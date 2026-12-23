--[[--
Overleaf for KOReader: read your Overleaf projects as PDFs, and send the
notes you make while reading back as comments or suggested edits.

@module koplugin.Overleaf
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local DocSettings = require("docsettings")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local TextViewer = require("ui/widget/textviewer")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local filemanagerutil = require("apps/filemanager/filemanagerutil")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local Screen = require("device").screen
local Size = require("ui/size")
local ffiutil = require("ffi/util")
local T = ffiutil.template
local _ = require("gettext")
local N_ = _.ngettext

local Comments = require("ol/comments")
local Feedback = require("ol/feedback")
local Realtime = require("ol/realtime")
local Session = require("ol/client")
local olutil = require("ol/util")

local function notify(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout })
end

local Overleaf = WidgetContainer:extend{
    name = "overleaf",
    is_doc_only = false,
}

function Overleaf:init()
    math.randomseed(os.time())
    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/overleaf.lua")
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    if self.ui.highlight then
        self:addHighlightButton()
    end
    if self.ui.view and self.ui.paging then
        self.ui.view:registerViewModule("overleaf", {
            paintTo = function(_self, bb) self:underlineUnsent(bb) end,
        })
    end
    UIManager:nextTick(function() self:offerToSendAfterClose() end)
end

function Overleaf:onDispatcherRegisterActions()
    Dispatcher:registerAction("overleaf_projects", { category = "none", event = "OverleafProjects",
        title = _("Overleaf projects"), general = true })
    Dispatcher:registerAction("overleaf_send_notes", { category = "none", event = "OverleafSendNotes",
        title = _("Send notes to Overleaf"), reader = true })
    Dispatcher:registerAction("overleaf_update_pdf", { category = "none", event = "OverleafUpdatePdf",
        title = _("Update Overleaf PDF"), reader = true })
    Dispatcher:registerAction("overleaf_comments", { category = "none", event = "OverleafShowComments",
        title = _("List Overleaf comments"), reader = true })
    Dispatcher:registerAction("overleaf_get_comments", { category = "none", event = "OverleafGetComments",
        title = _("Import Overleaf comments to PDF"), reader = true })
    Dispatcher:registerAction("overleaf_export_notes", { category = "none", event = "OverleafExportNotes",
        title = _("Export notes on Overleaf PDF"), reader = true })
end

function Overleaf:onOverleafGetComments()
    local project_id = self:requireProject()
    if project_id then self:getComments(project_id) end
    return true
end

function Overleaf:onOverleafExportNotes()
    local project_id = self:requireProject()
    if project_id then self:exportNotes(project_id) end
    return true
end

function Overleaf:onOverleafProjects()
    self:showProjects()
    return true
end

--- The open document's project, or nil after telling the user there is none.
function Overleaf:requireProject()
    local project_id = self:currentProject()
    if not project_id then
        UIManager:show(InfoMessage:new{
            text = _("This document was not downloaded from Overleaf. Open it from Overleaf → Projects."),
            timeout = 3,
        })
    end
    return project_id
end

function Overleaf:onOverleafSendNotes()
    local project_id = self:requireProject()
    if not project_id then return true end
    if #self:pendingNotes() == 0 then
        UIManager:show(InfoMessage:new{ text = _("No unsent notes on this PDF."), timeout = 2 })
        return true
    end
    self:sendNotes(project_id)
    return true
end

function Overleaf:onOverleafUpdatePdf()
    local project_id = self:requireProject()
    if project_id then self:download(project_id) end
    return true
end

function Overleaf:onOverleafShowComments()
    local project_id = self:requireProject()
    if project_id then self:showComments(project_id) end
    return true
end

-- Stored state ---------------------------------------------------------------
--
-- account:  { cookie, gclb, email, ended } the logged-in session, if any;
--             ended is true once Overleaf was found to have ended the login
-- guest:    { cookie, gclb }              anonymous session used for sharing links
-- links:    { [project_id] = { token, name } }
-- projects: { [project_id] = { name, file, build, clsi_server, downloaded,
--             main_file, sync } }; sync is a newer compile used for SyncTeX
--             once Overleaf has discarded the PDF's own (see hintFinder())
-- listing:  { { id, name, updated } ... } last project list seen, for offline use
-- prompt:   { project_id, file }          unsent notes left when a PDF was closed
-- ask_on_close: false to turn that reminder off
-- auto_send: true to send notes in the background when saved, if Wi-Fi is on
-- auto_comments: true to show Overleaf comments on downloaded PDFs
-- download_dir: where new PDFs are saved, if not the default
--
-- On highlights, the plugin adds:
--   overleaf_sent         time the note was sent
--   overleaf_thread       its comment thread on Overleaf, if it became one
--   overleaf_sent_note    note text last put on Overleaf, for comments; when
--                         the note is changed, the comment is edited to match.
--                         "" when unknown (comments sent by older versions)
--   overleaf_replacement  text of a suggested edit
--   overleaf_source       { file, line, text }: the LaTeX source the suggested
--                         edit replaces, when it was made on the source
--   overleaf_build        compile the highlight was made on, set when the PDF
--                         was replaced while the note was still unsent
--   overleaf_imported     a collaborator's comment shown from Overleaf

function Overleaf:read(key)
    return self.settings:readSetting(key)
end

function Overleaf:save(key, value)
    self.settings:saveSetting(key, value)
    self.settings:flush()
end

function Overleaf:accountSession()
    local account = self:read("account")
    if account then
        return Session:new(account)
    end
end

function Overleaf:guestSession()
    return Session:new(self:read("guest") or {})
end

--- Whether notes can be sent, as far as known: there is an account and its
-- login has not ended. For things the plugin does by itself; what the user
-- asks for is always tried, as the login may work after all.
function Overleaf:canSend()
    local account = self:read("account")
    return account ~= nil and not account.ended
end

--- Writes back session cookies that Overleaf renewed, and whether the
-- account's login has ended.
function Overleaf:keepSession(session, key)
    if session and key == "account" and session.state.ended ~= session.expired then
        session.state.ended = session.expired
        session.changed = true
    end
    -- Not when the account was removed meanwhile (during a background send).
    if session and session.changed and (key ~= "account" or self:read(key)) then
        self:save(key, session.state)
        session.changed = false
    end
end

--- The session to read a project with: the account when it has the
-- project, otherwise the sharing link's session, let into the project.
-- @return session, settings key, link (when going through a sharing link)
--   -- or nil + message
function Overleaf:readerSession(project_id)
    local link = (self:read("links") or {})[project_id]
    local account = self:accountSession()
    if account and (not link or self:listedProject(project_id)) then
        return account, "account"
    end
    if not link then
        return nil, _("This project is no longer connected.")
    end
    local session = self:guestSession()
    local ok, err = session:openSharedProject(project_id, link.token)
    self:keepSession(session, "guest")
    if not ok then return nil, err end
    return session, "guest", link
end

--- readerSession() inside runOnline(), telling the user when the project
-- cannot be reached.
function Overleaf:projectSession(project_id)
    local session, key, link = self:readerSession(project_id)
    if not session then
        Trapper:clear()
        notify(key) -- the message
    end
    return session, key, link
end

--- The project as it appeared in the account's last project list.
function Overleaf:listedProject(project_id)
    for _i, project in ipairs(self:read("listing") or {}) do
        if project.id == project_id then return project end
    end
end

function Overleaf:downloadDir()
    local dir = self:read("download_dir")
    if not dir then
        local home = G_reader_settings:readSetting("home_dir") or filemanagerutil.getDefaultDir()
        dir = home .. "/Overleaf"
    end
    return dir
end

--- The project the currently open document belongs to, if any.
-- @return project id, project record
function Overleaf:currentProject()
    local file = self.ui.document and self.ui.document.file
    if not file then return nil end
    return self:projectForFile(file)
end

function Overleaf:projectForFile(file)
    for id, project in pairs(self:read("projects") or {}) do
        if project.file == file then
            return id, project
        end
    end
end

-- Small UI helpers -----------------------------------------------------------

--- Progress for Comments.load inside runOnline: the one step that can be
-- stopped. Returns false when the user tapped the message and chose Stop.
local function commentProgress(kind, step, total)
    local text = kind == "file"
        and T(_("Getting comments: reading file %1 of %2…"), step, total)
        or T(_("Getting comments: finding comment %1 of %2 in the PDF…"), step, total)
    return Trapper:info(text .. "\n\n" .. _("Tap to stop."), step > 1)
end

--- Shows a full-screen list.
local function showMenu(title, items)
    local menu = Menu:new{
        title = title,
        item_table = items,
        is_borderless = true,
        is_popout = false,
        covers_fullscreen = true,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
    }
    UIManager:show(menu)
    return menu
end

--- Runs a network job with progress messages. Inside `job`, call
-- progress(text, fast) between steps; fast for a quick e-ink refresh. Only getting comments can be stopped
-- (see commentProgress).
function Overleaf:runOnline(job)
    self:finishBackground()
    if self.busy then
        -- Running two jobs at once could send the same note twice.
        notify(_("Overleaf is still busy with the previous task."), 2)
        return
    end
    NetworkMgr:runWhenOnline(function()
        -- Mark busy only here: if the user declines turning on Wi-Fi,
        -- this never runs and nothing would clear the flag.
        if self.busy then return end
        self.busy = true
        Trapper:wrap(function()
            -- Shown when the comment progress message is tapped.
            Trapper:setPausedText(_("Stop now?"), _("Stop"), _("Keep going"))
            local function progress(text, fast)
                Trapper:info(text, fast, true) -- true: tapping does nothing
            end
            local ok, err = pcall(job, progress)
            Trapper:reset()
            self.busy = false
            if not ok then
                logger.err("Overleaf:", err)
                notify(T(_("Something went wrong:\n%1"), tostring(err)))
            end
        end)
    end)
end

--- Runs a network job without holding up the reader: the job's session
-- pauses before each request (see Session.pause), so KOReader handles page
-- turns and taps in between. The job gets a progress function that does
-- nothing. finishBackground() runs the rest at once.
function Overleaf:runInBackground(job)
    if self.busy then return end
    self.busy = true
    local co = coroutine.create(function() job(function() end) end)
    self.background = co
    local function step()
        if self.background ~= co then return end -- finished by finishBackground()
        self:resumeBackground()
        UIManager:nextTick(step)
    end
    UIManager:nextTick(step)
end

function Overleaf:resumeBackground()
    local co = self.background
    local ok, err = coroutine.resume(co)
    if coroutine.status(co) == "dead" then
        self.background = nil
        self.busy = false
        if not ok then
            logger.err("Overleaf:", err)
            notify(T(_("Something went wrong:\n%1"), tostring(err)))
        end
    end
end

--- Runs the rest of a background job now, with a message while the reader waits.
function Overleaf:finishBackground()
    -- Not from inside the job itself: it could never finish there.
    if not self.background or coroutine.running() == self.background then return end
    local message = InfoMessage:new{ text = _("Sending notes to Overleaf…") }
    UIManager:show(message)
    UIManager:forceRePaint()
    while self.background do
        self:resumeBackground()
    end
    UIManager:close(message)
end

--- KOReader saves notes when a PDF is closed, when the device goes to
-- sleep, and every few minutes. A send still running in the background is
-- finished first, so its notes are saved as sent and not sent again; the
-- reader waits for it.
function Overleaf:onSaveSettings()
    self:finishBackground()
end

--- Reports a failed request. When the account's login has run out, says so
-- and offers to connect again instead of showing a technical error.
-- Call from inside runOnline() or runInBackground().
-- @param opts optional { background = true when the user did not ask for the
--   request: an ended login is then only remembered, and reported when they
--   next use the plugin; timeout = seconds to show the message }
-- @return true when the login has ended
function Overleaf:reportFailure(session, key, message, err, opts)
    opts = opts or {}
    if self:checkLoginEnded(session, key) then
        if not opts.background then self:loginEnded() end
        return true
    end
    notify(T(message, err), opts.timeout)
end

--- After a failed request: whether the account's login has ended. Many
-- failures look alike, so this asks Overleaf when it is not clear yet.
function Overleaf:checkLoginEnded(session, key)
    if key ~= "account" or not session then return false end
    if not session.expired then session:whoAmI() end
    if not session.expired then return false end
    self:keepSession(session, key)
    return true
end

--- Why Overleaf could not be used, for things that carry on without it.
-- Call from inside runOnline().
function Overleaf:failureReason(session, key, err)
    if self:checkLoginEnded(session, key) then
        return _("your Overleaf login has ended; connect again under Overleaf → Connect")
    end
    return err
end

--- Runs action(session), keeps the session, and reports a failure with
-- `message` (see reportFailure()). The error "cancelled" is not reported: the
-- user stopped it.
-- @return what action returned, or nil + whether the login has ended
function Overleaf:try(session, key, message, action, opts)
    local result, err = action(session)
    self:keepSession(session, key)
    if result then return result end
    Trapper:clear()
    if err == "cancelled" then return nil end
    return nil, self:reportFailure(session, key, message, err, opts)
end

--- Offers to connect again after Overleaf ended the login.
function Overleaf:loginEnded()
    UIManager:show(ConfirmBox:new{
        text = _("Your Overleaf login has ended. Overleaf ends a login after 5 days without use, or when you log out in the browser it was copied from.\n\nConnect again from a computer to send notes. Your notes stay on this device."),
        ok_text = _("Connect"),
        cancel_text = _("Later"),
        ok_callback = function() self:pair() end,
    })
end

--- Runs action(session) with the account in a subprocess, so a slow
-- connection does not hold up the reader, and keeps the session afterwards.
-- @param action function(session) returning a result that can be written as
--   JSON, or nil + message
-- @param on_done function(result, message, whether the login has ended),
--   not called when this screen was closed meanwhile
function Overleaf:inSubprocess(action, on_done)
    local session = self:accountSession()
    local account, cookie = session.state, session.state.cookie

    local function run()
        local own = Session:new{ cookie = cookie, gclb = account.gclb }
        local result, err = action(own)
        return olutil.jsonEncode({ result = result, err = err, expired = own.expired == true,
            cookie = own.state.cookie, gclb = own.state.gclb })
    end
    local function finish(text)
        if self.closed then return end
        local answer = olutil.jsonDecode(text)
        if not answer then return on_done(nil, "no answer") end
        -- Not when the account was removed or replaced meanwhile.
        if self:read("account") ~= account then return on_done(nil, "the account has changed") end
        -- Not when the cookie was renewed meanwhile.
        if (answer.result or answer.expired) and account.cookie == cookie then
            session.changed = answer.cookie ~= account.cookie or answer.gclb ~= account.gclb
            account.cookie, account.gclb = answer.cookie, answer.gclb
            session.expired = answer.expired or nil
            self:keepSession(session, "account")
        end
        on_done(answer.result, answer.err, answer.expired)
    end

    local pid, fd = ffiutil.runInSubProcess(function(_pid, child_fd)
        ffiutil.writeToFD(child_fd, run(), true)
    end, true)
    if not pid then
        logger.warn("Overleaf: could not start a subprocess:", fd)
        return finish(run())
    end
    local polls = 0
    local function poll()
        local done = ffiutil.isSubProcessDone(pid)
        -- Read as soon as there is something: a long answer does not fit in
        -- the pipe, and the subprocess waits until it is read.
        if done or (ffiutil.getNonBlockingReadSize(fd) or 0) > 0 then
            local text = ffiutil.readAllFromFD(fd) -- also closes it
            if not done then ffiutil.isSubProcessDone(pid, true) end
            finish(text)
            return
        end
        polls = polls + 1
        if polls == 120 then ffiutil.terminateSubProcess(pid) end -- hangs
        UIManager:scheduleIn(0.5, poll)
    end
    UIManager:scheduleIn(0.5, poll)
end

--- Overleaf ends a login after 5 days without use, and copying a new one
-- needs a computer, so use it whenever Wi-Fi comes on. An ended login is
-- only remembered here; the user hears of it when they next use the plugin.
-- @param on_done function() called afterwards, unless this screen was closed
function Overleaf:renewLogin(on_done)
    if self.busy or not self:read("account") then return on_done() end
    self:inSubprocess(function(session) return session:whoAmI(10) end, function() on_done() end)
end

--- The reader or file manager this instance belongs to was closed; the next
-- one has its own instance, whose settings must not be overwritten.
function Overleaf:onCloseWidget()
    self.closed = true
end

-- Notes on a document --------------------------------------------------------

--- Access to the highlights of a downloaded PDF, whether it is open or not.
-- @param closed true to use the saved highlights even if the file looks open
--   (while the reader is reloading it)
-- @return { annotations = list, save = function(changed_items),
--   add = function(item), remove = function(item) }
function Overleaf:notesOf(file, closed)
    if not closed and self.ui.document and self.ui.document.file == file and self.ui.annotation then
        return {
            annotations = self.ui.annotation.annotations,
            save = function(changed)
                -- Removals announce themselves; only changed items need this.
                if changed and changed[1] then
                    self.ui:handleEvent(Event:new("AnnotationsModified", changed))
                end
                UIManager:setDirty(self.ui.dialog, "ui")
            end,
            add = function(item)
                self.ui.annotation:addItem(item)
            end,
            remove = function(item)
                self.ui.bookmark:removeItem(item)
            end,
        }
    end
    local doc_settings = DocSettings:open(file)
    local annotations = doc_settings:readSetting("annotations") or {}
    return {
        annotations = annotations,
        save = function()
            -- KOReader keeps highlights in reading order.
            table.sort(annotations, function(a, b)
                if a.page ~= b.page then return a.page < b.page end
                local pa, pb = a.pos0 or {}, b.pos0 or {}
                if (pa.y or 0) ~= (pb.y or 0) then return (pa.y or 0) < (pb.y or 0) end
                return (pa.x or 0) < (pb.x or 0)
            end)
            doc_settings:saveSetting("annotations", annotations)
            doc_settings:flush()
        end,
        add = function(item)
            table.insert(annotations, item)
        end,
        remove = function(item)
            for i = #annotations, 1, -1 do
                if annotations[i] == item then table.remove(annotations, i) end
            end
        end,
    }
end

--- Whether a highlight is a note or suggested edit made on the reader.
local function isNote(item)
    return item.text and item.text ~= "" and not item.overleaf_imported
        and (item.overleaf_replacement or (item.note and item.note ~= "")) and true or false
end

--- Whether a note still has to be sent: it never was, or it is a sent
-- comment whose note was changed since.
local function isPending(item)
    if not isNote(item) then return false end
    if not item.overleaf_sent then return true end
    return item.overleaf_sent_note ~= nil and item.note ~= item.overleaf_sent_note
end

local function pendingNotes(annotations)
    local pending = {}
    for _i, item in ipairs(annotations or {}) do
        if isPending(item) then table.insert(pending, item) end
    end
    return pending
end

function Overleaf:pendingNotes()
    return pendingNotes(self.ui.annotation and self.ui.annotation.annotations)
end

--- Draws a line under unsent notes on the visible pages, on top of their
-- normal highlight.
function Overleaf:underlineUnsent(bb)
    if not self:currentProject() then return end
    local view, document = self.ui.view, self.ui.document
    local pending = self:pendingNotes()
    for _i, page in ipairs(view:getCurrentPageList()) do
        for _j, item in ipairs(pending) do
            if item.page == page then
                for _k, box in ipairs(document:getPageBoxesFromPositions(page, item.pos0, item.pos1) or {}) do
                    local rect = view:pageToScreenTransform(page, box)
                    if rect then
                        bb:paintRect(rect.x, rect.y + rect.h - 1, rect.w, Size.line.thick, Blitbuffer.COLOR_BLACK)
                    end
                end
            end
        end
    end
end

--- All notes and suggested edits, sent or not.
local function allNotes(annotations)
    local notes = {}
    for _i, item in ipairs(annotations or {}) do
        if isNote(item) then table.insert(notes, item) end
    end
    return notes
end

function Overleaf:allNotes()
    return allNotes(self.ui.annotation and self.ui.annotation.annotations)
end

--- The note KOReader shows for a suggested edit.
local function suggestionNote(replacement)
    return replacement == "" and _("Suggested edit: delete this")
        or T(_("Suggested edit: %1"), replacement)
end

--- What the user wrote on a highlight, leaving out the text the plugin
-- generated for a suggested edit.
local function ownNote(item)
    local note = item.note
    if not note or note == "" then return nil end
    if item.overleaf_replacement and note == suggestionNote(item.overleaf_replacement) then
        return nil
    end
    return note
end

-- Menu -----------------------------------------------------------------------

function Overleaf:addToMainMenu(menu_items)
    menu_items.overleaf = {
        text = _("Overleaf"),
        sorting_hint = "tools",
        sub_item_table_func = function()
            return self:menuItems()
        end,
    }
end

function Overleaf:menuItems()
    local project_id = self:currentProject()
    local items = {
        {
            text = _("Projects"),
            keep_menu_open = false,
            callback = function() self:showProjects() end,
        },
    }
    if project_id then
        table.insert(items, {
            text = _("Update this PDF"),
            callback = function() self:download(project_id) end,
        })
        if self:read("account") then
            table.insert(items, {
                text_func = function()
                    return T(_("Send notes to Overleaf (%1)"), #self:pendingNotes())
                end,
                enabled_func = function() return #self:pendingNotes() > 0 end,
                callback = function() self:sendNotes(project_id) end,
            })
        end
        table.insert(items, {
            text_func = function()
                return T(_("Export notes (%1)"), #self:allNotes())
            end,
            enabled_func = function() return #self:allNotes() > 0 end,
            callback = function() self:exportNotes(project_id) end,
        })
        table.insert(items, {
            text = _("Comments"),
            separator = true,
            sub_item_table = {
                {
                    text = _("List comments"),
                    help_text = _("Lists all open comments of the project, including those that could not be added to the PDF. Open one to reply, resolve or turn to its page."),
                    callback = function() self:showComments(project_id) end,
                },
                {
                    text = _("Import Overleaf comments to PDF"),
                    help_text = _("Downloads the project's open comments from Overleaf and shows them on this PDF as notes. Tap one to read it."),
                    callback = function() self:getComments(project_id) end,
                },
            },
        })
    end
    table.insert(items, {
        text = _("Connect"),
        sub_item_table_func = function() return self:connectMenuItems() end,
    })
    table.insert(items, {
        text = _("Settings"),
        sub_item_table_func = function() return self:settingsMenuItems(project_id) end,
    })
    return items
end

--- @param project_id the open PDF's project, if any
function Overleaf:settingsMenuItems(project_id)
    local items = {
        {
            text = _("Send notes automatically"),
            help_text = _("Sends each note in the background as soon as you save it, if Wi-Fi is on, so you can keep reading. Changing a sent note changes the comment on Overleaf too."),
            checked_func = function() return self:read("auto_send") == true end,
            callback = function()
                self:save("auto_send", not self:read("auto_send"))
            end,
        },
        {
            text = _("Import Overleaf comments when downloading a PDF"),
            help_text = _("After each download or update, also downloads the project's open comments from Overleaf and shows them on the PDF, like Import Overleaf comments to PDF. This can take a while on large projects; tap the progress message to stop."),
            checked_func = function() return self:read("auto_comments") == true end,
            callback = function()
                self:save("auto_comments", self:read("auto_comments") ~= true)
            end,
        },
        {
            text = _("Ask to send notes when closing a PDF"),
            checked_func = function() return self:read("ask_on_close") ~= false end,
            callback = function()
                self:save("ask_on_close", self:read("ask_on_close") == false)
            end,
        },
        {
            text_func = function()
                return T(_("Download folder: %1"), filemanagerutil.abbreviate(self:downloadDir()))
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                require("ui/downloadmgr"):new{
                    onConfirm = function(path)
                        self:save("download_dir", path)
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                }:chooseDir(self:downloadDir())
            end,
        },
    }
    if project_id then
        table.insert(items, {
            text_func = function()
                return T(_("Main LaTeX file: %1"), self:mainFile(project_id) or _("as on Overleaf"))
            end,
            help_text = _("The file this reader builds. Choosing one here does not change the project on Overleaf."),
            keep_menu_open = false,
            callback = function() self:chooseMainFile(project_id) end,
        })
    end
    return items
end

function Overleaf:connectMenuItems()
    local function linkCount()
        local n = 0
        for _ in pairs(self:read("links") or {}) do n = n + 1 end
        return n
    end
    return {
        {
            text_func = function()
                local account = self:read("account")
                if not account then return _("Account: not connected") end
                return T(account.ended and _("Account: %1 (login ended)") or _("Account: %1"),
                    account.email or _("connected"))
            end,
            enabled_func = function() return self:read("account") ~= nil end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                UIManager:show(ConfirmBox:new{
                    text = _("Remove the Overleaf account from this device?\n\nDownloaded PDFs are kept. To also end the session on Overleaf's side, log out on overleaf.com."),
                    ok_text = _("Remove"),
                    ok_callback = function()
                        self.settings:delSetting("account")
                        self.settings:delSetting("listing")
                        self.settings:flush()
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                })
            end,
        },
        {
            text_func = function() return T(_("Sharing links: %1"), linkCount()) end,
            enabled_func = function() return linkCount() > 0 end,
            separator = true,
            callback = function() self:showLinks() end,
        },
        {
            text = _("Add from phone or computer (QR code)"),
            callback = function() self:pair() end,
        },
        {
            text = _("Type a sharing link or cookie"),
            callback = function() self:typeCredential() end,
        },
        {
            text = _("Help"),
            keep_menu_open = true,
            callback = function()
                notify(_([[There are two ways to connect. You can use either or both.

Sharing link: read-only access to one project, without an account. The project owner creates it under Share → link sharing on overleaf.com. You can add it from your phone. To get your notes to the authors, use Export notes.

Your account: lets you send notes as comments and suggested edits on all your projects. It needs a computer once: the page behind "Add from phone or computer" explains the steps. The reader stays logged in as long as it reaches Overleaf at least every 5 days, which it does whenever Wi-Fi is on.]]))
            end,
        },
    }
end

-- Connecting -----------------------------------------------------------------

--- Checks and stores a pasted sharing link or cookie.
-- @return success, message for the user
function Overleaf:addCredential(text)
    local credential = olutil.parseCredential(text)
    if not credential then
        return false, _("This is neither an Overleaf sharing link nor a session cookie.")
    end

    if credential.kind == "cookie" then
        local state = { cookie = credential.value }
        local session = Session:new(state)
        local me, err = session:whoAmI()
        if not me then
            logger.info("Overleaf: cookie rejected:", err)
            return false, _("Overleaf did not accept this cookie. It may have expired; log in again and copy a fresh one.")
        end
        state.email = me.email
        self.settings:delSetting("listing") -- the old account's projects
        self:save("account", state)
        self.auto_send_paused = false -- see autoSend()
        return true, T(_("Connected as %1."), me.email)
    end

    local session = self:guestSession()
    local ok, err = session:openSharedProject(credential.project_id, credential.token)
    local name
    if ok then
        name, err = session:projectName(credential.project_id)
    end
    self:keepSession(session, "guest")
    if not name then
        return false, T(_("Could not open this sharing link: %1"), err)
    end
    local links = self:read("links") or {}
    links[credential.project_id] = { token = credential.token, name = name }
    self:save("links", links)
    return true, T(_("Added project \"%1\"."), name)
end

function Overleaf:pair()
    NetworkMgr:runWhenOnline(function()
        local ok, err = require("ol/pairing"):start(
            function(text) return self:addCredential(text) end,
            function(success, message)
                if success then notify(message) end
            end)
        if not ok then notify(err) end
    end)
end

function Overleaf:typeCredential()
    local dialog
    dialog = InputDialog:new{
        title = _("Sharing link or session cookie"),
        input_hint = "https://www.overleaf.com/project/…/share#…",
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = _("Add"),
                is_enter_default = true,
                callback = function()
                    local text = dialog:getInputText()
                    UIManager:close(dialog)
                    self:runOnline(function(progress)
                        progress(_("Checking with Overleaf…"))
                        local _ok, message = self:addCredential(text)
                        Trapper:clear()
                        notify(message)
                    end)
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Overleaf:showLinks()
    local links = self:read("links") or {}
    local buttons = {}
    local dialog
    for id, link in pairs(links) do
        table.insert(buttons, { {
            text = T(_("Remove \"%1\""), link.name),
            callback = function()
                links[id] = nil
                self:save("links", links)
                UIManager:close(dialog)
            end,
        } })
    end
    dialog = ButtonDialog:new{ title = _("Projects added by sharing link"), buttons = buttons }
    UIManager:show(dialog)
end

-- Project list ---------------------------------------------------------------

function Overleaf:showProjects()
    if not self:read("account") and not next(self:read("links") or {}) then
        notify(_("Nothing connected yet.\n\nUse Overleaf → Connect to add a sharing link or your account."))
        return
    end
    if not (self:read("account") and NetworkMgr:isOnline()) then
        self:showProjectMenu()
    elseif self:read("listing") then
        self:refreshProjects(self:showProjectMenu(_("Overleaf projects (refreshing…)")))
    else
        self:runOnline(function(progress)
            progress(_("Loading projects…"))
            local projects, ended = self:try(self:accountSession(), "account",
                _("Could not load the project list: %1"),
                function(session) return session:listProjects() end, { timeout = 4 })
            if ended then return end
            Trapper:clear()
            if projects then self:save("listing", projects) end
            self:showProjectMenu()
        end)
    end
end

--- Refreshes the project list while the last known one is shown.
-- @param list what showProjectMenu() returned
function Overleaf:refreshProjects(list)
    list.refreshing = true
    self:inSubprocess(function(session)
        local projects, err = session:listProjects()
        if not projects and not session.expired then session:whoAmI(10) end
        return projects, err
    end, function(projects, err, ended)
        list.refreshing = false
        if projects then
            self:save("listing", projects)
        else
            logger.info("Overleaf: could not refresh the project list:", err)
        end
        if list.shown then
            list.update(projects and _("Overleaf projects") or _("Overleaf projects (could not refresh)"))
            -- Only while the list is there: otherwise the user has moved on.
            if ended then self:loginEnded() end
        end
        if list.on_refreshed then list.on_refreshed() end
    end)
end

--- True when Overleaf reports changes made after the copy was downloaded.
function Overleaf:hasNewerVersion(project_id, record)
    local listed = self:listedProject(project_id)
    local updated = listed and olutil.parseIsoUtc(listed.updated)
    return updated ~= nil and record.downloaded ~= nil and updated > record.downloaded + 60
end

--- The project list as menu items.
-- @param choose function(id, name, whether there is a downloaded copy)
function Overleaf:projectItems(choose)
    local downloaded = self:read("projects") or {}
    local items, seen = {}, {}
    local function add(id, name, via_link)
        if seen[id] then return end
        seen[id] = true
        local record = downloaded[id]
        local have_file = record and record.file and lfs.attributes(record.file, "mode") == "file"
        local status = ""
        if have_file then
            status = self:hasNewerVersion(id, record) and _("changed")
                or os.date("%d %b", record.downloaded)
        end
        if via_link then
            status = status .. (status ~= "" and " · " or "") .. _("link")
        end
        table.insert(items, {
            text = name,
            mandatory = status,
            callback = function() choose(id, name, have_file) end,
        })
    end
    for id, link in pairs(self:read("links") or {}) do
        add(id, link.name, true)
    end
    for _i, project in ipairs(self:read("listing") or {}) do
        add(project.id, project.name)
    end
    return items
end

--- @return { shown = whether it is still open, update = function(title)
--   listing the projects anew }; see refreshProjects() for the other fields
function Overleaf:showProjectMenu(title)
    local list = { shown = true }
    local menu
    local function choose(id, name, have_file)
        UIManager:close(menu)
        local function open()
            self:openProject(id, name, have_file and self:read("projects")[id])
        end
        if have_file and list.refreshing then
            self:afterRefresh(list, open)
        else
            open()
        end
    end
    menu = showMenu(title or _("Overleaf projects"), self:projectItems(choose))
    local on_close_widget = menu.onCloseWidget
    menu.onCloseWidget = function(...)
        list.shown = false
        if on_close_widget then return on_close_widget(...) end
    end
    list.update = function(new_title)
        menu:switchItemTable(new_title, self:projectItems(choose), -1) -- -1: stay on this page
    end
    return list
end

--- Calls open() once the list is refreshed, so that a changed project is
-- noticed, or as soon as the user taps the message.
function Overleaf:afterRefresh(list, open)
    local opened = false
    local function openOnce()
        if opened then return end
        opened = true
        list.on_refreshed = nil
        UIManager:nextTick(open) -- once the message has closed
    end
    local message = InfoMessage:new{
        text = _("Checking for changes on Overleaf…\n\nTap to open your copy now."),
        dismiss_callback = openOnce,
    }
    list.on_refreshed = function() UIManager:close(message) openOnce() end
    UIManager:show(message)
end

--- Opens the downloaded copy, or downloads one. Only asks when Overleaf
-- says the project changed since the copy was made.
function Overleaf:openProject(project_id, name, record)
    if not record then
        return self:download(project_id, name)
    end
    if not self:hasNewerVersion(project_id, record) then
        return self:openFile(record.file)
    end
    local dialog
    dialog = ButtonDialog:new{
        title = T(_("\"%1\" has changed on Overleaf since your copy from %2."),
            name, os.date("%d %b %H:%M", record.downloaded)),
        buttons = {
            { {
                text = _("Download the latest version"),
                callback = function()
                    UIManager:close(dialog)
                    self:download(project_id, name)
                end,
            } },
            { {
                text = _("Open my copy"),
                callback = function()
                    UIManager:close(dialog)
                    self:openFile(record.file)
                end,
            } },
        },
    }
    UIManager:show(dialog)
end

function Overleaf:openFile(file)
    if self.ui.document then
        if self.ui.document.file ~= file then
            self.ui:switchDocument(file)
        end
    else
        require("apps/reader/readerui"):showReader(file)
    end
end

-- Compile and download -------------------------------------------------------

--- The file chosen to build on this reader, or nil for the project's own.
function Overleaf:mainFile(project_id)
    local record = (self:read("projects") or {})[project_id]
    return record and record.main_file
end

--- Lets the user pick which .tex file this reader builds, then rebuilds.
function Overleaf:chooseMainFile(project_id)
    self:runOnline(function(progress)
        progress(_("Loading the project's files…"))
        local session, key = self:projectSession(project_id)
        if not session then return end
        local channel = self:try(session, key, _("Could not load the project's files: %1"),
            function() return Realtime:connect(session, project_id) end)
        if not channel then return end
        Trapper:clear()
        local root_id, docs = channel:rootDocId(), channel:docs()
        channel:close()

        local menu
        local function choose(main_file)
            UIManager:close(menu)
            local projects = self:read("projects")
            projects[project_id].main_file = main_file
            self:save("projects", projects)
            self:download(project_id)
        end
        local items = { {
            text = _("As on Overleaf"),
            mandatory = not self:mainFile(project_id) and "✓" or nil,
            callback = function() choose(nil) end,
        } }
        for _i, doc in ipairs(docs) do
            if doc.path:match("%.tex$") then
                table.insert(items, {
                    text = doc.path,
                    mandatory = (doc.path == self:mainFile(project_id) and "✓")
                        or (doc.id == root_id and _("Overleaf's")) or nil,
                    callback = function() choose(doc.path) end,
                })
            end
        end
        menu = showMenu(_("Main LaTeX file"), items)
    end)
end

--- All words on a PDF page, in reading order.
local function pageWords(document, page)
    local words = {}
    for _i, line in ipairs(document:getTextBoxes(page) or {}) do
        for _j, word in ipairs(line) do
            table.insert(words, word)
        end
    end
    return words
end

--- Downloads the latest PDF. If the existing copy has unsent notes, first
-- offers to send them, because a new PDF can move highlights onto the
-- wrong text.
function Overleaf:download(project_id, name, skip_check)
    local record = (self:read("projects") or {})[project_id]
    if not skip_check and record and record.file and lfs.attributes(record.file, "mode") == "file" then
        local pending = pendingNotes(self:notesOf(record.file).annotations)
        if #pending > 0 then
            local dialog
            local buttons = {}
            if self:read("account") then
                table.insert(buttons, { {
                    text = _("Send them, then update"),
                    callback = function()
                        UIManager:close(dialog)
                        self:sendNotes(project_id, function(all_sent)
                            if all_sent then self:download(project_id, name, true) end
                        end)
                    end,
                } })
            end
            table.insert(buttons, { {
                text = _("Update anyway"),
                callback = function()
                    UIManager:close(dialog)
                    self:download(project_id, name, true)
                end,
            } })
            table.insert(buttons, { {
                text = _("Cancel"),
                callback = function() UIManager:close(dialog) end,
            } })
            dialog = ButtonDialog:new{
                title = T(N_("1 note on this PDF has not been sent to Overleaf. In the new version, its highlight may sit on the wrong text.", "%1 notes on this PDF have not been sent to Overleaf. In the new version, their highlights may sit on the wrong text.", #pending), #pending),
                buttons = buttons,
            }
            UIManager:show(dialog)
            return
        end
    end

    self:runOnline(function(progress)
        local projects = self:read("projects") or {}
        record = projects[project_id] or {}
        name = name or record.name or project_id

        progress(T(_("Compiling \"%1\" on Overleaf…"), name))
        local session, key = self:projectSession(project_id)
        if not session then return end
        local compiled = self:try(session, key, _("Could not get the PDF: %1"), function()
            return session:compile(project_id, self:mainFile(project_id))
        end)
        if not compiled then return end

        local file = record.file
        if not file then
            local dir = self:downloadDir()
            util.makePath(dir)
            file = dir .. "/" .. util.getSafeFilename(name) .. ".pdf"
            -- Two projects can share a name; keep their files apart.
            for other_id, other in pairs(projects) do
                if other_id ~= project_id and other.file == file then
                    file = dir .. "/" .. util.getSafeFilename(name) .. " " .. project_id:sub(-6) .. ".pdf"
                end
            end
        end

        progress(_("Downloading PDF…"))
        local temp = file .. ".part"
        local size, shown, last = compiled.size, 0, os.time()
        local function received(bytes)
            -- At most once a second, with a quick e-ink refresh: refreshing
            -- takes time, and the download waits for it.
            local percent = size and size > 0 and math.floor(bytes * 100 / size) or 0
            if percent > shown and percent < 100 and os.time() > last then
                shown, last = percent, os.time()
                progress(T(_("Downloading PDF… %1% of %2 MB"), percent,
                    string.format("%.1f", size / 1e6)), true)
            end
        end
        local ok, err = session:download(compiled.pdf_url, temp, received)
        if not ok then
            Trapper:clear()
            notify(T(_("Could not download the PDF: %1"), err))
            return
        end

        local comments
        if self:read("auto_comments") == true then
            -- Cancelling skips the comments but keeps the new PDF.
            comments = Comments.load(session, project_id, compiled, nil, commentProgress)
        end

        -- Highlights belong to the old PDF. Drop the ones Overleaf already
        -- has, and remember which compile the unsent ones were made on.
        local removed = 0
        if lfs.attributes(file, "mode") == "file" then
            local notes = self:notesOf(file)
            local to_remove = {}
            for _i, item in ipairs(notes.annotations) do
                -- A sent comment with an unsent edit stays until the edit is
                -- sent; that needs only its thread, not its place.
                if item.overleaf_sent and not isPending(item) then
                    table.insert(to_remove, item)
                elseif not item.overleaf_build then
                    item.overleaf_build = record.build
                end
            end
            for _i, item in ipairs(to_remove) do
                notes.remove(item)
                if not item.overleaf_imported then removed = removed + 1 end
            end
            notes.save()
        end

        record.name = name
        record.file = file
        record.build = compiled.build
        record.clsi_server = compiled.clsi_server
        record.sync = nil -- see hintFinder()
        record.downloaded = os.time()
        projects[project_id] = record
        self:save("projects", projects)
        Trapper:clear()

        local function swap()
            os.rename(temp, file)
            if comments then self:placeCommentsInFile(file, comments) end
        end
        if self.ui.document and self.ui.document.file == file then
            -- The file is open: swap it while the reader is closed.
            self.ui:reloadDocument(swap)
        else
            swap()
            self:openFile(file)
        end
        if removed > 0 then
            UIManager:scheduleIn(1, function()
                notify(T(N_("Updated. Removed 1 highlight that was already sent to Overleaf.", "Updated. Removed %1 highlights that were already sent to Overleaf.", removed), removed), 4)
            end)
        end
    end)
end

-- Notes → comments and suggested edits -----------------------------------------

--- Where on the page a highlight starts: page number and a point in PDF
-- points from the top-left corner.
local function highlightPoint(item)
    local page = type(item.page) == "number" and item.page or (item.pos0 and item.pos0.page)
    local box = item.pboxes and item.pboxes[1]
    if page and box then
        return page, box.x + box.w / 2, box.y + box.h / 2
    end
    if page and item.pos0 and item.pos0.x then
        return page, item.pos0.x, item.pos0.y
    end
end

--- Returns function(item) giving the SyncTeX location { file, line } of a
-- highlight, or nil.
-- SyncTeX lookups need the compile the PDF came from. When Overleaf has
-- discarded it, this compiles once more and keeps using that compile until
-- the next download; without one, the text search alone has to find each
-- passage.
function Overleaf:hintFinder(session, project_id, record)
    local compiled = record.sync or (record.build and { build = record.build, clsi_server = record.clsi_server })
    local recompiled = false
    return function(item)
        if item.overleaf_build and item.overleaf_build ~= record.build then
            return nil -- made on an older version of the PDF
        end
        local page, h, v = highlightPoint(item)
        if not page or not compiled then return nil end
        local hint, _err, code = session:pdfToSource(project_id, page, h, v, compiled)
        -- An HTTP error, rather than no place found, means Overleaf has
        -- discarded the compile.
        if not hint and code and not recompiled then
            recompiled = true
            compiled = session:compile(project_id, record.main_file)
            if compiled then
                hint = session:pdfToSource(project_id, page, h, v, compiled)
                -- Keep using it until the next download, so later notes do
                -- not each wait for a compile (slow for a large project).
                local projects = self:read("projects") or {}
                if projects[project_id] then
                    projects[project_id].sync = { build = compiled.build, clsi_server = compiled.clsi_server }
                    self:save("projects", projects)
                end
            end
        end
        return hint
    end
end

--- Notes as plain text, for the authors.
-- @param located list parallel to `items`: { file, line, placement } or false
local function formatNotes(name, downloaded, items, located)
    local out = { T(_("Notes on \"%1\""), name) }
    if downloaded then
        table.insert(out, T(N_("1 note, made on the PDF from %2", "%1 notes, made on the PDF from %2", #items),
            #items, os.date("%d %b %Y %H:%M", downloaded)))
    end
    table.insert(out, "")
    for i, item in ipairs(items) do
        local parts = {}
        local where = located[i]
        if where then
            table.insert(parts, where.placement == "exact" and T(_("%1, line %2"), where.file, where.line)
                or T(_("%1, around line %2"), where.file, where.line))
        end
        local page = highlightPoint(item) or (type(item.page) == "number" and item.page)
        if page then
            table.insert(parts, T(_("page %1"), page))
        end
        table.insert(out, i .. ". " .. table.concat(parts, " · "))
        local quoted = util.cleanupSelectedText(item.text):gsub("%s+", " ")
        table.insert(out, "   “" .. quoted .. "”")
        if item.overleaf_replacement then
            table.insert(out, "   " .. (item.overleaf_replacement == "" and _("Delete this passage.")
                or T(_("Replace with: “%1”"), item.overleaf_replacement)))
        end
        local note = ownNote(item)
        if note then
            for line in (note .. "\n"):gmatch("(.-)\n") do
                table.insert(out, "   " .. line)
            end
        end
        table.insert(out, "")
    end
    return table.concat(out, "\n")
end

--- Exports a project's notes as text: with their place in the LaTeX
-- source when Overleaf can be reached, offered to a phone or computer and
-- saved next to the PDF. Works with a sharing link alone.
function Overleaf:exportNotes(project_id)
    local record = (self:read("projects") or {})[project_id]
    if not record or not record.file then return end
    local items = allNotes(self:notesOf(record.file).annotations)
    if #items == 0 then
        notify(_("There are no notes on this PDF yet. Highlight text and add a note to make one."))
        return
    end
    -- Offline the notes are saved with page numbers only.
    local function export(progress, online)
        progress(_("Finding your notes in the LaTeX source…"))
        -- Where each note is in the source; false when that cannot be found.
        local located = {}
        local session, key, feedback
        local reason = _("there is no Wi-Fi connection")
        if online then
            session, key = self:readerSession(project_id)
            reason = key -- the message, when there is no session
        end
        if session then
            local err
            feedback, err = Feedback:open(session, project_id, true)
            reason = not feedback and self:failureReason(session, key, err) or nil
        end
        if feedback then
            local hintFor = self:hintFinder(session, project_id, record)
            for index, item in ipairs(items) do
                located[index] = feedback:where(item.text, hintFor(item)) or false
            end
            feedback:close()
            self:keepSession(session, key)
        end
        Trapper:clear()

        local name = record.name or project_id
        local text = formatNotes(name, record.downloaded, items, located)
        local filename = util.getSafeFilename(name .. " - notes") .. ".txt"
        local path = record.file:match("^(.*)/") .. "/" .. filename
        local f = assert(io.open(path, "w"))
        f:write(text)
        f:close()
        local saved = T(_("Saved as %1"), filemanagerutil.abbreviate(path))
        if reason then
            saved = saved .. "\n\n" .. T(_("Without the places in the LaTeX source: %1."), reason)
        end
        if not require("ol/pairing"):share(T(_("Notes on \"%1\""), name), text, filename, saved) then
            notify(saved)
        end
    end
    if NetworkMgr:isOnline() then
        self:runOnline(function(progress) export(progress, true) end)
    else
        export(function() end, false)
    end
end


function Overleaf:addHighlightButton()
    self.ui.highlight:addToHighlightDialog("13_overleaf_suggest", function(this)
        return {
            text = _("Suggest edit (Overleaf)"),
            show_in_highlight_dialog_func = function()
                return self:currentProject() ~= nil
            end,
            callback = function()
                local selected = this.selected_text and this.selected_text.text
                if not selected or selected == "" then return end
                self:suggestEdit(this, util.cleanupSelectedText(selected))
            end,
        }
    end)
end

--- A long-press on a single word shows the dictionary instead of the
-- highlight menu, so offer suggesting an edit there too.
function Overleaf:onDictButtonsReady(popup, buttons)
    if popup.is_wiki or not popup.highlight or not self:currentProject() then return end
    table.insert(buttons, 1, { {
        id = "overleaf_suggest",
        text = _("Suggest edit (Overleaf)"),
        callback = function()
            local highlight = popup.highlight
            local selected = highlight.selected_text and highlight.selected_text.text
            popup:onClose(true) -- true: keep the word selected
            if selected and selected ~= "" then
                self:suggestEdit(highlight, util.cleanupSelectedText(selected))
            end
        end,
    } })
end

--- Asks for the replacement of a highlighted passage. With Wi-Fi on, the
-- passage's LaTeX source is fetched and edited, so markup and math in it
-- survive; otherwise the text shown in the PDF is edited.
function Overleaf:suggestEdit(highlight, selected)
    local project_id = self:currentProject()
    local session = self:accountSession()
    if not (project_id and session and NetworkMgr:isConnected()) then
        -- Without an account, editing the source is never possible: say nothing.
        self:editSuggestion(highlight, selected, nil, session and _("there is no Wi-Fi connection"))
        return
    end
    self:runOnline(function(progress)
        progress(_("Getting the LaTeX source…"))
        local record = (self:read("projects") or {})[project_id] or {}
        local source, reason
        local feedback, err = Feedback:open(session, project_id, true)
        if feedback then
            source, reason = feedback:source(selected, self:hintFinder(session, project_id, record)(highlight.selected_text))
            feedback:close()
        else
            reason = self:failureReason(session, "account", err)
        end
        self:keepSession(session, "account")
        Trapper:clear()
        UIManager:nextTick(function() self:editSuggestion(highlight, selected, source, reason) end)
    end)
end

--- @param source optional { file, line, text } from Feedback:source()
-- @param reason optional: why there is no source, shown to the user
function Overleaf:editSuggestion(highlight, selected, source, reason)
    local original = source and source.text or selected
    local dialog
    dialog = InputDialog:new{
        title = source and _("Replace the LaTeX source with:") or _("Replace the selected text with:"),
        description = not source and reason
            and T(_("This is the text as shown in the PDF, not its LaTeX source: %1."), reason) or nil,
        input = original,
        allow_newline = source ~= nil,
        buttons = { {
            {
                text = _("Cancel"),
                id = "close",
                callback = function()
                    UIManager:close(dialog)
                    highlight:onClose()
                end,
            },
            {
                text = _("Save suggestion"),
                is_enter_default = true,
                callback = function()
                    local replacement = dialog:getInputText()
                    UIManager:close(dialog)
                    if replacement == original then
                        highlight:onClose()
                        return
                    end
                    local index = highlight:saveHighlight(true)
                    highlight:onClose()
                    local item = index and self.ui.annotation.annotations[index]
                    if not item then return end
                    item.overleaf_replacement = replacement
                    item.overleaf_source = source
                    item.note = suggestionNote(replacement)
                    -- The highlight saved above now counts as a note instead.
                    self.ui:handleEvent(Event:new("AnnotationsModified",
                        { item, nb_highlights_added = -1, nb_notes_added = 1 }))
                    if self:read("account") and not self:read("auto_send") then
                        notify(_("Saved. It is sent with \"Send notes to Overleaf\"."), 3)
                    end
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--- Changes a sent comment on Overleaf to the note's new text, keeping the
-- "[On: ...]" line Feedback:comment() may have put in front of the note.
-- @param threads what Session:threads() returned
local function editComment(session, project_id, threads, item, note)
    local thread = threads[item.overleaf_thread]
    local message = thread and thread.messages and thread.messages[1]
    if not message then
        -- Deleted on Overleaf: nothing to edit, so stop trying.
        item.overleaf_sent_note = note
        return nil, _("the comment is no longer on Overleaf")
    end
    local content = message.content or ""
    local new = (content:match('^%[On: ".-"%]\n') or "") .. note
    if new ~= content then
        local ok, err = session:editMessage(project_id, item.overleaf_thread, message.id, new)
        if not ok then return nil, err end
    end
    return { thread = item.overleaf_thread }
end

--- Sends the unsent notes of a project's PDF (open or not), and edits of
-- sent comments.
-- @param on_done optional function(all_sent); when given and everything
--   went through, only a short confirmation is shown
-- @param background run with runInBackground() instead of runOnline()
function Overleaf:sendNotes(project_id, on_done, background)
    local session = self:accountSession()
    if not session then
        notify(_("Sending comments needs your Overleaf account; a sharing link is read-only.\n\nYou can connect your account under Overleaf → Connect, or use Export notes to send them to the authors yourself."))
        return
    end
    local record = (self:read("projects") or {})[project_id]
    if not record or not record.file then return end
    local notes = self:notesOf(record.file)
    local pending = pendingNotes(notes.annotations)
    if #pending == 0 then
        if on_done then on_done(true) end
        return
    end

    local new, edited = false, false
    for _i, item in ipairs(pending) do
        if item.overleaf_sent then edited = true else new = true end
    end

    if background then
        session.pause = coroutine.yield
    end
    local run = background and self.runInBackground or self.runOnline
    run(self, function(progress)
        progress(_("Connecting to Overleaf…"))
        -- New notes need the editing channel; edits only the comment list.
        local feedback, threads
        local ready = self:try(session, "account", _("Could not send notes: %1"), function()
            local err
            if new then
                feedback, err = Feedback:open(session, project_id)
                if not feedback then return nil, err end
            end
            if edited then
                threads, err = session:threads(project_id)
                if not threads then
                    if feedback then feedback:close() end
                    return nil, err
                end
            end
            return true
        end, { background = background })
        if not ready then return end

        local hintFor = self:hintFinder(session, project_id, record)
        local total, sent, as_comment, approximate, failed = #pending, 0, 0, 0, {}
        for index, item in ipairs(pending) do
            progress(T(_("Sending note %1 of %2…"), index, #pending))
            -- In the background the reader can change or delete the note
            -- meanwhile; send it as it is now, and only if it still needs it.
            local note = item.note
            local result, send_err
            if not isPending(item) or not util.arrayContains(notes.annotations, item) then
                total = total - 1
            elseif item.overleaf_sent then
                result, send_err = editComment(session, project_id, threads, item, note)
            elseif item.overleaf_replacement then
                -- Made on the LaTeX source: found by that text, no SyncTeX needed.
                local hint = not item.overleaf_source and hintFor(item) or nil
                result, send_err = feedback:replace(item.text, item.overleaf_replacement, hint,
                    ownNote(item), item.overleaf_source)
                if result and result.kind == "comment" then
                    as_comment = as_comment + 1
                end
            else
                result, send_err = feedback:comment(item.text, note, hintFor(item))
            end
            if result then
                sent = sent + 1
                if result.placement and result.placement ~= "exact" then
                    approximate = approximate + 1
                end
                item.overleaf_sent = os.time()
                item.overleaf_thread = result.thread
                if not item.overleaf_replacement then
                    item.overleaf_sent_note = note
                end
                -- Record it at once, so an interrupted run cannot send it twice.
                notes.save({ item })
            elseif send_err then
                -- Shorten the passage without cutting a character in half.
                local excerpt = item.text:sub(1, 40):gsub("[\192-\255][\128-\191]*$", "")
                table.insert(failed, T("• %1…: %2", excerpt, send_err))
            end
        end
        if feedback then feedback:close() end
        self:keepSession(session, "account")
        Trapper:clear()

        local all_sent = sent == total
        if all_sent then
            self.auto_send_paused = false -- see autoSend()
        end
        if on_done and all_sent then
            -- Continue once this job has finished, so its progress messages
            -- do not get tangled with the next job's.
            UIManager:nextTick(function() on_done(true) end)
            return
        end
        local lines = { T(N_("Sent %1 of 1 note to Overleaf.", "Sent %1 of %2 notes to Overleaf.", total), sent, total) }
        if approximate > 0 then
            table.insert(lines, T(N_("1 could not be matched word for word in the LaTeX source, so it is attached to the nearest matching text or to the whole line.", "%1 could not be matched word for word in the LaTeX source, so they are attached to the nearest matching text or to the whole line.", approximate), approximate))
        end
        if as_comment > 0 then
            table.insert(lines, T(N_("1 suggested edit was left as a comment, because the passage could not be matched exactly, editing is not allowed, or the project has no track changes.", "%1 suggested edits were left as comments, because the passage could not be matched exactly, editing is not allowed, or the project has no track changes.", as_comment), as_comment))
        end
        if #failed > 0 then
            table.insert(lines, _("Not sent (they stay on this device and can be retried):"))
            table.insert(lines, table.concat(failed, "\n"))
        end
        notify(table.concat(lines, "\n\n"))
        if on_done then UIManager:nextTick(function() on_done(false) end) end
    end)
end

--- Called when a PDF is closed: remembers unsent notes, to offer sending
-- them once the next screen is up.
function Overleaf:onCloseDocument()
    if self.ui.reloading or self:read("ask_on_close") == false or not self:canSend() then
        return
    end
    local project_id = self:currentProject()
    if project_id and #self:pendingNotes() > 0 then
        self:save("prompt", { project_id = project_id, file = self.ui.document.file })
    end
end

function Overleaf:offerToSendAfterClose()
    local prompt = self:read("prompt")
    if not prompt then return end
    self.settings:delSetting("prompt")
    self.settings:flush()
    if self.ui.document and self.ui.document.file == prompt.file then
        return -- the same PDF was reopened
    end
    if lfs.attributes(prompt.file, "mode") ~= "file" then return end
    local count = #pendingNotes(self:notesOf(prompt.file).annotations)
    if count == 0 then return end
    local _id, record = self:projectForFile(prompt.file)
    UIManager:show(ConfirmBox:new{
        text = T(N_("You have 1 unsent note on \"%2\". Send it to Overleaf now?", "You have %1 unsent notes on \"%2\". Send them to Overleaf now?", count),
            count, record and record.name or prompt.file:match("[^/]+$")),
        ok_text = _("Send"),
        cancel_text = _("Later"),
        ok_callback = function() self:sendNotes(prompt.project_id) end,
    })
end

--- With automatic sending on, sends unsent notes and edits in the
-- background. Never turns Wi-Fi on.
function Overleaf:autoSend()
    if not self:read("auto_send") or self.busy or self.auto_send_paused
        or not NetworkMgr:isConnected() or not self:canSend() then
        return
    end
    local project_id = self:currentProject()
    if not project_id or #self:pendingNotes() == 0 then return end
    -- Paused until a send gets everything through (an automatic one, or
    -- Send notes), so a failure is reported once, not after every note.
    self.auto_send_paused = true
    self:sendNotes(project_id, function(all_sent)
        if all_sent then
            Notification:notify(_("Sent to Overleaf."))
            self:autoSend() -- notes saved while this send ran
        end
    end, true)
end

--- A note was added, changed or deleted.
function Overleaf:onAnnotationsModified(items)
    for _i, item in ipairs(items or {}) do
        if item.overleaf_sent and item.overleaf_thread and item.overleaf_sent_note == nil
            and not item.overleaf_replacement and not item.overleaf_imported then
            -- Sent by an older version, which did not keep the sent text:
            -- compare with Overleaf when sending (see editComment()).
            item.overleaf_sent_note = ""
        end
    end
    -- Start once the note dialog has closed.
    UIManager:nextTick(function() self:autoSend() end)
end

--- When Wi-Fi comes on while reading: sends automatically, or else offers
-- once to send unsent notes.
function Overleaf:onNetworkConnected()
    local was_busy = self.busy
    -- Give the connection a moment to settle before using it.
    UIManager:scheduleIn(3, function()
        if self.closed then return end
        self:renewLogin(function()
            self:autoSend()
            -- After renewLogin(), so as not to offer it when the login has ended.
            if not was_busy then self:offerToSendOnConnect() end
        end)
    end)
end

function Overleaf:offerToSendOnConnect()
    if self.busy or self.offered_on_connect or self:read("auto_send") or not self:canSend() then return end
    local project_id = self:currentProject()
    if not project_id then return end
    local count = #self:pendingNotes()
    if count == 0 then return end
    self.offered_on_connect = true
    UIManager:show(ConfirmBox:new{
        text = T(N_("Wi-Fi is on. Send your unsent note to Overleaf?", "Wi-Fi is on. Send your %1 unsent notes to Overleaf?", count), count),
        ok_text = _("Send"),
        cancel_text = _("Later"),
        ok_callback = function() self:sendNotes(project_id) end,
    })
end

-- Reading existing comments ----------------------------------------------------

local function authorName(message)
    local user = message.user
    if type(user) == "table" then
        local name = ((user.first_name or "") .. " " .. (user.last_name or "")):gsub("^%s+", ""):gsub("%s+$", "")
        if name ~= "" then return name end
        if user.email then return user.email end
    end
    return _("Someone")
end

--- Shows Overleaf comments as highlights on a PDF, replacing the ones shown
-- before (they may have been resolved since). Comments on text that is not
-- in this PDF, or was deleted from the source, are left out.
-- @param list what Comments.load() returned for this PDF's compile
-- @return number of comments placed, number left out
function Overleaf:placeComments(document, notes, list)
    local own, old = {}, {}
    for _i, item in ipairs(notes.annotations) do
        if item.overleaf_imported then
            table.insert(old, item)
        elseif item.overleaf_thread then
            own[item.overleaf_thread] = true -- sent from here; already shown
        end
    end
    for _i, item in ipairs(old) do
        notes.remove(item)
    end

    local words, added, missed = {}, {}, 0
    for _i, comment in ipairs(list) do
        if not own[comment.thread_id] and #Comments.words(comment.quoted) > 0 then
            local page = comment.page
            local rects, text
            if page then
                words[page] = words[page] or pageWords(document, page)
                rects, text = Comments.findOnPage(comment.quoted, words[page], comment.rects)
            end
            if rects then
                local messages = {}
                for _j, message in ipairs(comment.thread.messages) do
                    table.insert(messages, authorName(message) .. ": " .. message.content)
                end
                local first, last = rects[1], rects[#rects]
                local item = {
                    page = page,
                    pos0 = { page = page, x = first.x + 1, y = first.y + first.h / 2, zoom = 1, rotation = 0 },
                    pos1 = { page = page, x = last.x + last.w - 1, y = last.y + last.h / 2, zoom = 1, rotation = 0 },
                    pboxes = rects,
                    text = text,
                    note = table.concat(messages, "\n"),
                    drawer = G_reader_settings:readSetting("highlight_drawing_style") or "lighten",
                    datetime = os.date("%Y-%m-%d %H:%M:%S"),
                    overleaf_imported = true,
                    overleaf_sent = os.time(), -- never send it back
                    overleaf_thread = comment.thread_id,
                }
                notes.add(item)
                table.insert(added, item)
            else
                missed = missed + 1
            end
        end
    end
    added.nb_notes_added = #added -- removing them later counts them down
    notes.save(added)
    return #added, missed
end

--- Like placeComments(), for a PDF that is not open.
function Overleaf:placeCommentsInFile(file, list)
    local document = require("document/documentregistry"):openDocument(file)
    if not document then return 0, #list end
    local ok, placed, missed = pcall(self.placeComments, self, document, self:notesOf(file, true), list)
    document:close() -- also tells the registry
    if not ok then
        logger.err("Overleaf: could not place comments:", placed)
        return 0, #list
    end
    return placed, missed
end

--- Loads a project's open comments inside runOnline(), telling the user
-- when that fails.
-- @param record when given, each comment is also found in this downloaded
--   PDF. If Overleaf no longer has its compile, a new one is good enough:
--   the commented words are checked on the page anyway.
-- @return list of comments, settings key of the session -- or nil
function Overleaf:loadComments(project_id, record)
    local session, key, link = self:projectSession(project_id)
    if not session then return end
    local compiled, recompile
    if record and record.build then
        compiled = { build = record.build, clsi_server = record.clsi_server }
        recompile = function() return session:compile(project_id, self:mainFile(project_id)) end
    end
    local message = link and _("Overleaf shows comments only to collaborators, not through a view-only sharing link.")
        or _("Could not load comments: %1")
    local list = self:try(session, key, message, function()
        return Comments.load(session, project_id, compiled, recompile, commentProgress)
    end)
    Trapper:clear()
    return list, key
end

--- Fetches the project's comments now and shows them on its PDF.
function Overleaf:getComments(project_id)
    local record = (self:read("projects") or {})[project_id]
    if not record or not record.file then return end
    self:runOnline(function(progress)
        progress(_("Getting comments…"))
        local list = self:loadComments(project_id, record)
        if not list then return end
        local placed, missed
        if self.ui.document and self.ui.document.file == record.file then
            placed, missed = self:placeComments(self.ui.document, self:notesOf(record.file), list)
        else
            placed, missed = self:placeCommentsInFile(record.file, list)
        end
        local text = T(N_("Showing 1 comment from Overleaf.", "Showing %1 comments from Overleaf.", placed), placed)
        if missed > 0 then
            text = text .. "\n\n" .. T(N_("1 comment could not be added: its text was not found on the page (for example a formula, figure or reference, or text that changed since this PDF). It is under Comments → List comments.",
                "%1 comments could not be added: their text was not found on the page (for example a formula, figure or reference, or text that changed since this PDF). They are under Comments → List comments.", missed), missed)
        end
        notify(text)
    end)
end

function Overleaf:showComments(project_id)
    local record = (self:read("projects") or {})[project_id]
    self:runOnline(function(progress)
        progress(_("Getting comments…"))
        -- Page numbers only when that PDF is the one open.
        local open = record and self.ui.document and self.ui.document.file == record.file
        local list, key = self:loadComments(project_id, open and record or nil)
        if not list then return end
        if #list == 0 then
            notify(_("This project has no open comments."))
            return
        end

        local items = {}
        local menu
        for _i, comment in ipairs(list) do
            local first = comment.thread.messages[1]
            table.insert(items, {
                text = first.content:gsub("%s+", " "),
                mandatory = comment.page and T(_("p. %1"), comment.page) or authorName(first),
                callback = function()
                    self:showThread(project_id, comment, key == "account", menu)
                end,
            })
        end
        menu = showMenu(T(_("Open comments (%1)"), #items), items)
    end)
end

--- Turns to the page of a comment and marks the commented text.
function Overleaf:showCommentInPdf(comment)
    local page = comment.page
    local rects = comment.rects
    local ok, words = pcall(pageWords, self.ui.document, page)
    if ok then
        rects = Comments.findOnPage(comment.quoted, words, comment.rects) or rects
    end
    self.ui:handleEvent(Event:new("GotoPage", page))
    self.ui.view.highlight.temp[page] = rects
    UIManager:setDirty(self.ui.dialog, "ui")
end

function Overleaf:showThread(project_id, comment, can_write, list_menu)
    local thread = comment.thread
    local lines = { "“" .. comment.quoted .. "”", "" }
    for _i, message in ipairs(thread.messages) do
        table.insert(lines, authorName(message) .. " · " .. os.date("%d %b %Y %H:%M", (message.timestamp or 0) / 1000))
        table.insert(lines, message.content)
        table.insert(lines, "")
    end

    local viewer
    local function act(label, action)
        self:runOnline(function(progress)
            progress(label)
            if self:try(self:accountSession(), "account", _("That did not work: %1"), action) then
                Trapper:clear()
                UIManager:close(viewer)
                notify(_("Done."), 2)
            end
        end)
    end

    local row = {}
    if comment.page and self.ui.document then
        table.insert(row, {
            text = T(_("Show on p. %1"), comment.page),
            callback = function()
                UIManager:close(viewer)
                if list_menu then UIManager:close(list_menu) end
                self:showCommentInPdf(comment)
            end,
        })
    end
    if can_write then
        table.insert(row, {
            text = _("Reply"),
            callback = function()
                local dialog
                dialog = InputDialog:new{
                    title = _("Reply"),
                    allow_newline = true,
                    buttons = { {
                        { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
                        {
                            text = _("Send"),
                            callback = function()
                                local text = dialog:getInputText()
                                UIManager:close(dialog)
                                if text == "" then return end
                                act(_("Sending reply…"), function(session)
                                    return session:postMessage(project_id, comment.thread_id, text)
                                end)
                            end,
                        },
                    } },
                }
                UIManager:show(dialog)
                dialog:onShowKeyboard()
            end,
        })
        table.insert(row, {
            text = _("Resolve"),
            callback = function()
                act(_("Resolving…"), function(session)
                    return session:resolveThread(project_id, comment.doc_id, comment.thread_id)
                end)
            end,
        })
    end
    table.insert(row, { text = _("Close"), callback = function() UIManager:close(viewer) end })

    viewer = TextViewer:new{
        title = comment.page and T(_("Comment · p. %1"), comment.page) or _("Comment"),
        text = table.concat(lines, "\n"),
        buttons_table = { row },
    }
    UIManager:show(viewer)
end

return Overleaf
