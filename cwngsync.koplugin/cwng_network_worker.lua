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
--
-- Two jobs cannot work that way: a book download, whose every received chunk
-- is new garbage, and the library scan, whose folder walk makes thousands of
-- small allocations. In a fork each of those copies a page of the inherited
-- heap, so either can cost as much memory as KOReader itself. Where KOReader's
-- own ./luajit can be started (Kindle, Kobo, PocketBook, desktop), they run
-- instead in a fresh process that inherits nothing: the fork is replaced by
-- exec() before it touches a page (cwng_child.lua). Elsewhere (Android has no
-- such binary), or once a fresh process has failed to start, they run in a
-- fork as before.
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
-- nil: not checked yet; false: fresh processes are not available.
local fresh_root
local lfs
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

-- KOReader's directory, if a fresh ./luajit can be started from it: the
-- current directory, where KOReader's start scripts put it.
function Worker.freshRoot()
    if fresh_root == nil then
        fresh_root = false
        local has_lfs, module = pcall(require, "libs/libkoreader-lfs")
        lfs = has_lfs and module or nil
        local dir = lfs and lfs.currentdir()
        if dir then
            local function exists(name)
                local file = io.open(dir .. "/" .. name, "rb")
                if file then file:close() end
                return file ~= nil
            end
            if exists("luajit") and exists("setupkoenv.lua") then fresh_root = dir end
        end
    end
    return fresh_root or nil
end

local CHILD_SCRIPT = (debug.getinfo(1, "S").source:match("^@(.*/)") or "./") .. "cwng_child.lua"

-- Replace the forked child with ./luajit running cwng_child.lua. Its stdin is
-- the anonymous request file; descriptor 3 is the reply file.
-- Not stdout: KOReader's own modules print to it while they load (ffi/loadlib
-- reports "has monolibtic? yes"), and that text would spoil the reply. Its
-- stdout stays KOReader's, so what it prints lands in crash.log.
local function execFresh(root, request, reply, cwd)
    local ffi = require("ffi")
    local C = ffi.C
    require("ffi/posix_h")
    -- setupkoenv's paths are relative to KOReader's directory.
    pcall(ffi.cdef, "int chdir(const char *);")
    if C.chdir(root) ~= 0 then C._exit(127) end
    local luajit = root .. "/luajit"
    local script = CHILD_SCRIPT
    if script:sub(1, 1) ~= "/" then script = (cwd or root) .. "/" .. script end
    local input_fd, reply_fd = C.fileno(request), C.fileno(reply)
    if C.dup2(input_fd, 0) < 0 or C.dup2(reply_fd, 3) < 0 then C._exit(127) end
    if input_fd > 3 then C.close(input_fd) end
    if reply_fd > 3 then C.close(reply_fd) end
    C.execl(luajit, luajit, script, nil)
    -- exec failed: no reply tells the parent to fall back to a fork.
    C._exit(127)
end

-- Start one child for the slot already taken. Returns its pid, the reply
-- file and nil, or nil and nil and a reason.
local function spawn(task, fresh)
    -- An anonymous file can hold a manifest larger than a pipe buffer.
    local reply = io.tmpfile()
    if not reply then return nil, nil, "CWNG could not allocate worker reply" end
    local root = fresh and Worker.freshRoot()
    -- A relative script path is relative to where KOReader runs now.
    local cwd = root and lfs.currentdir() or nil
    local started_worker, worker_pid
    if root then
        -- Prepare stdin before the fork so a large scan never waits for the
        -- child to start reading. The child inherits its own descriptor.
        local request = io.tmpfile()
        if not request then
            reply:close()
            return nil, nil, "CWNG could not allocate worker request"
        end
        local prepared = pcall(function()
            assert(request:write(buffer.encode(fresh)))
            assert(request:seek("set", 0))
        end)
        if prepared then
            started_worker, worker_pid = pcall(ffiutil.runInSubProcess, function()
                execFresh(root, request, reply, cwd)
            end)
        end
        request:close()
        if not prepared then
            reply:close()
            return nil, nil, "CWNG could not prepare worker request"
        end
    else
        started_worker, worker_pid = pcall(ffiutil.runInSubProcess, function()
            collectgarbage("stop")
            local result = pack(pcall(task))
            if not result[1] then
                result = pack(false, "CWNG network worker failed: " .. tostring(result[2]))
            end
            assert(reply:write(buffer.encode(result)))
            assert(reply:flush())
        end)
    end
    local pid = started_worker and tonumber(worker_pid)
    if not pid or pid <= 0 then
        reply:close()
        return nil, nil, "CWNG could not start network worker"
    end
    return pid, reply, nil, root and true or false
end

-- Wait in the coroutine for the child to end. Returns ok and the decoded
-- result, or false and a reason; `unanswered` is true when the child wrote no
-- reply it could read.
local function collect(co, pid, reply, deadline)
    local started = os.time()
    local killed = false
    local function poll()
        if not ffiutil.isSubProcessDone(pid) then
            if not killed and os.time() - started > deadline and ffiutil.terminateSubProcess then
                killed = true
                logger.warn("CWNG network worker timed out after", deadline, "seconds")
                ffiutil.terminateSubProcess(pid)
            end
            UI:scheduleIn(POLL_INTERVAL, poll)
            return
        end
        local data
        local ok, result = pcall(function()
            assert(reply:seek("set", 0))
            data = reply:read("*a")
            if not data or data == "" then return nil end
            return buffer.decode(data)
        end)
        reply:close()
        if not ok then
            -- The start of it says what wrote it instead.
            local start = tostring(data or ""):sub(1, 60):gsub("[^%w%p ]", "?")
            logger.warn("CWNG network worker reply unreadable:", start)
        end
        local resumed, err
        if killed then
            resumed, err = coroutine.resume(co, false, "timeout: the request took too long")
        elseif not ok or result == nil then
            resumed, err = coroutine.resume(co, false, "CWNG network worker returned no reply", true)
        else
            resumed, err = coroutine.resume(co, true, result)
        end
        if not resumed then logger.warn("CWNG background continuation:", err) end
    end
    UI:scheduleIn(POLL_INTERVAL, poll)
    return coroutine.yield()
end

-- deadline: seconds the child may run before it is killed.
-- urgent: a small, time-sensitive request that may use the spare slot.
-- fresh: optional { job = name, spec = table }: run that job of cwng_child.lua
-- in a fresh LuaJIT process where one can be started, else `task` in a fork.
-- Both must return the same values.
function Worker.await(task, deadline, urgent, fresh)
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
    local function stop(reason)
        release(urgent)
        UI:allowStandby()
        error(reason)
    end
    local pid, reply, failure, was_fresh = spawn(task, fresh)
    if not pid then stop(failure) end
    local ok, result, unanswered = collect(co, pid, reply, deadline)
    if not ok and was_fresh and unanswered then
        -- The fresh process could not set itself up, exec failed, or what it
        -- wrote cannot be read: use
        -- forks from now on, and run this request in one.
        logger.warn("CWNG fresh worker process failed to start; using a fork")
        fresh_root = false
        pid, reply, failure = spawn(task, nil)
        if not pid then stop(failure) end
        ok, result = collect(co, pid, reply, deadline)
    end
    release(urgent)
    UI:allowStandby()
    if not ok then error(result) end
    if not result[1] then error(result[2]) end
    return unpack(result, 2, result.n)
end

return Worker
