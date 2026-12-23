--[[--
Part of the plugin (see main.lua): showing comments that are on Overleaf.
]]

local ConfirmBox = require("ui/widget/confirmbox")
local Event = require("ui/event")
local InputDialog = require("ui/widget/inputdialog")
local TextViewer = require("ui/widget/textviewer")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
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

--- Puts a thread's messages on the highlight that shows it: as its note, and
-- one by one for showImported().
local function setMessages(item, messages)
    local lines, kept = {}, {}
    for _i, message in ipairs(messages) do
        local author = authorName(message)
        table.insert(lines, author .. ": " .. message.content)
        table.insert(kept, { user = { first_name = author }, content = message.content, timestamp = message.timestamp })
    end
    item.note = table.concat(lines, "\n")
    item.overleaf_messages = kept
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
                local first, last = rects[1], rects[#rects]
                local item = {
                    page = page,
                    pos0 = { page = page, x = first.x + 1, y = first.y + first.h / 2, zoom = 1, rotation = 0 },
                    pos1 = { page = page, x = last.x + last.w - 1, y = last.y + last.h / 2, zoom = 1, rotation = 0 },
                    pboxes = rects,
                    text = text,
                    drawer = G_reader_settings:readSetting("highlight_drawing_style") or "lighten",
                    datetime = os.date("%Y-%m-%d %H:%M:%S"),
                    overleaf_imported = true,
                    overleaf_sent = os.time(), -- never send it back
                    overleaf_thread = comment.thread_id,
                    overleaf_doc = comment.doc_id,
                }
                setMessages(item, comment.thread.messages)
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
        local function title() return T(_("Open comments (%1)"), #items) end
        local function removeFromList(comment)
            for i = #items, 1, -1 do
                if items[i].comment == comment then table.remove(items, i) end
            end
            if #items == 0 then
                UIManager:close(menu)
            else
                menu:switchItemTable(title(), items, -1) -- -1: stay on this page
            end
        end
        for _i, comment in ipairs(list) do
            local first = comment.thread.messages[1]
            table.insert(items, {
                comment = comment,
                text = first.content:gsub("%s+", " "),
                mandatory = comment.page and T(_("p. %1"), comment.page) or authorName(first),
                callback = function()
                    self:showThread(project_id, comment, key == "account", menu, removeFromList)
                end,
            })
        end
        menu = showMenu(title(), items)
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

--- Changes the highlight that shows a comment on the project's PDF, if any.
-- @param change function(item, notes) changing the highlight; `notes` is what
--   notesOf() returned
function Overleaf:changeImported(project_id, thread_id, change)
    local record = (self:read("projects") or {})[project_id]
    if not record or not record.file or lfs.attributes(record.file, "mode") ~= "file" then return end
    local notes = self:notesOf(record.file)
    for _i, item in ipairs(notes.annotations) do
        if item.overleaf_imported and item.overleaf_thread == thread_id then
            change(item, notes)
            notes.save()
            return
        end
    end
end

--- Shows the thread when an imported comment is tapped on the PDF, instead of
-- KOReader's note window, to reply or resolve from there. KOReader has no
-- hook for this, so its function is wrapped; without that function (it was
-- renamed before), tapping shows the normal note window.
function Overleaf:addThreadOnTap()
    local highlight = self.ui.highlight
    for _i, name in ipairs({ "showHighlightNoteOrDialog", "onShowHighlightNoteOrDialog" }) do
        local original = highlight[name]
        if type(original) == "function" then
            highlight[name] = function(this, index, ...)
                local item = self.ui.annotation and self.ui.annotation.annotations[index]
                local project_id = item and item.overleaf_imported and self:currentProject()
                -- Comments imported by older versions lack the messages.
                if not project_id or not item.overleaf_messages then
                    return original(this, index, ...)
                end
                self:showImported(project_id, item)
                return true
            end
            return
        end
    end
    logger.info("Overleaf: cannot show threads on tap in this version of KOReader")
end

function Overleaf:showImported(project_id, item)
    local messages = {}
    for i, message in ipairs(item.overleaf_messages) do messages[i] = message end
    self:showThread(project_id, {
        quoted = item.text,
        thread = { messages = messages },
        thread_id = item.overleaf_thread,
        doc_id = item.overleaf_doc,
    }, self:read("account") ~= nil)
end

--- @param list_menu optional: the list the comment was opened from
-- @param on_resolved optional function(comment)
function Overleaf:showThread(project_id, comment, can_write, list_menu, on_resolved)
    local thread = comment.thread
    local lines = { "“" .. comment.quoted .. "”", "" }
    for _i, message in ipairs(thread.messages) do
        table.insert(lines, authorName(message) .. " · " .. os.date("%d %b %Y %H:%M", (message.timestamp or 0) / 1000))
        table.insert(lines, message.content)
        table.insert(lines, "")
    end

    local viewer
    local function act(label, action, on_success)
        self:runOnline(function(progress)
            progress(label)
            if self:try(self:accountSession(), "account", _("That did not work: %1"), action) then
                Trapper:clear()
                UIManager:close(viewer)
                on_success()
            end
        end)
    end
    local function reply()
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
                        if text == "" then return end
                        -- The dialog stays until the reply is sent, so the
                        -- text is not lost when that fails.
                        dialog:onCloseKeyboard()
                        act(_("Sending reply…"), function(session)
                            return session:postMessage(project_id, comment.thread_id, text)
                        end, function()
                            UIManager:close(dialog)
                            table.insert(thread.messages,
                                { user = { first_name = _("You") }, content = text, timestamp = os.time() * 1000 })
                            self:changeImported(project_id, comment.thread_id, function(item)
                                setMessages(item, thread.messages)
                            end)
                            self:showThread(project_id, comment, can_write, list_menu, on_resolved)
                        end)
                    end,
                },
            } },
        }
        UIManager:show(dialog)
        dialog:onShowKeyboard()
    end
    local function resolve()
        UIManager:show(ConfirmBox:new{
            text = _("Resolve this comment on Overleaf? It then disappears from the open comments, for your collaborators too."),
            ok_text = _("Resolve"),
            ok_callback = function()
                act(_("Resolving…"), function(session)
                    return session:resolveThread(project_id, comment.doc_id, comment.thread_id)
                end, function()
                    self:changeImported(project_id, comment.thread_id, function(item, notes) notes.remove(item) end)
                    if on_resolved then on_resolved(comment) end
                    notify(_("Resolved."), 2)
                end)
            end,
        })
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
        table.insert(row, { text = _("Reply"), callback = reply })
        table.insert(row, { text = _("Resolve"), callback = resolve })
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
