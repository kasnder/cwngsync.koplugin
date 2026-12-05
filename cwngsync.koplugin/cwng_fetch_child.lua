-- A download in a fresh LuaJIT process.
--
-- cwng_network_worker.lua starts this with KOReader's own ./luajit, from
-- KOReader's directory, so setupkoenv finds the same LuaSocket and LuaSec
-- (and the same CA bundle) that KOReader uses. stdin carries the request,
-- credentials included, so they never appear on a command line. stdout is the
-- worker's reply file: this writes one encoded result to it, in the shape a
-- forked worker writes.
--
-- A process that cannot set itself up exits without a reply. The worker then
-- stops starting fresh processes and repeats the request in a fork.
local buffer = require("string.buffer")
local function pack(...) return { n = select("#", ...), ... } end

local dir = (arg and arg[0] or ""):match("^(.*/)") or "./"
local ready, spec = pcall(function()
    require("setupkoenv")
    package.path = dir .. "?.lua;" .. package.path
    local request = buffer.decode(io.stdin:read("*a"))
    local http = require("socket.http")
    local socket = require("socket")
    -- What socketutil:set_timeout does in KOReader. socketutil itself loads
    -- the device module, which has no business in this process.
    http.TIMEOUT = request.block
    local has_https, https = pcall(require, "ssl.https")
    if has_https then https.TIMEOUT = request.block end
    if request.user_agent then http.USERAGENT = request.user_agent end
    local tcp = socket.tcp
    socket.tcp = function(...)
        local sock, err = tcp(...)
        if not sock then return sock, err end
        sock:settimeout(request.block, "b")
        sock:settimeout(request.total, "t")
        return sock
    end
    return request
end)
if not ready then
    io.stderr:write("CWNG fresh download process could not start: ", tostring(spec), "\n")
    os.exit(127)
end

local result = pack(pcall(require("cwng_fetch").toFile, spec))
if not result[1] then
    result = pack(false, "CWNG network worker failed: " .. tostring(result[2]))
end
-- Response headers are plain strings, but an encoding failure must still
-- reach the parent as an answer, not as silence.
local encoded, reply = pcall(buffer.encode, result)
if not encoded then
    reply = buffer.encode(pack(false, "CWNG network worker failed: " .. tostring(reply)))
end
io.stdout:write(reply)
io.stdout:flush()
os.exit(0)
