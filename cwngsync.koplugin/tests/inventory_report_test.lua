-- The device inventory while its scan runs outside KOReader's process: one
-- report at a time, in order, and none for an account that has left. The
-- functions are taken from main.lua as they are, as in delivery_collection_test.lua.
local source_file = assert(io.open("../main.lua", "r"))
local source = source_file:read("*a")
source_file:close()
local first = assert(source:find("-- What cwng_inventory_scan.lua found", 1, true))
local last = assert(source:find("\nfunction CWNGSync:collectDeliveries", first, true))
last = assert(source:find("client:report_inventory(", first, true), last)
last = select(2, assert(source:find("\nend\n", last, true)))

local function assertEqual(actual, expected, message)
    if actual ~= expected then
        error(message .. "\nexpected: " .. tostring(expected) .. "\nactual: " .. tostring(actual), 2)
    end
end

local scans, sent, blocking = {}, {}, 0
local available = true
local CWNGSync = {}
local env = setmetatable({
    CWNGSync = CWNGSync,
    Background = {
        available = function() return available end,
        run = function(fn) assert(coroutine.resume(coroutine.create(fn))) end,
        request = function()
            scans[#scans + 1] = coroutine.running()
            return coroutine.yield()
        end,
    },
    Reach = { tryNow = function() end },
    NetworkMgr = { willRerunWhenOnline = function() return false end },
    Device = { model = "Kindle" },
    logger = { info = function() end, warn = function() end },
    inventoryRelativePath = function(path, root) return path:sub(#root + 2) end,
    ensureServerConfigured = function() return true end,
    _ = function(text) return text end,
    require = function(name)
        if name == "document/documentregistry" then
            return { hasProvider = function(_, path) return path:find("known", 1, true) ~= nil end }
        end
        assert(name == "CWNGSyncClient")
        return { new = function() return { report_inventory = function(_, username, _, _, _, inventory, _, _, done)
            local names = {}
            for i, item in ipairs(inventory) do names[i] = item.lpath end
            sent[#sent + 1] = username .. ":" .. table.concat(names, ",")
            done(true, {})
        end } end }
    end,
}, { __index = _G })
local chunk = source:sub(first, last)
local loaded
if setfenv then -- luacheck: ignore
    loaded = assert(loadstring(chunk, "inventory")) -- luacheck: ignore
    setfenv(loaded, env) -- luacheck: ignore
else
    loaded = assert(load(chunk, "inventory", "t", env))
end
loaded()

local plugin = setmetatable({ settings = { server = "s", username = "ann", password = "p" }, path = "" },
    { __index = CWNGSync })
function plugin:inventoryScanJob() return { job = "scan", spec = { root = "/books" } } end
function plugin:getStorageSpace() return 1, 2 end
function plugin:stillConcerned()
    local username = self.settings.username
    return function() return self.settings.username == username end
end
function plugin:getInventoryBooks() blocking = blocking + 1 return { "/books/here.epub" }, "/books" end
function plugin:buildInventory(paths, root)
    local items = {}
    for i, path in ipairs(paths) do items[i] = { lpath = path:sub(#root + 2) } end
    return items
end
local told = {}
local function report(name)
    plugin:reportInventory(false, false, function(ok, _, reason) told[#told + 1] = name .. "=" .. tostring(ok or reason) end)
end
local function answer(...) assert(coroutine.resume(table.remove(scans, 1), ...)) end
local function found(name, more)
    local scan = { items = { { path = "/books/" .. name } }, candidates = {}, unresolved = {}, skipped = {} }
    for key, value in pairs(more or {}) do scan[key] = value end
    return scan
end

report("first")
report("second")
report("third")
assertEqual(#scans .. "/" .. #sent, "1/0", "one scan at a time")
answer(true, found("a.epub", { candidates = { "/books/x.known", "/books/y.txt" }, unresolved = { "/books/z.epub" } }))
assertEqual(sent[1], "ann:a.epub,x.known,z.epub", "with what only KOReader could settle")
assertEqual(told[1], "first=true", "the first caller is told")
assertEqual(#scans, 1, "what was asked for meanwhile gets a scan of its own")
answer(true, found("b.epub"))
answer(true, found("c.epub"))
assertEqual(table.concat(told, " "), "first=true second=true third=true", "in turn")
assertEqual(sent[3], "ann:c.epub", "each with what it found")

report("left")
plugin.settings.username = "bob"
answer(true, found("anns.epub"))
assertEqual(told[4] .. "/" .. #sent, "left=the account changed/3", "one account's books are not reported for another")

report("slow")
answer(true, false, "timeout")
assertEqual(told[5] .. "/" .. blocking, "slow=timeout/0", "a scan that takes too long is not repeated in KOReader")
report("broken")
answer(false)
assertEqual(sent[4] .. "/" .. blocking, "bob:here.epub/1", "without a process KOReader scans as before")
available = false
report("android")
assertEqual(sent[5] .. "/" .. blocking .. "/" .. #scans, "bob:here.epub/2/0", "and does not try one where there is none")
assertEqual(told[7], "android=true", "with the same outcome")
print("inventory report tests passed")
