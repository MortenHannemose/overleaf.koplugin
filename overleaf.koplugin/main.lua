--[[--
Overleaf for KOReader: read your Overleaf projects as PDFs, and send the
notes you make while reading back as comments or suggested edits.

@module koplugin.Overleaf
--]]--

local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local LuaSettings = require("luasettings")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local filemanagerutil = require("apps/filemanager/filemanagerutil")
local lfs = require("libs/libkoreader-lfs")
local ffiutil = require("ffi/util")
local T = ffiutil.template
local _ = require("gettext")
local N_ = _.ngettext

local VERSION = require("ol/version")
local Widgets = require("ol/app/widgets")
local notify = Widgets.notify
local when = Widgets.when

local Overleaf = WidgetContainer:extend{
    name = "overleaf",
    is_doc_only = false,
}

-- The rest of the methods, by subject.
for _i, part in ipairs({ "session", "projects", "notes", "comments", "update" }) do
    for name, method in pairs(require("ol/app/" .. part)) do
        Overleaf[name] = method
    end
end

-- First in the Tools menu, unless the user has put it somewhere; plugins are
-- last otherwise, on its second page. (As KOReader's ui/plugin/insert_menu does
-- for "More tools"; this file is loaded once.)
for _i, menu in ipairs({ "reader", "filemanager" }) do
    local order = require("ui/elements/" .. menu .. "_menu_order")
    local arranged = io.open(DataStorage:getSettingsDir() .. "/" .. menu .. "_menu_order.lua")
    if order.tools and not (arranged and arranged:read("*a"):find("overleaf", 1, true)) then
        table.insert(order.tools, 1, "overleaf")
    end
    if arranged then arranged:close() end
end

function Overleaf:init()
    math.randomseed(os.time())
    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/overleaf.lua")
    self:onDispatcherRegisterActions()
    self:recognizeMovedFile()
    self.ui.menu:registerToMainMenu(self)
    if self.ui.highlight then
        self:addHighlightButton()
        self:adaptHighlightMenu()
        self:addThreadOnTap()
        self:addMenuOnWord()
    end
    if self.ui.link then self:ignoreLinks() end
    if self.ui.view and self.ui.paging then
        self.ui.view:registerViewModule("overleaf", {
            paintTo = function(_self, bb) self:underlineUnsent(bb) end,
        })
    end
    UIManager:nextTick(function()
        self:offerToSendAfterClose()
        self:autoSend() -- what could not be sent before
    end)
end

--- Papers are full of links, on every citation and reference, where one wants
-- to turn the page or open a comment. So in Overleaf PDFs a tap ignores them,
-- unless the user wants to follow them.
function Overleaf:ignoreLinks()
    local link = self.ui.link
    local original = link.onTap
    link.onTap = function(...)
        if self:read("follow_links") or not self:currentProject() then return original(...) end
    end
end

-- Gestures ---------------------------------------------------------------------

--- Actions for KOReader's gesture settings. The names are stored there, so
-- they must not change. All but the first are for the open PDF's project.
local ACTIONS = {
    { name = "overleaf_projects", event = "OverleafProjects", title = _("Overleaf projects"),
        general = true, run = function(self) self:showProjects() end },
    { name = "overleaf_send_notes", event = "OverleafSendNotes", title = _("Send notes to Overleaf"),
        run = function(self, project_id)
            if #self:pendingNotes() == 0 then
                notify(_("No unsent notes on this PDF."), 2)
            else
                self:sendNotes(project_id)
            end
        end },
    { name = "overleaf_update_pdf", event = "OverleafUpdatePdf", title = _("Update Overleaf PDF"),
        run = function(self, project_id) self:download(project_id) end },
    { name = "overleaf_comments", event = "OverleafShowComments", title = _("List Overleaf comments"),
        run = function(self, project_id) self:showComments(project_id) end },
    { name = "overleaf_get_comments", event = "OverleafGetComments", title = _("Import Overleaf comments to PDF"),
        run = function(self, project_id) self:getComments(project_id) end },
}

function Overleaf:onDispatcherRegisterActions()
    for _i, action in ipairs(ACTIONS) do
        Dispatcher:registerAction(action.name, { category = "none", event = action.event,
            title = action.title, general = action.general, reader = not action.general or nil })
    end
end

for _i, action in ipairs(ACTIONS) do
    Overleaf["on" .. action.event] = function(self)
        local project_id = not action.general and self:currentProject()
        if action.general or project_id then
            action.run(self, project_id)
        else
            notify(_("This document was not downloaded from Overleaf. Open it from Overleaf → Projects."), 3)
        end
        return true
    end
end

-- Stored state ---------------------------------------------------------------
--
-- account:  { cookie, gclb, email, ended } the logged-in session, if any;
--             ended is true once Overleaf was found to have ended the login
-- guest:    { cookie, gclb }              anonymous session used for sharing links
-- links:    { [project_id] = { token, name } }
-- projects: { [project_id] = { name, file, build, clsi_server, downloaded,
--             main_file, included, sync } }; included is what the PDF was made
--             from (see Realtime:docs()); sync is a newer compile used for SyncTeX
--             once Overleaf has discarded the PDF's own (see hintFinder())
-- listing:  { { id, name, updated } ... } last project list seen, for offline use
-- prompt:   { project_id, file, closed }  unsent notes left when a PDF was closed
-- sending:  "auto", "ask" or "manual", see sending()
-- update_explained: true once the user was told that an updated PDF starts clean
-- line_explained: true once the user was told what the line under a note means
-- follow_links: true to follow the links in Overleaf PDFs on a tap
-- auto_comments: true to show Overleaf comments on downloaded PDFs
-- update:   { checked, version }          when a new version was last looked for, and the newest
-- check_updates: false to look for new versions only when asked
-- download_dir: where new PDFs are saved, if not the default
--
-- In KOReader's settings for a PDF: overleaf_project, its project's id, see
-- recognizeMovedFile().
--
-- On highlights, the plugin adds:
--   overleaf_sent         time the note was sent
--   overleaf_thread       its comment thread on Overleaf, if it became one
--   overleaf_doc          the id of the source file it is in
--   overleaf_messages     that thread's messages when last seen
--   overleaf_resolved     true when the thread was found to be resolved
--   overleaf_sent_note    note text last put on Overleaf, for comments; when
--                         the note is changed, the comment is edited to match
--   overleaf_replacement  text of a suggested edit
--   overleaf_source       { file, line, text }: the LaTeX source the suggested
--                         edit replaces, when it was made on the source
--   overleaf_build        compile the highlight was made on, set when the PDF
--                         was replaced while the note was still unsent
--   overleaf_context      { before, after }: the words around it on that PDF
--   overleaf_attempt      { id, text } while it is not known whether it reached
--                         Overleaf, see sendNew()
--   overleaf_held         the note's text when it could not be placed in the
--                         source, or was changed on Overleaf too; not sent by
--                         itself again until it changes
--   overleaf_imported     a collaborator's comment shown from Overleaf
--   overleaf_rough        true when the note is not on exactly these words on Overleaf
--   overleaf_approximate  the words it is on, when only about where these are in
--                         the PDF is known (true in versions before 0.2.10)

function Overleaf:read(key)
    return self.settings:readSetting(key)
end

function Overleaf:save(key, value)
    self.settings:saveSetting(key, value)
    self.settings:flush()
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

--- The same, if the project takes comments. In other PDFs, such as those from
-- a sharing link, highlights and notes are KOReader's own.
function Overleaf:commentProject()
    local project_id = self:currentProject()
    return project_id and self:canComment(project_id) and project_id or nil
end

--- KOReader does not tell when a file is moved or renamed, but its settings
-- for the file move along. So the project is noted there too.
function Overleaf:recognizeMovedFile()
    local doc_settings = self.ui.document and self.ui.doc_settings
    if not doc_settings then return end
    local project_id = self:currentProject()
    if project_id then
        doc_settings:saveSetting("overleaf_project", project_id)
        return
    end
    local projects = self:read("projects") or {}
    local record = projects[doc_settings:readSetting("overleaf_project")]
    -- Not when this is a copy, and the original is still there.
    if record and not (record.file and lfs.attributes(record.file, "mode")) then
        record.file = self.ui.document.file
        self:save("projects", projects)
    end
end

function Overleaf:projectForFile(file)
    for id, project in pairs(self:read("projects") or {}) do
        if project.file == file then
            return id, project
        end
    end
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

--- Whether there is anything to list projects from.
function Overleaf:isConnected()
    return self:read("account") ~= nil or next(self:read("links") or {}) ~= nil
end

--- The menu shows what applies to the open PDF. As in KOReader's own menus,
-- what never applies to it is left out, and what does not apply now is grey.
function Overleaf:menuItems()
    local project_id, record = self:currentProject()
    local account = self:read("account")
    local items = {}
    if self:isConnected() then
        table.insert(items, {
            text = _("Projects"),
            callback = function() self:showProjects() end,
        })
    else
        table.insert(items, {
            text = _("Connect"),
            sub_item_table_func = function() return self:connectMenuItems() end,
        })
    end
    if account and account.ended then
        table.insert(items, {
            text = _("Login ended: connect again"),
            callback = function() self:pair() end,
        })
    end
    if project_id and self:isConnected() then
        table.insert(items, {
            text = record.downloaded and T(_("Update PDF (yours: %1)"), when(record.downloaded)) or _("Update PDF"),
            callback = function() self:download(project_id) end,
        })
        self:addSendItem(items, project_id)
        if self:isCollaborator(project_id) then
            table.insert(items, {
                text = _("Comments"),
                sub_item_table = {
                    {
                        text = _("List comments"),
                        help_text = _("The open comments on this PDF, as they are on Overleaf now. Tap one to read all of it or go to its page."),
                        callback = function() self:showComments(project_id) end,
                    },
                    {
                        text = _("Import Overleaf comments to PDF"),
                        help_text = _("Shows the open comments from Overleaf on this PDF."),
                        callback = function() self:getComments(project_id) end,
                    },
                },
            })
        end
    end
    if project_id and self:isConnected() then
        table.insert(items, {
            text = T(_("Main LaTeX file: %1"), self:mainFile(project_id) or _("as on Overleaf")),
            help_text = _("The file to make the PDF from. This does not change the project on Overleaf."),
            callback = function() self:chooseMainFile(project_id) end,
        })
    end
    items[#items].separator = true
    table.insert(items, {
        text = _("Settings"),
        sub_item_table_func = function() return self:settingsMenuItems() end,
    })
    if self:availableUpdate() then
        table.insert(items, {
            text = T(_("Update plugin to %1"), self:availableUpdate()),
            callback = function() self:checkForUpdate() end,
        })
    end
    return items
end

--- Sending, unless it happens by itself; then only when notes are waiting.
function Overleaf:addSendItem(items, project_id)
    local count = #self:pendingNotes()
    local automatic = self:sending() == "auto"
    if not self:canComment(project_id) or automatic and count == 0 then return end
    local text = _("Send notes")
    if count > 0 then
        text = T(automatic and N_("Send 1 waiting note", "Send %1 waiting notes", count)
            or N_("Send 1 note", "Send %1 notes", count), count)
    end
    table.insert(items, {
        text = text,
        help_text = _("Sends your notes to Overleaf as comments and suggested edits. Highlights with a line under them are not sent yet."),
        enabled = count > 0,
        callback = function() self:sendNotes(project_id) end,
    })
end

local SENDING = {
    { value = "auto", short = _("automatically"), text = _("Automatically"),
        help_text = _("Sends each note when you save it, if Wi-Fi is on. If any are left when you close the PDF, you are asked.") },
    { value = "ask", short = _("ask me"), text = _("Ask when I close the PDF"),
        help_text = _("Also asks once if Wi-Fi comes on while you are reading.") },
    { value = "manual", short = _("only when I choose"), text = _("Only when I choose"),
        help_text = _("Notes stay on this device until you send them from the Overleaf menu.") },
}

function Overleaf:sendingMenuItems()
    local items = {}
    for _i, choice in ipairs(SENDING) do
        table.insert(items, {
            text = choice.text,
            help_text = choice.help_text,
            radio = true,
            checked_func = function() return self:sending() == choice.value end,
            callback = function()
                self:save("sending", choice.value)
                self:autoSend()
            end,
        })
    end
    return items
end

function Overleaf:settingsMenuItems()
    local items = {
        {
            text_func = function()
                for _i, choice in ipairs(SENDING) do
                    if choice.value == self:sending() then return T(_("Send notes: %1"), choice.short) end
                end
            end,
            sub_item_table = self:sendingMenuItems(),
        },
        {
            text = _("Import comments with each download"),
            help_text = _("Shows the open comments from Overleaf on every PDF you download or update. This can take a while if there are many."),
            checked_func = function() return self:read("auto_comments") == true end,
            callback = function()
                self:save("auto_comments", self:read("auto_comments") ~= true)
            end,
        },
        {
            text = _("Follow links in Overleaf PDFs"),
            help_text = _("Whether tapping a citation, reference or web address opens it. When off, such a tap turns the page or opens a comment, as on other text."),
            enabled_func = function() return G_reader_settings:nilOrTrue("tap_to_follow_links") end,
            checked_func = function() return self:read("follow_links") == true end,
            callback = function()
                self:save("follow_links", self:read("follow_links") ~= true)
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
        {
            text = _("Check for updates every week"),
            help_text = _("An update is shown in the Overleaf menu. It is only installed if you choose to."),
            checked_func = function() return self:read("check_updates") ~= false end,
            callback = function()
                self:save("check_updates", self:read("check_updates") == false)
            end,
        },
        {
            text = T(_("Check for updates (current: %1)"), VERSION),
            callback = function() self:checkForUpdate() end,
        },
    }
    if self:isConnected() then
        table.insert(items, 1, {
            text = _("Account and sharing links"),
            sub_item_table_func = function() return self:connectMenuItems() end,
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
    local items = {}
    if self:read("account") then
        table.insert(items, {
            text_func = function()
                local account = self:read("account")
                if not account then return _("Account: removed") end
                return T(account.ended and _("Account: %1 (login ended)") or _("Account: %1"),
                    account.email or _("connected"))
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self:showAccount(function()
                    if touchmenu_instance then touchmenu_instance:updateItems() end
                end)
            end,
        })
    end
    if linkCount() > 0 then
        table.insert(items, {
            text_func = function() return T(_("Sharing links: %1"), linkCount()) end,
            enabled_func = function() return linkCount() > 0 end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self:showLinks(function()
                    if touchmenu_instance then touchmenu_instance:updateItems() end
                end)
            end,
        })
    end
    if #items > 0 then items[#items].separator = true end
    for _i, item in ipairs({
        {
            text = _("Connect from a computer or phone"),
            callback = function() self:pair() end,
        },
        {
            text = _("Type a sharing link or login cookie"),
            callback = function() self:typeCredential() end,
        },
        {
            text = _("What are the two ways to connect?"),
            keep_menu_open = true,
            callback = function()
                notify(_([[Your account: send notes as comments and suggested edits, in all your projects. You need a computer to connect it.

Sharing link: read one project. Your notes stay on this device, as in other books.

You can use both.

If you log out of Overleaf in the browser you connected from, this device is logged out too.]]))
            end,
        },
    }) do
        table.insert(items, item)
    end
    return items
end

return Overleaf
