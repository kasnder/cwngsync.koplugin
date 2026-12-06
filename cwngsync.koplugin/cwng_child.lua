-- One job in a fresh LuaJIT process: a download, or the library scan.
--
-- cwng_network_worker.lua starts this with KOReader's own ./luajit, from
-- KOReader's directory, so setupkoenv finds the same native modules (LuaSocket,
-- LuaSec and its CA bundle, lfs) that KOReader uses. stdin carries the request,
-- { job = name, spec = ... }, credentials included, so they never appear on a
-- command line. Descriptor 3 is the worker's reply file: this writes one
-- encoded result to it, in the shape a forked worker writes. stdout is not
-- used: KOReader's modules print to it while they load.
--
-- A process that cannot set itself up exits without a reply. The worker then
-- stops starting fresh processes and repeats the job in a fork.
local buffer = require("string.buffer")
local REPLY_FD = 3
local function pack(...) return { n = select("#", ...), ... } end

local jobs = {}

-- cwng_fetch.lua. Times out as socketutil:set_timeout would in KOReader;
-- socketutil itself loads the device module, which has no business here.
function jobs.fetch(spec)
    local http = require("socket.http")
    local socket = require("socket")
    http.TIMEOUT = spec.block
    local has_https, https = pcall(require, "ssl.https")
    if has_https then https.TIMEOUT = spec.block end
    if spec.user_agent then http.USERAGENT = spec.user_agent end
    local tcp = socket.tcp
    socket.tcp = function(...)
        local sock, err = tcp(...)
        if not sock then return sock, err end
        sock:settimeout(spec.block, "b")
        sock:settimeout(spec.total, "t")
        return sock
    end
    local Fetch = require("cwng_fetch")
    return function() return Fetch.toFile(spec) end
end

-- cwng_inventory_scan.lua.
function jobs.scan(spec)
    local deps = {
        lfs = require("libs/libkoreader-lfs"),
        md5 = require("ffi/sha2").md5,
    }
    local Placeholder = require("cwng_placeholder")
    local has_json, json = pcall(require, "json")
    deps.placeholderId = function(path)
        return Placeholder.readId(path, deps.lfs, has_json and json)
    end
    local Scan = require("cwng_inventory_scan")
    return function() return Scan.run(spec, deps) end
end

local dir = (arg and arg[0] or ""):match("^(.*/)") or "./"
local ready, run = pcall(function()
    require("setupkoenv")
    package.path = dir .. "?.lua;" .. package.path
    local request = buffer.decode(io.stdin:read("*a"))
    local job = assert(jobs[request.job], "unknown job")
    return job(request.spec)
end)
if not ready then
    io.stderr:write("CWNG fresh worker process could not start: ", tostring(run), "\n")
    os.exit(127)
end

local result = pack(pcall(run))
if not result[1] then
    result = pack(false, "CWNG network worker failed: " .. tostring(result[2]))
end
-- An encoding failure must still reach the parent as an answer, not as silence.
local encoded, reply = pcall(buffer.encode, result)
if not encoded then
    reply = buffer.encode(pack(false, "CWNG network worker failed: " .. tostring(reply)))
end
-- Lua has no file object for descriptor 3; write to it directly.
local ffi = require("ffi")
if not pcall(require, "ffi/posix_h") then
    pcall(ffi.cdef, "long write(int, const void *, unsigned long);")
end
local bytes = ffi.cast("const char *", reply)
local written = 0
while written < #reply do
    local n = tonumber(ffi.C.write(REPLY_FD, bytes + written, #reply - written))
    if not n or n <= 0 then
        io.stderr:write("CWNG fresh worker process could not write its reply\n")
        os.exit(1)
    end
    written = written + n
end
os.exit(0)
