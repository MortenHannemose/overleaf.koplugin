--[[--
Turns notes made on the PDF into Overleaf comments and suggested edits.

Each note is handled on its own: fetch the current text of the source file,
find the highlighted passage in it, and send one change. Fetching fresh text
every time keeps positions right even while collaborators are typing.

No dependency on KOReader's UI.
]]

local Anchor = require("ol/anchor")
local Realtime = require("ol/realtime")
local util = require("ol/util")

local Feedback = {}
Feedback.__index = Feedback

Feedback.NOT_FOUND = "could not find this passage in the LaTeX source"
Feedback.NO_WORDS = "only the line of this passage is known"
Feedback.UNCLEAR = "the same words are there more than once"

--- @param session a logged-in Session, or any session when `read_only`
-- @param read_only only locate passages (see where()); works with sharing links
-- @param included optional: what the PDF was made from, see Realtime:docs().
--   Passages are not looked for in other files, unless `all_files` is set.
function Feedback:open(session, project_id, read_only, included)
    local channel, err = Realtime:connect(session, project_id)
    if not channel then return nil, err end
    if not read_only and not channel:canComment() then
        channel:close()
        return nil, "your access to this project is read-only, so comments cannot be added"
    end
    local o = setmetatable({}, self)
    o.session = session
    o.project_id = project_id
    o.channel = channel
    o.docs = channel:docs(included)
    o.texts = {} -- by document id: its text when last read, see findIn()
    return o
end

--- Overleaf closes the channel when it refuses a change; the next note needs
-- a new one.
-- @return true, or nil + message
function Feedback:reopen()
    if not self.channel.closed then return true end
    local channel, err = Realtime:connect(self.session, self.project_id)
    if not channel then return nil, err end
    self.channel = channel
    return true
end

--- Looks for what comment() or replace() did with this id, when it is not
-- known whether that reached Overleaf.
-- @return { kind = "tracked"|"comment", thread, doc, note = the comment's text },
--   as they do; { posted = text } when only the message did; {} for nothing;
--   or nil + message
function Feedback:findSent(id)
    local ok, err = self:reopen()
    if not ok then return nil, err end
    local ids = {}
    for i, doc in ipairs(self.docs) do ids[i] = doc.id end
    local joined, threads
    joined, err = self.channel:joinDocs(ids)
    if not joined then return nil, err end
    threads, err = self.session:threads(self.project_id)
    if not threads then return nil, err end
    local message = threads[id] and threads[id].messages and threads[id].messages[1]
    for i, doc in ipairs(joined) do
        for _, comment in ipairs(doc.ranges.comments or {}) do
            if comment.op and comment.op.t == id then
                return { kind = "comment", thread = id, doc = ids[i], note = message and message.content }
            end
        end
        for _, change in ipairs(doc.ranges.changes or {}) do
            if tostring(change.id):sub(1, 18) == id:sub(1, 18) then return { kind = "tracked", doc = ids[i] } end
        end
    end
    return { posted = message and message.content }
end

function Feedback:close()
    self.channel:close()
end

--- Finds the project document a SyncTeX file name refers to.
function Feedback:docByPath(path)
    path = path:gsub("^%./", ""):gsub("^/compile/", "")
    for _, doc in ipairs(self.docs) do
        if doc.path == path then return doc end
    end
end

--- Reads the current text of a document.
function Feedback:join(doc)
    local joined, err = self.channel:joinDoc(doc.id)
    if joined then self.texts[doc.id] = joined.text end
    return joined, err
end

--- Finds the selection in one document. The text read before tells whether it
-- is there at all, so that a passage that is nowhere does not cost reading
-- every file again; the place comes from the current text.
-- @return joined document, match -- or nil (+ message on a network error)
function Feedback:findIn(doc, selection, line, context)
    local known = self.texts[doc.id]
    if known and not Anchor.find(known, selection, line, context) then return nil end
    local joined, err = self:join(doc)
    if not joined then return nil, err end
    local match = Anchor.find(joined.text, selection, line, context)
    if match then return joined, match end
end

--- Whether a passage from the PDF can be in a document.
function Feedback:mayHold(doc)
    return doc.path:match("%.tex$") and (self.all_files or not doc.left_out)
end

--- Finds the only place in the project where the selection can be; or where
-- the words around it fit clearly better than anywhere else.
-- @return doc, joined document, match -- or nil (+ message on a network error)
function Feedback:locateUnique(selection, context)
    local doc, joined, match
    local second = -math.huge -- the next best score
    for _, other in ipairs(self.docs) do
        if self:mayHold(other) then
            local found, result = self:findIn(other, selection, nil, context)
            if not found and result then return nil, result end
            if found then
                if not context and (doc or not result.unique) then return nil end
                if not doc or result.score > match.score then
                    second = doc and match.score or second
                    doc, joined, match = other, found, result
                else
                    second = math.max(second, result.score)
                end
            end
        end
    end
    -- By the same margin as in Anchor.find().
    if doc and match.unique and not match.ambiguous and match.score > second + 1 then return doc, joined, match end
end

--- Works out which file holds the selection and where.
-- Tries the hinted file first, then every LaTeX file in the project.
-- @param hint optional { file = , line = } from SyncTeX, or { later = function }
--   when getting that is slow: it is called only if the text alone does not
--   say where the passage is
--   (it returns the location, nil, or nil + why this has to wait)
-- @param context optional words around the selection, see Anchor.find()
-- @return doc, joined document, match -- or nil + message
function Feedback:locate(selection, hint, context)
    if not hint or hint.later then
        local doc, joined, match = self:locateUnique(selection, context)
        if doc or joined then return doc, joined, match end
        if hint then
            local err
            hint, err = hint.later()
            if err then return nil, err end
        end
    end

    local hinted, hinted_joined = hint and self:docByPath(hint.file), nil
    if hinted then
        local err
        hinted_joined, err = self:join(hinted)
        if not hinted_joined then return nil, err end
        local match = Anchor.find(hinted_joined.text, selection, hint.line, context)
        if match then
            match.hinted = true
            return hinted, hinted_joined, match
        end
    end
    for _, doc in ipairs(self.docs) do
        if doc ~= hinted and self:mayHold(doc) then
            local joined, match = self:findIn(doc, selection, nil, context)
            if joined then
                match.hinted = hint ~= nil
                -- Without a hint, see locateUnique(). When the hint is a file that
                -- is not in the project, the text is from the reference list.
                match.ambiguous = match.ambiguous or not hinted
                return doc, joined, match
            end
            if match then return nil, match end -- a network error
        end
    end

    -- Text not found anywhere: fall back to the whole SyncTeX line.
    if hinted_joined then
        local match = Anchor.line(hinted_joined.text, hint.line)
        if match then
            match.line_only = true
            return hinted, hinted_joined, match
        end
    end
    return nil, Feedback.NOT_FOUND
end

--- How well locate() placed a passage: "exact", "approximate" or "line".
local function placement(match)
    return match.line_only and "line" or (match.exact and not match.ambiguous and "exact" or "approximate")
end

-- How much of the source on each side of a passage is kept to recognize it by,
-- and how much of that has to be there still.
local AROUND, ENOUGH = 40, 15

--- How many characters two texts have in common, counted from their ends
-- (step -1) or their beginnings (step 1).
local function common(a, b, step)
    local n = 0
    while n < #a and n < #b do
        local i, j = step == 1 and n + 1 or #a - n, step == 1 and n + 1 or #b - n
        if a:byte(i) ~= b:byte(j) then break end
        n = n + 1
    end
    return n
end

--- The LaTeX source of a passage, so a suggested edit can be made on the
-- source itself instead of on the text shown in the PDF.
-- @return { file = path, line = 1-based, text = source text, before, after =
--   the source around it } or nil + message
function Feedback:source(selection, hint, context)
    local doc, joined, match = self:locate(selection, hint, context)
    if not doc then return nil, joined end
    if match.line_only then
        return nil, Feedback.NO_WORDS
    elseif match.ambiguous then
        return nil, Feedback.UNCLEAR
    end
    local first, last = Anchor.widen(joined.text, match.first, match.last)
    return { file = doc.path, line = Anchor.lineOf(joined.text, first), text = joined.text:sub(first, last),
        before = joined.text:sub(math.max(first - AROUND, 1), first - 1), after = joined.text:sub(last + 1, last + AROUND) }
end

--- Finds what source() returned in the current text of its file: the
-- occurrence with the same source around it, and of equal ones the nearest to
-- the line it was on. When the source around it has changed too much to be
-- sure, there is none.
-- @return doc, joined document, match -- or nil (+ message on a network error)
function Feedback:locateSource(source)
    local doc = self:docByPath(source.file)
    if not doc then return nil end
    local joined, err = self.channel:joinDoc(doc.id)
    if not joined then return nil, err end
    local source_before, source_after = source.before or "", source.after or ""
    local best, best_score, best_distance, tied
    local from = 1
    while true do
        local first, last = joined.text:find(source.text, from, true)
        if not first then break end
        local distance = math.abs(Anchor.lineOf(joined.text, first) - source.line)
        local before = common(source_before, joined.text:sub(math.max(first - AROUND, 1), first - 1), -1)
        local after = common(source_after, joined.text:sub(last + 1, last + AROUND), 1)
        local score = before + after
        local sure = before >= math.min(ENOUGH, math.max(#source_before, 1))
            or after >= math.min(ENOUGH, math.max(#source_after, 1))
        if sure and (not best or score > best_score or score == best_score and distance < best_distance) then
            best, best_score, best_distance = { first = first, last = last, exact = true, unique = true }, score, distance
            tied = false
        elseif sure and score == best_score and distance == best_distance then
            tied = true
        end
        from = first + 1
    end
    if not best or tied then return nil end
    return doc, joined, best
end

--- Adds a comment on the passage.
-- @param selection text highlighted in the PDF
-- @param note the comment
-- @param hint optional, see locate()
-- @param id optional: for the thread, from util.newObjectId(), see findSent()
-- @param posted optional: true when that thread already has its message
-- @return { thread = id, file = path, placement = "exact"|"approximate"|"line" } or nil + message
function Feedback:comment(selection, note, hint, context, id, posted)
    local ok, reopen_err = self:reopen()
    if not ok then return nil, reopen_err end
    local doc, joined, match = self:locate(selection, hint, context)
    if not doc then return nil, joined end

    local content = note
    if match.line_only then
        -- The comment sits on the right line but not on the exact words,
        -- so say which words were meant.
        content = "[On: \"" .. Anchor.cleanSelection(selection) .. "\"]\n" .. note
    elseif match.ambiguous then
        -- These words are there more than once: say between which others.
        local around = context and (context.before or "") .. " " .. selection .. " " .. (context.after or "")
        content = "[On: \"" .. Anchor.cleanSelection(around or selection) .. "\"]\n" .. note
    end

    local thread_id, err = self:attach(doc, joined, match.first, match.last, content, id, posted)
    if not thread_id then return nil, err end
    return {
        thread = thread_id,
        doc = doc.id,
        file = doc.path,
        placement = placement(match),
    }
end

--- Starts a comment thread on a byte range of a document.
-- @return the thread's id, or nil + message
function Feedback:attach(doc, joined, first, last, content, id, posted)
    local thread_id = id or util.newObjectId()
    local ok, err = posted, nil
    if not posted then ok, err = self.session:postMessage(self.project_id, thread_id, content) end
    if ok then
        ok, err = self.channel:applyUpdate(doc.id, joined.version, { {
            c = joined.text:sub(first, last),
            p = util.byteToUtf16(joined.text, first),
            t = thread_id,
        } })
    end
    if not ok then return nil, err end
    return thread_id
end

--- Escapes what would be a command in LaTeX, in a replacement written without
-- seeing the source. A character that the old text has too is left alone, and
-- so are pairs of $, which someone who knows LaTeX typed.
local function escapeLatex(text, old)
    local _, dollars = text:gsub("%$", "")
    local special = dollars % 2 == 1 and "[%%&#_$]" or dollars == 0 and "[%%&#_]" or "[%%&#]"
    return (text:gsub("()(" .. special .. ")", function(at, c)
        if text:sub(at - 1, at - 1) == "\\" or old:find(c, 1, true) then return nil end
        return "\\" .. c
    end))
end

--- Replaces the passage with new text as a tracked change. When the passage
-- cannot be pinned down exactly, editing is not allowed, or the project has
-- no track changes, the suggestion is left as a comment instead, so the
-- source is never changed without collaborators being able to review it.
-- @param source optional: what source() returned when the suggestion was
--   made; `replacement` is then LaTeX replacing `source.text`
-- @param note optional text to add when it is posted as a comment
-- @param id, posted optional, see comment()
-- @return { kind = "tracked"|"comment", file = path, ... } or nil + message
function Feedback:replace(selection, replacement, hint, note, source, context, id, posted)
    local open, open_err = self:reopen()
    if not open then return nil, open_err end
    id = id or util.newObjectId()
    local reason
    if not self.channel:canEdit() then
        reason = "you can comment on this project but not edit it"
    elseif not self.channel:hasTrackChanges() then
        -- Without track changes, collaborators could not review the edit.
        reason = "this project does not have track changes"
    end

    if not reason then
        local doc, joined, match
        if source then
            doc, joined, match = self:locateSource(source)
        else
            doc, joined, match = self:locate(selection, hint, context)
        end
        if not doc and joined then return nil, joined end -- a network error
        if doc and match.exact and (match.unique or match.hinted) and not match.ambiguous then
            local old = joined.text:sub(match.first, match.last)
            local offset, removed, inserted = Anchor.minimalEdit(old,
                source and replacement or escapeLatex(replacement, old))
            local position = util.byteToUtf16(joined.text, match.first + offset)
            local ops = {}
            if removed ~= "" then
                ops[#ops + 1] = { p = position, d = removed }
            end
            if inserted ~= "" then
                ops[#ops + 1] = { p = position, i = inserted }
            end
            if inserted:find("[\240-\244]") then
                -- It would become two question marks in the file.
                reason = "Overleaf cannot keep emoji in LaTeX files"
            elseif #ops > 0 then
                local ok, err = self.channel:applyUpdate(doc.id, joined.version, ops, id:sub(1, 18))
                if not ok then return nil, err end
                return { kind = "tracked", file = doc.path, doc = doc.id }
            end
            reason = reason or "it changes nothing but spaces"
        end
        reason = reason or source and "the LaTeX source of the passage has changed since"
            or "the passage could not be matched exactly in the source"
    end

    local content = replacement == "" and "Suggested edit: delete this passage."
        or "Suggested replacement: " .. replacement
    if note and note ~= "" then
        content = content .. "\n" .. note
    end
    local result, err = self:comment(selection, content, hint, context, id, posted)
    if not result then return nil, err end
    result.kind = "comment"
    result.reason = reason
    return result
end

return Feedback
