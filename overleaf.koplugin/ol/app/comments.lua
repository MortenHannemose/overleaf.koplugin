--[[--
Part of the plugin (see main.lua): showing comments that are on Overleaf.
]]

local Event = require("ui/event")
local InputDialog = require("ui/widget/inputdialog")
local TextViewer = require("ui/widget/textviewer")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local ffiutil = require("ffi/util")
local T = ffiutil.template
local _ = require("gettext")
local N_ = _.ngettext
local Comments = require("ol/comments")

local Widgets = require("ol/app/widgets")
local commentProgress = Widgets.commentProgress
local notify = Widgets.notify
local showMenu = Widgets.showMenu

local Overleaf = {}

-- Reading existing comments ----------------------------------------------------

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
