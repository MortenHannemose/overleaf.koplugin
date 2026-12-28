--[[--
Part of the plugin (see main.lua): notes on a PDF, and sending or exporting them.
]]

local logger = require("logger")
local Blitbuffer = require("ffi/blitbuffer")
local ConfirmBox = require("ui/widget/confirmbox")
local DocSettings = require("docsettings")
local Event = require("ui/event")
local InputDialog = require("ui/widget/inputdialog")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local filemanagerutil = require("apps/filemanager/filemanagerutil")
local lfs = require("libs/libkoreader-lfs")
local util = require("util")
local Size = require("ui/size")
local ffiutil = require("ffi/util")
local T = ffiutil.template
local _ = require("gettext")
local N_ = _.ngettext
local Anchor = require("ol/anchor")
local Feedback = require("ol/feedback")
local Notes = require("ol/notes")
local olutil = require("ol/util")

local Widgets = require("ol/app/widgets")
local failed = Widgets.failed
local nameNotes = Widgets.nameNotes
local notify = Widgets.notify
local when = Widgets.when
local pageWords = Widgets.pageWords

-- How long after closing a PDF the question about unsent notes still makes sense.
local ASK_WITHIN = 3600

-- How long automatic sending waits for each answer: the reader waits too.
local BACKGROUND_TIMEOUT = 8
-- Why a note is not sent yet, see hintFinder().
local COMPILING = "waiting for Overleaf to compile"

local Overleaf = {}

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
                for index, other in ipairs(self.ui.annotation.annotations) do
                    if other == item then
                        self.removing = true -- not by the user, see onAnnotationsModified()
                        -- KOReader after 2026.07 does not look up the index itself.
                        self.ui.bookmark:removeItem(item, index)
                        self.removing = false
                        break
                    end
                end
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

function Overleaf:pendingNotes()
    return Notes.pendingNotes(self.ui.annotation and self.ui.annotation.annotations)
end

--- Draws a line under unsent notes on the visible pages, on top of their
-- normal highlight.
function Overleaf:underlineUnsent(bb)
    local project_id = self:currentProject()
    if not project_id or not self:canComment(project_id) then return end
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

function Overleaf:allNotes()
    return Notes.allNotes(self.ui.annotation and self.ui.annotation.annotations)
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

--- Returns function(item) giving the words around a highlight in the PDF (see
-- Anchor.find()) or nil, and a function to call when done. Opens the PDF if
-- it is not the open document.
-- @param build the compile the PDF is from: a note made on an older one has
--   other words around its place now, and those of then are kept with it
function Overleaf:contextFinder(file, build)
    local document = self.ui.document
    local opened = false
    local words = {}
    if not document or document.file ~= file then
        document = require("document/documentregistry"):openDocument(file)
        opened = document ~= nil
    end
    return function(item)
        local page = highlightPoint(item)
        if not document or not page then return nil end
        if item.overleaf_build and item.overleaf_build ~= build then return item.overleaf_context end
        local ok, context = pcall(function()
            words[page] = words[page] or pageWords(document, page)
            return Anchor.context(words[page], item.pboxes)
        end)
        return ok and context or nil
    end, function()
        if opened then document:close() end -- also tells the registry
    end
end

--- Returns function(item) giving the SyncTeX location { file, line } of a
-- highlight, or nil.
-- SyncTeX lookups need the compile the PDF came from. When Overleaf has
-- discarded it, the answer is { later = function }, which compiles once more
-- (slow for a large project) and gives the location: only for a passage that
-- its text alone does not place (see Feedback:locate()). In the background
-- the note waits for that instead.
function Overleaf:hintFinder(session, project_id, record)
    local compiled = record.sync or (record.build and { build = record.build, clsi_server = record.clsi_server })
    local discarded, recompiled = false, false
    return function(item)
        if item.overleaf_build and item.overleaf_build ~= record.build then
            return nil -- made on an older version of the PDF
        end
        local page, h, v = highlightPoint(item)
        if not page or not compiled then return nil end
        if not discarded then
            local hint, _err, code = session:pdfToSource(project_id, page, h, v, compiled)
            -- An HTTP error, rather than no place found, means Overleaf has
            -- discarded the compile.
            if hint or not code or recompiled then return hint end
            discarded = true
        end
        return { later = function()
            if session.pause and not self.compiled_apart then
                self:compileApart(project_id, record.main_file)
                return nil, COMPILING
            elseif not recompiled and not session.pause then
                recompiled = true
                compiled = session:compile(project_id, record.main_file)
                discarded = false
                -- Keep using it until the next download, so later notes do
                -- not each wait for a compile.
                local projects = self:read("projects") or {}
                if compiled and projects[project_id] then
                    projects[project_id].sync = { build = compiled.build, clsi_server = compiled.clsi_server }
                    self:save("projects", projects)
                end
            end
            return compiled and session:pdfToSource(project_id, page, h, v, compiled) or nil
        end }
    end
end

--- Compiles without holding up the reader, for the places of notes that are
-- being sent in the background, and then sends those.
function Overleaf:compileApart(project_id, main_file)
    if self.compiling then return end
    self.compiling = {} -- with the notes that wait for it
    self:inSubprocess(function(session) return session:compile(project_id, main_file) end, function(compiled)
        self.compiling = nil
        -- Once for each time the PDF is opened: if that does not give the
        -- places, compiling again would not either.
        self.compiled_apart = true
        local projects = self:read("projects") or {}
        if compiled and projects[project_id] then
            projects[project_id].sync = { build = compiled.build, clsi_server = compiled.clsi_server }
            self:save("projects", projects)
        end
        self:autoSend()
    end, false, 300)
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
    local items = Notes.allNotes(self:notesOf(record.file).annotations)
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
        local reason = _("Wi-Fi is off")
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
            local contextFor, closePdf = self:contextFinder(record.file, record.build)
            for index, item in ipairs(items) do
                located[index] = feedback:where(item.text, hintFor(item), contextFor(item)) or false
            end
            closePdf()
            feedback:close()
            self:keepSession(session, key)
        end
        Trapper:clear()

        local name = record.name or project_id
        local text = formatNotes(name, record.downloaded, items, located)
        local filename = util.getSafeFilename(name .. " - notes") .. ".txt"
        local path = record.file:match("^(.*)/") .. "/" .. filename
        local f, open_err = io.open(path, "w")
        if f then
            f:write(text)
            f:close()
        end
        local saved = f and T(_("Saved as %1"), filemanagerutil.abbreviate(path))
            or T(_("Could not save them on this device: %1"), open_err)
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
    -- KOReader sorts the buttons by these names. This takes the place of
    -- "02_highlight", which is hidden, so all others stay where they are.
    self.ui.highlight:addToHighlightDialog("02_overleaf_suggest", function(this)
        return {
            text = _("Suggest edit"),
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

--- Adapts KOReader's highlight menu to Overleaf PDFs. Highlights without a
-- note cannot be sent, so it does not offer them. Notes have a dialog of
-- their own, which makes the highlight only once there is text to save.
function Overleaf:adaptHighlightMenu()
    local highlight = self.ui.highlight
    local function change(id, action)
        local original = highlight:removeFromHighlightDialog(id)
        if not original then return end
        highlight:addToHighlightDialog(id, function(...)
            local button = original(...)
            action(button)
            return button
        end)
    end
    change("02_highlight", function(button)
        button.show_in_highlight_dialog_func = function() return self:currentProject() == nil end
    end)
    change("04_add_note", function(button)
        local project_id = self:currentProject()
        if not project_id then return end
        if self:canComment(project_id) then button.text = _("Add comment") end
        button.callback = function() self:addNote(highlight, button.text) end
    end)
end

--- Highlights the selected text, with a note.
-- @return the new item, or nil
function Overleaf:saveNote(highlight, note, fields)
    local index = highlight:saveHighlight(true)
    highlight:onClose()
    local item = index and self.ui.annotation.annotations[index]
    if not item then return end
    for key, value in pairs(fields or {}) do item[key] = value end
    item.note = note
    if highlight.writePdfAnnotation then highlight:writePdfAnnotation("content", item, note) end
    -- It counts as a note instead of the highlight saved above.
    self.ui:handleEvent(Event:new("AnnotationsModified", { item, nb_highlights_added = -1, nb_notes_added = 1 }))
    return item
end

--- A button that asks first.
local function deleteButton(question, action)
    return {
        text = _("Delete"),
        callback = function()
            UIManager:show(ConfirmBox:new{ text = question, ok_text = _("Delete"), ok_callback = action })
        end,
    }
end

--- KOReader's highlight menu stays open while its buttons work.
local function closeHighlightMenu(highlight)
    if highlight.highlight_dialog then
        UIManager:close(highlight.highlight_dialog)
        highlight.highlight_dialog = nil
    end
end

--- Asks for the text of a note.
-- @param on_done function(text), with nil when cancelled or left empty
-- @param on_delete optional function(), adds a button for it
-- @param is_comment whether to call it a comment when asking to delete it
function Overleaf:askForNote(title, text, on_done, on_delete, is_comment)
    local dialog
    local function done(note)
        UIManager:close(dialog)
        on_done(note and note:match("%S") and note or nil)
    end
    local row = {
        { text = _("Cancel"), id = "close", callback = function() done() end },
        { text = _("Save"), is_enter_default = true, callback = function() done(dialog:getInputText()) end },
    }
    if on_delete then
        table.insert(row, 2, deleteButton(is_comment and _("Delete this comment?") or _("Delete this note?"), function()
            UIManager:close(dialog)
            on_delete()
        end))
    end
    dialog = InputDialog:new{
        title = title,
        input = text,
        allow_newline = true,
        text_height = Widgets.commentHeight(text),
        buttons = { row },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

local function notInSource()
    notify(_("This text was not found in the project's LaTeX files, so it cannot be edited or commented on. LaTeX makes some text by itself, such as the reference list and the table of contents."))
end

function Overleaf:addNote(highlight, title)
    closeHighlightMenu(highlight)
    local writing = true
    local project_id = self:currentProject()
    local place = highlight.selected_text
    if place and self:canComment(project_id) and self:canSend(project_id) and NetworkMgr:isOnline() then
        -- Says so while the user writes, instead of after it. Overleaf knows
        -- which file a place comes from: output.bbl and the like are LaTeX's.
        -- A title in the table of contents is in the source all the same.
        self:inSubprocess(function(session)
            local record = (self:read("projects") or {})[project_id] or {}
            local hint = self:hintFinder(session, project_id, record)(place)
            if not hint or not (hint.file or ""):match("^output%.%a+$") then return {} end
            local feedback, err = Feedback:open(session, project_id, true)
            if not feedback then return nil, err end
            local _source, why = feedback:source(util.cleanupSelectedText(place.text or ""), hint)
            feedback:close()
            return { missing = why == Feedback.NOT_FOUND }
        end, function(answer)
            if writing and answer and answer.missing then notInSource() end
        end)
    end
    self:askForNote(title, nil, function(note)
        writing = false
        if note then
            self:saveNote(highlight, note)
        else
            highlight:onClose()
        end
    end)
end

--- Changes the user's own note. One that is not on Overleaf yet can also be
-- deleted; the others have Resolve.
-- @param on_saved optional function(text)
function Overleaf:editNote(item, on_saved)
    local is_comment = self:canComment(self:currentProject())
    self:askForNote(is_comment and _("Edit comment") or _("Edit note"), item.note, function(note)
        if not note or note == item.note then return end
        item.note = note
        local highlight = self.ui.highlight
        if highlight.writePdfAnnotation then highlight:writePdfAnnotation("content", item, note) end
        self.ui:handleEvent(Event:new("AnnotationsModified", { item }))
        UIManager:setDirty(self.ui.dialog, "ui")
        if on_saved then on_saved(note) end
    end, not item.overleaf_sent and function()
        self:finishBackground() -- it may be on its way
        self:notesOf(self.ui.document.file).remove(item)
        UIManager:setDirty(self.ui.dialog, "ui")
        self:onNoteDeleted(item) -- if it was sent while the dialog was open
    end or nil, is_comment)
end

--- On an Overleaf PDF, makes a long-press on a single word show the highlight
-- menu, to comment on the word; the menu has the dictionary too. KOReader has
-- this only as a setting for all documents, so its function is wrapped.
-- Without that function (it was renamed before), the dictionary opens.
function Overleaf:addMenuOnWord()
    local highlight = self.ui.highlight
    for _i, name in ipairs({ "lookupDictWord", "lookup" }) do
        local original = highlight[name]
        if type(original) == "function" then
            highlight[name] = function(this, ...)
                local text = this.selected_text and this.selected_text.text
                -- Without text (a scanned page) KOReader has to read the word first.
                if self:read("menu_on_word") == false or not text or text == "" or not self:currentProject() then
                    return original(this, ...)
                end
                this.is_word_selection = false
                this:onShowHighlightMenu()
            end
            return
        end
    end
end

--- Offers the same in the dictionary window, which a long-press on a single
-- word shows with that turned off. Older versions of KOReader have no
-- addToDictButtons(); there the window has only its own buttons.
function Overleaf:addDictionaryButtons()
    local dictionary = self.ui.dictionary
    if not dictionary or not dictionary.addToDictButtons then return end
    local function add(id, text, action)
        dictionary:addToDictButtons({
            id = id,
            text_func = text,
            conditional = true, -- not in KOReader's settings for these buttons
            row_group = "overleaf",
            show_func = function(popup)
                return not popup.is_wiki and popup.highlight ~= nil and popup.highlight.selected_text ~= nil
                    and self:currentProject() ~= nil
            end,
            callback = function(popup)
                local highlight = popup.highlight
                popup.save_highlight = false -- the note makes its own
                popup:onClose(true) -- true: keep the word selected
                action(highlight)
            end,
        })
    end
    local function noteText()
        return self:canComment(self:currentProject()) and _("Add comment") or _("Add note")
    end
    add("overleaf_1_note", noteText, function(highlight) self:addNote(highlight, noteText()) end)
    add("overleaf_2_suggest", function() return _("Suggest edit") end, function(highlight)
        self:suggestEdit(highlight, util.cleanupSelectedText(highlight.selected_text.text))
    end)
end

--- Asks for the replacement of a highlighted passage. With Wi-Fi on, the
-- passage's LaTeX source is fetched and edited, so markup and math in it
-- survive; otherwise the text shown in the PDF is edited.
function Overleaf:suggestEdit(highlight, selected)
    closeHighlightMenu(highlight)
    local project_id = self:currentProject()
    local session = self:accountSession()
    -- Not isConnected(): on Wi-Fi without internet, runOnline() does nothing.
    if not (project_id and session and NetworkMgr:isOnline()) then
        -- Without an account, editing the source is never possible: say nothing.
        self:editSuggestion(highlight, selected, nil, session
            and (NetworkMgr:isConnected() and _("there is no internet connection") or _("Wi-Fi is off")))
        return
    end
    self:runOnline(function(progress)
        progress(_("Getting the LaTeX source…"))
        local record = (self:read("projects") or {})[project_id] or {}
        local source, reason
        local feedback, err = Feedback:open(session, project_id, true)
        if feedback then
            local contextFor, closePdf = self:contextFinder(self.ui.document.file)
            source, reason = feedback:source(selected,
                self:hintFinder(session, project_id, record)(highlight.selected_text), contextFor(highlight.selected_text))
            closePdf()
            feedback:close()
            if reason == Feedback.NOT_FOUND or reason == Feedback.NO_WORDS or reason == Feedback.UNCLEAR then
                self:keepSession(session, "account")
                Trapper:clear()
                UIManager:nextTick(function() self:cannotSuggest(highlight, reason) end)
                return
            end
            reason = reason and (Widgets.reason(reason))
        else
            reason = self:failureReason(session, "account", err)
        end
        self:keepSession(session, "account")
        Trapper:clear()
        UIManager:nextTick(function() self:editSuggestion(highlight, selected, source, reason) end)
    end)
end

--- Says why there is nothing to edit for the selected text. A suggestion could
-- only become a comment then, so offers that, if there is a place for one.
function Overleaf:cannotSuggest(highlight, reason)
    if reason == Feedback.NOT_FOUND then
        highlight:onClose()
        notInSource()
        return
    end
    UIManager:show(ConfirmBox:new{
        text = (reason == Feedback.UNCLEAR
            and _("These words are in the LaTeX source more than once, and it is not clear which ones you selected. To suggest an edit, select a few more words.")
            or _("These exact words are not in the LaTeX source, so there is nothing to edit."))
            .. "\n\n" .. _("Add a comment instead?"),
        ok_text = _("Add comment"),
        ok_callback = function() self:addNote(highlight, _("Add comment")) end,
        cancel_callback = function() highlight:onClose() end,
    })
end

--- @param highlight KOReader's highlight module with the text selected, or nil
--   when `item` is given
-- @param source optional { file, line, text } from Feedback:source()
-- @param reason optional: why there is no source, shown to the user
-- @param item optional: the suggestion to change, not sent yet
function Overleaf:editSuggestion(highlight, selected, source, reason, item)
    local original = source and source.text or selected
    local dialog
    local function close()
        UIManager:close(dialog)
        if highlight then highlight:onClose() end
    end
    local function save(replacement)
        -- It may be on its way: then wait, as changing it here is too late.
        self:finishBackground()
        if item and item.overleaf_sent then
            notify(_("This suggestion has just been sent, so it can no longer be changed here. You can change it on Overleaf."))
            return
        end
        local _offset, removed, inserted = Anchor.minimalEdit(original, replacement)
        if removed == "" and inserted == "" then
            notify(_("This is the same as the original text, so there is nothing to suggest yet."), 3)
            return
        end
        UIManager:close(dialog)
        if item then
            item.overleaf_replacement = replacement
            item.note = suggestionNote(replacement)
            self.ui:handleEvent(Event:new("AnnotationsModified", { item }))
        elseif not self:saveNote(highlight, suggestionNote(replacement),
                { overleaf_replacement = replacement, overleaf_source = source }) then
            return
        end
    end
    local buttons = { {
        { text = _("Cancel"), id = "close", callback = close },
        {
            text = _("Save"),
            is_enter_default = true,
            callback = function() save(dialog:getInputText()) end,
        },
    } }
    if item then
        table.insert(buttons[1], 2, deleteButton(_("Delete this suggestion?"), function()
            UIManager:close(dialog)
            self:finishBackground()
            self:notesOf(self.ui.document.file).remove(item)
            UIManager:setDirty(self.ui.dialog, "ui")
            self:onNoteDeleted(item) -- if it was sent while the dialog was open
        end))
    end
    dialog = InputDialog:new{
        title = source and _("Replace the LaTeX source with:") or _("Replace the selected text with:"),
        description = not source and reason
            and T(_("This is the text from the PDF, not the LaTeX source, because %1."), reason)
            or item and T(_("Original: %1"), Widgets.shorten(original, 200)) or nil,
        input = item and item.overleaf_replacement or original,
        input_hint = _("Save it empty to suggest deleting the text."),
        allow_newline = source ~= nil,
        text_height = Widgets.commentHeight(original),
        buttons = buttons,
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--- Shows a suggested edit that was sent, which can no longer be changed here.
function Overleaf:showSentSuggestion(item)
    local viewer
    local old = item.overleaf_source and item.overleaf_source.text or item.text
    local new = item.overleaf_replacement
    local offset, removed = Anchor.minimalEdit(old, new)
    local html = Widgets.html
    -- As on Overleaf, what goes is struck through.
    local before = html(old:sub(1, offset))
        .. (removed ~= "" and "<span style='text-decoration: line-through'>" .. html(removed) .. "</span>" or "")
        .. html(old:sub(offset + #removed + 1))
    local parts = { Widgets.section(nil, before), Widgets.section(html(T(_("Suggested %1"), when(item.overleaf_sent))),
        new ~= "" and html(new) or "<i>" .. html(_("Delete this text")) .. "</i>") }
    local own = ownNote(item)
    if own and own ~= "" then table.insert(parts, Widgets.section(nil, html(own))) end
    table.insert(parts, Widgets.remark(_("You can change or withdraw it on Overleaf.")))
    viewer = Widgets.textWindow(_("Suggested edit"), parts,
        { { { text = _("Close"), callback = function() UIManager:close(viewer) end } } })
    UIManager:show(viewer)
end

--- Changes a sent comment on Overleaf to the note's new text. When it was
-- changed there too, it is not replaced before the user knows.
-- @param threads what Session:threads() returned
-- @param background whether the user will not see the message
local function editComment(session, project_id, threads, item, note, background)
    local thread = threads[item.overleaf_thread]
    local message = thread and thread.messages and thread.messages[1]
    if not message then
        -- Deleted on Overleaf: nothing to edit, so stop trying.
        item.overleaf_sent_note = note
        return nil, _("the comment is no longer on Overleaf")
    end
    local content = message.content or ""
    local prefix, theirs = Notes.splitComment(content)
    local known = olutil.trim(item.overleaf_sent_note)
    if known ~= "" and olutil.trim(theirs) ~= known and olutil.trim(theirs) ~= olutil.trim(note) then
        if not background then
            item.overleaf_sent_note = theirs -- sending again replaces it,
            item.overleaf_held = note -- but only when the user does that
        end
        return nil, T(_("it was changed on Overleaf too, to “%1”. Try again to replace that with yours"), theirs)
    end
    local new = prefix .. note
    if new ~= content then
        local ok, err = session:editMessage(project_id, item.overleaf_thread, message.id, new)
        if not ok then return nil, err end
    end
    return { thread = item.overleaf_thread }
end

--- Sends a note or suggested edit for the first time. When an earlier try was
-- cut off, it may have arrived: then it is not sent again.
-- @return what Feedback:comment() or replace() does, with `note` when an
--   earlier text was sent; or nil + message
local function sendNew(feedback, item, hintFor, contextFor)
    local text = item.overleaf_replacement or item.note
    local attempt, posted = item.overleaf_attempt, nil
    if attempt then
        local found, err = feedback:findSent(attempt.id)
        if not found then return nil, err end
        posted = found.posted or found.note
        if found.kind then
            if item.overleaf_replacement and attempt.text ~= text then
                item.overleaf_replacement, item.note = attempt.text, suggestionNote(attempt.text)
                item.overleaf_sent, item.overleaf_doc, item.overleaf_thread = os.time(), found.doc, found.thread
                item.overleaf_attempt = nil
                return nil, T(_("your earlier version had already arrived. Change it on Overleaf to “%1”"), text)
            end
            found.note = posted and select(2, Notes.splitComment(posted))
            return found
        end
    end
    local id = attempt and attempt.id or olutil.newObjectId()
    item.overleaf_attempt = { id = id, text = text }
    local result, err
    if item.overleaf_replacement then
        -- Made on the LaTeX source: found by that text, no SyncTeX needed.
        local hint = not item.overleaf_source and hintFor(item) or nil
        result, err = feedback:replace(item.text, item.overleaf_replacement, hint,
            ownNote(item), item.overleaf_source, contextFor(item), id, posted ~= nil)
    else
        result, err = feedback:comment(item.text, text, hintFor(item), contextFor(item), id, posted ~= nil)
    end
    if result and posted then result.note = select(2, Notes.splitComment(posted)) end
    if err == Feedback.NOT_FOUND then item.overleaf_attempt = nil end -- nothing was sent
    return result, err
end

--- Sends the unsent notes of a project's PDF (open or not), and edits of
-- sent comments.
-- @param on_done optional function(all_sent); when given and everything
--   went through, only a short confirmation is shown
-- @param background run with runInBackground() instead of runOnline()
function Overleaf:sendNotes(project_id, on_done, background)
    local session = self:accountSession()
    if not session or not self:canComment(project_id) then
        notify(session and _("You can read this project but not comment on it. Use Export notes to send your notes to the authors yourself.")
            or _("Sending comments needs your Overleaf account; a sharing link is read-only.\n\nYou can connect your account from the Overleaf menu, or use Export notes to send your notes to the authors yourself."))
        return
    end
    local record = (self:read("projects") or {})[project_id]
    if not record or not record.file then return end
    local notes = self:notesOf(record.file)
    local pending = background and self:notesToAutoSend() or Notes.pendingNotes(notes.annotations)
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
        session.timeout = BACKGROUND_TIMEOUT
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
        end, { background = background, retry = function() self:sendNotes(project_id, on_done) end })
        if not ready then return end

        local hintFor = self:hintFinder(session, project_id, record)
        local contextFor, closePdf = self:contextFinder(record.file, record.build)
        local total, sent, as_comment, rough, unsent = #pending, 0, {}, {}, {}
        local no_network = false
        for index, item in ipairs(pending) do
            progress(T(_("Sending note %1 of %2…"), index, #pending))
            -- In the background the reader can change or delete the note
            -- meanwhile; send it as it is now, and only if it still needs it.
            local note = item.note
            local result, send_err
            if not Notes.isPending(item) or not util.arrayContains(notes.annotations, item) then
                total = total - 1
            elseif item.overleaf_sent then
                result, send_err = editComment(session, project_id, threads, item, note, background)
            else
                result, send_err = sendNew(feedback, item, hintFor, contextFor)
                if result and item.overleaf_replacement and result.kind == "comment" then
                    table.insert(as_comment, { text = item.text, reason = result.reason })
                end
            end
            if result then
                sent = sent + 1
                if result.placement then
                    item.overleaf_rough = result.placement ~= "exact" or nil -- said in its thread
                    if item.overleaf_rough then table.insert(rough, item) end
                end
                item.overleaf_sent = os.time()
                item.overleaf_thread = result.thread
                item.overleaf_doc = result.doc or item.overleaf_doc
                item.overleaf_attempt = nil
                item.overleaf_held = nil
                if not item.overleaf_replacement then
                    item.overleaf_sent_note = result.note or note
                end
                -- Record it at once, so an interrupted run cannot send it twice.
                notes.save({ item })
                if background and not util.arrayContains(notes.annotations, item) then
                    self:onNoteDeleted(item) -- while it was being sent
                end
            elseif send_err == COMPILING then
                total = total - 1 -- sent once that is done
                if self.compiling then self.compiling[item] = true end
            elseif send_err then
                local reason, network = Widgets.reason(send_err)
                table.insert(unsent, { text = item.text, reason = reason })
                if send_err == Feedback.NOT_FOUND then
                    item.overleaf_held = note
                elseif not network then
                    self.not_accepted = self.not_accepted or setmetatable({}, { __mode = "k" })
                    self.not_accepted[item] = note
                end
                notes.save() -- what sendNew() noted
                if network then -- the others would wait for an answer too
                    for i = index + 1, #pending do
                        if Notes.isPending(pending[i]) then
                            table.insert(unsent, { text = pending[i].text, reason = reason })
                        end
                    end
                    no_network = true
                    break
                end
            end
        end
        closePdf()
        if feedback then feedback:close() end
        self:keepSession(session, "account")
        Trapper:clear()

        local all_sent = sent == total
        if not no_network then
            self.auto_send_paused = false -- see autoSend()
        end
        if background then
            if no_network then
                -- Without the text of the notes: people share their logs.
                logger.info("Overleaf: notes not sent, no answer:", #unsent)
                self:notSentNotice()
                return
            end
            UIManager:nextTick(function()
                if #unsent > 0 then
                    notify(_("Not sent; still on this device:") .. "\n" .. nameNotes(unsent)
                        .. "\n\n" .. _("To try again, change the note or use Send notes in the Overleaf menu."))
                elseif sent > 0 then
                    Notification:notify(_("Sent to Overleaf."))
                end
                self:autoSend() -- notes saved while this send ran
            end)
            return
        end
        if on_done and all_sent then
            -- Continue once this job has finished, so its progress messages
            -- do not get tangled with the next job's.
            UIManager:nextTick(function() on_done(true) end)
            return
        end
        local lines = { all_sent and T(N_("Sent 1 note to Overleaf.", "Sent %1 notes to Overleaf.", total), total)
            or T(N_("Sent %1 of 1 note to Overleaf.", "Sent %1 of %2 notes to Overleaf.", total), sent, total) }
        if #rough > 0 then
            table.insert(lines, _("Could not be placed exactly in the LaTeX source, so attached to the closest match or the whole line:")
                .. "\n" .. nameNotes(rough))
        end
        if #as_comment > 0 then
            table.insert(lines, _("Sent as a comment instead of a suggested edit:")
                .. "\n" .. nameNotes(as_comment))
        end
        if #unsent > 0 then
            table.insert(lines, _("Not sent; still on this device:") .. "\n" .. nameNotes(unsent))
            failed(table.concat(lines, "\n\n"), function() self:sendNotes(project_id, on_done) end)
        else
            notify(table.concat(lines, "\n\n"))
        end
        if on_done then UIManager:nextTick(function() on_done(all_sent) end) end
    end)
end

--- Called when a PDF is closed: remembers unsent notes, to offer sending
-- them once the next screen is up.
function Overleaf:onCloseDocument()
    local project_id = self:currentProject()
    if self.ui.reloading or self:sending() == "manual" or not project_id or not self:canSend(project_id) then
        return
    end
    if #self:pendingNotes() > 0 then
        self:save("prompt", { project_id = project_id, file = self.ui.document.file, closed = os.time() })
    end
end

function Overleaf:offerToSendAfterClose()
    local prompt = self:read("prompt")
    if not prompt then return end
    -- Not while reading something else: ask later, in the file manager or an
    -- Overleaf PDF.
    if self.ui.document and not self:currentProject() then return end
    self.settings:delSetting("prompt")
    self.settings:flush()
    if self.ui.document and self.ui.document.file == prompt.file then
        return -- the same PDF was reopened
    end
    -- Not when picking up the device days later: the menu of the PDF still
    -- shows that notes are waiting.
    if os.time() - (prompt.closed or 0) > ASK_WITHIN then return end
    if lfs.attributes(prompt.file, "mode") ~= "file" then return end
    local count = #Notes.pendingNotes(self:notesOf(prompt.file).annotations)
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

--- The unsent notes, without those that Overleaf or the search turned down as
-- they are now; trying these again after every note would not help.
function Overleaf:notesToAutoSend()
    local notes = {}
    for _i, item in ipairs(self:pendingNotes()) do
        if item.overleaf_held ~= item.note and (self.not_accepted or {})[item] ~= item.note
            and not (self.compiling and self.compiling[item]) then
            table.insert(notes, item)
        end
    end
    return notes
end

--- With automatic sending on, sends unsent notes and edits in the
-- background. Never turns Wi-Fi on.
function Overleaf:autoSend()
    local project_id = self:currentProject()
    if self:sending() ~= "auto" or self.busy or self.auto_send_paused or not project_id
        or not NetworkMgr:isConnected() or not self:canSend(project_id) then
        return
    end
    if #self:notesToAutoSend() == 0 then return end
    -- Paused until Overleaf answers all through a send (an automatic one, or
    -- Send notes) or Wi-Fi comes on again, so having no connection is reported
    -- once, not after every note.
    self.auto_send_paused = true
    self:sendNotes(project_id, nil, true)
end

--- A note was added, changed or deleted.
function Overleaf:onAnnotationsModified(items)
    items = items or {}
    local item = items[1]
    if item and not self.removing then
        local removed = (items.index_modified or 0) < 0
        local note_removed = not removed and items.nb_notes_added == -1 and not item.note
        if removed or note_removed then self:onNoteDeleted(item, note_removed) end
    end
    for _i, changed in ipairs(items) do
        if changed.overleaf_sent and changed.overleaf_thread and changed.overleaf_sent_note == nil
            and not changed.overleaf_replacement and not changed.overleaf_imported then
            -- Sent by an older version, which did not keep the sent text:
            -- compare with Overleaf when sending (see editComment()).
            changed.overleaf_sent_note = ""
        end
    end
    -- Start once the note dialog has closed.
    UIManager:nextTick(function()
        self:autoSend()
        if item and (items.index_modified or 0) >= 0 then self:explainLine(item) end
    end)
end

--- Says once what the line under a note means, when the first one appears.
function Overleaf:explainLine(item)
    local project_id = self:currentProject()
    if self.busy or not project_id or self:read("line_explained") or not Notes.isPending(item)
        or not self:canSend(project_id) then
        return
    end
    self:save("line_explained", true)
    local sending = self:sending()
    if sending == "auto" and not NetworkMgr:isConnected() then
        notify(_("Wi-Fi is off, so this note is not on Overleaf yet. That is what the line under the highlight means.\n\nThe note is sent by itself once Wi-Fi is on while this PDF is open, and the line goes away."))
        return
    end
    local text = _("The line under this highlight means that its note is not on Overleaf yet. It goes away once the note is sent.")
    if sending == "ask" then
        text = text .. "\n\n" .. _("You can send your notes from the Overleaf menu, and are asked when you close the PDF.")
    elseif sending == "manual" then
        text = text .. "\n\n" .. _("You can send your notes from the Overleaf menu.")
    end
    notify(text)
end

--- When Wi-Fi comes on while reading: sends automatically, or else offers
-- once to send unsent notes.
function Overleaf:onNetworkConnected()
    local was_busy = self.busy
    -- Give the connection a moment to settle before using it.
    UIManager:scheduleIn(3, function()
        if self.closed then return end
        self:renewLogin(function()
            self.auto_send_paused = false
            self:autoSend()
            -- After renewLogin(), so as not to offer it when the login has ended.
            if not was_busy then self:offerToSendOnConnect() end
            self:checkForUpdateQuietly()
        end)
    end)
end

function Overleaf:offerToSendOnConnect()
    local project_id = self:currentProject()
    if self.busy or self.offered_on_connect or self:sending() ~= "ask" or not project_id
        or not self:canSend(project_id) then
        return
    end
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

return Overleaf
