-- Jobs in a fresh LuaJIT process: a download's request reaches it on stdin
-- (the password never on its command line), a library scan's result comes
-- back as a forked worker's would, and a process that cannot start hands its
-- job to a fork.
local ffi = require("ffi")
ffi.cdef[[
int fork(void); void _exit(int); int waitpid(int, int *, int); int usleep(unsigned int);
int setpgid(int, int); int getpid(void); int kill(int, int);
int close(int); int dup2(int, int); int fileno(void *); int execl(const char *, const char *, ...); int chdir(const char *);
]]
local C = ffi.C

local function shell(command)
    local pipe = assert(io.popen(command))
    local out = pipe:read("*a")
    pipe:close()
    return (out:gsub("%s+$", ""))
end
local here = shell("pwd")
-- An absolute path: the test moves into the stand-in directory below.
package.path = here .. "/../?.lua;" .. package.path
local luajit = shell("command -v " .. (arg[-1] or "luajit"))
assert(luajit ~= "", "no luajit to start")

-- A stand-in for KOReader's directory. Its setupkoenv supplies a fake server
-- through socket.http, which also writes down what reached the process.
local root = os.tmpname()
os.remove(root)
os.execute("mkdir " .. root)
os.execute("ln -s " .. luajit .. " " .. root .. "/luajit")
-- KOReader runs from its own directory.
assert(C.chdir(root) == 0)
local seen_path = root .. "/seen"
local function writeFile(path, text)
    local file = assert(io.open(path, "wb"))
    file:write(text)
    file:close()
end
local function setup(body)
    writeFile(root .. "/setupkoenv.lua", body)
end
local has_lfs = pcall(require, "lfs")
-- KOReader's ffi/loadlib prints while it loads; that must not reach the reply.
setup(string.format([[
print("has monolibtic? yes")
io.write("lib_search_path: libs/?\n")
local seen = %q
if pcall(require, "lfs") then package.loaded["libs/libkoreader-lfs"] = require("lfs") end
package.loaded["ffi/sha2"] = { md5 = dofile(%q) }
package.loaded["socket.http"] = { request = function(req)
    local cmd = io.open("/proc/self/cmdline", "rb")
    local line = cmd and cmd:read("*a") or ""
    if cmd then cmd:close() end
    local out = io.open(seen, "wb")
    out:write(req.url, "\n", req.headers.Authorization, "\n", req.headers["X-CWNG-Claim-Token"] or "-",
        "\n", line:find("secret", 1, true) and "argv" or "stdin")
    out:close()
    req.sink("ebook")
    req.sink(nil)
    return 1, 200, { ["content-length"] = "5", ["x-cwng-checksum"] = "abc" }, "HTTP/1.1 200 OK"
end }
package.loaded["socket"] = { tcp = function() end }
package.loaded["ltn12"] = { sink = { file = function(f)
    return function(chunk) if chunk then f:write(chunk) else f:close() end return 1 end
end } }
]], seen_path, here .. "/fixtures/fake_md5.lua"))

local queue, holds = {}, 0
package.loaded["ui/uimanager"] = {
    scheduleIn = function(_, _, fn) queue[#queue + 1] = fn end,
    preventStandby = function() holds = holds + 1 end,
    allowStandby = function() holds = holds - 1 end,
}
package.loaded["ffi/posix_h"] = true
package.loaded["libs/libkoreader-lfs"] = { currentdir = function() return root end }
local launches = 0
package.loaded["ffi/util"] = {
    runInSubProcess = function(fn)
        launches = launches + 1
        local pid = C.fork()
        assert(pid >= 0)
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
local warnings = {}
package.loaded.logger = { warn = function(...) warnings[#warnings + 1] = table.concat({ ... }, " ") end }
package.loaded.gettext = function(text) return text end
package.loaded.cwng_l10n = function(text) return text end
package.loaded.socketutil = { set_timeout = function() end, reset_timeout = function() end,
    FILE_BLOCK_TIMEOUT = 15, FILE_TOTAL_TIMEOUT = 60 }
package.loaded.mime = { b64 = function(text) return "b64(" .. text .. ")" end }
-- The fork fallback runs Fetch.toFile in this process, so it needs the same
-- fake server here.
package.loaded["socket.http"] = { request = function(req)
    req.sink("forked")
    req.sink(nil)
    return 1, 200, { ["content-length"] = "6" }, "HTTP/1.1 200 OK"
end }
package.loaded["ltn12"] = { sink = { file = function(f)
    return function(chunk) if chunk then f:write(chunk) else f:close() end return 1 end
end } }

local Worker = require("cwng_network_worker")
local Client = require("CWNGSyncClient")
local client = setmetatable({ service_url = "https://books" }, { __index = Client })

local function readFile(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    return text
end
local function run(fn)
    local result
    Worker.start(function() result = { fn() } end)()
    for _ = 1, 3000 do
        if result then return result end
        local step = table.remove(queue, 1)
        if step then step() end
        C.usleep(2000)
    end
    error("timed out")
end

local target = os.tmpname()

-- A book claimed for delivery: a fresh process fetches it.
local result = run(function()
    return client:download_delivery("reader", "secret", "Kindle", "id",
        { download_path = "/deliveries/3", claim_token = "token-3" }, target)
end)
assert(result[1] == true, "the fresh download succeeds: " .. tostring(result[4]))
assert(result[2] == 5 and result[3] == "abc", "length and checksum come back from the fresh process")
assert(readFile(target) == "ebook", "the fresh process wrote the book")
assert(readFile(seen_path) == "https://books/deliveries/3\nBasic b64(reader:secret)\ntoken-3\nstdin",
    "the request, claim token included, reached it on stdin: " .. tostring(readFile(seen_path)))
assert(launches == 1 and #warnings == 0, "the fresh download needed just one child")
assert(Worker.freshRoot() == root, "fresh processes stay in use")
print("PASS: a delivery downloads in a fresh process, credentials on stdin")

-- A library file: the same path, with the caller's timeouts.
os.remove(seen_path)
result = run(function()
    return client:download_file("reader", "secret", "Kindle", "id", "/syncs/library/books/7", target, { 2, 5 })
end)
assert(result[1] == true and readFile(target) == "ebook", "a library file downloads in a fresh process")
assert(readFile(seen_path):find("^https://books/syncs/library/books/7\n"), "to the url it was given")
print("PASS: a library file downloads in a fresh process")

-- A library scan: the same result as the scan run here, in-process.
if has_lfs then
    local library = root .. "/library"
    os.execute("mkdir -p '" .. library .. "/Author'")
    writeFile(library .. "/Author/Book.epub", string.rep("b", 3000))
    writeFile(library .. "/Author/Other.pdf", "pdf")
    writeFile(library .. "/notes.txt", "not a book")
    local spec = { root = library, matching = "binary", suffixes = { epub = true, pdf = true }, sidecar = {} }
    spec.placeholders = { recorded = {} }
    for i = 1, 10000 do
        spec.placeholders.recorded[library .. "/recorded-book-" .. i .. ".epub"] = true
    end
    -- Delay the child's stdin read until the parent runs its next UI callback.
    local gate = root .. "/start-scan"
    setup(string.format([[
local ffi = require("ffi")
ffi.cdef("int usleep(unsigned int);")
local ready
for i = 1, 300 do
    ready = io.open(%q, "r")
    if ready then break end
    ffi.C.usleep(10000)
end
assert(ready, "parent UI stalled during worker startup"):close()
]], gate) .. readFile(root .. "/setupkoenv.lua"))
    queue[#queue + 1] = function() writeFile(gate, "ready") end
    result = run(function()
        return Worker.await(function() error("the scan ran in a fork") end, 60, false, { job = "scan", spec = spec })
    end)
    local scan = result[1]
    local expected = require("cwng_inventory_scan").run(spec,
        { lfs = require("lfs"), md5 = dofile(here .. "/fixtures/fake_md5.lua") })
    table.sort(scan.items, function(a, b) return a.lpath < b.lpath end)
    table.sort(expected.items, function(a, b) return a.lpath < b.lpath end)
    assert(#scan.items == 2 and #expected.items == 2, "two books")
    for i, item in ipairs(expected.items) do
        local got = scan.items[i]
        assert(got.lpath == item.lpath and got.checksum == item.checksum and got.size == item.size
            and got.mtime == item.mtime, "the fresh process found " .. item.lpath .. " as the scan here does")
    end
    assert(scan.root == library and launches == 3 and #warnings == 0, "without a fork")
    print("PASS: a library scan runs in a fresh process")
else
    print("SKIP: the fresh scan needs LuaFileSystem")
end

-- A process that cannot set itself up: the download moves to a fork, and so
-- does every later one.
-- It also leaves junk where the reply goes, which must not count as one.
local before_failure = launches
setup('local junk = io.open("/proc/self/fd/3", "wb"); junk:write("junk"); junk:close(); error("not KOReader")')
result = run(function()
    return client:download_file("reader", "secret", "Kindle", "id", "/syncs/library/books/8", target, { 2, 5 })
end)
assert(result[1] == true and readFile(target) == "forked", "the fork fetched it: " .. tostring(result[4]))
assert(launches == before_failure + 2 and #warnings == 2, "after a warning about the junk and one about the fallback")
assert(Worker.freshRoot() == nil, "fresh processes are no longer tried")
result = run(function()
    return client:download_file("reader", "secret", "Kindle", "id", "/syncs/library/books/9", target, { 2, 5 })
end)
assert(result[1] == true and launches == before_failure + 3 and #warnings == 2, "the next download forks straight away")
assert(holds == 0, "standby is allowed again")
print("PASS: a fresh process that cannot start hands its download to a fork")

os.remove(target)
os.remove(seen_path)
os.execute("rm -r " .. root)
print("fresh worker tests passed")
