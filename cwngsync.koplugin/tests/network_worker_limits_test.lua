package.path = "../?.lua;" .. package.path
-- The worker's memory guards: at most two children at once, a child past its
-- deadline is killed, and a child runs with the garbage collector stopped.
local ffi = require("ffi")
ffi.cdef[[int fork(void); void _exit(int); int waitpid(int,int*,int); int usleep(unsigned int); int kill(int,int);]]
local queue, holds = {}, 0
package.loaded["ui/uimanager"] = {
    scheduleIn = function(_, _, fn) queue[#queue + 1] = fn end,
    preventStandby = function() holds = holds + 1 end,
    allowStandby = function() holds = holds - 1 end,
}
local live, most = 0, 0
local killed = {}
package.loaded["ffi/util"] = {
    runInSubProcess = function(fn)
        local pid = ffi.C.fork(); assert(pid >= 0)
        if pid == 0 then local ok = pcall(fn); ffi.C._exit(ok and 0 or 1) end
        live = live + 1
        if live > most then most = live end
        return pid
    end,
    isSubProcessDone = function(pid)
        local done = ffi.C.waitpid(pid, nil, 1) == pid
        if done then live = live - 1 end
        return done
    end,
    terminateSubProcess = function(pid) killed[#killed + 1] = pid; ffi.C.kill(pid, 9) end,
}
package.loaded.logger = { warn = function() end }

local function run_until(check, rounds)
    for _ = 1, rounds or 1000 do
        if check() then return end
        local fn = table.remove(queue, 1)
        if fn then fn() end
        ffi.C.usleep(2000)
    end
    error("timed out")
end

local Worker = require("cwng_network_worker")

-- A KOReader launcher hook can raise. Every failed request must release its
-- slot and standby hold so subsequent requests can still run.
local launcher = package.loaded["ffi/util"]
local normal_launch = launcher.runInSubProcess
launcher.runInSubProcess = function() error("worker startup hook failed") end
local failures = 0
for _ = 1, 3 do
    Worker.start(function()
        local ok = pcall(Worker.await, function() end)
        if not ok then failures = failures + 1 end
    end)()
end
assert(failures == 3 and holds == 0 and #queue == 0)
launcher.runInSubProcess = normal_launch

-- Five slow requests: never more than two children alive.
local finished = 0
for i = 1, 5 do
    Worker.start(function()
        local value = Worker.await(function() ffi.C.usleep(100000); return i end)
        assert(value == i)
        finished = finished + 1
    end)()
end
assert(holds == 5, "every waiting request holds off standby")
run_until(function() return finished == 5 end)
assert(most == 2, "at most two children ran at once, saw " .. most)
assert(holds == 0 and live == 0)
print("PASS: five requests ran two at a time and all completed.")

-- A completed request chains a second one before its queued waiter wakes.
local completed = 0
local function fetch(delay)
    Worker.await(function() ffi.C.usleep(delay); return true end)
end
Worker.start(function() fetch(10000); fetch(120000); completed = completed + 1 end)()
Worker.start(function() fetch(240000); completed = completed + 1 end)()
Worker.start(function() fetch(120000); completed = completed + 1 end)()
run_until(function() return completed == 3 end)
assert(most == 2 and holds == 0 and live == 0, "a queued waiter must retain its slot")

-- A position request uses the spare slot instead of waiting behind two
-- long transfers; a third ordinary request still waits.
most = 0
local long_done, urgent_done, third_started = 0, false, nil
for _ = 1, 2 do
    Worker.start(function() fetch(400000); long_done = long_done + 1 end)()
end
Worker.start(function()
    Worker.await(function() return true end, nil, true)
    urgent_done = true
end)()
Worker.start(function()
    Worker.await(function() return true end)
    third_started = long_done
end)()
run_until(function() return urgent_done end)
assert(long_done == 0, "the urgent request finished while both transfers still ran")
run_until(function() return third_started ~= nil end)
assert(third_started >= 1, "an ordinary request waited for an ordinary slot")
run_until(function() return long_done == 2 end)
assert(most == 3 and holds == 0 and live == 0, "two transfers plus one urgent request, saw " .. most)
print("PASS: a position request did not wait behind two transfers.")

-- An idle transfer that throws while starting gives its slot and its standby
-- hold back, so the next idle transfer and ordinary requests still run.
local idle_ran = false
Worker.whenIdle(function() error("could not start") end)
assert(holds == 0, "a failed idle start releases its standby hold")
Worker.whenIdle(function(free) idle_ran = true; free(); free() end)
assert(idle_ran and holds == 0, "the slot came back and freeing twice is harmless")
local after = false
Worker.start(function() Worker.await(function() return true end); after = true end)()
run_until(function() return after end)
assert(live == 0 and holds == 0)
print("PASS: a failed idle transfer released its slot.")

-- A child past its deadline is killed and the caller gets a timeout.
local outcome
Worker.start(function()
    local ok, err = pcall(Worker.await, function() ffi.C.usleep(10 * 1000000); return true end, 0)
    outcome = { ok = ok, err = err }
end)()
-- os.time() has one-second resolution: wait for it to move past the deadline.
run_until(function() return outcome ~= nil end, 2000)
assert(not outcome.ok and tostring(outcome.err):find("timeout", 1, true), tostring(outcome.err))
assert(#killed == 1 and holds == 0 and live == 0)
print("PASS: a child past its deadline was killed and reported a timeout.")

-- The child does not collect: 32 MB of dropped strings stay counted.
local grew
Worker.start(function()
    grew = Worker.await(function()
        local before = collectgarbage("count")
        for _ = 1, 32 do local _ = string.rep("x", 1024 * 1024 - 1) .. tostring(math.random()) end
        return collectgarbage("count") - before
    end)
end)()
run_until(function() return grew ~= nil end)
assert(grew > 30 * 1024, "the child's collector ran: grew only " .. grew .. " KB")
print("PASS: the child ran with the garbage collector stopped.")
print("network_worker_limits tests passed")
