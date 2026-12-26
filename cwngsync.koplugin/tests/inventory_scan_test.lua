package.path = "../?.lua;" .. package.path
-- The library scan a fresh process runs (cwng_inventory_scan.lua) finds the
-- books CWNGSync:getInventoryBooks would, and leaves to the parent what only
-- KOReader's own code can settle.
local has_lfs, lfs = pcall(require, "lfs")
if not has_lfs or not rawget(_G, "bit") then
    print("SKIP: inventory scan tests need LuaJIT and LuaFileSystem")
    return
end
local md5 = dofile("fixtures/fake_md5.lua")
local Scan = require("cwng_inventory_scan")

local root = os.tmpname()
os.remove(root)
local data = root .. "-data"
local function mkdir(path) assert(lfs.mkdir(path)) end
local function write(path, text)
    local file = assert(io.open(path, "wb"))
    file:write(text)
    file:close()
end
mkdir(root)
mkdir(data)
mkdir(data .. "/docsettings")
mkdir(root .. "/Author")
mkdir(root .. "/Author/Book.sdr")
mkdir(root .. "/Library")
local book_bytes = string.rep("b", 5000)
write(root .. "/Author/Book.epub", book_bytes)
write(root .. "/Author/Book.sdr/metadata.epub.lua", "return {}")
write(root .. "/Author/Second.PDF", "pdf bytes")
write(root .. "/notes.txt", "not a book")
-- An unknown type with book settings beside it: its settings may name a reader.
write(root .. "/Author/Comic.xyz", "x")
mkdir(root .. "/Author/Comic.sdr")
write(root .. "/Author/Comic.sdr/metadata.xyz.lua", "return { provider = 'x' }")
-- The same, with its settings in KOReader's docsettings folder.
write(root .. "/Elsewhere.abc", "a")
os.execute("mkdir -p '" .. data .. "/docsettings" .. root .. "/Elsewhere.sdr'")
write(data .. "/docsettings" .. root .. "/Elsewhere.sdr/metadata.abc.lua", "return {}")
-- Library placeholders: a recorded one, a recorded one that became the book,
-- an unrecorded one, and a book nobody recorded.
write(root .. "/Library/Cover.epub", "cover")
write(root .. "/Library/Grown.epub", "the whole book now")
write(root .. "/Library/Fresh.epub", "unrecorded cover")
write(root .. "/Library/Mine.epub", "copied by the reader")

local spec = {
    root = root,
    recursive = true,
    matching = "binary",
    suffixes = { epub = true, pdf = true },
    sidecar = { dir = data .. "/docsettings" },
    placeholders = {
        sizes = { [root .. "/Library/Cover.epub"] = 5, [root .. "/Library/Grown.epub"] = 5 },
        recorded = { [root .. "/Library/Cover.epub"] = true, [root .. "/Library/Grown.epub"] = true },
        prefix = root .. "/Library/",
        max_bytes = 1024 * 1024,
    },
}
local asked = {}
local deps = { lfs = lfs, md5 = md5, placeholderId = function(path)
    asked[#asked + 1] = path
    return path:find("Fresh", 1, true) and 7 or nil
end }

local result = Scan.run(spec, deps)
local found = {}
for _, item in ipairs(result.items) do found[item.path:sub(#root + 2)] = item end
local function count(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end

assert(count(found) == 4, "four books: " .. count(found))
assert(found["Author/Book.epub"] and found["Author/Second.PDF"], "books by type, in any case")
assert(found["Library/Grown.epub"], "a recorded cover that is now the book")
assert(found["Library/Mine.epub"], "a book the reader copied into the library")
assert(not found["notes.txt"], "not a type KOReader opens")
assert(not found["Library/Cover.epub"] and not found["Library/Fresh.epub"], "covers are not books on the device")
for _, path in ipairs(asked) do
    assert(path:find("/Library/", 1, true) and not path:find("Cover", 1, true) and not path:find("Grown", 1, true),
        "only unrecorded library files are opened as possible placeholders: " .. path)
end

local book = found["Author/Book.epub"]
assert(book.size == 5000 and type(book.mtime) == "number", "size and time from the file")
-- KOReader's partialMD5 samples 1 KB at 256 bytes, 1 KB and 4 KB (a short
-- read here), and stops at the first offset past the end.
local file = assert(io.open(root .. "/Author/Book.epub", "rb"))
local samples = {}
for i = -1, 10 do
    file:seek("set", bit.lshift(1024, 2 * i))
    local sample = file:read(1024)
    if not sample then break end
    samples[#samples + 1] = sample
end
file:close()
assert(book.checksum == md5(table.concat(samples)), "the partial checksum KOReader computes")

table.sort(result.candidates)
assert(#result.candidates == 2 and result.candidates[1] == root .. "/Author/Comic.xyz"
    and result.candidates[2] == root .. "/Elsewhere.abc",
    "unknown types with book settings, beside them or in docsettings, go to the parent")
print("PASS: the scan finds books, skips covers and hands settings-only types to the parent")

-- Filename matching: the digest is of the name, as getDocumentDigest gives it.
spec.matching = "filename"
result = Scan.run(spec, deps)
for _, item in ipairs(result.items) do
    assert(item.checksum == md5(item.path:match("([^/]+)$")), "filename digest for " .. item.path)
end
print("PASS: filename matching hashes the name")

-- A book whose bytes cannot be read: the parent has KOReader's cached value.
spec.matching = "binary"
local real_open = io.open
io.open = function(path, mode) -- luacheck: ignore 122
    if path:find("Second.PDF", 1, true) and mode == "rb" then return nil end
    return real_open(path, mode)
end
result = Scan.run(spec, deps)
io.open = real_open -- luacheck: ignore 122
assert(#result.unresolved == 1 and result.unresolved[1] == root .. "/Author/Second.PDF", "left to the parent")
print("PASS: an unreadable checksum is left to the parent")

-- Book settings in KOReader's legacy history folder count too.
spec.sidecar = { history_dir = data .. "/history" }
mkdir(data .. "/history")
local name = (root .. "/Odd.qqq"):gsub("(.*/)([^/]+)", "%1] %2"):gsub("/", "#")
write(root .. "/Odd.qqq", "q")
write(data .. "/history/[" .. name .. ".lua", "return {}")
result = Scan.run(spec, deps)
local odd = false
for _, path in ipairs(result.candidates) do odd = odd or path == root .. "/Odd.qqq" end
assert(odd, "history settings make a candidate")
print("PASS: legacy history settings are found")

-- A folder of the reader's own that also takes downloaded books: only the
-- library's are reported, and not those of an account that has left.
write(root .. "/Mine.epub", "mine")
write(root .. "/Ours [3].epub", "ours")
write(root .. "/Theirs [4].epub", "theirs")
result = Scan.run({ root = root, only_ours = true, left = { ["Theirs [4].epub"] = "bob" }, matching = "binary",
    suffixes = { epub = true }, sidecar = {} },
    { lfs = lfs, md5 = md5, isOurName = require("cwng_library").isOurName })
assert(#result.items == 1 and result.items[1].path == root .. "/Ours [3].epub", "only the library's own books")
print("PASS: a folder shared with the reader's own books reports only the library's")

os.execute("rm -r '" .. root .. "' '" .. data .. "'")
print("inventory scan tests passed")
