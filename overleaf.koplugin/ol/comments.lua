--[[--
Collects a project's open comments, with where each one sits in the source,
and finds them in the PDF.

No dependency on KOReader's UI.
]]

local Anchor = require("ol/anchor")
local Realtime = require("ol/realtime")
local util = require("ol/util")

local Comments = {}

--- 1-based line and 0-based UTF-16 column of a UTF-16 offset in `text`.
local function lineAndColumn(text, offset)
    local byte_index = util.skipUtf16(text, 1, offset)
    local line, line_start = 1, 1
    for pos in text:sub(1, byte_index - 1):gmatch("\n()") do
        line = line + 1
        line_start = pos
    end
    return line, util.utf16Length(text, line_start, byte_index - 1)
end
Comments._lineAndColumn = lineAndColumn

--- @param progress optional function(kind, step, total) called before each
--   file is read, with kind "file"; returning false cancels
-- @return list of { thread_id, doc_id, file, line, quoted, thread, passage },
--   sorted by position in the source, or nil + message
function Comments.load(session, project_id, progress)
    progress = progress or function() return true end
    local threads, err = session:threads(project_id)
    if not threads then return nil, err end

    local channel
    channel, err = Realtime:connect(session, project_id)
    if not channel then return nil, err end

    -- Only files with open comments need reading. One request says which;
    -- if it fails, every file is read.
    local docs = channel:docs()
    local ranges = session:ranges(project_id)
    if ranges then
        local has_comments = {}
        for _, doc in ipairs(ranges) do
            for _, comment in ipairs(doc.ranges and doc.ranges.comments or {}) do
                local thread = comment.op and threads[comment.op.t]
                if thread and not thread.resolved then has_comments[doc.id] = true end
            end
        end
        local wanted = {}
        for _, doc in ipairs(docs) do
            if has_comments[doc.id] then wanted[#wanted + 1] = doc end
        end
        docs = wanted
    end

    local list = {}
    for doc_index, doc in ipairs(docs) do
        if not progress("file", doc_index, #docs) then
            channel:close()
            return nil, "cancelled"
        end
        local joined
        joined, err = channel:joinDoc(doc.id)
        if not joined then
            channel:close()
            return nil, err
        end
        for _, comment in ipairs(joined.ranges.comments or {}) do
            local op = comment.op or {}
            local thread = op.t and threads[op.t]
            if thread and not thread.resolved and thread.messages and thread.messages[1] then
                local line, column = lineAndColumn(joined.text, op.p or 0)
                local quoted = util.decodeByteString(op.c or "")
                local first = util.skipUtf16(joined.text, 1, op.p or 0)
                list[#list + 1] = {
                    thread_id = op.t,
                    doc_id = doc.id,
                    doc_index = doc_index,
                    file = doc.path,
                    line = line,
                    column = column,
                    offset = op.p or 0,
                    quoted = quoted,
                    passage = Anchor.passage(joined.text, first, first + #quoted - 1),
                    thread = thread,
                }
            end
        end
    end
    channel:close()

    Comments.sort(list)
    return list
end

--- By position in the PDF as far as known, then in the source.
function Comments.sort(list)
    table.sort(list, function(a, b)
        if a.page and b.page and a.page ~= b.page then return a.page < b.page end
        if (a.page == nil) ~= (b.page == nil) then return a.page ~= nil end
        if a.page and b.page and a.rects[1] and b.rects[1] and a.rects[1].y ~= b.rects[1].y then
            return a.rects[1].y < b.rects[1].y
        end
        if a.doc_index ~= b.doc_index then return a.doc_index < b.doc_index end
        return a.offset < b.offset
    end)
end

--- Finds each comment in a PDF: sets its page, rects and text, and
-- `approximate` when only the place Overleaf gives for its line is known.
-- The PDF is searched first, which needs no network. Comparing with SyncTeX on
-- real papers, that also finds more, and does not take one place for another.
-- @param pdf { pages = number of pages, words = function(page) }
-- @param ask optional function(comment) returning what Session:sourceToPdf()
--   does, for the comments that are not found
-- @param progress optional, as for load(), with kind "comment"
-- @return true, or nil when cancelled
function Comments.locate(list, pdf, ask, progress)
    local words = {}
    local function wordsOn(page)
        words[page] = words[page] or Anchor.wordsOf(pdf.words(page))
        return words[page]
    end
    for index, comment in ipairs(list) do
        if progress and not progress("comment", index, #list) then return nil end
        local page, first, last
        if comment.passage then page, first, last = Anchor.findPassage(comment.passage, pdf.pages, wordsOn) end
        if page then
            comment.page = page
            comment.rects, comment.text = Comments.wordRects(pdf.words(page), first, last)
        elseif ask and comment.quoted ~= "" then
            local rects, code
            page, rects, code = ask(comment)
            if page and page <= pdf.pages then
                comment.page = page
                comment.rects, comment.text = Comments.findOnPage(comment.quoted, pdf.words(page), rects)
                if not comment.rects then comment.rects, comment.approximate = rects, true end
            elseif code then
                ask = nil -- Overleaf has discarded this PDF's compile
            end
        end
    end
    Comments.sort(list)
    return true
end

--- Lowercase words of a passage, with LaTeX commands, braces and
-- punctuation removed.
function Comments.words(text)
    for from, to in pairs({
        ["\239\172\128"] = "ff", ["\239\172\129"] = "fi", ["\239\172\130"] = "fl",
        ["\239\172\131"] = "ffi", ["\239\172\132"] = "ffl",
    }) do
        text = text:gsub(from, to)
    end
    -- Quotes, dashes, minus, ellipsis and the like from the PDF.
    text = text:gsub("\226\128[\144-\191]", " "):gsub("\226\136\146", " ")
    text = text:gsub("\\%a+%*?", " "):gsub("[{}%%~]", " ")
    local words = {}
    for word in text:gmatch("[%w\128-\255]+") do
        words[#words + 1] = word:lower()
    end
    return words
end

--- Finds a commented passage on a PDF page, at or below the rectangles
-- SyncTeX gave (which mark where the source line starts). Only letters and
-- digits are compared, so line-break hyphens, symbols and punctuation do
-- not matter. The start and end of the passage are looked for separately,
-- so a citation or reference near the end, which reads differently in the
-- PDF, does not stop the match either. If that fails, numbers are
-- left out on both sides, for review copies with line numbers in the margin.
-- @param page_words list of { word, x0, y0, x1, y1 } in reading order
-- @return list of rectangles covering the passage and its text on the page, or nil
function Comments.findOnPage(quoted, page_words, rects)
    local top, bottom = math.huge, -math.huge
    for _, r in ipairs(rects or {}) do
        top = math.min(top, r.y)
        bottom = math.max(bottom, r.y + r.h)
    end
    local function distance(y)
        if top == math.huge then return 0 end
        if y < top - 10 then return nil end -- before the source line starts
        return math.max(0, y - bottom - 40)
    end

    local function search(keep_numbers)
        local function letters(text)
            local kept = {}
            for _, word in ipairs(Comments.words(text)) do
                if keep_numbers or word:find("%D") then kept[#kept + 1] = word end
            end
            return table.concat(kept)
        end
        local wanted = letters(quoted)
        if wanted == "" then return nil end
        -- The page as one string, remembering which word each character is from.
        local parts, owner = {}, {}
        for i, w in ipairs(page_words) do
            local text = letters(w.word)
            parts[#parts + 1] = text
            for _ = 1, #text do owner[#owner + 1] = i end
        end
        local page = table.concat(parts)

        local n = math.min(#wanted, 16)
        local head, tail = wanted:sub(1, n), wanted:sub(-n)
        local best_first, best_last, best_distance
        local start = page:find(head, 1, true)
        while start do
            local stop = start + n - 1
            if #wanted > n then
                -- If the end reads differently (say, a reference), assume the
                -- passage is as long as in the source.
                local at = page:find(tail, start + 1, true)
                if not at or at + n - start > 2 * #wanted + 20 then
                    at = start + #wanted - n
                end
                stop = math.min(#page, at + n - 1)
            end
            -- Prefer whole words: "SCALE" rather than the start of "scales".
            local whole = owner[start - 1] ~= owner[start] and owner[stop + 1] ~= owner[stop]
            local d = distance(page_words[owner[start]].y0)
            d = d and d + (whole and 0 or 0.5)
            if d and (not best_distance or d < best_distance) then
                best_first, best_last, best_distance = owner[start], owner[stop], d
            end
            start = page:find(head, start + 1, true)
        end
        if best_distance and best_distance <= 200 then return best_first, best_last end
    end

    local first, last = search(true)
    if not first then first, last = search(false) end
    if not first then return nil end
    return Comments.wordRects(page_words, first, last)
end

--- @return list of rectangles covering some words of a page, and their text
function Comments.wordRects(page_words, first, last)
    local rects_out, text = {}, {}
    for i = first, last do
        local w = page_words[i]
        rects_out[#rects_out + 1] = { x = w.x0, y = w.y0, w = w.x1 - w.x0, h = w.y1 - w.y0 }
        text[#text + 1] = w.word
    end
    return rects_out, table.concat(text, " ")
end

return Comments
