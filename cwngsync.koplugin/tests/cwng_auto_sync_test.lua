-- Which refusals let a queued change go, through AutoSync:deliverPending.
--
-- A change made offline (a read status, a position) waits in the queue until
-- the server takes it. A refusal that sending again cannot change drops it;
-- one that asks to try later must keep it, or the change is lost.

package.path = table.concat({ "../?.lua", "./?.lua", package.path }, ";")
package.loaded["device"] = { model = "Kindle" }
package.loaded["docsettings"] = {}
package.loaded["json"] = { decode = function() return {} end }
package.loaded["ui/network/manager"] = { isConnected = function() return true end }
package.loaded["ui/uimanager"] = { nextTick = function(_, f) f() end, scheduleIn = function() end }
package.loaded["logger"] = { info = function() end, warn = function() end, dbg = function() end }
package.loaded["gettext"] = function(text) return text end

local AutoSync = require("cwng_auto_sync")

local function assertEqual(actual, expected, message)
    if actual ~= expected then
        error(string.format("%s\nexpected: %s\nactual: %s",
            message, tostring(expected), tostring(actual)), 2)
    end
end

-- Deliver a queued read status the server answers with `answer`.
local function deliverStatus(answer)
    local plugin = setmetatable({
        settings = { username = "reader", password = "app" },
        device_id = "device",
        bookIdFor = function() return 7 end,
        saveBookSetting = function() end,
    }, { __index = AutoSync })
    local client = {
        update_read_status = function(_, _, _, _, _, _, _, _, callback)
            callback(answer == nil, nil, answer)
        end,
    }
    local delivered
    plugin:deliverPending(client, { file = "/books/b.epub", book_id = 7, status = "finished" },
        function(ok) delivered = ok end)
    return delivered
end

local function testAChangeTheServerWillNeverTakeIsLetGo()
    assertEqual(deliverStatus(nil), true, "taken")
    assertEqual(deliverStatus("HTTP 404"), true, "a book the server no longer has: let go")
    assertEqual(deliverStatus("HTTP 422"), true, "a change the server cannot take: let go")
end

local function testAChangeTheServerAsksToSendLaterIsKept()
    for _, answer in ipairs({ "HTTP 408", "HTTP 425", "HTTP 429", "HTTP 401", "HTTP 403", "HTTP 503", "timeout" }) do
        assertEqual(deliverStatus(answer), false, answer .. " keeps the change queued")
    end
end

local function testAQueuedHighlightSaysWhichDeviceMadeIt()
    local plugin = setmetatable({
        settings = { username = "reader", password = "app" },
        device_id = "this-kindle",
        saveBookSetting = function() end,
    }, { __index = AutoSync })
    local pushed
    local client = {
        push_annotations = function(_, _, _, _, list, deleted, device, device_id, callback)
            pushed = { count = #list, device = device, device_id = device_id }
            callback(true, {}, nil)
        end,
    }
    local delivered
    plugin:deliverPending(client, { file = "/books/b.epub", document = "digest",
        annotations = { list = { { text = "mine" } }, deletions = {} } }, function(ok) delivered = ok end)
    assertEqual(delivered, true, "delivered")
    assertEqual(pushed and pushed.count, 1, "the highlight is pushed")
    assertEqual(pushed.device_id, "this-kindle", "with this device's id")
    assertEqual(pushed.device, "Kindle", "and its model")
end

-- A book open on page 42, as the reader left it last time.
local function openBook(highlights)
    local provider = { push_all_local = true, readAll = function() return highlights end }
    package.loaded["device_annotations"] = { getProvider = function() return provider end }
    local plugin = setmetatable({
        settings = { username = "reader", password = "app", sync_annotations = true },
        ui = { doc_settings = { readSetting = function() return nil end } },
        hasCurrentDocument = function() return true end,
        getDocumentDigest = function() return "digest" end,
        getCurrentDocumentFile = function() return "/books/b.epub" end,
        getLastProgress = function() return "page42" end,
        getLastPercent = function() return 0.36 end,
        readAnnotationWatermark = function() return {} end,
    }, { __index = AutoSync })
    plugin:recordOpenedPosition()
    plugin:recordOpenedAnnotations()
    return plugin
end

local function testAHighlightMadeWithoutTurningAPageIsSent()
    local highlights = { { annotation_id = "old", highlighted_text = "there before" } }
    local plugin = openBook(highlights)
    highlights[2] = { annotation_id = "new", highlighted_text = "broom" }
    local entry = plugin:captureOpenBook(true)
    assertEqual(entry ~= nil, true, "closing the book owes the server the new highlight")
    assertEqual(entry.annotations and #entry.annotations.list, 2, "the book's highlights are sent")
    assertEqual(entry.percentage, nil, "but not the position, which did not move")
end

local function testANoteWrittenWithoutTurningAPageIsSent()
    local highlights = { { annotation_id = "old", highlighted_text = "there before" } }
    local plugin = openBook(highlights)
    highlights[1] = { annotation_id = "old", highlighted_text = "there before", note_text = "why?" }
    local entry = plugin:captureOpenBook(true)
    assertEqual(entry and entry.annotations and #entry.annotations.list, 1, "the edited note is sent")
end

local function testABookOnlyGlancedAtSendsNothing()
    local plugin = openBook({ { annotation_id = "old", highlighted_text = "there before" } })
    assertEqual(plugin:captureOpenBook(true), nil, "opening and closing a book says nothing")
end

local function testAutomaticDeliveryCooldown()
    local real_time = os.time
    local now, checks = 1000, 0
    local root = os.tmpname()
    os.remove(root)
    assert(os.execute("mkdir -p " .. root))
    package.loaded["datastorage"] = { getSettingsDir = function() return root end }
    package.loaded["ffi/sha2"] = { md5 = function(value) return value end }
    os.time = function() return now end
    local function instance(owner)
        return setmetatable({
            accountOwner = function() return owner end,
            collectDeliveries = function() checks = checks + 1 end,
        }, { __index = require("cwng_auto_sync") })
    end
    local reader = instance("first")
    local network = require("ui/network/manager")
    local connected = network.isConnected
    network.isConnected = function() return false end
    reader:checkDeliveriesIfDue()
    assertEqual(checks, 0, "a queued callback after disconnect skips the inventory")
    network.isConnected = connected
    reader:checkDeliveriesIfDue()
    assertEqual(checks, 1, "the first online check is still due")
    now = now + 299
    package.loaded["cwng_auto_sync"] = nil
    local browser = instance("first")
    browser:checkDeliveriesIfDue()
    assertEqual(checks, 1, "returning to the browser shares the reader's inventory check")
    now = now + 1
    browser:checkDeliveriesIfDue()
    assertEqual(checks, 2, "automatic delivery resumes at five minutes")
    instance("second"):checkDeliveriesIfDue()
    assertEqual(checks, 3, "a different account gets its own first check")
    now = 900
    browser:checkDeliveriesIfDue()
    assertEqual(checks, 4, "moving the clock back cannot suppress delivery")
    os.time = real_time
    os.remove(root .. "/cwngsync_delivery_first")
    os.remove(root .. "/cwngsync_delivery_second")
    os.remove(root)
end

testAutomaticDeliveryCooldown()
testAChangeTheServerWillNeverTakeIsLetGo()
testAChangeTheServerAsksToSendLaterIsKept()
testAQueuedHighlightSaysWhichDeviceMadeIt()
testAHighlightMadeWithoutTurningAPageIsSent()
testANoteWrittenWithoutTurningAPageIsSent()
testABookOnlyGlancedAtSendsNothing()

print("cwng_auto_sync tests passed")

-- Two callers share a slow flush. It must drain captures added during the
-- upload before either caller pulls. An unresolved book stays on disk.
do
    local q = { a = {owner="owner", document="a", seq=1},
                held = {owner="owner", document="held", seq=1, awaiting_pull=true} }
    local completions, sent, acknowledge = {}, {}, nil
    local plugin = setmetatable({
        isConfigured=function() return true end,
        accountOwner=function() return "owner" end,
        readPending=function() return q end,
        writePending=function(_,value) q=value end,
        newSyncClient=function() return {} end,
        deliverPending=function(_, _, entry, done)
            sent[#sent+1] = entry.document
            acknowledge = done
        end,
    }, {__index=AutoSync})
    local function waiter(ok) completions[#completions+1] = ok end
    plugin:flushPending(waiter)
    local clock = os.time
    os.time = function() return clock()+200 end
    plugin:flushPending(waiter)
    os.time = clock
    assert(#sent==1 and #completions==0)
    q.b = {owner="owner", document="b", seq=1}
    acknowledge(true)
    assert(#sent==2 and #completions==0)
    acknowledge(true)
    assert(#completions==2 and completions[1]==false and completions[2]==false and q.held and not q.a and not q.b)
    q.held.awaiting_pull=nil
    plugin:flushPending(waiter)
    plugin:flushPending(waiter)
    acknowledge(false,"timeout")
    assert(#completions==4 and not completions[3] and not completions[4] and q.held)
end

-- No open book: a failed comparison stays durable and is retried on reconnect.
do
    local entry = {owner="O", document="A", file="A.epub", seq=1, progress="here",
        percentage=.4, awaiting_pull=true, pull_baseline="start"}
    local queue = { A=entry }
    local mock = {}
    local plugin = setmetatable({
        settings={username="reader",password="test"}, isConfigured=function() return true end,
        accountOwner=function() return "O" end, readPending=function() return queue end,
        writePending=function(_,value) queue=value end, newSyncClient=function() return mock end,
    }, {__index=AutoSync})
    local outcome
    local function flush() plugin:flushPending(function(ok,why) outcome={ok,why} end,true) end
    function mock:get_progress(_,_,_,_,_,cb) cb(false,nil,"timeout") end
    flush()
    assert(outcome[1]==false and queue.A.awaiting_pull)
    function mock:get_progress(_,_,_,_,_,cb) cb(true,{progress="start",percentage=.1}) end
    local uploaded
    function mock:update_progress(_,_,_,pos,_,_,_,cb) uploaded=pos; cb(true) end
    flush()
    assert(outcome[1] and uploaded=="here" and not queue.A)
    queue.A=entry
    entry.awaiting_pull=true
    function mock:get_progress(_,_,_,_,_,cb) cb(true,{progress="another",percentage=.8}) end
    package.loaded["ui/widget/confirmbox"]={new=function(_,options) return options end}
    local prompt
    package.loaded["ui/uimanager"].show=function(_,dialog) prompt=dialog end
    uploaded=nil
    flush()
    assert(not outcome[1] and outcome[2]=="position awaiting choice" and queue.A and not uploaded)
    prompt.cancel_callback()
    assert(not queue.A and not uploaded)
end

-- The position conflict names this device, not a Kindle, and asks once: a
-- second flush while the reader is choosing does not stack another dialog.
do
    local entry = {owner="O", document="A", file="/books/A.epub", seq=1, progress="here",
        percentage=.4, awaiting_pull=true, pull_baseline="start"}
    local queue = { A=entry }
    local mock = {}
    local plugin = setmetatable({
        settings={username="reader",password="test"}, isConfigured=function() return true end,
        accountOwner=function() return "O" end, readPending=function() return queue end,
        writePending=function(_,value) queue=value end, newSyncClient=function() return mock end,
    }, {__index=AutoSync})
    function mock:get_progress(_,_,_,_,_,cb) cb(true,{progress="another",percentage=.8}) end
    local uploaded
    function mock:update_progress(_,_,_,pos,_,_,_,cb) uploaded=pos; cb(true) end
    local dialogs = {}
    package.loaded["ui/uimanager"].show=function(_,dialog) dialogs[#dialogs+1]=dialog end
    local outcomes = {}
    local function flush() plugin:flushPending(function(ok,why) outcomes[#outcomes+1]={ok,why} end,true) end
    flush()
    assert(#dialogs==1, "one dialog")
    local text = dialogs[1].text .. dialogs[1].ok_text
    assert(not text:find("Kindle"), "no Kindle in: " .. text)
    assert(dialogs[1].text=="Reading position for A.epub: this device 40.0%, server 80.0%.", dialogs[1].text)
    flush()
    assert(#dialogs==1, "a flush during the choice asks nothing more")
    assert(outcomes[2][1]==false and outcomes[2][2]=="position awaiting choice")
    dialogs[1].ok_callback()
    assert(uploaded=="here" and not queue.A, "the chosen position is sent")
end

-- An error in a delivery's callback ends the flush, so the next one runs.
do
    local queue = { A={owner="O", document="A", file="/books/A.epub", seq=1, status="finished"} }
    local mock = {}
    local plugin = setmetatable({
        settings={username="reader",password="test"}, device_id="device",
        isConfigured=function() return true end,
        accountOwner=function() return "O" end, readPending=function() return queue end,
        writePending=function(_,value) queue=value end, newSyncClient=function() return mock end,
        bookIdFor=function() return 7 end,
        saveBookSetting=function() error("sidecar unwritable") end,
    }, {__index=AutoSync})
    -- The answer arrives later, from the worker, outside flushPending's call.
    local reply
    function mock:update_read_status(_,_,_,_,_,_,_,cb) reply=cb end
    local outcome
    plugin:flushPending(function(ok,why) outcome={ok,why} end)
    assert(outcome==nil and reply)
    pcall(reply, true)
    assert(outcome and outcome[1]==false and tostring(outcome[2]):find("sidecar unwritable"),
        "the failed step ends the flush with its reason")
    plugin.saveBookSetting = function() end
    outcome = nil
    plugin:flushPending(function(ok) outcome={ok} end)
    reply(true)
    assert(outcome and outcome[1]==true and not queue.A, "the next flush is not locked out and delivers")
end
print("position dialog and flush recovery tests passed")

-- Going to sleep with a capture held for an unanswered pull: it is sent if
-- the server still holds what the reader saw, and kept if it holds another
-- device's newer place (there is no time to ask).
do
    local function sleeping(server)
        local queue = { A={owner="O", document="A", file="/books/A.epub", seq=1, progress="here",
            percentage=.4, awaiting_pull=true, pull_baseline="start"} }
        local mock, uploaded = {}, nil
        local plugin = setmetatable({
            settings={username="reader",password="test"}, device_id="device",
            isConfigured=function() return true end,
            accountOwner=function() return "O" end, readPending=function() return queue end,
            writePending=function(_,value) queue=value end, newSyncClient=function() return mock end,
            recordOpenBook=function() return true, nil, "A" end,
            pending_pull={document="A"},
        }, {__index=AutoSync})
        function mock:get_progress(_,_,_,_,_,cb) cb(true, server) end
        function mock:update_progress(_,_,_,pos,_,_,_,cb) uploaded=pos; cb(true) end
        plugin:sendOpenBookBeforeOffline()
        return uploaded, queue.A, plugin
    end
    local uploaded, left, plugin = sleeping({progress="start", percentage=.1})
    assert(uploaded=="here" and not left, "the held place goes before sleep")
    assert(plugin.pending_pull==nil, "the pull's late answer has nothing left to decide")
    uploaded, left = sleeping({progress="another", percentage=.8, device_id="phone", timestamp=1})
    assert(not uploaded and left and left.awaiting_pull, "a real conflict waits for the reader")
end

-- The reader's answer to the conflict stands even if the book was captured
-- again while the question was on screen (the device slept meanwhile).
do
    local entry = {owner="O", document="A", file="/books/A.epub", seq=1, progress="here",
        percentage=.4, awaiting_pull=true, pull_baseline="start"}
    local queue = { A=entry }
    local mock = {}
    local plugin = setmetatable({
        settings={username="reader",password="test"}, isConfigured=function() return true end,
        accountOwner=function() return "O" end, readPending=function() return queue end,
        writePending=function(_,value) queue=value end, newSyncClient=function() return mock end,
    }, {__index=AutoSync})
    function mock:get_progress(_,_,_,_,_,cb) cb(true,{progress="another",percentage=.8}) end
    local uploaded
    function mock:update_progress(_,_,_,pos,_,_,_,cb) uploaded=pos; cb(true) end
    local dialogs = {}
    package.loaded["ui/uimanager"].show=function(_,dialog) dialogs[#dialogs+1]=dialog end
    plugin:flushPending(nil, true)
    assert(#dialogs==1)
    queue.A = {owner="O", document="A", file="/books/A.epub", seq=2, progress="here",
        percentage=.4, awaiting_pull=true, pull_baseline="start"}
    dialogs[1].ok_callback()
    assert(uploaded=="here" and not queue.A and #dialogs==1, "the choice is applied, not asked again")
end
print("held position at sleep tests passed")

-- A delayed response from A cannot settle A's capture under B or leave B
-- waiting for a flush that will never receive another response.
do
    local owner, reply, outcome = "A"
    local queue = { book = { owner = "A", document = "book", progress = "p", percentage = .2, seq = 1 } }
    local client = { get_progress = function(_, _, _, _, _, _, callback) reply = callback end }
    local plugin = setmetatable({
        settings = { username = "reader", password = "secret" },
        isConfigured = function() return true end,
        accountOwner = function() return owner end,
        readPending = function() return owner == "A" and queue or {} end,
        newSyncClient = function() return client end,
    }, { __index = AutoSync })
    plugin:flushPending(function(ok, reason) outcome = { ok, reason } end)
    owner = "B"
    reply(true, {})
    assert(outcome and outcome[1] == false and outcome[2] == "account changed")
    assert(queue.book and not plugin:afterActiveFlush(function() end))
    plugin:flushPending(function(ok) outcome = { ok } end)
    assert(outcome[1] == true, "the new account can flush immediately")
end
