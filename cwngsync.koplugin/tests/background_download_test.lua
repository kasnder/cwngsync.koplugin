-- Book downloads outside KOReader's process, with a real fork, exec and anonymous files.
-- Needs LuaJIT, as KOReader has; elsewhere there is nothing to run.
local has_ffi, ffi = pcall(require, "ffi")
if not has_ffi or not pcall(require, "string.buffer") then
    print("SKIP: background downloads need LuaJIT")
    return
end
ffi.cdef[[
int fork(void); void _exit(int); int waitpid(int, int *, int); int usleep(unsigned int);
int close(int); int setpgid(int, int); int getpid(void); int kill(int, int);
int dup2(int, int); int fileno(void *); int execl(const char *, const char *, ...); int chdir(const char *);
]]
local C = ffi.C

local function shell(command)
    local pipe = assert(io.popen(command))
    local out = pipe:read("*a")
    pipe:close()
    return (out:gsub("%s+$", ""))
end
local function assertEqual(actual, expected, message)
    if actual ~= expected then
        error(message .. "\nexpected: " .. tostring(expected) .. "\nactual: " .. tostring(actual), 2)
    end
end
local function read(path)
    local file = io.open(path, "rb")
    local text = file and file:read("*a")
    if file then file:close() end
    return text
end
local function write(path, text)
    local file = assert(io.open(path, "wb"))
    file:write(text)
    file:close()
end

package.path = shell("pwd") .. "/../?.lua;" .. package.path
local luajit = shell("command -v " .. (arg[-1] or "luajit"))
assert(luajit ~= "", "no LuaJIT to start")

-- A stand-in for KOReader's directory. Its setupkoenv prints as KOReader's
-- does, and brings a fake server that writes down each request.
local root = os.tmpname()
os.remove(root)
os.execute("mkdir " .. root .. " && ln -s " .. luajit .. " " .. root .. "/luajit")
assert(C.chdir(root) == 0)
local seen = root .. "/seen"
local function setup(body) write(root .. "/setupkoenv.lua", body) end
local WORKING = string.format([[
print("has monolibtic? yes")
io.write("lib_search_path: libs/?\n")
package.loaded["socket.http"] = { request = function(req)
    local cmdline = io.open("/proc/self/cmdline", "rb")
    local command = cmdline and cmdline:read("*a") or ""
    if cmdline then cmdline:close() end
    local log = io.open(%q, "ab")
    log:write(req.url, " ", req.headers.Authorization, " ", req.headers["X-CWNG-Claim-Token"] or "-", " ",
        command:find("secret", 1, true) and "on the command line" or "on stdin", "\n")
    log:close()
    if req.url:find("gone") then return nil, "timeout" end
    if req.url:find("slow") then while true do end end
    if req.url:find("syncs") then
        local body = req.source and req.source() or "-"
        if req.url:find("silent") then return nil, "wantread" end
        req.sink('{"asked":"' .. req.method .. " " .. body .. '"}')
        return 1, 200, { ["content-type"] = "application/json" }, "HTTP/1.1 200 OK"
    end
    if req.url:find("missing") then return 1, 404, {}, "HTTP/1.1 404 NOT FOUND" end
    req.sink("ebook")
    req.sink(nil)
    return 1, 200, { ["content-length"] = "5", ["x-cwng-checksum"] = "abc" }, "HTTP/1.1 200 OK"
end }
package.loaded["socket"] = { tcp = function() return {
    settimeout = function() end, close = function() end,
    connect = function(_, host) if host == "here" then return 1 end return nil, "timeout" end,
} end }
package.loaded["ltn12"] = { sink = { file = function(file)
    return function(chunk) if chunk then file:write(chunk) else file:close() end return 1 end
end, table = function(list) return function(chunk) list[#list + 1] = chunk return 1 end end },
source = { string = function(text) return function() return text end end } }
]], seen)

local queue, awake, forks, blocking, warnings = {}, 0, 0, 0, {}
package.loaded["ui/uimanager"] = {
    scheduleIn = function(_, _, fn) queue[#queue + 1] = fn end,
    preventStandby = function() awake = awake + 1 end,
    allowStandby = function() awake = awake - 1 end,
}
package.loaded["ffi/posix_h"] = true
package.loaded["libs/libkoreader-lfs"] = { currentdir = function() return root end }
-- KOReader's ffi/util.runInSubProcess.
package.loaded["ffi/util"] = {
    runInSubProcess = function(fn, mode)
        assert(not mode, "the UI must not feed the worker through a pipe")
        forks = forks + 1
        local pid = C.fork()
        if pid == 0 then
            C.setpgid(0, 0)
            pcall(fn, C.getpid())
            C._exit(0)
        end
        return pid
    end,
    isSubProcessDone = function(pid) return C.waitpid(pid, nil, 1) == pid end,
    terminateSubProcess = function(pid) C.kill(-pid, 9) end,
}
package.loaded.logger = {
    info = function() end,
    warn = function(...) warnings[#warnings + 1] = table.concat({ ... }, " ") end,
}
package.loaded.gettext = function(text) return text end
package.loaded.cwng_l10n = package.loaded.gettext
package.loaded.server_reach = { guard = function(client) return client end }
package.loaded.socketutil = { set_timeout = function() end, reset_timeout = function() end,
    FILE_BLOCK_TIMEOUT = 15, FILE_TOTAL_TIMEOUT = 60 }
package.loaded.mime = { b64 = function(text) return "b64(" .. text .. ")" end }
-- What a download in KOReader's own process gets.
package.loaded["socket.http"] = { request = function(req)
    blocking = blocking + 1
    req.sink("in KOReader")
    req.sink(nil)
    return 1, 200, {}, "HTTP/1.1 200 OK"
end }
package.loaded["ltn12"] = { sink = { file = function(file)
    return function(chunk) if chunk then file:write(chunk) else file:close() end return 1 end
end } }

local Background, Client
local function restart(body)
    setup(body)
    package.loaded.cwng_background, package.loaded.CWNGSyncClient = nil, nil
    Background, Client = require("cwng_background"), require("CWNGSyncClient")
    os.remove(seen)
    queue, forks, blocking, warnings = {}, 0, 0, {}
    return setmetatable({ service_url = "https://books" }, { __index = Client })
end
-- KOReader's loop, until every task in it is done. Returns how often it ran.
local function loop()
    local turns = 0
    while #queue > 0 do
        turns = turns + 1
        assert(turns < 5000, "timed out")
        table.remove(queue, 1)()
        C.usleep(2000)
    end
    return turns
end
local function start(fn)
    local result = {}
    Background.run(function() result.values = { fn() } end)
    return result
end
local target = root .. "/book.part"

local client = restart(WORKING)
local function get(name)
    return client:download_file("reader", "secret", "Kindle", "id", "/" .. name, target, { 2, 5 })
end
local first = start(function() return get("book") end)
assertEqual(first.values, nil, "KOReader has its screen back before the book is here")
local second = start(function() return get("book") end)
assertEqual(second.values[4], Client.ALREADY_DOWNLOADING, "the same file is not written twice at once")
assertEqual(loop() > 0, true, "and goes on meanwhile")
assertEqual(first.values[1], true, "the book arrives")
assertEqual(first.values[2] .. first.values[3], "5abc", "with its length and checksum")
assertEqual(read(target), "ebook", "whole")
assertEqual(read(seen), "https://books/book Basic b64(reader:secret) - on stdin\n",
    "without the password on a command line")
assertEqual(blocking, 0, "nothing of it ran in KOReader")

os.remove(seen)
local delivery = start(function()
    return client:download_delivery("reader", "secret", "Kindle", "id",
        { download_path = "/sent", claim_token = "claim" }, target)
end)
loop()
assertEqual(delivery.values[1], true, "a sent book arrives the same way")
assertEqual(read(seen), "https://books/sent Basic b64(reader:secret) claim on stdin\n", "with its claim")

local refused = start(function() return get("missing") end)
loop()
assertEqual(refused.values[1], false, "a refusal is a failure")
assertEqual(refused.values[5], 404, "with the server's status")
assertEqual(read(target), nil, "and leaves no file")
local silent = start(function() return get("gone") end)
loop()
assertEqual(silent.values[4], "timeout", "no answer is told as that")
assertEqual(silent.values[5], nil, "without a status")
assertEqual(blocking + #warnings + awake, 0, "none of which is a reason to stop using processes")

-- Covers come several to a process.
os.remove(seen)
forks = 0
local covers = {}
for i, name in ipairs({ "cover1", "missing2", "cover3", "gone4", "gone5", "cover6" }) do
    covers[i] = { url_path = "/" .. name, path = root .. "/" .. name }
end
local function cover(i)
    return client:download_file("reader", "secret", "Kindle", "id", covers[i].url_path, covers[i].path, { 2, 5 })
end
local ahead = start(function()
    client:fetch_ahead("reader", "secret", "Kindle", "id", covers, { 2, 5 }, 2)
    return cover(1), select(5, cover(2))
end)
loop()
assertEqual(ahead.values[1], true, "the first is there")
assertEqual(ahead.values[2], 404, "a refused one is known as that")
assertEqual(forks, 1, "all from one process")
assertEqual(select(2, read(seen):gsub("\n", "")), 5, "which stops when the server is gone")
assertEqual(read(covers[3].path), "ebook", "one not asked for yet waits on disk")
client:drop_fetched()
assertEqual(read(covers[3].path), nil, "until it is dropped")

-- The small requests of a sync. Spore runs each middleware in turn; one that
-- returns a response has made the request.
package.loaded["Spore"] = { new_from_spec = function()
    local middlewares = {}
    return setmetatable({
        reset_middlewares = function() middlewares = {} end,
        enable = function(_, name, args)
            middlewares[#middlewares + 1] = { require("Spore.Middleware." .. name), args }
        end,
    }, { __index = function(_, name) return function(_, params)
        local req = { method = params.payload and "PUT" or "GET", url = "https://books/syncs/" .. name,
            headers = {}, env = { spore = { body = params.document } }, finalize = function() end }
        for _, middleware in ipairs(middlewares) do
            local response = middleware[1].call(middleware[2], req)
            if response then return response end
        end
        blocking = blocking + 1
        return { status = 200, body = "in KOReader" }
    end end })
end }
package.loaded["Spore.Middleware.Format.JSON"] = { call = function() end }
local sync = Client:new{ service_url = "https://books", service_spec = "api.json" }
os.remove(seen)
forks = 0
local answers = {}
local function note(name)
    return function(ok, body, reason) answers[#answers + 1] = name .. "=" .. tostring(ok and body or reason) end
end
sync:pull_annotations("reader", "secret", "digest", "Kindle", "id", note("highlights"))
sync:get_progress("reader", "secret", "digest", "Kindle", "id", note("place"))
sync:claim_deletion("reader", "secret", "Kindle", "id", note("deletion"))
assertEqual(#answers .. "/" .. forks, "0/1", "KOReader goes on at once, with one process at a time")
loop()
assertEqual(table.concat(answers, " "),
    'highlights={"asked":"GET digest"} place={"asked":"GET digest"} deletion={"asked":"GET -"}',
    "each is answered, in the order asked")
assertEqual(forks .. "/" .. blocking, "3/0", "none of them from KOReader")
assertEqual(read(seen):find("on the command line", 1, true), nil, "without the password on a command line")

-- A request larger than a typical pipe must already be readable in full at exec.
setup([[
assert(io.stdin:seek("end") > 65536)
assert(io.stdin:seek("set", 0))
]] .. WORKING)
local large = string.rep("x", 128 * 1024)
sync:get_progress("reader", "secret", large, "Kindle", "id", note("large"))
assertEqual(#answers, 3, "the large request is pending")
loop()
assert(answers[4] == 'large={"asked":"GET ' .. large .. '"}', "the worker received the entire request")
setup(WORKING)

-- What goes out before the device sleeps cannot wait for a tick that may not come.
answers = {}
sync:get_progress("reader", "secret", "digest", "Kindle", "id", note("place"), true)
assertEqual(table.concat(answers), "place=in KOReader", "an inline request is answered before it returns")
assertEqual(#queue, 0, "with nothing left to do")
-- Inside run() one can be waited for without holding the screen.
blocking = 0
local waited = start(function()
    sync:get_progress("reader", "secret", "digest", "Kindle", "id", note("later"), "wait")
    return #answers
end)
assertEqual(waited.values, nil, "KOReader goes on")
loop()
assertEqual(waited.values[1] .. "/" .. blocking, "2/0", "and the caller has its answer")

-- An error in what follows an answer must not stop the requests after it.
answers = {}
sync:get_progress("reader", "secret", "digest", "Kindle", "id", function() error("a bug") end)
sync:get_progress("reader", "secret", "digest", "Kindle", "id", note("next"))
loop()
assertEqual(#answers .. "/" .. #warnings, "1/1", "it is logged, and the next one goes out")
sync:get_progress("reader", "secret", "digest", "Kindle", "id", note("after"))
loop()
assertEqual(#answers, 2, "as do later ones")
warnings, blocking = {}, 0

-- Whether a server that gave no answer is back (server_reach.lua).
for host, expected in pairs({ here = true, away = false }) do
    local probe = start(function()
        return Background.request({ job = "probe", spec = { host = host, port = 443, seconds = 2 } })
    end)
    loop()
    assertEqual(probe.values[1], true, "it is asked outside KOReader too")
    assertEqual(probe.values[2], expected, host)
end
assertEqual(#warnings, 0, "without a complaint")

-- A process that hangs is ended.
local hung = start(function() return Background.request({ job = "fetch", spec = {
    files = { { url = "slow", path = target, headers = { Authorization = "-" } } } } }, 0) end)
loop()
assertEqual(hung.values[1] and hung.values[3], "timeout", "after its time is up")
assertEqual(awake, 0, "and the device may sleep again")

-- Outside Background.run the caller gets its answer before going on.
assertEqual(get("book"), true, "a caller that cannot wait still gets the file")
assertEqual(blocking, 1, "from KOReader itself")

-- A process that cannot start: the same download runs in KOReader, as do later ones.
client = restart('io.open("/proc/self/fd/3", "wb"):write("junk"); error("not KOReader")')
local fallback = start(function() return get("book") end)
loop()
assertEqual(fallback.values[1], true, "the book still arrives")
assertEqual(read(target), "in KOReader", "the way it did before")
assertEqual(#warnings, 1, "with a note in the log")
fallback = start(function() return get("book") end)
assertEqual(fallback.values and fallback.values[1], true, "the next one does not try a process first")
assertEqual(forks .. "/" .. blocking, "1/2", "at all")

-- Android has no ./luajit.
os.remove(root .. "/luajit")
client = restart(WORKING)
local android = start(function()
    client:fetch_ahead("reader", "secret", "Kindle", "id", covers, { 2, 5 }, 2)
    return get("book")
end)
assertEqual(android.values and android.values[1], true, "without KOReader's LuaJIT the download runs as before")
assertEqual(forks .. "/" .. blocking, "0/1", "with nothing fetched ahead")

os.execute("rm -r " .. root)
print("background download tests passed")
