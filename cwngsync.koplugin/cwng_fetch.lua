-- Stream one HTTP GET into a file.
--
-- This runs in a network worker, which is either a fork of KOReader or a
-- fresh LuaJIT process (cwng_fetch_child.lua). It therefore uses nothing from
-- KOReader's frontend: timeouts are set by whichever side starts it.
--
-- spec: url, headers, path (the file to write).
-- wrap: optional function that wraps the file sink.
-- Returns true, code, headers, status once the server answered, or
-- false and the transport's error.
local Fetch = {}

function Fetch.toFile(spec, wrap)
    local http = require("socket.http")
    local ltn12 = require("ltn12")
    local handle, open_error = io.open(spec.path, "wb")
    if not handle then
        return false, open_error or "could not open temporary file"
    end
    local sink = ltn12.sink.file(handle)
    if wrap then sink = wrap(sink) end
    local ok, one, code, headers, status = pcall(http.request, {
        url = spec.url,
        method = "GET",
        headers = spec.headers,
        sink = sink,
    })
    -- LuaSocket normally closes this through the sink's end-of-stream call.
    -- A transport exception can bypass that callback, so close defensively.
    pcall(handle.close, handle)
    if not ok then return false, one end
    -- http.request returns nil and the error when it never got an answer.
    if one == nil then return false, code end
    return true, code, headers, status
end

return Fetch
