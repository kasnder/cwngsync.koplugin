package.path = "../?.lua;" .. package.path
local provider = require("kobo_sqlite_provider")
local reads, removed, closed = 0, nil, 0
local function close()
    closed = closed + 1
    return true
end
local input = {
    read = function(_, size)
        assert(size == 1024 * 1024)
        reads = reads + 1
        if reads == 1 then return "first chunk" end
        return nil, "I/O error"
    end,
    close = close,
}
local output = { write = function(_, data) assert(data == "first chunk"); return true end, close = close }
local open, remove = io.open, os.remove
io.open = function(_, mode) return mode == "rb" and input or output end
os.remove = function(path) removed = path end
local result = provider.backup()
io.open, os.remove = open, remove
assert(result == false and closed == 2 and removed:find(".cwn-bak-", 1, true))
print("Kobo backup read-error test passed")
