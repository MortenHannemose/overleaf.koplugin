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

--- @param session a logged-in Session, or any session when `read_only`
-- @param read_only only locate passages (see where()); works with sharing links
function Feedback:open(session, project_id, read_only)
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
    o.docs = channel:docs()
    o.texts = {} -- by document id: its text when last read, see findIn()
    return o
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

--- Finds the only place in the project where the selection can be.
-- @return doc, joined document, match -- or nil (+ message on a network error)
function Feedback:locateUnique(selection, context)
    local doc, joined, match
    for _, other in ipairs(self.docs) do
        if other.path:match("%.tex$") then
            local found, result = self:findIn(other, selection, nil, context)
            if not found and result then return nil, result end
            if found then
                if doc or not result.unique then return nil end
                doc, joined, match = other, found, result
            end
        end
    end
    return doc, joined, match
end

--- Works out which file holds the selection and where.
-- Tries the hinted file first, then every LaTeX file in the project.
-- @param hint optional { file = , line = } from SyncTeX, or { later = function }
--   when getting that is slow: it is called only if the text alone does not
--   say where the passage is
-- @param context optional words around the selection, see Anchor.find()
-- @return doc, joined document, match -- or nil + message
function Feedback:locate(selection, hint, context)
    if hint and hint.later then
        local doc, joined, match = self:locateUnique(selection, context)
        if doc or joined then return doc, joined, match end
        hint = hint.later()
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
        if doc ~= hinted and doc.path:match("%.tex$") then
            local joined, match = self:findIn(doc, selection, nil, context)
            if joined then
                match.hinted = hint ~= nil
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
    return match.line_only and "line" or (match.exact and "exact" or "approximate")
end

--- Where a passage is in the source, without changing anything.
-- @return { file = path, line = 1-based, placement = "exact"|"approximate"|"line" } or nil + message
function Feedback:where(selection, hint, context)
    local doc, joined, match = self:locate(selection, hint, context)
    if not doc then return nil, joined end
    return { file = doc.path, line = Anchor.lineOf(joined.text, match.first), placement = placement(match) }
end

--- The LaTeX source of a passage, so a suggested edit can be made on the
-- source itself instead of on the text shown in the PDF.
-- @return { file = path, line = 1-based, text = source text } or nil + message
function Feedback:source(selection, hint, context)
    local doc, joined, match = self:locate(selection, hint, context)
    if not doc then return nil, joined end
    if match.line_only then
        return nil, Feedback.NOT_FOUND
    end
    local first, last = Anchor.widen(joined.text, match.first, match.last)
    return { file = doc.path, line = Anchor.lineOf(joined.text, first), text = joined.text:sub(first, last) }
end

--- Finds what source() returned in the current text of its file: the
-- occurrence nearest the line it was on.
-- @return doc, joined document, match -- or nil (+ message on a network error)
function Feedback:locateSource(source)
    local doc = self:docByPath(source.file)
    if not doc then return nil end
    local joined, err = self.channel:joinDoc(doc.id)
    if not joined then return nil, err end
    local best, best_distance
    local from = 1
    while true do
        local first, last = joined.text:find(source.text, from, true)
        if not first then break end
        local distance = math.abs(Anchor.lineOf(joined.text, first) - source.line)
        if not best or distance < best_distance then
            best, best_distance = { first = first, last = last, exact = true, unique = true }, distance
        end
        from = first + 1
    end
    if not best then
        return nil
    end
    return doc, joined, best
end

--- Adds a comment on the passage.
-- @param selection text highlighted in the PDF
-- @param note the comment
-- @param hint optional, see locate()
-- @return { thread = id, file = path, placement = "exact"|"approximate"|"line" } or nil + message
function Feedback:comment(selection, note, hint, context)
    local doc, joined, match = self:locate(selection, hint, context)
    if not doc then return nil, joined end

    local content = note
    if match.line_only then
        -- The comment sits on the right line but not on the exact words,
        -- so say which words were meant.
        content = "[On: \"" .. Anchor.cleanSelection(selection) .. "\"]\n" .. note
    end

    local thread_id, err = self:attach(doc, joined, match.first, match.last, content)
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
function Feedback:attach(doc, joined, first, last, content)
    local thread_id = util.newObjectId()
    local ok, err = self.session:postMessage(self.project_id, thread_id, content)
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

--- Replaces the passage with new text as a tracked change. When the passage
-- cannot be pinned down exactly, editing is not allowed, or the project has
-- no track changes, the suggestion is left as a comment instead, so the
-- source is never changed without collaborators being able to review it.
-- @param source optional: what source() returned when the suggestion was
--   made; `replacement` is then LaTeX replacing `source.text`
-- @param note optional text to add when it is posted as a comment
-- @return { kind = "tracked"|"comment", file = path, ... } or nil + message;
function Feedback:replace(selection, replacement, hint, note, source, context)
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
            local offset, removed, inserted = Anchor.minimalEdit(old, replacement)
            local position = util.byteToUtf16(joined.text, match.first + offset)
            local ops = {}
            if removed ~= "" then
                ops[#ops + 1] = { p = position, d = removed }
            end
            if inserted ~= "" then
                ops[#ops + 1] = { p = position, i = inserted }
            end
            local ok, err = true, nil
            if #ops > 0 then
                ok, err = self.channel:applyUpdate(doc.id, joined.version, ops, true)
            end
            if not ok then return nil, err end
            return { kind = "tracked", file = doc.path, doc = doc.id }
        end
        reason = source and "the LaTeX source of the passage has changed since"
            or "the passage could not be matched exactly in the source"
    end

    local content = replacement == "" and "Suggested edit: delete this passage."
        or "Suggested replacement: " .. replacement
    if note and note ~= "" then
        content = content .. "\n" .. note
    end
    local result, err = self:comment(selection, content, hint, context)
    if not result then return nil, err end
    result.kind = "comment"
    result.reason = reason
    return result
end

return Feedback
