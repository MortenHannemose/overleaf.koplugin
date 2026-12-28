--[[--
Part of the plugin (see main.lua): showing comments that are on Overleaf.
]]

local NetworkMgr = require("ui/network/manager")
local ConfirmBox = require("ui/widget/confirmbox")
local Event = require("ui/event")
local InputDialog = require("ui/widget/inputdialog")
local Notification = require("ui/widget/notification")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local ffiutil = require("ffi/util")
local T = ffiutil.template
local _ = require("gettext")
local N_ = _.ngettext
local Comments = require("ol/comments")
local Notes = require("ol/notes")

local Widgets = require("ol/app/widgets")
local notify = Widgets.notify
local pageWords = Widgets.pageWords
local showMenu = Widgets.showMenu
local when = Widgets.when

local Overleaf = {}

-- Reading existing comments ----------------------------------------------------

--- @param short whether the first name will do
function Overleaf:authorName(message, short)
    local user = message.user
    if type(user) == "table" then
        local account = self:read("account")
        if user.email and account and user.email == account.email then return _("You") end
        if short and (user.first_name or "") ~= "" then return user.first_name end
        local name = ((user.first_name or "") .. " " .. (user.last_name or "")):gsub("^%s+", ""):gsub("%s+$", "")
        if name ~= "" then return name end
        if user.email then return user.email end
    end
    return _("Someone")
end

--- Whether the user wrote a message.
function Overleaf:isOwn(message)
    local account = self:read("account")
    return message.own or (type(message.user) == "table" and message.user.email ~= nil
        and account ~= nil and message.user.email == account.email)
end

--- Puts a thread's messages on the highlight that shows it, for
-- showImported(); on a collaborator's comment also as its note.
function Overleaf:setMessages(item, messages)
    local lines, kept = {}, {}
    for _i, message in ipairs(messages) do
        local author = self:authorName(message)
        table.insert(lines, author .. ": " .. message.content)
        table.insert(kept, { user = { first_name = author }, content = message.content, timestamp = message.timestamp,
            id = message.id, own = self:isOwn(message) or nil })
    end
    if item.overleaf_imported then item.note = table.concat(lines, "\n") end
    item.overleaf_messages = kept
end

--- Puts Overleaf's open comments on a PDF as highlights, so that it shows
-- exactly those: ones shown before that are no longer open are taken off. The
-- user's own comments come back as their own notes, which they can edit.
-- Comments without a place in this PDF are left out.
-- @param list what loadComments() returned for this PDF
-- @return number of comments shown, number not found, number whose text was
--   deleted on Overleaf
function Overleaf:placeComments(notes, list)
    local account = self:read("account")
    local open, own, old = {}, {}, {}
    for _i, comment in ipairs(list) do open[comment.thread_id] = true end
    for _i, item in ipairs(notes.annotations) do
        if item.overleaf_thread then
            if not item.overleaf_imported and (open[item.overleaf_thread] or Notes.isPending(item)) then
                own[item.overleaf_thread] = item -- made on this PDF: the place is right
            else
                table.insert(old, item)
            end
        end
    end
    for _i, item in ipairs(old) do notes.remove(item) end

    local added, shown, missed, deleted = {}, 0, 0, 0
    for _i, comment in ipairs(list) do
        local messages = comment.thread.messages
        if own[comment.thread_id] then
            self:setMessages(own[comment.thread_id], messages) -- maybe with replies
            shown = shown + 1
        elseif comment.page and comment.rects[1] then
            local page, rects = comment.page, comment.rects
            local first, last = rects[1], rects[#rects]
            local author = type(messages[1].user) == "table" and messages[1].user.email
            local mine = account and account.email and author == account.email
            local item = {
                page = page,
                pos0 = { page = page, x = first.x + 1, y = first.y + first.h / 2, zoom = 1, rotation = 0 },
                pos1 = { page = page, x = last.x + last.w - 1, y = last.y + last.h / 2, zoom = 1, rotation = 0 },
                pboxes = rects,
                text = comment.text or comment.quoted,
                drawer = G_reader_settings:readSetting("highlight_drawing_style") or "lighten",
                datetime = os.date("%Y-%m-%d %H:%M:%S"),
                overleaf_sent = os.time(), -- never send it back
                overleaf_thread = comment.thread_id,
                overleaf_doc = comment.doc_id,
                overleaf_approximate = comment.approximate,
            }
            if mine then
                -- Without the line Feedback:comment() may have put in front.
                item.note = select(2, Notes.splitComment(messages[1].content))
                item.overleaf_sent_note = item.note
            else
                item.overleaf_imported = true
            end
            self:setMessages(item, messages)
            notes.add(item)
            table.insert(added, item)
            shown = shown + 1
        elseif comment.quoted == "" then
            deleted = deleted + 1
        else
            missed = missed + 1
        end
    end
    added.nb_notes_added = #added -- removing them later counts them down
    notes.save(added)
    return shown, missed, deleted
end

--- Finds comments in a PDF, see Comments.locate().
-- @param compiled optional { build, clsi_server } of this PDF, to ask Overleaf
--   about comments that searching does not find
-- @return true, or nil when the user stopped it
function Overleaf:locateComments(session, project_id, list, document, compiled)
    local show, close = self:stoppableProgress()
    local done = Comments.locate(list, {
        pages = document:getPageCount(),
        words = function(page) return pageWords(document, page) end,
    }, compiled and function(comment)
        return session:sourceToPdf(project_id, comment.file, comment.line, comment.column, compiled)
    end, function(step, total)
        return show(T(_("Finding comment %1 of %2 in the PDF…"), step, total))
    end)
    close()
    return done
end

--- Comments.load() with a Stop button.
-- @return list, or nil + message ("cancelled" when stopped)
function Overleaf:fetchComments(session, project_id)
    return self:runStoppable(session, _("Getting comments…"), function(own, report)
        return Comments.load(own, project_id, function(step, total)
            report(T(_("Getting comments: file %1 of %2…"), step, total))
        end)
    end)
end

--- Loads a project's open comments inside runOnline(), telling the user
-- when that fails.
-- @param document optional: the PDF to find them in; compiled: see locateComments()
-- @param retry function() trying the whole job again
-- @return list of comments, settings key of the session -- or nil
function Overleaf:loadComments(project_id, document, compiled, retry)
    local session, key, link = self:projectSession(project_id, retry)
    if not session then return end
    local message = link and _("Overleaf shows comments only to collaborators, not through a view-only sharing link.")
        or _("Could not load comments: %1")
    local list = self:try(session, key, message, function()
        local loaded, err = self:fetchComments(session, project_id)
        if loaded and document and not self:locateComments(session, project_id, loaded, document, compiled) then
            return nil, "cancelled"
        end
        return loaded, err
    end, { retry = not link and retry or nil })
    Trapper:clear()
    return list, key
end

--- Fetches the project's comments now and shows them on its PDF.
function Overleaf:getComments(project_id)
    local record = (self:read("projects") or {})[project_id]
    if not record or not record.file then return end
    self:runOnline(function(progress)
        progress(_("Getting comments…"))
        local open = self.ui.document and self.ui.document.file == record.file
        local document = open and self.ui.document or require("document/documentregistry"):openDocument(record.file)
        if not document then return end
        local list = self:loadComments(project_id, document,
            record.build and { build = record.build, clsi_server = record.clsi_server },
            function() self:getComments(project_id) end)
        if not open then document:close() end -- also tells the registry
        if not list then return end
        local shown, missed, deleted = self:placeComments(self:notesOf(record.file), list)
        if #list == 0 then
            notify(_("This project has no open comments."))
            return
        end
        -- The rest can be seen on the page; this helps when it has none.
        if shown > 0 then
            Notification:notify(T(N_("Imported 1 comment.", "Imported %1 comments.", shown), shown), Notification.SOURCE_ALWAYS_SHOW)
        end
        local lines = {}
        if deleted > 0 then
            table.insert(lines, T(N_("1 comment is on text that has been deleted on Overleaf.",
                "%1 comments are on text that has been deleted on Overleaf.", deleted), deleted))
        end
        if missed > 0 then
            table.insert(lines, T(N_("1 comment is on text that was not found in this PDF.",
                "%1 comments are on text that was not found in this PDF.", missed), missed))
        end
        if #lines > 0 then
            table.insert(lines, N_("You can read it under Comments → List comments.",
                "You can read them under Comments → List comments.", deleted + missed))
            notify(table.concat(lines, "\n\n"))
        end
    end)
end

function Overleaf:showComments(project_id)
    local record = (self:read("projects") or {})[project_id]
    self:runOnline(function(progress)
        progress(_("Getting comments…"))
        -- Page numbers only when that PDF is the one open.
        local open = record and self.ui.document and self.ui.document.file == record.file
        local list, key = self:loadComments(project_id, open and self.ui.document or nil, nil,
            function() self:showComments(project_id) end)
        if not list then return end
        if #list == 0 then
            notify(_("This project has no open comments."))
            return
        end

        -- Importing may have asked Overleaf about those that are not found.
        local places = {}
        for _i, item in ipairs(open and self.ui.annotation.annotations or {}) do
            if item.overleaf_thread then places[item.overleaf_thread] = item end
        end
        for _i, comment in ipairs(list) do
            local item = not comment.page and places[comment.thread_id]
            if item then
                comment.page, comment.rects, comment.approximate = item.page, item.pboxes or {}, item.overleaf_approximate
            end
            comment.not_found = open and not comment.page and comment.quoted ~= ""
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
        local function line(message)
            return self:authorName(message, true) .. ": " .. message.content:gsub("%s+", " ")
        end
        for _i, comment in ipairs(list) do
            local first = comment.thread.messages[1]
            local own = places[comment.thread_id]
            comment.on_edited = function()
                for _j, item in ipairs(items) do
                    if item.comment == comment then item.text = line(comment.thread.messages[1]) end
                end
                menu:switchItemTable(title(), items, -1)
            end
            if own and not own.overleaf_imported then
                comment.edit = not own.overleaf_replacement and function()
                    self:editNote(own, function(text)
                        first.content = Notes.splitComment(first.content) .. text
                        comment.on_edited()
                    end)
                end
            end
            table.insert(items, {
                comment = comment,
                text = line(first),
                mandatory = comment.page and T(_("p. %1"), comment.page)
                    or comment.quoted == "" and _("text deleted on Overleaf")
                    or comment.not_found and _("not found in PDF") or nil,
                callback = function()
                    self:showThread(project_id, comment, key == "account", menu, removeFromList)
                end,
            })
        end
        menu = showMenu(title(), items)
    end)
end

--- Whether a message of a thread can be edited here: the user's own ones. The
-- first one may be a note on this device (comment.edit), or a suggested edit
-- that became a comment (comment.edit = false).
function Overleaf:isEditable(comment, i)
    if i == 1 and comment.edit ~= nil then return comment.edit and true or false end
    local message = comment.thread.messages[i]
    return message.id ~= nil and self:isOwn(message)
end

--- Asks for the text of a message. The dialog stays until close() is called,
-- so the text is not lost when it cannot be sent.
-- @param on_send function(text, close)
local function writeMessage(title, text, send_label, on_send)
    local dialog
    local function close() UIManager:close(dialog) end
    dialog = InputDialog:new{
        title = title,
        input = text,
        allow_newline = true,
        text_height = Widgets.commentHeight(text),
        buttons = { {
            { text = _("Cancel"), id = "close", callback = close },
            {
                text = send_label,
                callback = function()
                    local new = dialog:getInputText()
                    if not new:match("%S") or new == text then return close() end
                    dialog:onCloseKeyboard()
                    on_send(new, close)
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--- Changes a message the user wrote, directly on Overleaf. When it was changed
-- there too, it is not replaced before the user knows.
-- @param on_saved function(), after changing message.content too
function Overleaf:editOnOverleaf(project_id, thread_id, message, on_saved)
    local known = message.content
    local _prefix, text = Notes.splitComment(known)
    writeMessage(_("Edit comment"), text, _("Save"), function(new, close)
        self:runOnline(function(progress)
            progress(_("Changing the comment…"))
            local content
            local done = self:try(self:accountSession(), "account", _("Could not change the comment: %1"), function(session)
                local threads, err = session:threads(project_id)
                if not threads then return nil, err end
                local current
                for _i, other in ipairs(threads[thread_id] and threads[thread_id].messages or {}) do
                    if other.id == message.id then current = other.content end
                end
                if not current then return nil, _("the comment is no longer on Overleaf") end
                local prefix, theirs = Notes.splitComment(current)
                content = prefix .. new
                if current ~= known and current ~= content then
                    known = current
                    return nil, T(_("it was changed on Overleaf too, to “%1”. Save again to replace that with yours"), theirs)
                end
                return session:editMessage(project_id, thread_id, message.id, content)
            end)
            if done then
                Trapper:clear()
                close()
                message.content = content
                on_saved()
            end
        end)
    end)
end

--- Turns to the page of a comment and marks the commented text.
function Overleaf:showCommentInPdf(comment)
    self.ui:handleEvent(Event:new("GotoPage", comment.page))
    self.ui.view.highlight.temp[comment.page] = comment.rects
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
        if item.overleaf_thread == thread_id then
            change(item, notes)
            notes.save()
            return
        end
    end
end

--- Shows the thread when a comment that is on Overleaf is tapped on the PDF,
-- instead of KOReader's note window, to reply or resolve from there; and lets
-- the user change a note or suggested edit that is not. KOReader has no
-- hook for this, so its function is wrapped; without that function (it was
-- renamed before), tapping shows the normal note window.
function Overleaf:addThreadOnTap()
    local highlight = self.ui.highlight
    for _i, name in ipairs({ "showHighlightNoteOrDialog", "onShowHighlightNoteOrDialog" }) do
        local original = highlight[name]
        if type(original) == "function" then
            highlight[name] = function(this, index, ...)
                local item = self.ui.annotation and self.ui.annotation.annotations[index]
                local project_id = item and self:currentProject()
                if item and not item.overleaf_sent and not self:commentProject() then
                    return original(this, index, ...) -- KOReader's own note
                elseif project_id and item.overleaf_replacement and not item.overleaf_sent then
                    self:editSuggestion(nil, item.text, item.overleaf_source, nil, item)
                    return true
                elseif project_id and item.overleaf_thread then
                    self:showImported(project_id, item)
                    return true
                elseif project_id and item.overleaf_replacement then
                    self:showSentSuggestion(item)
                    return true
                elseif project_id and Notes.isNote(item) then
                    self:editNote(item)
                    return true
                end
                return original(this, index, ...)
            end
            return
        end
    end
    logger.info("Overleaf: cannot show threads on tap in this version of KOReader")
end

--- Shows the thread of a comment on the open PDF as last known, and again
-- when Overleaf turns out to have replies. That asks for the threads only, so
-- it does not take longer in a project with many comments on many pages.
function Overleaf:showImported(project_id, item)
    local own = not item.overleaf_imported
    local function current()
        local messages = {}
        for i, message in ipairs(item.overleaf_messages or {}) do messages[i] = message end
        if #messages == 0 or (own and Notes.isPending(item)) then
            messages[1] = { user = { first_name = own and _("You") or _("Comment") }, content = item.note or "",
                timestamp = (item.overleaf_sent or 0) * 1000 }
        end
        local edit
        if own then edit = not item.overleaf_replacement and function() self:editNote(item) end end
        return {
            quoted = item.text,
            thread = { messages = messages },
            thread_id = item.overleaf_thread,
            doc_id = item.overleaf_doc,
            resolved = item.overleaf_resolved,
            approximate = item.overleaf_approximate,
            rough = item.overleaf_rough,
            edit = edit,
        }
    end
    local can_write = self:read("account") ~= nil
    local shown = current()
    self:showThread(project_id, shown, can_write)
    if not self:canSend() or self.busy or not NetworkMgr:isConnected() then return end

    local thread_id = item.overleaf_thread
    self:inSubprocess(function(session)
        local threads, err = session:threads(project_id)
        if not threads then return nil, err end
        local thread = threads[thread_id]
        if not thread or not thread.messages then return { gone = true } end
        local messages = {}
        for _i, message in ipairs(thread.messages) do
            table.insert(messages, { user = { first_name = self:authorName(message) },
                content = message.content, timestamp = message.timestamp, id = message.id, own = self:isOwn(message) })
        end
        return { messages = messages, resolved = thread.resolved and true or false }
    end, function(answer)
        if not answer or shown.used then return end -- being answered or resolved
        local before = #(item.overleaf_messages or {})
        local changed = (item.overleaf_resolved == true) ~= (answer.gone or answer.resolved or false)
        if answer.messages then
            for i, message in ipairs(answer.messages) do
                local known = item.overleaf_messages and item.overleaf_messages[i]
                if not known or known.content ~= message.content or known.id ~= message.id then changed = true end
            end
            if before ~= #answer.messages then changed = true end
            self:setMessages(item, answer.messages)
        end
        item.overleaf_resolved = (answer.gone or answer.resolved) and true or nil
        if changed and shown.viewer then
            UIManager:close(shown.viewer)
            shown = current()
            self:showThread(project_id, shown, can_write)
        end
    end)
end

--- Resolves a thread; notes sent by older versions lack the document it is in.
local function resolveThread(session, project_id, thread_id, doc_id)
    if not doc_id then
        local ranges, err = session:ranges(project_id)
        if not ranges then return nil, err end
        for _i, doc in ipairs(ranges) do
            for _j, comment in ipairs(doc.ranges and doc.ranges.comments or {}) do
                if comment.op and comment.op.t == thread_id then doc_id = doc.id end
            end
        end
        if not doc_id then return nil, _("the comment is no longer on Overleaf") end
    end
    return session:resolveThread(project_id, doc_id, thread_id)
end

--- The user removed a highlight, or only its note, that is on Overleaf too:
-- asks what to do with it there. Several removed together are asked about once.
-- @param highlight_stays true when only the note was removed
function Overleaf:onNoteDeleted(item, highlight_stays)
    local project_id = item.overleaf_sent and self:currentProject()
    if not project_id then return end
    if item.overleaf_thread and not item.overleaf_resolved then
        local first = self.deleted == nil
        self.deleted = self.deleted or {}
        table.insert(self.deleted, { thread_id = item.overleaf_thread, doc_id = item.overleaf_doc })
        if first then
            UIManager:nextTick(function()
                local deleted = self.deleted
                self.deleted = nil
                self:askToResolve(project_id, deleted)
            end)
        end
    elseif item.overleaf_replacement then
        notify(_("Removed here only. The suggested edit is still on Overleaf."), 3)
    end
    if highlight_stays then
        -- Now a plain highlight; a new note on it is a new comment.
        for key in pairs(item) do
            if type(key) == "string" and key:find("^overleaf_") then item[key] = nil end
        end
    end
end

function Overleaf:askToResolve(project_id, deleted)
    local count = #deleted
    local function resolve()
        self:runOnline(function(progress)
            progress(_("Resolving…"))
            local done = self:try(self:accountSession(), "account", _("Could not resolve on Overleaf: %1"), function(session)
                while deleted[1] do
                    local ok, err = resolveThread(session, project_id, deleted[1].thread_id, deleted[1].doc_id)
                    if not ok then return nil, err end
                    table.remove(deleted, 1)
                end
                return true
            end, { retry = resolve })
            if done then Trapper:clear() end
        end)
    end
    if not self:canSend() or not NetworkMgr:isConnected() then
        notify(N_("Removed here only. The comment is still on Overleaf.",
            "Removed here only. The comments are still on Overleaf.", count), 3)
        return
    end
    UIManager:show(ConfirmBox:new{
        text = T(N_("Removed from this PDF. Resolve the comment on Overleaf too?\n\nIt then disappears from the open comments, for your collaborators too.",
            "Removed from this PDF. Resolve the %1 comments on Overleaf too?\n\nThey then disappear from the open comments, for your collaborators too.", count), count),
        ok_text = _("Resolve"),
        cancel_text = _("Only remove here"),
        ok_callback = resolve,
    })
end

--- @param list_menu optional: the list the comment was opened from
-- @param on_resolved optional function(comment)
-- @param position optional: how far down to start, from 0 to 1
function Overleaf:showThread(project_id, comment, can_write, list_menu, on_resolved, position)
    local thread = comment.thread
    local parts = {}
    for i, message in ipairs(thread.messages) do
        local can_edit = can_write and not comment.resolved and self:isEditable(comment, i)
        table.insert(parts, Widgets.section("<b>" .. Widgets.html(self:authorName(message)) .. "</b> · "
            .. Widgets.html(when((message.timestamp or 0) / 1000))
            .. (can_edit and " · <b>" .. Widgets.html(_("Edit")) .. "</b>" or ""),
            Widgets.html(message.content), can_edit and "edit:" .. i))
    end
    local function remark(text)
        table.insert(parts, Widgets.remark(text))
    end

    if comment.quoted == "" then
        remark(_("The text this comment is on has been deleted on Overleaf."))
    end
    if comment.approximate then
        remark(_("These words were not found in this PDF. The highlight is about where they belong."))
    end
    if comment.not_found then
        remark(_("These words were not found in your PDF. They may have been changed or deleted, or be newer than your PDF."))
    end
    if comment.rough then
        remark(_("Your passage could not be placed exactly in the LaTeX source, so on Overleaf this is attached to the closest match or the whole line."))
    end
    if comment.resolved then
        remark(_("This comment was resolved on Overleaf."))
    end

    local viewer
    local function act(label, message, action, on_success)
        self:runOnline(function(progress)
            progress(label)
            if self:try(self:accountSession(), "account", message, action) then
                Trapper:clear()
                UIManager:close(viewer)
                on_success()
            end
        end)
    end
    local function reply()
        comment.used = true
        local tried, messages_now
        --- Sends the reply, unless an earlier try did arrive after all.
        local function post(session, text)
            if tried then
                local threads, err = session:threads(project_id)
                if not threads then return nil, err end
                local messages = threads[comment.thread_id] and threads[comment.thread_id].messages or {}
                for i = #thread.messages + 1, #messages do
                    if messages[i].content == text then return true end
                end
            end
            tried = true
            local ok, err = session:postMessage(project_id, comment.thread_id, text)
            if not ok then return nil, err end
            -- To know the reply's id, which editing it needs.
            local threads = session:threads(project_id)
            local messages = threads and threads[comment.thread_id] and threads[comment.thread_id].messages or {}
            for _i, message in ipairs(messages) do
                if message.content == text then messages_now = messages end
            end
            return true
        end
        writeMessage(_("Reply"), nil, _("Send"), function(text, close)
            act(_("Sending reply…"), _("Could not send the reply: %1"), function(session)
                return post(session, text)
            end, function()
                close()
                if messages_now then
                    -- The user's own note may have changes that are not sent yet.
                    if comment.edit then messages_now[1] = thread.messages[1] end
                    thread.messages = messages_now
                else
                    table.insert(thread.messages,
                        { user = { first_name = _("You") }, content = text, timestamp = os.time() * 1000 })
                end
                self:changeImported(project_id, comment.thread_id, function(item)
                    self:setMessages(item, thread.messages)
                end)
                self:showThread(project_id, comment, can_write, list_menu, on_resolved, 1)
            end)
        end)
    end
    local function resolve()
        comment.used = true
        UIManager:show(ConfirmBox:new{
            text = _("Resolve this comment on Overleaf? It then disappears from the open comments, for your collaborators too."),
            ok_text = _("Resolve"),
            ok_callback = function()
                act(_("Resolving…"), _("Could not resolve the comment: %1"), function(session)
                    return resolveThread(session, project_id, comment.thread_id, comment.doc_id)
                end, function()
                    self:changeImported(project_id, comment.thread_id, function(item, notes) notes.remove(item) end)
                    if on_resolved then on_resolved(comment) end
                end)
            end,
        })
    end

    local function edit(link)
        local i = tonumber(link:match("^edit:(%d+)$"))
        if not i then return end
        comment.used = true
        if i == 1 and comment.edit then
            UIManager:close(viewer)
            comment.edit()
            return
        end
        self:editOnOverleaf(project_id, comment.thread_id, thread.messages[i], function()
            local box = viewer.scroll_widget.htmlbox_widget
            local middle = (box.page_number - 0.5) / box.page_count -- of the page now shown
            UIManager:close(viewer)
            self:changeImported(project_id, comment.thread_id, function(item) self:setMessages(item, thread.messages) end)
            if comment.on_edited then comment.on_edited() end
            self:showThread(project_id, comment, can_write, list_menu, on_resolved, middle)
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
        table.insert(row, { text = _("Reply"), callback = reply })
        if not comment.resolved then
            table.insert(row, { text = _("Resolve"), callback = resolve })
        end
    end
    table.insert(row, { text = _("Close"), callback = function() UIManager:close(viewer) end })

    viewer = Widgets.textWindow(comment.quoted == "" and _("Comment") or "“" .. Widgets.shorten(comment.quoted, 100) .. "”",
        parts, { row }, edit)
    comment.viewer = viewer
    local on_close_widget = viewer.onCloseWidget
    viewer.onCloseWidget = function(...)
        comment.viewer = nil
        if on_close_widget then return on_close_widget(...) end
    end
    UIManager:show(viewer)
    if position and viewer.scroll_widget then viewer.scroll_widget:scrollToRatio(position) end
end

return Overleaf
