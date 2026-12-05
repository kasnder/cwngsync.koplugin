-- Run the real inventory entry point with a worker paused until the next UI tick.
-- Enumeration and hashing belong to the child; only the parent may start an
-- upload, and only for the account that requested the scan. Free space is one
-- statfs call, made by the parent for the folder the child scanned.
local f = assert(io.open("../main.lua"))
local source = f:read("*a")
f:close()
local method = assert(source:match("(function CWNGSync:reportInventory%(.-)\nfunction CWNGSync:getDeliveryRootPath"))
local worker, job, resume, in_child = {}, nil, nil, false
function worker.start(fn)
    return function(...)
        local co = coroutine.create(fn)
        assert(coroutine.resume(co, ...))
        resume = function(...)
            assert(coroutine.resume(co, ...))
        end
    end
end
function worker.await(fn)
    job = fn
    return coroutine.yield()
end

local sent, ended = 0, nil
local fake = {
    settings = { username = "reader", password = "test", server = "https://example.invalid" },
    accountOwner = function(self) return self.settings.server end,
    path = ".", device_id = "reader",
    getInventoryBooks = function() assert(in_child); return {"file"}, "/books" end,
    buildInventory = function(_, paths) assert(in_child and paths[1]=="file"); return {{checksum="digest"}} end,
    getStorageSpace = function(_, root) assert(not in_child and root == "/books"); return 10, 20 end,
    inventoryScanJob = function() assert(not in_child); return nil end,
    completeInventory = function(_, scan) assert(not in_child); return scan.items end,
}
local client = {report_inventory = function(_, _, _, _, _, items, free, total, cb)
    assert(not in_child and items[1].checksum == "digest" and free == 10 and total == 20)
    sent = sent + 1
    cb(true, {})
end}
local env = setmetatable({
    CWNGSync=fake, Worker=worker, Device={model="test"}, logger={info=function() end, warn=function() end},
    ensureServerConfigured=function() return true end, NetworkMgr={isConnected=function() return true end},
    UIManager={show=function() end}, InfoMessage={new=function(_, x) return x end}, T=function(s) return s end,
    require=function() return {new=function() return client end} end, _=function(s) return s end,
}, {__index=_G})
assert(load(method, "inventory", "t", env))()
local function begin()
    ended=nil
    fake:reportInventory(false,false,function(ok) ended=ok end)
    assert(ended==nil and job)
end
local function finish()
    in_child=true
    local scan=job()
    in_child=false
    resume(scan)
end
begin()
assert(sent==0)
finish()
assert(sent==1 and ended==true)
begin()
fake.settings.password="other"
finish()
assert(sent==1 and ended==false)
fake.settings.password="test"

-- A second caller while a scan runs joins it: one scan, both told.
local joined
begin()
local first_job, first_resume = job, resume
job = nil
fake:reportInventory(false,false,function(ok) joined=ok end)
assert(job==nil, "a second scan must not start while one runs")
job, resume = first_job, first_resume
finish()
assert(sent==2 and ended==true and joined==true)

-- An error after the scan still tells the caller, so the delivery check
-- waiting on it releases its lock; the next scan can start.
local original_new = env.require
env.require=function() error("client unavailable") end
begin()
finish()
assert(ended==false, "a failure must reach on_complete")
env.require=original_new
begin()
finish()
assert(sent==3 and ended==true)
print("inventory_worker tests passed")
