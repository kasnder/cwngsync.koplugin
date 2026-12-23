-- The copy of KoboReader.sqlite made before the plugin first writes to it.
package.path = "../?.lua;" .. package.path
local Provider = require("kobo_sqlite_provider")
local DB = "/mnt/onboard/.kobo/KoboReader.sqlite"
local bytes = string.rep("0123456789abcdef", 160 * 1024) .. "end" -- 2.5 MB and a bit
local real_open, real_remove = io.open, os.remove
local position, largest, written, removed, room
io.open = function(path, mode) -- luacheck: ignore
    if path == DB then
        return {
            read = function(_, n)
                assert(type(n) == "number", "the database is not read in one go")
                if position > #bytes then return nil end
                local chunk = bytes:sub(position, position + n - 1)
                position, largest = position + n, math.max(largest, #chunk)
                return chunk
            end,
            close = function() return true end,
        }
    end
    assert(path:find(DB .. ".cwn-bak-", 1, true) == 1 and mode == "wb", path)
    return {
        write = function(self, chunk)
            if #written >= room then return nil, "No space left on device" end
            written[#written + 1] = chunk
            return self
        end,
        close = function() return true end,
    }
end
os.remove = function(path) removed = path return true end -- luacheck: ignore

position, largest, written, room = 1, 0, {}, 99
local backup = Provider.backup()
assert(type(backup) == "string" and removed == nil, "a backup is made")
assert(table.concat(written) == bytes, "whole")
assert(largest <= 1024 * 1024, "a megabyte at a time")

position, written, room = 1, {}, 1
assert(Provider.backup() == false, "a backup that did not fit is not taken for one")
assert(removed and removed:find(".cwn-bak-", 1, true), "and does not stay behind")
io.open, os.remove = real_open, real_remove -- luacheck: ignore
print("kobo backup tests passed")
