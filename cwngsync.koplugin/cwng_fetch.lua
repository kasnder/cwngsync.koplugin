-- Streams one HTTP GET into a file. Runs in KOReader or in the process
-- cwng_child.lua starts, so it uses nothing of KOReader's frontend: whoever
-- calls it sets the timeouts.
local Fetch = {}

-- spec: url, headers, path (the file to write). Returns true, code, headers
-- and status once the server answered, or false and the transport's error.
function Fetch.toFile(spec)
    local http = require("socket.http")
    local ltn12 = require("ltn12")
    local handle, open_error = io.open(spec.path, "wb")
    if not handle then return false, open_error or "could not open temporary file" end
    local ok, answered, code, headers, status = pcall(http.request, {
        url = spec.url,
        method = "GET",
        headers = spec.headers,
        sink = ltn12.sink.file(handle),
    })
    -- LuaSocket normally closes this through the sink's end-of-stream call.
    -- A transport exception can bypass that callback, so close defensively.
    pcall(handle.close, handle)
    if not ok then return false, answered end
    if answered == nil then return false, code end
    return true, code, headers, status
end

-- Whether a connection to the port opens within `seconds`. True when that can't
-- be tried.
function Fetch.opens(host, port, seconds)
    local loaded, socket = pcall(require, "socket")
    if not loaded then return true end
    -- IPv6 names need the family LuaSocket picks by itself only in connect().
    local tcp = host:find(":", 1, true) and socket.tcp6 or socket.tcp
    local connection = tcp and tcp()
    if not connection then return true end
    connection:settimeout(seconds)
    local opened = connection:connect(host, port)
    connection:close()
    return opened ~= nil
end

return Fetch
