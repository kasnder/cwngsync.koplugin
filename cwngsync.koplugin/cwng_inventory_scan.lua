-- The library scan behind the device inventory, for a fresh LuaJIT process
-- (cwng_child.lua).
--
-- In a fork of KOReader even the folder walk is expensive: each small
-- allocation lands in a gap of the inherited heap and copies a whole page, so
-- a few hundred books cost tens of MB (cwng_network_worker.lua). This module
-- does what CWNGSync:getInventoryBooks and CWNGSync:buildInventory do without
-- KOReader's frontend. What it needs from KOReader (the file types it opens,
-- where book settings live, the library's placeholder records) the parent
-- sends in `spec`.
--
-- Two cases are left to the parent, which has KOReader's own code for them:
-- a file of an unknown type with book settings next to it ("candidates": its
-- settings may name a reader for it), and a book whose checksum could not be
-- read from the file ("unresolved": KOReader may have one cached).
--
-- spec:
--   root          the folder to scan
--   matching      "filename" or "binary", as the plugin's document_matching
--   suffixes      set of lower-case suffixes KOReader opens
--   sidecar       { dir = docsettings dir, hash_dir = or nil, history_dir = or nil }
--   placeholders  nil, or { sizes = { [path] = size }, recorded = { [path] = true },
--                  prefix = library folder with a trailing slash, or nil,
--                  max_bytes = the largest file that can be a placeholder }
-- deps: lfs, md5 (KOReader's ffi/sha2 md5), placeholderId(path) or nil.
local Scan = {}

-- The path the server knows a book by: relative to the scanned folder.
function Scan.relativePath(path, root_path)
    if root_path and path:sub(1, #root_path) == root_path
            and (root_path:sub(-1) == "/"
                or path:sub(#root_path + 1, #root_path + 1) == "/") then
        local relative = path:sub(#root_path + 1):gsub("^/+", "")
        if relative ~= "" then
            return relative
        end
    end
    return path:match("([^/]+)$")
end

-- KOReader's util.findFiles, recursive.
local function findFiles(lfs, dir, cb)
    local function scan(current)
        local ok, iter, dir_obj = pcall(lfs.dir, current)
        if not ok then return end
        for f in iter, dir_obj do
            local path = current .. "/" .. f
            local attr = lfs.attributes(path) or {}
            if attr.mode == "directory" then
                if f ~= "." and f ~= ".." then scan(path) end
            elseif attr.mode == "file" or attr.mode == "link" then
                cb(path)
            end
        end
    end
    scan(dir)
end

-- KOReader's util.partialMD5.
local function partialMD5(md5, path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local ok, digest = pcall(function()
        local update = md5()
        for i = -1, 10 do
            file:seek("set", bit.lshift(1024, 2 * i))
            local sample = file:read(1024)
            if sample then update(sample) else break end
        end
        return update()
    end)
    pcall(file.close, file)
    if ok and type(digest) == "string" and digest ~= "" then return digest end
    return nil
end

-- DocumentRegistry's getSuffix: everything after the path's last dot.
local function suffixOf(path)
    if not path:find("%.") then return "" end
    local _, suffix = path:match("(.*)%.(.*)")
    return suffix:lower()
end

-- Whether DocSettings:findSidecarFile would find book settings for `path`.
local function hasSidecar(spec, deps, path)
    local lfs = deps.lfs
    local function isFile(file) return lfs.attributes(file, "mode") == "file" end
    local filename = "metadata." .. (path:match(".*%.(.+)") or "_") .. ".lua"
    local base = path:match("(.*)%.") or path
    local sidecar = spec.sidecar or {}
    if isFile(base .. ".sdr/" .. filename) then return true end
    if sidecar.dir and isFile(sidecar.dir .. base .. ".sdr/" .. filename) then return true end
    if sidecar.hash_dir then
        local digest = partialMD5(deps.md5, path)
        local dir = digest and string.format("%s/%s/%s.sdr", sidecar.hash_dir, digest:sub(1, 2), digest)
            or base .. ".sdr"
        if isFile(dir .. "/" .. filename) then return true end
    end
    if sidecar.history_dir then
        local name = path:gsub("(.*/)([^/]+)", "%1] %2"):gsub("/", "#")
        if isFile(sidecar.history_dir .. "/[" .. name .. ".lua") then return true end
    end
    return false
end

-- Runtime:libraryPlaceholderTest.
local function isPlaceholder(spec, deps, path)
    local placeholders = spec.placeholders
    if not placeholders then return false end
    local size = placeholders.sizes and placeholders.sizes[path]
    if size then return deps.lfs.attributes(path, "size") == size end
    local prefix = placeholders.prefix
    if (placeholders.recorded and placeholders.recorded[path]) or not prefix
            or path:sub(1, #prefix) ~= prefix then
        return false
    end
    return deps.placeholderId ~= nil and deps.placeholderId(path) ~= nil
end

local function digestOf(spec, deps, path)
    if spec.matching == "filename" then
        local filename = path:match("([^/]+)$")
        return filename and deps.md5(filename)
    end
    return partialMD5(deps.md5, path)
end

function Scan.run(spec, deps)
    local lfs = deps.lfs
    local suffixes = spec.suffixes or {}
    local result = { root = spec.root, items = {}, candidates = {}, unresolved = {}, skipped = {} }
    local books = {}
    findFiles(lfs, spec.root, function(path)
        local known = suffixes[suffixOf(path)]
        if not known and not hasSidecar(spec, deps, path) then return end
        if isPlaceholder(spec, deps, path) then return end
        if known then
            books[#books + 1] = path
        else
            result.candidates[#result.candidates + 1] = path
        end
    end)
    for _, path in ipairs(books) do
        local checksum = digestOf(spec, deps, path)
        local attributes = lfs.attributes(path)
        local lpath = Scan.relativePath(path, spec.root)
        if not checksum then
            result.unresolved[#result.unresolved + 1] = path
        elseif lpath and type(attributes) == "table"
                and type(attributes.size) == "number"
                and type(attributes.modification) == "number" then
            result.items[#result.items + 1] = {
                lpath = lpath,
                checksum = checksum,
                size = math.floor(attributes.size),
                mtime = math.floor(attributes.modification),
            }
        else
            result.skipped[#result.skipped + 1] = path
        end
    end
    return result
end

return Scan
