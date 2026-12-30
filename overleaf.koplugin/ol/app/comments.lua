--[[--
Part of the plugin (see main.lua): showing comments that are on Overleaf.
]]

local NetworkMgr = require("ui/network/manager")
local ConfirmBox = require("ui/widget/confirmbox")
local Event = require("ui/event")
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
local olutil = require("ol/util")

local Widgets = require("ol/app/widgets")
local notify = Widgets.notify
local pageWords = Widgets.pageWords
local showMenu = Widgets.showMenu
local when = Widgets.when

local Overleaf = {}

-- The comments that were just put on a PDF, for showComments():
-- { project_id, list, time }.
local imported
local IMPORTED_FOR = 60 -- seconds

-- Reading existing comments ----------------------------------------------------

--- @param short whether the first name will do
function Overleaf:authorName(message, short)
    if self:isOwn(message) then return _("You") end
    local user = message.user
    if type(user) == "table" then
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
            if self:isOwn(messages[1]) then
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

--- Gets a project's open comments, with a Stop button.
-- @param file optional: the PDF to find them in, see Comments.locate()
-- @param compiled optional { build, clsi_server } of this PDF, to ask Overleaf
--   about comments that searching does not find
-- @param included optional: what this PDF was made from, see Realtime:docs()
-- @return list, or nil + message ("cancelled" when stopped)
function Overleaf:fetchComments(session, project_id, file, compiled, included)
    return self:runStoppable(session, _("Getting comments…"), function(own, report)
        local list, err = Comments.load(own, project_id, function(step, total)
            report(T(_("Getting comments: file %1 of %2…"), step, total))
        end, included)
        if not list or not file then return list, err end
        -- Not through KOReader's registry: that gives the document on the
        -- screen, which reads through the same file handle as this subprocess.
        local document = require("document/pdfdocument"):new{ file = file }
        Comments.locate(list, {
            pages = document:getPageCount(),
            words = function(page) return pageWords(document, page) end,
        }, compiled and function(comment)
            return own:sourceToPdf(project_id, comment.file, comment.line, comment.column, compiled)
        end, function(step, total)
            report(T(_("Finding comment %1 of %2 in the PDF…"), step, total))
        end)
        return list
    end)
end

--- Loads a project's open comments inside runOnline(), telling the user
-- when that fails.
-- @param file, compiled optional, see fetchComments()
-- @param retry function() trying the whole job again
-- @return list of comments, or nil
function Overleaf:loadComments(project_id, file, compiled, retry)
    local session, key, link = self:projectSession(project_id, retry)
    if not session then return end
    local message = link and _("Overleaf shows comments only to collaborators, not through a view-only sharing link.")
        or _("Could not load comments: %1")
    local list = self:try(session, key, message, function()
        return self:fetchComments(session, project_id, file, compiled, file and self:projectRecord(project_id).included)
    end, { retry = not link and retry or nil })
    Trapper:clear()
    return list
end

--- Fetches the project's comments now and shows them on its PDF.
function Overleaf:getComments(project_id)
    local record = self:projectRecord(project_id)
    if not record or not record.file then return end
    self:runOnline(function(progress)
        progress(_("Getting comments…"))
        local list = self:loadComments(project_id, record.file,
            record.build and { build = record.build, clsi_server = record.clsi_server },
            function() self:getComments(project_id) end)
        if not list then return end
        local shown, missed, deleted = self:placeComments(self:notesOf(record.file), list)
        self:keepImported(project_id, list)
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

--- Remembers the comments just put on a project's PDF, so that listing them
-- right after does not get them again.
function Overleaf:keepImported(project_id, list)
    imported = { project_id = project_id, list = list, time = os.time() }
end

--- Something may have changed on Overleaf since keepImported().
function Overleaf:forgetImported()
    imported = nil
end

--- Lists the project's open comments: those just imported, but only once, so
-- that opening the list again always gets what is on Overleaf now.
function Overleaf:showComments(project_id)
    local record = self:projectRecord(project_id)
    -- Page numbers only when that PDF is the one open.
    local open = record and self.ui.document and self.ui.document.file == record.file
    local recent = open and imported
    if recent and recent.project_id == project_id and math.abs(os.time() - recent.time) <= IMPORTED_FOR then
        self:forgetImported()
        self:listComments(project_id, recent.list, open)
        return
    end
    self:runOnline(function(progress)
        progress(_("Getting comments…"))
        local list = self:loadComments(project_id, open and record.file or nil, nil,
            function() self:showComments(project_id) end)
        if list then self:listComments(project_id, list, open) end
    end)
end

--- @param list what loadComments() returned
-- @param open whether the project's PDF is the one open
function Overleaf:listComments(project_id, list, open)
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
        comment.not_found = open and not comment.page and comment.quoted ~= "" and not comment.left_out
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
            -- Without a page, where to find it on Overleaf.
            mandatory = comment.page and T(_("p. %1"), comment.page)
                or T(_("%1, line %2"), comment.file:match("[^/]+$"), comment.line),
            callback = function()
                self:showThread(project_id, comment, self:canComment(project_id), menu, removeFromList)
            end,
        })
    end
    menu = showMenu(title(), items)
end

--- Whether a message of a thread can be edited here: the user's own ones. The
-- first one may be a note on this device (comment.edit), or a suggested edit
-- that became a comment (comment.edit = false).
function Overleaf:isEditable(comment, i)
    if i == 1 and comment.edit ~= nil then return comment.edit and true or false end
    local message = comment.thread.messages[i]
    return message.id ~= nil and self:isOwn(message)
end

--- Changes a message on Overleaf. When it was changed there too, it is not
-- replaced before the user knows.
-- @param message what Session:threads() has for it now, if it is still there
-- @param known the text it had when the user last saw it
-- @param text the new text
-- @return the message's new content -- or nil + message, and the text on
--   Overleaf when that is not the known one
function Overleaf:changeMessage(session, project_id, thread_id, message, known, text)
    if not message then return nil, _("the comment is no longer on Overleaf") end
    local content = message.content or ""
    -- The line Feedback:comment() may have put in front stays.
    local prefix, theirs = Notes.splitComment(content)
    if olutil.trim(theirs) ~= olutil.trim(known) and olutil.trim(theirs) ~= olutil.trim(text) then
        return nil, T(_("it was changed on Overleaf too, to “%1”. If you try again, yours replaces that"), theirs), theirs
    end
    local new = prefix .. text
    if new ~= content then
        local ok, err = session:editMessage(project_id, thread_id, message.id, new)
        if not ok then return nil, err end
    end
    return new
end

--- Lets the user change a message of theirs, directly on Overleaf.
-- @param on_saved function(), after changing message.content too
function Overleaf:editOnOverleaf(project_id, thread_id, message, on_saved)
    local _prefix, known = Notes.splitComment(message.content)
    self:askForComment(_("Edit comment"), known, function(new, close)
        self:runOnline(function(progress)
            progress(_("Changing the comment…"))
            local content = self:try(self:accountSession(), "account", _("Could not change the comment: %1"), function(session)
                local threads, err = session:threads(project_id)
                if not threads then return nil, err end
                local current
                for _i, other in ipairs(threads[thread_id] and threads[thread_id].messages or {}) do
                    if other.id == message.id then current = other end
                end
                local changed, change_err, theirs = self:changeMessage(session, project_id, thread_id, current, known, new)
                known = theirs or known
                return changed, change_err
            end)
            if content then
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
    local record = self:projectRecord(project_id)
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
    local can_write = self:canComment(project_id)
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
                    local ok, err = session:resolveThread(project_id, deleted[1].doc_id, deleted[1].thread_id)
                    if not ok then return nil, err end
                    table.remove(deleted, 1)
                end
                return true
            end, { retry = resolve })
            if done then Trapper:clear() end
        end)
    end
    if not self:canSend(project_id) or not NetworkMgr:isConnected() then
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

--- What a thread's window shows, for Widgets.textWindow(): each message, and
-- remarks about where the comment is.
function Overleaf:threadSections(comment, can_write)
    local parts = {}
    for i, message in ipairs(comment.thread.messages) do
        local can_edit = can_write and not comment.resolved and self:isEditable(comment, i)
        table.insert(parts, Widgets.section("<b>" .. Widgets.html(self:authorName(message)) .. "</b> · "
            .. Widgets.html(when((message.timestamp or 0) / 1000))
            .. (can_edit and " · <b>" .. Widgets.html(_("Edit")) .. "</b>" or ""),
            Widgets.html(message.content), can_edit and "edit:" .. i))
    end
    local function remark(condition, text)
        if condition then table.insert(parts, Widgets.remark(text)) end
    end
    remark(comment.quoted == "", T(_("The text this comment is on has been deleted on Overleaf. It was in %1, line %2."),
        comment.file, comment.line))
    remark(comment.approximate, _("This was not found in the PDF, so the highlight is only approximate."))
    -- The title may be cut off, and there is no highlight to see the words.
    remark(comment.left_out and comment.quoted ~= "", T(_("This is on “%1” in %2, line %3. That file is not part of your PDF."),
        Widgets.shorten(comment.quoted, 300), comment.file, comment.line))
    remark(comment.not_found, T(_("This is on “%1” in %2, line %3, which was not found in your PDF. It may have been changed or commented out, or be newer than your PDF."),
        Widgets.shorten(comment.quoted, 300), comment.file, comment.line))
    remark(comment.rough, _("Your passage could not be placed exactly in the LaTeX source, so on Overleaf this is attached to the closest match or the whole line."))
    remark(comment.resolved, _("This comment was resolved on Overleaf."))
    return parts
end

--- Sends a reply, unless an earlier try did arrive after all.
-- @param tried whether there was one
-- @return the thread's messages now, or {} when these are not known; or nil + message
local function sendReply(session, project_id, comment, text, tried)
    --- The messages, if the reply is among those from number `from` on.
    local function arrived(from)
        local threads, err = session:threads(project_id)
        if not threads then return nil, err end
        local messages = threads[comment.thread_id] and threads[comment.thread_id].messages or {}
        for i = from, #messages do
            if messages[i].content == text then return messages end
        end
        return {}
    end
    if tried then
        local messages, err = arrived(#comment.thread.messages + 1)
        if not messages or messages[1] then return messages, err end
    end
    local ok, err = session:postMessage(project_id, comment.thread_id, text)
    if not ok then return nil, err end
    return arrived(1) or {} -- they have the reply's id, which editing it needs
end

--- Asks for a reply and sends it.
-- @param act, reopen see showThread()
function Overleaf:replyTo(project_id, comment, act, reopen)
    local tried = false
    self:askForComment(_("Reply"), nil, function(text, close)
        act(_("Sending reply…"), _("Could not send the reply: %1"), function(session)
            local again = tried
            tried = true
            return sendReply(session, project_id, comment, text, again)
        end, function(messages)
            close()
            local thread = comment.thread
            if messages[1] then
                -- The user's own note may have changes that are not sent yet.
                if comment.edit then messages[1] = thread.messages[1] end
                thread.messages = messages
            else
                table.insert(thread.messages,
                    { user = { first_name = _("You") }, content = text, timestamp = os.time() * 1000 })
            end
            reopen(1)
        end)
    end, { ok_text = _("Send") })
end

--- Shows a comment with its replies, to answer, change or resolve.
-- @param list_menu optional: the list the comment was opened from
-- @param on_resolved optional function(comment)
-- @param position optional: how far down to start, from 0 to 1
function Overleaf:showThread(project_id, comment, can_write, list_menu, on_resolved, position)
    local viewer
    local function close() UIManager:close(viewer) end
    --- Does something on Overleaf; closes the window and calls on_success(what
    -- action returned) if that worked.
    local function act(label, message, action, on_success)
        self:runOnline(function(progress)
            progress(label)
            local result = self:try(self:accountSession(), "account", message, action)
            if result then
                Trapper:clear()
                close()
                on_success(result)
            end
        end)
    end
    --- Shows the thread anew, after its messages have changed.
    local function reopen(new_position)
        self:changeImported(project_id, comment.thread_id, function(item)
            self:setMessages(item, comment.thread.messages)
        end)
        self:showThread(project_id, comment, can_write, list_menu, on_resolved, new_position)
    end
    local function resolve()
        act(_("Resolving…"), _("Could not resolve the comment: %1"), function(session)
            return session:resolveThread(project_id, comment.doc_id, comment.thread_id)
        end, function()
            self:changeImported(project_id, comment.thread_id, function(item, notes) notes.remove(item) end)
            if on_resolved then on_resolved(comment) end
        end)
    end
    local function edit(link)
        local i = tonumber(link:match("^edit:(%d+)$"))
        if not i then return end
        comment.used = true
        if i == 1 and comment.edit then
            close()
            comment.edit()
            return
        end
        self:editOnOverleaf(project_id, comment.thread_id, comment.thread.messages[i], function()
            local box = viewer.scroll_widget.htmlbox_widget
            local middle = (box.page_number - 0.5) / box.page_count -- of the page now shown
            close()
            if comment.on_edited then comment.on_edited() end
            reopen(middle)
        end)
    end

    local row = {}
    local function button(text, callback) table.insert(row, { text = text, callback = callback }) end
    if comment.page and self.ui.document then
        button(T(_("Show on p. %1"), comment.page), function()
            close()
            if list_menu then UIManager:close(list_menu) end
            self:showCommentInPdf(comment)
        end)
    end
    if can_write then
        button(_("Reply"), function()
            comment.used = true
            self:replyTo(project_id, comment, act, reopen)
        end)
        if not comment.resolved then
            button(_("Resolve"), function()
                comment.used = true
                UIManager:show(ConfirmBox:new{
                    text = _("Resolve this comment on Overleaf? It then disappears from the open comments, for your collaborators too."),
                    ok_text = _("Resolve"),
                    ok_callback = resolve,
                })
            end)
        end
    end
    button(_("Close"), close)

    viewer = Widgets.textWindow(comment.quoted == "" and _("Comment") or "“" .. Widgets.shorten(comment.quoted, 100) .. "”",
        self:threadSections(comment, can_write), { row }, edit)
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
