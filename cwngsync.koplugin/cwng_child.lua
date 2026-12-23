-- One job in a LuaJIT process of its own (cwng_background.lua).
--
-- It is started from KOReader's directory, so setupkoenv finds the same native
-- modules KOReader uses (LuaSocket, LuaSec and its certificates). stdin
-- carries the job, sign-in included, so that never shows on a command line.
-- The results go to descriptor 3. A process that cannot set itself up exits
-- without any, and KOReader then does the work itself.
local buffer = require("string.buffer")
local REPLY_FD = 3
local function pack(...) return { n = select("#", ...), ... } end

local jobs = {}

-- Downloads spec.files one after the other: { url, headers, path } each.
-- Returns a list with each one's results from Fetch.toFile. After
-- spec.stop_after requests in a row that got no answer the rest are left out:
-- each would only wait out its timeouts too.
function jobs.fetch(spec)
    local http = require("socket.http")
    local socket = require("socket")
    -- What socketutil:set_timeout does in KOReader. socketutil itself loads
    -- KOReader's device module, which has no business here.
    http.TIMEOUT = spec.block
    local has_https, https = pcall(require, "ssl.https")
    if has_https then https.TIMEOUT = spec.block end
    if spec.user_agent then http.USERAGENT = spec.user_agent end
    local tcp = socket.tcp
    socket.tcp = function(...)
        local sock, err = tcp(...)
        if not sock then return sock, err end
        sock:settimeout(spec.block, "b")
        sock:settimeout(spec.total, "t")
        return sock
    end
    local Fetch = require("cwng_fetch")
    return function()
        local results, unanswered = {}, 0
        for i, file in ipairs(spec.files) do
            results[i] = pack(Fetch.toFile(file))
            unanswered = results[i][1] and 0 or unanswered + 1
            if spec.stop_after and unanswered >= spec.stop_after then break end
        end
        return results
    end
end

-- cwng_inventory_scan.lua.
function jobs.scan(spec)
    local deps = {
        lfs = require("libs/libkoreader-lfs"),
        md5 = require("ffi/sha2").md5,
        isOurName = require("cwng_library").isOurName,
    }
    -- Runtime.readPlaceholderId: a placeholder is a small archive naming its
    -- book. Without libarchive no file is taken for one, as in KOReader.
    local has_archiver, Archiver = pcall(require, "ffi/archiver")
    local has_json, Json = pcall(require, "json")
    if has_archiver and spec.placeholders then
        deps.placeholderId = function(path)
            local attributes = deps.lfs.attributes(path)
            if not attributes or attributes.mode ~= "file" or attributes.size > spec.placeholders.max_bytes then
                return nil
            end
            local arc = Archiver.Reader:new()
            if not arc:open(path) then return nil end
            local ok, content = pcall(function()
                for entry in arc:iterate() do
                    if entry.path == "META-INF/cwng-placeholder.json" then
                        return arc:extractToMemory(entry.path)
                    end
                end
            end)
            pcall(arc.close, arc)
            if not ok or type(content) ~= "string" or content == "" then return nil end
            if has_json then
                local decoded, data = pcall(Json.decode, content)
                if decoded and type(data) == "table" then return tonumber(data.book_id) end
                return nil
            end
            return tonumber(content:match('"book_id"%s*:%s*"?(%d+)'))
        end
    end
    local Scan = require("cwng_inventory_scan")
    return function() return Scan.run(spec, deps) end
end

local dir = (arg and arg[0] or ""):match("^(.*/)") or "./"
local ready, run = pcall(function()
    require("setupkoenv")
    package.path = dir .. "?.lua;" .. package.path
    local request = buffer.decode(io.stdin:read("*a"))
    return assert(jobs[request.job], "unknown job")(request.spec)
end)
if not ready then
    io.stderr:write("CWNGSync background process could not start: ", tostring(run), "\n")
    os.exit(127)
end

local results = pack(pcall(run))
if results[1] then
    results = pack(unpack(results, 2, results.n))
else
    results = pack(false, tostring(results[2]))
end
local reply = buffer.encode(results)
-- Lua has no file object for descriptor 3; write to it directly.
local ffi = require("ffi")
if not pcall(require, "ffi/posix_h") then
    pcall(ffi.cdef, "long write(int, const void *, unsigned long);")
end
local bytes = ffi.cast("const char *", reply)
local written = 0
while written < #reply do
    local n = tonumber(ffi.C.write(REPLY_FD, bytes + written, #reply - written))
    if not n or n <= 0 then os.exit(1) end
    written = written + n
end
os.exit(0)
