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

function Overleaf:init()
    math.randomseed(os.time())
    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/overleaf.lua")
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    if self.ui.highlight then
        self:addHighlightButton()
        self:addThreadOnTap()
        self:addMenuOnWord()
    end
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
    { name = "overleaf_export_notes", event = "OverleafExportNotes", title = _("Export notes on Overleaf PDF"),
        run = function(self, project_id) self:exportNotes(project_id) end },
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
--             main_file, sync } }; sync is a newer compile used for SyncTeX
--             once Overleaf has discarded the PDF's own (see hintFinder())
-- listing:  { { id, name, updated } ... } last project list seen, for offline use
-- prompt:   { project_id, file, closed }  unsent notes left when a PDF was closed
-- sending:  "auto", "ask" or "manual", see sending(); it replaces auto_send
--             and ask_on_close of version 0.1.1
-- line_explained: true once the user was told what the line under a note means
-- auto_comments: true to show Overleaf comments on downloaded PDFs
-- menu_on_word: false to open the dictionary for a single word, as in other PDFs
-- update:   { checked, version }          when a new version was last looked for, and the newest
-- check_updates: false to look for new versions only when asked
-- download_dir: where new PDFs are saved, if not the default
--
-- On highlights, the plugin adds:
--   overleaf_sent         time the note was sent
--   overleaf_thread       its comment thread on Overleaf, if it became one
--   overleaf_doc          the id of the source file it is in
--   overleaf_messages     that thread's messages when last seen
--   overleaf_resolved     true when the thread was found to be resolved
--   overleaf_sent_note    note text last put on Overleaf, for comments; when
--                         the note is changed, the comment is edited to match.
--                         "" when unknown (comments sent by older versions)
--   overleaf_replacement  text of a suggested edit
--   overleaf_source       { file, line, text }: the LaTeX source the suggested
--                         edit replaces, when it was made on the source
--   overleaf_build        compile the highlight was made on, set when the PDF
--                         was replaced while the note was still unsent
--   overleaf_imported     a collaborator's comment shown from Overleaf
--   overleaf_rough        true when the note is not on exactly these words on Overleaf
--   overleaf_approximate  true when only its line's place in the PDF is known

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
                        help_text = _("Lists all open comments of the project, including those that are not found in this PDF. Open one to reply, resolve or turn to its page."),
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
    end
    if project_id and not self:canComment(project_id) then
        local count = #self:allNotes()
        table.insert(items, {
            text = count > 0 and T(N_("Export 1 note", "Export %1 notes", count), count) or _("Export notes"),
            help_text = _("Lists your notes with their places in the LaTeX source, to copy or email from your phone or computer."),
            enabled = count > 0,
            callback = function() self:exportNotes(project_id) end,
        })
    end
    if project_id and self:isConnected() then
        table.insert(items, {
            text = T(_("Main LaTeX file: %1"), self:mainFile(project_id) or _("as on Overleaf")),
            help_text = _("The file this reader builds. Choosing one here does not change the project on Overleaf."),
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
            text = T(_("New version of this plugin: %1"), self:availableUpdate()),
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
        help_text = _("Puts your unsent notes on Overleaf as comments and suggested edits. A line under a highlight means that its note is not sent yet."),
        enabled = count > 0,
        callback = function() self:sendNotes(project_id) end,
    })
end

local SENDING = {
    { value = "auto", short = _("automatically"), text = _("Automatically"),
        help_text = _("Sends each note in the background as soon as you save it, if Wi-Fi is on, so you can keep reading. Asks when you close the PDF and notes are still unsent, for example because Wi-Fi was off. Changing a sent note changes the comment on Overleaf too.") },
    { value = "ask", short = _("ask me"), text = _("Ask when I close the PDF"),
        help_text = _("Also asks when Wi-Fi comes on while you read the PDF, once.") },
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
            help_text = _("After each download or update, also downloads the project's open comments from Overleaf and shows them on the PDF, like Import Overleaf comments to PDF. This can take a while on large projects; tap the progress message to stop."),
            checked_func = function() return self:read("auto_comments") == true end,
            callback = function()
                self:save("auto_comments", self:read("auto_comments") ~= true)
            end,
        },
        {
            text = _("Show highlight menu for single words"),
            help_text = _("In Overleaf PDFs, a long-press on a single word opens the highlight menu, to comment on it or suggest an edit, instead of the dictionary. The dictionary is in that menu."),
            checked_func = function() return self:read("menu_on_word") ~= false end,
            callback = function()
                self:save("menu_on_word", self:read("menu_on_word") == false)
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
            text = _("Look for new versions every week"),
            help_text = _("Asks GitHub when Wi-Fi is on. A new version is only mentioned in the Overleaf menu, and only installed when you say so."),
            checked_func = function() return self:read("check_updates") ~= false end,
            callback = function()
                self:save("check_updates", self:read("check_updates") == false)
            end,
        },
        {
            text = T(_("Check for updates (this is version %1)"), VERSION),
            callback = function() self:checkForUpdate() end,
        },
    }
    if self:isConnected() then
        table.insert(items, 1, {
            text_func = function()
                local account = self:read("account")
                return account and T(account.ended and _("Account: %1 (login ended)") or _("Account: %1"),
                    account.email or _("connected")) or _("Account and sharing links")
            end,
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
                notify(_([[There are two ways to connect. You can use either or both.

Sharing link: read-only access to one project, without an account. The project owner creates it under Share → link sharing on overleaf.com. You can add it from a computer or phone. To get your notes to the authors, use Export notes.

Your account: lets you send notes as comments and suggested edits on all your projects. It needs a computer: the page behind "Connect from a computer or phone" explains the steps. The reader shares the login of that browser: using Overleaf in either one keeps both logged in, for 5 days each time. Logging out in the browser disconnects the reader.]]))
            end,
        },
    }) do
        table.insert(items, item)
    end
    return items
end

return Overleaf
