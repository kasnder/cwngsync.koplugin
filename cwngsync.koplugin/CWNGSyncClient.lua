local Background = require("cwng_background")
local Fetch = require("cwng_fetch")
local Reach = require("server_reach")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local socketutil = require("socketutil")
local _ = require("cwng_l10n")

-- Push/Pull
local PROGRESS_TIMEOUTS = { 2,  5 }
-- Authentication
local AUTH_TIMEOUTS     = { 5, 10 }
-- Annotations: payloads can be larger than a progress ping, so allow longer.
local ANNOTATION_TIMEOUTS = { 5, 15 }
-- A full library observation hashes local files before this call; the wire
-- payload itself can also be larger than progress or annotation traffic.
local INVENTORY_TIMEOUTS = { 10, 30 }

local unpack = table.unpack or unpack -- luacheck: ignore

-- The plugin sets plugin_version and on_sign_in_refused when it starts.
local CWNGSyncClient = {
    service_spec = nil,
    service_url = nil,
}

-- Turn whatever a failed call produced into one line a user can read off the
-- screen or find in crash.log.
--
-- Two shapes arrive here. A call that reached the server returns a response, so
-- the useful fact is its status. A call that never got that far raises, and
-- `pcall` hands back the error itself -- a string from the transport, or a table
-- from lua-Spore.
--
-- This exists because both used to be thrown away. The failure was logged with
-- `logger.dbg`, which KOReader suppresses unless the user has switched on debug
-- logging, and the callback was handed `res.body` -- always nil on a raise,
-- since the error is not a response. A push that never reached the server
-- therefore left no trace on the device and none in the server log either, and
-- "Server push failed" was the whole of what anyone could report. #920 survived
-- three wrong diagnoses that way; the server's half of the same gap was closed
-- in #1101, and this is the device's half.
local function describeFailure(err)
    if type(err) == "table" then
        local detail = err.message or err.error or err.reason
        if detail then return tostring(detail) end
        if err.status then return "HTTP " .. tostring(err.status) end
    elseif type(err) == "string" and err ~= "" then
        return err
    end
    return "no response from server"
end

CWNGSyncClient.describeFailure = describeFailure

-- The HTTP status inside a reason, in either shape it arrives: "HTTP 409" from
-- finish(), or "405 not expected" when lua-Spore meets a status the spec omits.
function CWNGSyncClient.statusOf(reason)
    if type(reason) ~= "string" then return nil end
    return tonumber(reason:match("^HTTP (%d%d%d)$") or reason:match("^(%d%d%d) not expected"))
end

-- The same reason in words for the screen. crash.log keeps the exact text.
-- The secure connection failed because the other end does not speak TLS:
-- an https request sent to a plain http port. LuaSec says "wantread" when the
-- reply to its hello never parses as a handshake.
function CWNGSyncClient.notHttps(reason)
    local lower = type(reason) == "string" and reason:lower() or ""
    return lower:find("wantread", 1, true) ~= nil or lower:find("wantwrite", 1, true) ~= nil
        or lower:find("wrong version number", 1, true) ~= nil or lower:find("unknown protocol", 1, true) ~= nil
end

function CWNGSyncClient.plainReason(reason)
    if type(reason) ~= "string" or reason == "" then return _("no response from server") end
    local lower = reason:lower()
    if lower:find("timeout", 1, true) or lower:find("timed out", 1, true) then
        return _("the server took too long to answer")
    elseif CWNGSyncClient.notHttps(reason) then
        return _("that address does not answer over https")
    elseif lower:find("refused", 1, true) then
        return _("nothing answered at that address")
    elseif lower:find("host not found", 1, true) or lower:find("name or service", 1, true) then
        return _("that address could not be found")
    elseif lower:find("unreachable", 1, true) or lower:find("no route", 1, true) then
        return _("this device could not reach that address")
    end
    local status = CWNGSyncClient.statusOf(reason)
    if status == 401 then
        return _("the server did not accept this device's sign-in")
    elseif status then
        return (_("the server answered with error %1"):gsub("%%1", tostring(status)))
    end
    -- Where in KOReader's code it was raised means nothing to a reader.
    return (reason:gsub("^[^%s:]+%.lua:%d+:%s*", ""))
end


-- A 401 doesn't pass by itself, and until the device connects again nothing
-- syncs, so the plugin tells the reader (#2693). Not from an inline call: the
-- device is going to sleep, and the next call says the same.
local function noteRefusal(reason, inline)
    if not inline and CWNGSyncClient.statusOf(reason) == 401 and CWNGSyncClient.on_sign_in_refused then
        CWNGSyncClient.on_sign_in_refused()
    end
end

-- Report a completed call. `reason` is nil when it succeeded, and otherwise
-- names why, so callers never have to guess from a bare boolean.
local function finish(callback, ok, res, label, inline)
    if ok then
        local succeeded = res.status == 200
        -- Not `succeeded and nil or ...`: that idiom cannot yield nil, so a
        -- success would carry the reason "HTTP 200" and callers branching on
        -- `reason` would treat every sync as failed.
        local reason
        if not succeeded then reason = "HTTP " .. tostring(res.status) end
        noteRefusal(reason, inline)
        callback(succeeded, res.body, reason)
    else
        -- The projection, not the raw error. Raising this from dbg to warn puts
        -- it in crash.log, which is the file users paste into issue threads, so
        -- what goes in is kept to the message/status rather than whatever object
        -- the transport happened to raise.
        logger.warn(label .. " failure:", describeFailure(res))
        noteRefusal(describeFailure(res), inline)
        callback(false, nil, describeFailure(res))
    end
end

-- Exposed for the offline tests: every sync call funnels its outcome through
-- here, and the contract (a reason whenever ok is false) is what stops a
-- failure going unreported again.
CWNGSyncClient._reportOutcome = finish

function CWNGSyncClient:new(o)
    if o == nil then o = {} end
    setmetatable(o, self)
    self.__index = self
    if o.init then o:init() end
    return o
end

function CWNGSyncClient:init()
    local Spore = require("Spore")
    self.client = Reach.guard(Spore.new_from_spec(self.service_spec, {
        base_url = self.service_url,
    }), self.service_url)
    package.loaded["Spore.Middleware.GinClient"] = {}
    require("Spore.Middleware.GinClient").call = function(_, req)
        req.headers["accept"] = "application/vnd.koreader.v1+json"
    end
    package.loaded["Spore.Middleware.CWNGSyncAuth"] = {}
    require("Spore.Middleware.CWNGSyncAuth").call = function(args, req)
        -- Use HTTP Basic Authentication
        local credentials = args.username .. ":" .. args.password
        -- Base64 encode the credentials (compatible implementation)
        local base64_chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
        local function base64_encode(data)
            local encoded = ""
            local i = 1
            while i <= #data do
                local a = string.byte(data, i) or 0
                local b = string.byte(data, i + 1) or 0
                local c = string.byte(data, i + 2) or 0

                -- Use bit operations compatible with Lua 5.1+
                local bitmap = a * 65536 + b * 256 + c

                -- Extract 6-bit chunks
                local c1 = math.floor(bitmap / 262144) % 64  -- bits 18-23
                local c2 = math.floor(bitmap / 4096) % 64    -- bits 12-17
                local c3 = math.floor(bitmap / 64) % 64      -- bits 6-11
                local c4 = bitmap % 64                       -- bits 0-5

                encoded = encoded .. string.sub(base64_chars, c1 + 1, c1 + 1)
                encoded = encoded .. string.sub(base64_chars, c2 + 1, c2 + 1)

                if i + 1 <= #data then
                    encoded = encoded .. string.sub(base64_chars, c3 + 1, c3 + 1)
                else
                    encoded = encoded .. "="
                end

                if i + 2 <= #data then
                    encoded = encoded .. string.sub(base64_chars, c4 + 1, c4 + 1)
                else
                    encoded = encoded .. "="
                end

                i = i + 3
            end
            return encoded
        end

        local base64_credentials = base64_encode(credentials)
        req.headers["Authorization"] = "Basic " .. base64_credentials
    end
    package.loaded["Spore.Middleware.CWNGDeviceHeaders"] = {}
    require("Spore.Middleware.CWNGDeviceHeaders").call = function(args, req)
        -- GET calls carry no body, so device identity rides in headers, the
        -- same ones the delivery download already sends.
        if args.device_id then req.headers["X-CWNG-Device-ID"] = args.device_id end
        if args.device then req.headers["X-CWNG-Device-Name"] = args.device end
        -- Older plugins send the two above for the library but not when they
        -- ask for a place, so the version is what tells the server that
        -- "Share my place" works here before a first place is sent.
        req.headers["X-CWNG-Plugin-Version"] = CWNGSyncClient.plugin_version
    end
    -- Not under the name below: KOReader's own sync plugin puts its version
    -- there, perhaps while a request here waits for its turn.
    package.loaded["Spore.Middleware.CWNGOutside"] = {
        call = function(args, req) return CWNGSyncClient._requestOutside(req, args.timeouts) end,
    }
    package.loaded["Spore.Middleware.AsyncHTTP"] = {}
    require("Spore.Middleware.AsyncHTTP").call = function(args, req)
        -- disable async http if Turbo looper is missing
        if not UIManager.looper then return end
        req:finalize()
        local result
        require("httpclient"):new():request({
            url = req.url,
            method = req.method,
            body = req.env.spore.payload,
            on_headers = function(headers)
                for header, value in pairs(req.headers) do
                    if type(header) == "string" then
                        headers:add(header, value)
                    end
                end
            end,
        }, function(res)
            result = res
            -- Turbo HTTP client uses code instead of status
            -- change to status so that Spore can understand
            result.status = res.code
            coroutine.resume(args.thread)
        end)
        return coroutine.create(function() coroutine.yield(result) end)
    end
end

function CWNGSyncClient:authorize(username, password)
    self.client:reset_middlewares()
    self.client:enable("Format.JSON")
    self.client:enable("GinClient")
    self.client:enable("CWNGSyncAuth", {
        username = username,
        password = password,
    })
    socketutil:set_timeout(AUTH_TIMEOUTS[1], AUTH_TIMEOUTS[2])
    local ok, res = pcall(function()
        return self.client:authorize()
    end)
    socketutil:reset_timeout()
    if ok then
        return res.status == 200, res.body
    else
        -- Same reasoning as `finish`, and it matters most here: this is the one
        -- call that is handed a password.
        logger.warn("CWNGSyncClient:authorize failure:", describeFailure(res))
        return false, nil, describeFailure(res)
    end
end

-- How long a background request may take beyond its own limits: starting the
-- process and finding the server's address have none.
local BACKGROUND_GRACE = 20

-- Every small request. `request` has:
--   call        the Spore call
--   callback    see finish()
--   label       for the log
--   timeouts    socketutil's { block, total }
--   username, password     left out before the device has any
--   device, device_id      sent as headers, for calls without a body
--   inline      true: the answer comes before this returns, with the screen
--               held; "wait": the same, except that inside Background.run
--               KOReader stays usable meanwhile
--   no_queue    doesn't wait for the requests asked for before
--
-- Otherwise the callback comes later, with KOReader usable until then. Where
-- no process can be started (cwng_background.lua) and without Turbo, it comes
-- before this returns.
local function performRequest(self, request)
    local timeouts = request.timeouts
    -- transport: the middleware that makes the request, if not Spore itself.
    -- Set up only now: a request may have waited for its turn, and the client
    -- been used in between.
    local function ask(transport, args)
        self.client:reset_middlewares()
        self.client:enable("Format.JSON")
        self.client:enable("GinClient")
        if request.username then
            self.client:enable("CWNGSyncAuth", { username = request.username, password = request.password })
        end
        if request.device_id then
            self.client:enable("CWNGDeviceHeaders", { device = request.device, device_id = request.device_id })
        end
        if transport then self.client:enable(transport, args) end
        return request.call()
    end
    local function blocking(...)
        socketutil:set_timeout(timeouts[1], timeouts[2])
        local ok, res = pcall(ask, ...)
        socketutil:reset_timeout()
        return finish(request.callback, ok, res, request.label, request.inline)
    end
    local function background()
        -- Not set_timeout() here: KOReader's own requests go on meanwhile.
        local ok, res = pcall(ask, "CWNGOutside", { timeouts = timeouts })
        socketutil:reset_timeout()
        if not ok then error(res, 0) end
        return res
    end
    if request.inline == true or (request.inline and not Background.available()) then
        -- Suspend and Wi-Fi teardown need the reply before the event returns.
        return blocking()
    elseif request.inline then
        local ok, res = pcall(background)
        return finish(request.callback, ok, res, request.label, true)
    end
    if not UIManager.looper and Background.available() then
        local function done(ok, res) finish(request.callback, ok, res, request.label) end
        if not request.no_queue then return Background.queue(background, done) end
        return Background.run(function() done(pcall(background)) end)
    end
    local co = coroutine.create(blocking)
    coroutine.resume(co, "AsyncHTTP", { thread = co })
    if UIManager.looper then UIManager:setInputTimeout() end
    socketutil:reset_timeout()
end

-- One request of performRequest's, made by cwng_child.lua. Returns the
-- response as Spore wants it, or nil when KOReader has to make it.
local function requestOutside(req, timeouts)
    req:finalize()
    local headers = {}
    for name, value in pairs(req.headers) do
        if type(name) == "string" then headers[name] = tostring(value) end
    end
    local body = req.env.spore.body or req.env.spore.payload
    if req.method == "POST" and not headers["content-length"] then headers["content-length"] = "0" end
    local http = require("socket.http")
    local asked, status, response_headers, response_body = Background.request({ job = "http", spec = {
        url = req.url,
        method = req.method,
        headers = headers,
        body = type(body) == "string" and body or nil,
        block = timeouts[1],
        total = timeouts[2],
        user_agent = http.USERAGENT,
        proxy = http.PROXY,
    } }, timeouts[2] + BACKGROUND_GRACE)
    if not asked then
        socketutil:set_timeout(timeouts[1], timeouts[2])
        return nil
    end
    -- Without an answer the second is the reason, as LuaSocket gives it.
    if not status then error(response_headers or "no response from server", 0) end
    return { request = req, status = status, headers = response_headers, body = response_body }
end
CWNGSyncClient._requestOutside = requestOutside

function CWNGSyncClient:update_progress(
        username,
        password,
        document,
        progress,
        percentage,
        device,
        device_id,
        callback,
        timestamp,
        inline,
        content_digest)
    performRequest(self, {
        call = function()
            return self.client:update_progress({
                document = document,
                content_digest = content_digest,
                progress = tostring(progress),
                percentage = percentage,
                device = device,
                device_id = device_id,
                timestamp = timestamp or os.time(),
            })
        end,
        callback = callback,
        label = "CWNGSyncClient:update_progress",
        timeouts = PROGRESS_TIMEOUTS,
        username = username, password = password,
        device = device, device_id = device_id,
        inline = inline,
    })
end

function CWNGSyncClient:get_progress(
        username,
        password,
        document,
        device,
        device_id,
        callback,
        inline,
        content_digest)
    performRequest(self, {
        call = function()
            return self.client:get_progress({
                document = document,
                content_digest = content_digest,
                -- Tell the server this build can act on a percentage with no
                -- locator (#1366). Servers that predate it ignore the
                -- parameter; servers that understand it withhold those rows
                -- from clients that stay silent, so sending it is what opts
                -- this device into web-reader and Kobo positions.
                position_kinds = "locator,percentage",
            })
        end,
        callback = callback,
        label = "CWNGSyncClient:get_progress",
        timeouts = PROGRESS_TIMEOUTS,
        username = username, password = password,
        device = device, device_id = device_id,
        inline = inline,
    })
end

function CWNGSyncClient:report_inventory(
        username, password, device, device_id, inventory, free_space, total_space, callback)
    performRequest(self, {
        call = function()
            return self.client:report_inventory({
                device = device,
                device_id = device_id,
                inventory = inventory,
                free_space = free_space,
                total_space = total_space,
            })
        end,
        callback = callback,
        label = "CWNGSyncClient:report_inventory",
        timeouts = INVENTORY_TIMEOUTS,
        username = username, password = password,
    })
end

function CWNGSyncClient:claim_delivery(
        username, password, device, device_id, free_space, total_space, callback, skipped)
    performRequest(self, {
        call = function()
            return self.client:claim_delivery({
                device = device,
                device_id = device_id,
                free_space = free_space,
                total_space = total_space,
                -- Left out when empty: servers before v4.1.84 refuse the field.
                skip = skipped and #skipped > 0 and skipped or nil,
            })
        end,
        callback = callback,
        label = "CWNGSyncClient:claim_delivery",
        timeouts = INVENTORY_TIMEOUTS,
        username = username, password = password,
    })
end

local function jsonRequest(self, operation, username, password, callback, label, device, device_id, inline, limits, no_queue)
    performRequest(self, {
        call = operation,
        callback = callback,
        label = label,
        timeouts = limits or (inline and PROGRESS_TIMEOUTS or INVENTORY_TIMEOUTS),
        username = username, password = password,
        device = device, device_id = device_id,
        inline = inline,
        no_queue = no_queue,
    })
end

function CWNGSyncClient:get_book_description(username, password, device, device_id, book_id, callback)
    local function request(done, inline)
        jsonRequest(self, function()
            return self.client:get_book_description({
                book_id = tostring(book_id),
            })
        end, username, password, done, "CWNGSyncClient:get_book_description",
            device, device_id, inline, { 1, 3 }, true)
    end
    if UIManager.looper or Background.available() then
        return request(callback, false)
    end
    -- Otherwise AsyncHTTP falls back to blocking LuaSocket. Keep even
    -- DNS resolution off the UI thread and return only the description.
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        local completed, text = Trapper:dismissableRunInSubprocess(function()
            local description
            request(function(ok, body)
                if ok and type(body) == "table" then description = body.description end
            end, true)
            if type(description) == "string" then return description end
        end, false, true)
        callback(completed, { description = text })
    end)
end

function CWNGSyncClient:refuse_delivery(
        username, password, device, device_id, delivery_id, claim_token, reason,
        free_space, total_space, callback)
    jsonRequest(self, function()
        return self.client:refuse_delivery({
            device = device,
            device_id = device_id,
            delivery_id = delivery_id,
            claim_token = claim_token,
            reason = reason,
            free_space = free_space,
            total_space = total_space,
        })
    end, username, password, callback, "CWNGSyncClient:refuse_delivery")
end

function CWNGSyncClient:claim_deletion(username, password, device, device_id, callback)
    jsonRequest(self, function()
        return self.client:claim_deletion({
            device = device,
            device_id = device_id,
        })
    end, username, password, callback, "CWNGSyncClient:claim_deletion")
end

function CWNGSyncClient:complete_deletion(
        username, password, device, device_id, deletion_id, claim_token,
        deleted, failure_reason, callback)
    jsonRequest(self, function()
        return self.client:complete_deletion({
            device = device,
            device_id = device_id,
            deletion_id = deletion_id,
            claim_token = claim_token,
            deleted = deleted,
            failure_reason = failure_reason,
        })
    end, username, password, callback, "CWNGSyncClient:complete_deletion")
end

function CWNGSyncClient:get_collections(username, password, device, device_id, callback)
    jsonRequest(self, function()
        return self.client:get_collections({
            device = device,
            device_id = device_id,
        })
    end, username, password, callback, "CWNGSyncClient:get_collections")
end

function CWNGSyncClient:complete_collections(
        username, password, device, device_id, revision, callback)
    jsonRequest(self, function()
        return self.client:complete_collections({
            device = device,
            device_id = device_id,
            revision = revision,
        })
    end, username, password, callback, "CWNGSyncClient:complete_collections")
end

function CWNGSyncClient:complete_delivery(
        username, password, device, device_id, delivery_id, claim_token,
        lpath, checksum, size, mtime, callback)
    performRequest(self, {
        call = function()
            return self.client:complete_delivery({
                device = device,
                device_id = device_id,
                delivery_id = delivery_id,
                claim_token = claim_token,
                lpath = lpath,
                checksum = checksum,
                size = size,
                mtime = mtime,
            })
        end,
        callback = callback,
        label = "CWNGSyncClient:complete_delivery",
        timeouts = INVENTORY_TIMEOUTS,
        username = username, password = password,
    })
end

local function responseHeader(headers, wanted)
    if type(headers) ~= "table" then return nil end
    wanted = wanted:lower()
    for name, value in pairs(headers) do
        if type(name) == "string" and name:lower() == wanted then
            return value
        end
    end
    return nil -- not nothing: tonumber() refuses that
end

-- Files being written now, by path. Downloads can overlap once they run
-- outside KOReader's process, and two must not write the same file.
local writing = {}
CWNGSyncClient.ALREADY_DOWNLOADING = "already being downloaded"

local function downloadHeaders(username, password, device, device_id, extra)
    local mime = require("mime")
    local headers = {
        ["Accept-Encoding"] = "identity",
        ["Authorization"] = "Basic " .. mime.b64(username .. ":" .. password):gsub("%s", ""),
        ["X-CWNG-Device-ID"] = device_id,
        ["X-CWNG-Device-Name"] = device,
    }
    for name, value in pairs(extra or {}) do headers[name] = value end
    return headers
end

-- What Fetch.toFile returned, as this client's downloads report it.
local function downloadOutcome(local_path, fetched, code, headers, status)
    if not fetched then
        os.remove(local_path)
        return false, nil, nil, describeFailure(code)
    end
    if code ~= 200 then
        os.remove(local_path)
        return false, nil, nil, status or ("HTTP " .. tostring(code)), tonumber(code)
    end
    return true,
        tonumber(responseHeader(headers, "content-length")),
        responseHeader(headers, "x-cwng-checksum"),
        nil
end

local function fetchJob(files, timeouts, stop_after)
    local http = require("socket.http")
    return { job = "fetch", spec = {
        files = files,
        block = timeouts[1],
        total = timeouts[2],
        user_agent = http.USERAGENT,
        proxy = http.PROXY,
        stop_after = stop_after,
    } }
end

-- Book bytes intentionally use LuaSocket's file sink instead of Spore's JSON
-- middleware: the latter buffers the complete body in memory. Claim and
-- completion still travel through Spore and its double-declared wire contract.
--
-- Inside Background.run KOReader stays usable meanwhile, where the device
-- allows it; otherwise this blocks until the file is here.
local function download(file, timeouts)
    if writing[file.path] then return false, nil, nil, CWNGSyncClient.ALREADY_DOWNLOADING end
    writing[file.path] = true
    local asked, results, reason = Background.request(fetchJob({ file }, timeouts))
    writing[file.path] = nil
    if asked then
        if not results then return downloadOutcome(file.path, false, reason) end
        return downloadOutcome(file.path, unpack(results[1], 1, results[1].n))
    end
    socketutil:set_timeout(timeouts[1], timeouts[2])
    local fetched, code, headers, status = Fetch.toFile(file)
    socketutil:reset_timeout()
    return downloadOutcome(file.path, fetched, code, headers, status)
end

function CWNGSyncClient:download_delivery(
        username, password, device, device_id, delivery, local_path)
    if type(delivery) ~= "table" or type(delivery.download_path) ~= "string"
            or type(delivery.claim_token) ~= "string" then
        return false, nil, nil, "invalid delivery response"
    end
    return download({
        url = self.service_url .. delivery.download_path,
        path = local_path,
        headers = downloadHeaders(username, password, device, device_id,
            { ["X-CWNG-Claim-Token"] = delivery.claim_token }),
    }, { socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT })
end

-- The library manifest: which books this device should show, one page at a
-- time. `if_revision` lets an unchanged library answer in one small response.
-- timeouts: socketutil's { block, total } for this page (the longest wait for
-- the server, and for the whole answer once it starts arriving). An automatic
-- sync passes short ones (#2329); without them the page gets INVENTORY_TIMEOUTS.
function CWNGSyncClient:get_library(
        username, password, device, device_id, cursor, if_revision, limit, timeouts, callback)
    timeouts = timeouts or INVENTORY_TIMEOUTS
    performRequest(self, {
        call = function()
            return self.client:get_library({
                device = device,
                device_id = device_id,
                cursor = cursor,
                limit = limit,
                if_revision = if_revision,
            })
        end,
        callback = callback,
        label = "CWNGSyncClient:get_library",
        timeouts = timeouts,
        username = username, password = password,
        device = device, device_id = device_id,
    })
end

function CWNGSyncClient:update_read_status(
        username, password, device, device_id, book_id, document, status, callback, inline)
    jsonRequest(self, function()
        return self.client:update_read_status({
            device = device,
            device_id = device_id,
            book_id = book_id,
            document = document,
            status = status,
        })
    end, username, password, callback, "CWNGSyncClient:update_read_status", device, device_id, inline)
end

-- Pairing runs before the device has any credentials, so these two calls go
-- out without the auth middleware.
local function publicJsonRequest(self, operation, callback, label)
    performRequest(self, { call = operation, callback = callback, label = label, timeouts = AUTH_TIMEOUTS })
end

function CWNGSyncClient:pair_start(device, device_id, callback)
    publicJsonRequest(self, function()
        return self.client:pair_start({ device = device, device_id = device_id })
    end, callback, "CWNGSyncClient:pair_start")
end

function CWNGSyncClient:pair_poll(device_code, callback)
    publicJsonRequest(self, function()
        return self.client:pair_poll({ device_code = device_code })
    end, callback, "CWNGSyncClient:pair_poll")
end

-- Stream one library file (a placeholder or the real book) to `local_path`.
-- Returns ok, content_length, checksum, reason, and the HTTP status when the
-- server answered with an error.
function CWNGSyncClient:download_file(
        username, password, device, device_id, url_path, local_path, timeouts)
    if type(url_path) ~= "string" or url_path:sub(1, 1) ~= "/" then
        return false, nil, nil, "invalid download path"
    end
    local ahead = self.fetched_ahead and self.fetched_ahead[local_path]
    if ahead then
        self.fetched_ahead[local_path] = nil
        writing[local_path] = nil
        return downloadOutcome(local_path, unpack(ahead, 1, ahead.n))
    end
    return download({
        url = self.service_url .. url_path,
        path = local_path,
        headers = downloadHeaders(username, password, device, device_id),
    }, timeouts or { socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT })
end

-- Fetches several small files, { url_path, path } each, in one background
-- process; download_file then finds each of them here. Does nothing where no
-- such process can be started. Whatever is not asked for in the end has to go
-- with drop_fetched().
function CWNGSyncClient:fetch_ahead(username, password, device, device_id, files, timeouts, stop_after)
    if not Background.available() then return end
    local headers = downloadHeaders(username, password, device, device_id)
    local list = {}
    for _, file in ipairs(files) do
        if not writing[file.path] then
            writing[file.path] = true
            list[#list + 1] = { url = self.service_url .. file.url_path, path = file.path, headers = headers }
        end
    end
    if #list == 0 then return end
    local asked, results = Background.request(fetchJob(list, timeouts, stop_after))
    self.fetched_ahead = self.fetched_ahead or {}
    for i, file in ipairs(list) do
        local result = asked and results and results[i]
        if result then
            self.fetched_ahead[file.path] = result
        else
            writing[file.path] = nil
            os.remove(file.path)
        end
    end
end

function CWNGSyncClient:drop_fetched()
    for path in pairs(self.fetched_ahead or {}) do
        os.remove(path)
        writing[path] = nil
    end
    self.fetched_ahead = nil
end

-- Sleep screens use a conditional, same-server transport. Redirects are
-- forbidden so an asset response can never forward Basic credentials elsewhere.
function CWNGSyncClient:_sleep_screen_request(username, password, device, device_id, method, path, body, etag, target)
    if type(path) ~= "string" or not path:match("^/syncs/sleep%-screen")
        or path:find("[\r\n]") then return false, nil, "invalid_manifest" end
    local http, ltn12, mime = require("socket.http"), require("ltn12"), require("mime")
    local json = require("json")
    local headers = {
        ["Authorization"] = "Basic " .. mime.b64(username .. ":" .. password):gsub("%s", ""),
        ["X-CWNG-Device-ID"] = device_id, ["X-CWNG-Device-Name"] = device,
        ["Accept-Encoding"] = "identity",
    }
    if etag then headers["If-None-Match"] = etag end
    local payload = body and json.encode(body)
    if payload and path == "/syncs/sleep-screen/device" then
        -- KOReader versions use different JSON libraries/null sentinels.
        -- These two trusted protocol members are the only nullable fields;
        -- encode absent values explicitly without a library-specific sentinel.
        if body.screen_width == nil then payload = payload:gsub("}%s*$", ',"screen_width":null}') end
        if body.screen_height == nil then payload = payload:gsub("}%s*$", ',"screen_height":null}') end
    end
    if payload then headers["Content-Type"] = "application/json"; headers["Content-Length"] = tostring(#payload) end
    local chunks, size, handle, sink_error = {}, 0, nil, nil
    -- Do not open/truncate a file before knowing the response: a 304 has no
    -- bytes. The bounded sink opens lazily, and closes before returning success.
    local function sink(chunk, err)
        if err then sink_error = "download_failed"; return nil, sink_error end
        if not chunk then return 1 end
        size = size + #chunk
        if size > (target and 8 * 1024 * 1024 or 128 * 1024) then sink_error = "download_failed"; return nil, sink_error end
        if target then
            if not handle then handle = io.open(target, "wb") end
            if not handle or not handle:write(chunk) then sink_error = "storage_failed"; return nil, sink_error end
        else chunks[#chunks + 1] = chunk end
        return 1
    end
    socketutil:set_timeout(10, 30)
    local called, sent, code, response = pcall(http.request, {
        url = self.service_url .. path, method = method, headers = headers,
        source = payload and ltn12.source.string(payload), sink = sink, redirect = false,
    })
    local closed = true
    if handle then closed = handle:close() end
    socketutil:reset_timeout()
    code = tonumber(code)
    if not called or not sent or sink_error or not closed or (code ~= 200 and code ~= 304) then
        if target then os.remove(target) end
        return false, nil, sink_error or (code and ("HTTP " .. code) or "download_failed")
    end
    local observed_etag = responseHeader(response, "etag")
    if code == 304 then
        if target then os.remove(target) end
        return true, { status = 304, etag = observed_etag or etag }
    end
    if target then
        local length = tonumber(responseHeader(response, "content-length"))
        if (length and length ~= size) or responseHeader(response, "content-type") ~= "image/png" then
            os.remove(target); return false, nil, "invalid_image"
        end
        return true, { status = 200, etag = observed_etag, size = size }
    end
    local decoded, result = pcall(json.decode, table.concat(chunks))
    if not decoded or type(result) ~= "table" then return false, nil, "invalid_manifest" end
    result.etag = observed_etag
    return true, result
end

function CWNGSyncClient:report_sleep_screen_device(username, password, device, device_id, report)
    -- Probe before reporting so older servers never receive this route.
    local ok, body, reason = self:authorize(username, password)
    if not ok then return false, nil, reason or "authentication_failed" end
    local available = type(body) == "table" and body.sleep_screen_v1 == true
    if type(body) == "table" and type(body.capabilities) == "table" then
        for _, capability in ipairs(body.capabilities) do if capability == "sleep_screen_v1" then available = true end end
    end
    if not available then return false, nil, "sleep_screen_unavailable" end
    return self:_sleep_screen_request(username, password, device, device_id, "PUT", "/syncs/sleep-screen/device", report)
end

function CWNGSyncClient:get_sleep_screen_manifest(username, password, device, device_id, etag)
    return self:_sleep_screen_request(username, password, device, device_id, "GET", "/syncs/sleep-screen", nil, etag)
end

function CWNGSyncClient:download_sleep_screen_image(username, password, device, device_id, path, target, etag)
    if type(path) ~= "string" or not path:match("^/syncs/sleep%-screen/image%?revision=[%w_-]+$") then
        return false, nil, "invalid_manifest"
    end
    return self:_sleep_screen_request(username, password, device, device_id, "GET", path, nil, etag, target)
end

function CWNGSyncClient:ack_sleep_screen(username, password, device, device_id, receipt)
    return self:_sleep_screen_request(username, password, device, device_id, "POST", "/syncs/sleep-screen/ack", receipt)
end

-- Phase 2: pull annotations for a document (server -> device).
function CWNGSyncClient:pull_annotations(username, password, document, device, device_id, callback)
    performRequest(self, {
        call = function()
            return self.client:pull_annotations({
                document = document,
            })
        end,
        callback = callback,
        label = "CWNGSyncClient:pull_annotations",
        timeouts = ANNOTATION_TIMEOUTS,
        username = username, password = password,
        device = device, device_id = device_id,
    })
end

-- Phase 2: push annotations for a document (device -> server).
--
-- ``complete`` marks this as the device's whole live set for the document, which
-- is what lets the server observe deletions: KOReader keeps no tombstone when a
-- highlight is removed, so a delete reaches us only as an omission (#905). Only
-- pass it when the full set was actually read — the server reaps what's absent.
-- `deleted` is the list of annotation_ids this device used to have and the user
-- has since removed. The server never infers a deletion from an omission (#920),
-- so anything not named here is left alone.
--
-- Every key sent must be listed TWICE in api.json for push_annotations, in two
-- lists that Spore treats as unrelated:
--   * `payload` — Spore rebuilds the request body from exactly that list and
--     silently drops everything else, which is how #906's `complete` flag was
--     thrown away before it ever reached the wire.
--   * `required_params` or `optional_params` — Spore's validate() runs first and
--     raises "<key> is not expected for method push_annotations" on any name it
--     was not told to expect. #924 declared these two in `payload` alone, so
--     every delete cycle died inside the plugin and no request went out (#920).
-- Declaring one and not the other is not caught by review or by a server-side
-- HTTP test; tests/unit/test_cwngsync_plugin_wire_contract.py pins both.
-- `device` and `device_id` name the e-reader, so the website can say which one
-- a highlight came from.
function CWNGSyncClient:push_annotations(username, password, document, annotations, deleted, device, device_id, callback)
    performRequest(self, {
        call = function()
            return self.client:push_annotations({
                document = document,
                annotations = annotations,
                deleted = (deleted and #deleted > 0) and deleted or nil,
                delete_source = (deleted and #deleted > 0) and "koreader" or nil,
                device = device,
                device_id = device_id,
            })
        end,
        callback = callback,
        label = "CWNGSyncClient:push_annotations",
        timeouts = ANNOTATION_TIMEOUTS,
        username = username, password = password,
        device = device, device_id = device_id,
    })
end

return CWNGSyncClient
