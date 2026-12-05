-- Only the transport runs in the child. Queue acknowledgements and UI
-- callbacks resume in the original KOReader process.
--
-- The child is a fork of the whole KOReader process. Its pages are shared with
-- the parent until either side writes to them, so a child costs little memory
-- only as long as it leaves the inherited Lua heap alone. A garbage collection
-- cycle writes a mark into every live object and so copies most of that heap,
-- and it can also run finalisers for objects the parent still owns. The child
-- therefore runs with the collector stopped; a download that would leave too
-- much garbage restarts it itself (see CWNGSyncClient). At most MAX_RUNNING
-- ordinary children exist at once, and one that outlives its deadline (LuaSocket's
-- timeouts do not cover a stuck DNS lookup) is killed.
--
-- One more slot is kept for urgent requests: reading positions, which are a
-- few hundred bytes each way. Without it a position waits behind two book
-- downloads or a library scan, and everything the reader does meanwhile is
-- held back until the comparison it waits for has an answer.
local UI = require("ui/uimanager")
local ffiutil = require("ffi/util")
local buffer = require("string.buffer")
local logger = require("logger")
local Worker = {}
local unpack = table.unpack or unpack
local function pack(...) return { n = select("#", ...), ... } end

local MAX_RUNNING = 2
local URGENT_SPARE = 1
local DEFAULT_DEADLINE = 120
local POLL_INTERVAL = 0.1

local running, ordinary = 0, 0
local waiting, waiting_urgent = {}, {}

function Worker.start(fn)
    return function(...)
        local co = coroutine.create(fn)
        local ok, err = coroutine.resume(co, ...)
        if not ok then logger.warn("CWNG background continuation:", err) end
    end
end

local function admits(urgent)
    if running >= MAX_RUNNING + URGENT_SPARE then return false end
    return urgent or ordinary < MAX_RUNNING
end

local function take(urgent)
    running = running + 1
    if not urgent then ordinary = ordinary + 1 end
end

-- The optional sleep-screen transfer yields to ordinary work. Its own
-- cancellation/timeout code keeps the reservation until it reaps the child.
local idle_task
local startIdleTask

-- A woken waiter is counted as running from here, before its scheduled
-- callback runs, so no other request can take its place in between.
local function release(urgent)
    running = running - 1
    if not urgent then ordinary = ordinary - 1 end
    while true do
        local queue = (#waiting_urgent > 0 and admits(true)) and waiting_urgent
            or (#waiting > 0 and admits(false)) and waiting or nil
        if not queue then break end
        local nextco = table.remove(queue, 1)
        take(queue == waiting_urgent)
        UI:scheduleIn(0, function()
            local ok, err = coroutine.resume(nextco)
            if not ok then logger.warn("CWNG background continuation:", err) end
        end)
    end
    if running == 0 and idle_task then UI:scheduleIn(0, startIdleTask) end
end

startIdleTask = function()
    if running ~= 0 or not idle_task then return end
    local task = idle_task
    idle_task = nil
    take(false)
    UI:preventStandby()
    local freed = false
    local function free()
        if freed then return end
        freed = true
        UI:allowStandby()
        release(false)
    end
    -- A transfer that fails to start must not keep the slot for good.
    local ok, err = pcall(task, free)
    if not ok then
        logger.warn("CWNG idle transfer failed:", err)
        free()
    end
end

-- task(free): free() gives the slot back, once, when the transfer has ended.
function Worker.whenIdle(task)
    assert(not idle_task, "sleep-screen transfer already waiting")
    idle_task = task
    startIdleTask()
    return function()
        if idle_task == task then idle_task = nil end
    end
end

-- deadline: seconds the child may run before it is killed.
-- urgent: a small, time-sensitive request that may use the spare slot.
function Worker.await(task, deadline, urgent)
    local co = assert(coroutine.running(), "CWNG network request outside continuation")
    deadline = deadline or DEFAULT_DEADLINE
    urgent = urgent and true or false
    UI:preventStandby()
    if admits(urgent) then
        take(urgent)
    else
        local queue = urgent and waiting_urgent or waiting
        queue[#queue + 1] = co
        coroutine.yield()
    end
    -- An anonymous file can hold a manifest larger than a pipe buffer.
    local reply = io.tmpfile()
    if not reply then
        release(urgent)
        UI:allowStandby()
        error("CWNG could not allocate worker reply")
    end
    local started_worker, worker_pid = pcall(ffiutil.runInSubProcess, function()
        collectgarbage("stop")
        local result = pack(pcall(task))
        if not result[1] then
            result = pack(false, "CWNG network worker failed: " .. tostring(result[2]))
        end
        assert(reply:write(buffer.encode(result)))
        assert(reply:flush())
    end)
    local pid = started_worker and tonumber(worker_pid)
    if not pid or pid <= 0 then
        reply:close()
        release(urgent)
        UI:allowStandby()
        error("CWNG could not start network worker")
    end
    local started = os.time()
    local killed = false
    local function collect()
        if not ffiutil.isSubProcessDone(pid) then
            if not killed and os.time() - started > deadline and ffiutil.terminateSubProcess then
                killed = true
                logger.warn("CWNG network worker timed out after", deadline, "seconds")
                ffiutil.terminateSubProcess(pid)
            end
            UI:scheduleIn(POLL_INTERVAL, collect)
            return
        end
        local ok, result = pcall(function()
            assert(reply:seek("set", 0))
            return buffer.decode(assert(reply:read("*a")))
        end)
        reply:close()
        release(urgent)
        UI:allowStandby()
        if killed then
            result = pack(false, "timeout: the request took too long")
        elseif not ok then
            result = pack(false, "CWNG network worker returned no reply")
        end
        local resumed, err = coroutine.resume(co, unpack(result, 1, result.n))
        if not resumed then logger.warn("CWNG background continuation:", err) end
    end
    UI:scheduleIn(POLL_INTERVAL, collect)
    local result = pack(coroutine.yield())
    if not result[1] then error(result[2]) end
    return unpack(result, 2, result.n)
end

return Worker
