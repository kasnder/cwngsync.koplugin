--[[
Runs requests to the server, book downloads and scans of the library outside
KOReader's own process.

Without Turbo a request holds KOReader's screen until it ends, which for a
book is as long as the whole download (#3096). A forked copy of KOReader would
free the screen, but each fork writes to the memory it shares with KOReader
and so copies it: a download could cost more than KOReader itself uses, and an
older Kindle crashed on it. So the fork is replaced at once by KOReader's own
./luajit running cwng_child.lua, which inherits nothing and needs a few MB.

Where that cannot be started (Android has no such binary), or once it has
failed to start, nothing changes: the caller does the work itself, blocking,
as before.
]]
local UIManager = require("ui/uimanager")
local logger = require("logger")

local Background = {}
local unpack = table.unpack or unpack -- luacheck: ignore

local POLL_SECONDS = 0.1
local DEFAULT_DEADLINE = 15 * 60

-- Coroutines started by run(): only those may wait for a process. A caller
-- in any other coroutine (a request's own, say) must not be left hanging.
local ours = setmetatable({}, { __mode = "k" })
-- KOReader's directory; nil: not checked yet, false: no process can be started.
local root

local CHILD_SCRIPT = (debug.getinfo(1, "S").source:match("^@(.*/)") or "./") .. "cwng_child.lua"

-- KOReader's start scripts run it from its own directory, where ./luajit and
-- setupkoenv.lua are.
function Background.available()
    if root ~= nil then return root and true or false end
    root = false
    local ok, dir = pcall(function()
        require("string.buffer")
        assert(require("ffi/util").runInSubProcess and UIManager.preventStandby)
        return require("libs/libkoreader-lfs").currentdir()
    end)
    if not ok or type(dir) ~= "string" then return false end
    for _, name in ipairs({ "luajit", "setupkoenv.lua" }) do
        local file = io.open(dir .. "/" .. name, "rb")
        if not file then return false end
        file:close()
    end
    root = dir
    return true
end

local function resume(co, ...)
    local ok, err = coroutine.resume(co, ...)
    if not ok then logger.warn("CWNGSync: background task failed", err) end
end

-- Calls fn(...). It may return before fn has finished: at each request() fn
-- waits while KOReader goes on.
function Background.run(fn, ...)
    if not Background.available() then
        fn(...)
        return
    end
    local co = coroutine.create(fn)
    ours[co] = true
    resume(co, ...)
end

-- Requests that take turns: whether one is out, and who waits.
local turn_taken, line = false, {}

-- Calls fn() as run() does, then done(...) with what pcall(fn) returned.
-- These take turns, in the order they were asked for: one sync is many small
-- requests, some of which count on the one before, and a process for each at
-- once would be a crowd on an older Kindle. done() is called as if outside
-- run(): nothing it does waits for a process by accident.
function Background.queue(fn, done)
    if not Background.available() then return done(pcall(fn)) end
    local co
    co = coroutine.create(function()
        if turn_taken then
            line[#line + 1] = co
            coroutine.yield()
        end
        turn_taken = true
        local ok, result = pcall(fn)
        -- On the next tick, so that done() comes before the next request.
        UIManager:scheduleIn(0, function()
            local following = table.remove(line, 1)
            if following then return resume(following) end
            turn_taken = false
        end)
        ours[co] = nil
        done(ok, result)
    end)
    ours[co] = true
    resume(co)
end

-- In the forked child: become ./luajit running cwng_child.lua. The job comes
-- in on stdin. The reply goes to descriptor 3, not stdout: KOReader's modules
-- print to that while they load.
local function becomeChild(reply, output_fd, input_fd, dir)
    local ffi = require("ffi")
    local C = ffi.C
    require("ffi/posix_h")
    pcall(ffi.cdef, "int chdir(const char *);")
    local script = CHILD_SCRIPT
    if script:sub(1, 1) ~= "/" then script = dir .. "/" .. script end
    local luajit = dir .. "/luajit"
    C.close(output_fd)
    if C.chdir(dir) == 0 and C.dup2(input_fd, 0) >= 0 and C.dup2(C.fileno(reply), 3) >= 0 then
        C.close(input_fd)
        C.execl(luajit, luajit, script, nil)
    end
    C._exit(127)
end

local function start(job)
    local ffiUtil = require("ffi/util")
    local message = require("string.buffer").encode(job)
    local reply = io.tmpfile()
    if not reply then return nil end
    local dir = root
    local ok, pid, output_fd, input_fd = pcall(ffiUtil.runInSubProcess,
        function(_, child_write_fd, child_read_fd)
            becomeChild(reply, child_write_fd, child_read_fd, dir)
        end, "bidi")
    pid = ok and tonumber(pid)
    if not pid or pid <= 0 then
        reply:close()
        return nil
    end
    require("ffi").C.close(output_fd)
    ffiUtil.writeToFD(input_fd, message, true)
    return pid, reply
end

-- Runs one job of cwng_child.lua: { job = name, spec = table }, in at most
-- `deadline` seconds. Returns true and the job's results; or true, false and
-- a reason when it ran and failed; or false when the caller has to do the
-- work itself, because no process can be started here or it was not called
-- from run().
function Background.request(job, deadline)
    local co, is_main = coroutine.running()
    if not co or is_main or not ours[co] or not Background.available() then return false end
    local ffiUtil = require("ffi/util")
    local started, pid, reply = pcall(start, job)
    if not started or not pid then
        logger.warn("CWNGSync: could not start a background process", not started and pid or "")
        root = false
        return false
    end

    UIManager:preventStandby()
    local begun, killed = os.time(), false
    local function poll()
        if ffiUtil.isSubProcessDone(pid) then return resume(co) end
        if not killed and os.time() - begun > (deadline or DEFAULT_DEADLINE) then
            killed = true
            ffiUtil.terminateSubProcess(pid)
        end
        UIManager:scheduleIn(POLL_SECONDS, poll)
    end
    UIManager:scheduleIn(POLL_SECONDS, poll)
    coroutine.yield()
    UIManager:allowStandby()

    local data
    local ok, result = pcall(function()
        reply:seek("set", 0)
        data = reply:read("*a")
        return require("string.buffer").decode(data)
    end)
    reply:close()
    if killed then return true, false, "timeout" end
    if not ok or type(result) ~= "table" then
        -- What it wrote instead, if anything, says why.
        logger.warn("CWNGSync: the background process gave no answer:",
            (tostring(data or ""):sub(1, 60):gsub("[^%w%p ]", "?")))
        root = false
        return false
    end
    return true, unpack(result, 1, result.n)
end

return Background
