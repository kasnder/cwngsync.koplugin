-- #2501: a book downloaded again opened on page 1, and the first pages turned
-- in it replaced the place the account had reached. A copy that has just
-- arrived must start where the account last read. This runs the shipped
-- startCopyAtSavedPlace with main.lua's own sidecar functions.

package.path = table.concat({ "./?.lua", "../?.lua", package.path }, ";")

local function quiet() end
local sidecars = {}
local DocSettings = {
    open = function(_, file)
        sidecars[file] = sidecars[file] or {}
        local data = sidecars[file]
        return {
            readSetting = function(_, key) return data[key] end,
            saveSetting = function(_, key, value) data[key] = value end,
            delSetting = function(_, key) data[key] = nil end,
            flush = quiet,
        }
    end,
}
for name, stub in pairs({
    ["device"] = { model = "Kobo" }, ["docsettings"] = DocSettings, ["json"] = {},
    ["ui/network/manager"] = {}, ["ui/uimanager"] = {},
    ["logger"] = { info = quiet, warn = quiet, dbg = quiet },
}) do package.loaded[name] = stub end

local AutoSync = require("cwng_auto_sync")
local SyncLogic = require("sync_logic")

local function assertEqual(actual, expected, message)
    if actual ~= expected then
        error(string.format("%s\nexpected: %s\nactual: %s", message, tostring(expected), tostring(actual)), 2)
    end
end

local function fromMain(...)
    local f = assert(io.open(assert(package.searchpath("main", package.path)), "r"))
    local source = f:read("*a")
    f:close()
    local chunk = { "local CWNGSync = {}" }
    for _, name in ipairs({ ... }) do
        local start = assert(source:find("function CWNGSync:" .. name .. "(", 1, true), name)
        chunk[#chunk + 1] = source:sub(start, assert(source:find("\nend\n", start, true)) + 4)
    end
    chunk[#chunk + 1] = "return CWNGSync"
    return assert(load(table.concat(chunk, "\n"), "main", "t",
        setmetatable({ SyncLogic = SyncLogic, logger = package.loaded["logger"],
            NetworkMgr = { isConnected = function() return false end },
            Event = { new = function(_, name, value) return { name, value } end } }, { __index = _G })))()
end
local Main = fromMain("wasReadHere", "onReaderReady", "syncToProgress")

local PLACE = "/body/DocFragment[9]/body/p[4]/text().17"

-- A copy of a book arrives. Returns its sidecar, how often the server was
-- asked, and the plugin.
local files = 0
local function arrive(opts)
    files = files + 1
    local file = "/books/" .. files .. ".epub"
    sidecars[file] = opts.sidecar or {}
    local asked = 0
    local plugin = setmetatable({
        settings = { username = "u", password = "p", auto_sync = opts.auto_sync ~= false,
            document_matching = opts.matching, sync_forward = opts.sync_forward or 1 },
        SYNC_STRATEGY = { PROMPT = 1, SILENT = 2, DISABLE = 3 },
        device_id = "kobo-id",
        isConfigured = function() return true end,
        accountOwner = function(self) return self.settings.username end,
        getDocumentDigest = function() return "digest" end,
        getDocumentContentDigest = function(_, path)
            if path == file then return string.rep("a", 32) end
        end,
        readPending = function() return opts.pending or {} end,
        wasReadHere = Main.wasReadHere,
        newSyncClient = function()
            return { get_progress = function(_, _, _, digest, _, _, callback, inline, content_digest)
                asked = asked + 1
                assertEqual(digest, "digest", "asks about this book")
                assertEqual(inline, "wait", "the answer is needed before the book opens")
                assertEqual(content_digest, opts.expected_digest, "names the file just downloaded")
                if opts.remote then callback(true, opts.remote) else callback(false, nil) end
            end }
        end,
    }, { __index = AutoSync })
    plugin:startCopyAtSavedPlace(file, opts.cover)
    -- The file manager downloads the book, then a different plugin instance opens it.
    local page = opts.page or 1
    local xp = "/body/start"
    local paged = opts.paged or false
    plugin = setmetatable({
        settings = plugin.settings, SYNC_STRATEGY = plugin.SYNC_STRATEGY,
        accountOwner = plugin.accountOwner,
        isConfigured = plugin.isConfigured,
        registerEvents = quiet, recordOpenedAnnotations = quiet, askForPlace = quiet,
        rescueOpenedPlaceholder = quiet, markOpened = quiet,
        getCurrentDocumentFile = function() return file end,
        hasCurrentDocument = function() return true end,
        getDocumentDigest = function() return "digest" end,
        getLastProgress = function() return paged and page or xp end,
        getLastPercent = function() return page / 100 end,
        ui = {
            doc_settings = DocSettings:open(file),
            document = {
                info = { has_pages = paged, number_of_pages = 100 },
                isXPointerInDocument = function(_, value) return value:match("^/body/") ~= nil end,
                isXPointerInCurrentPage = function(_, value) return page == 42 and xp == value end,
            },
            getCurrentPage = function() return page end,
            handleEvent = function(_, event)
                assertEqual(event[1], paged and "GotoPage" or "GotoXPointer", "only exact navigation")
                plugin.jumped = event[2]
                xp = event[2]
                if not opts.stuck then page = paged and event[2] or 42 end
            end,
        },
        exactPlaceUnavailable = function(self) self.warned = true return false end,
        syncToProgress = Main.syncToProgress,
    }, { __index = AutoSync })
    if opts.switch then plugin.settings.username = "other" end
    Main.onReaderReady(plugin)
    return sidecars[file], asked, plugin, file
end

local function saved(fields)
    local body = { device = "Kobo", device_id = "kobo-id", percentage = 0.2, progress = PLACE, timestamp = 10 }
    for key, value in pairs(fields or {}) do body[key] = value end
    return body
end

local sidecar, _, plugin, file = arrive({ remote = saved({ percentage = 0.37 }), cover = 0.37 })
assertEqual(sidecar.last_xpointer, nil, "no unverified locator in KOReader settings")
assertEqual(plugin.jumped, PLACE, "the reader receives the exact character offset")
assertEqual(plugin.opened_progress, PLACE, "the verified destination becomes the opening position")
assertEqual(plugin:captureOpenBook(false), nil, "closing without reading sends nothing")
assertEqual(plugin:startedAt(file, PLACE), true, "only the verified position is remembered")
assertEqual(plugin:startedAt(file, "/body/elsewhere"), false, "another position remains eligible")
assertEqual(sidecar.cwngsync_copy_place, nil, "consume the position once")

local function jump(opts)
    opts.cover = 0.37
    local _, _, reader = arrive(opts)
    return reader.jumped
end
assertEqual(jump({remote = saved(), matching = "filename", expected_digest = string.rep("a", 32)}), PLACE,
    "a filename-matched copy asks for its own file")
assertEqual(jump({ remote = saved({ progress = "57" }), paged = true }), 57, "a PDF opens on the exact page")
assertEqual(jump({ remote = saved({ progress = "101" }), paged = true }), nil, "an invalid page is rejected")
assertEqual(jump({ remote = saved({ progress = "57" }) }), nil, "a page is not an EPUB locator")
assertEqual(jump({ remote = saved(), page = 15 }), nil, "do not replace reading since download")
assertEqual(jump({ remote = saved(), switch = true }), nil, "a different account cannot inherit the place")
for _, opts in ipairs({
    { cover = 0.37 },
    { remote = saved({ position_kind = "percentage", progress = "cwng:percentage" }) },
    { remote = saved({ progress = "unresolvable" }) },
    { remote = saved(), stuck = true },
}) do
    local _, _, reader, path = arrive(opts)
    assert(reader.warned, "a missing or failed exact position is reported")
    assert(not reader:startedAt(path, PLACE), "a failed jump must not suppress a retry")
    assertEqual(reader:captureOpenBook(false), nil, "a failed jump is not new reading")
end

local asked
sidecar, asked = arrive({ remote = saved(), sidecar = { last_xpointer = "/body/mine" } })
assertEqual(sidecar.last_xpointer, "/body/mine", "a place kept on the device stays")
assertEqual(asked, 0, "without asking the server")

sidecar, asked = arrive({ remote = saved({ progress = "57" }), sidecar = { last_page = 12 } })
assertEqual(sidecar.last_page, 12, "a PDF's place kept on the device stays too")
assertEqual(asked, 0, "without asking the server")

sidecar = arrive({ remote = saved({ percentage = 0.9 }), sidecar = { summary = { status = "complete" } } })
assertEqual(sidecar.last_xpointer, nil, "a finished book starts over")
assertEqual(sidecar.summary.status, "complete", "and stays finished")
sidecar = arrive({ remote = saved({ percentage = 1 }) })
assertEqual(sidecar.last_xpointer, nil, "a place at the very end is not where to begin")

sidecar = arrive({ remote = saved({ position_kind = "percentage", progress = "cwng:percentage" }) })
assertEqual(sidecar.last_xpointer, nil, "a bare percentage is not a locator")
assertEqual(sidecar.percent_finished, nil, "and nothing claims the copy was read that far")
sidecar = arrive({ remote = nil })
assertEqual(sidecar.last_xpointer, nil, "no answer leaves the new copy as it is")

sidecar, asked, plugin = arrive({ remote = saved(), pending = { digest = { progress = "/body/later", percentage = 0.5 } } })
assertEqual(plugin.jumped, "/body/later", "reading still waiting to be sent is the newer place")
assertEqual(asked, 0, "and needs no answer from the server")

sidecar, asked = arrive({ remote = saved(), auto_sync = false })
assertEqual(asked, 0, "nothing happens by itself with automatic sync off")
sidecar, asked = arrive({ remote = saved(), sync_forward = 3 })
assertEqual(asked, 0, "or when newer places are not wanted")

-- Whether an open book has a place to protect.
local page = 1
local open = setmetatable({ ui = { getCurrentPage = function() return page end },
    getLastProgress = function() return paged and page or xp end }, { __index = AutoSync })
open:recordOpenedPosition()
assertEqual(open:openBookHasOwnPlace(), false, "a copy opened on page 1 has none")
page = 4
assertEqual(open:openBookHasOwnPlace(), false, "nor after the pages turned while the server was asked")
open.isConfigured = function() return true end
open.accountOwner = function() return "u" end
open.captureOpenBook = function() return { document = "digest", progress = "p4", percentage = 0.01 }, "digest" end
open.readPending, open.writePending = function() return {} end, quiet
open:recordOpenBook(false)
assertEqual(open:openBookHasOwnPlace(), true, "reading that is on its way to the server is one")
page = 40
open:recordOpenedPosition()
assertEqual(open:openBookHasOwnPlace(), true, "so is a book opened further on")

print("new_copy_place tests passed")
