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

--- @param progress optional function(step, total) called while the files are read
-- @param included optional, see Realtime:docs(): leaves out the comments in
--   files that the PDF was not made from
-- @return list of { thread_id, doc_id, file, line, quoted, thread, passage },
--   sorted by position in the source, or nil + message
function Comments.load(session, project_id, progress, included)
    local threads, err = session:threads(project_id)
    if not threads then return nil, err end

    local channel
    channel, err = Realtime:connect(session, project_id)
    if not channel then return nil, err end

    -- Only files with open comments need reading. One request says which;
    -- if it fails, every file is read.
    local docs = {}
    for _, doc in ipairs(channel:docs(included)) do
        if not doc.left_out then docs[#docs + 1] = doc end
    end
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

    local ids = {}
    for i, doc in ipairs(docs) do ids[i] = doc.id end
    local texts
    texts, err = channel:joinDocs(ids, progress and function(count) progress(count + 1, #docs) end)
    channel:close()
    if not texts then return nil, err end

    local list = {}
    for doc_index, doc in ipairs(docs) do
        local joined = texts[doc_index]
        for _, comment in ipairs(joined.ranges.comments or {}) do
            local op = comment.op or {}
            local thread = op.t and threads[op.t]
            if thread and not thread.resolved and thread.messages and thread.messages[1] then
                local line, column = lineAndColumn(joined.text, op.p or 0)
                local quoted = util.decodeByteString(op.c or "")
                local first = util.skipUtf16(joined.text, 1, op.p or 0)
                local passage, captions = Comments.toFind(joined.text, first, first + #quoted - 1)
                list[#list + 1] = {
                    thread_id = op.t,
                    doc_id = doc.id,
                    doc_index = doc_index,
                    file = doc.path,
                    line = line,
                    column = column,
                    offset = op.p or 0,
                    quoted = quoted,
                    passage = passage,
                    captions = captions,
                    thread = thread,
                }
            end
        end
    end

    Comments.sort(list)
    return list
end

-- How much of a long comment to look for, in bytes. Searching for a whole
-- section takes a reader minutes, and its beginning shows where it is.
local MOST = 1500

--- Whether an environment is a figure or table, not a part of one.
local function isFloat(name)
    return not name:find("^sub") and name ~= "threeparttable"
        and (name:find("figure") or name:find("table") or name:find("^algorithm%*?$")) and true or false
end

--- Whether a passage has anything to search for in the PDF. An image, a label
-- or \centering has not.
local function hasWords(passage)
    for i = passage and passage.a or 1, passage and passage.b or 0 do
        if passage.tokens[i].wild ~= "macro" then return true end
    end
    return false
end

--- The captions of the figure or table that a piece of source without words is
-- in, as passages: of a subfigure first, then of the whole.
-- @return list, or nil when it is not in one, or in a caption itself
local function captionsAround(source, first, last)
    -- The environments around it, or that it is the beginning or end of.
    local open, around, parts = {}, {}, {}
    for at, kind, name, stop in source:gmatch("()\\(%a+)%s*{([%a%*]+)}()") do
        if kind == "begin" then
            open[#open + 1] = { name = name, from = at }
        elseif kind == "end" and open[#open] and open[#open].name == name then
            local env = table.remove(open)
            env.to = stop - 1
            if env.from <= last and env.to >= first then around[#around + 1] = env end
            if name:find("^sub") or name == "minipage" then parts[#parts + 1] = env end
        end
        if #open == 0 and at > last then break end
    end
    local float
    for i, env in ipairs(around) do
        if isFloat(env.name) and not env.name:find("^alg") then -- there the line says more
            float = i
            break
        end
    end
    if not float then return nil end

    --- Whether a caption is one of a part of this environment.
    local function ofPart(env, from)
        for _, part in ipairs(parts) do
            if part.from > env.from and part.to < env.to and from > part.from and from < part.to then return true end
        end
        return false
    end
    local passages = {}
    for i = 1, float do
        local before, after
        local at = around[i].from
        while true do
            local from, stop = source:find("\\caption%*?%s*", at)
            if not from or from > around[i].to then break end
            local _, option = source:find("^%b[]%s*", stop + 1)
            stop = option or stop
            local _, close = source:find("^%b{}", stop + 1)
            local line = source:sub(1, from):match("[^\n]*$")
            if close and not line:gsub("\\%%", ""):find("%%") and not ofPart(around[i], from) then
                if from <= first and close >= last then return nil end
                if from < first then before = { stop + 2, close - 1 } else after = after or { stop + 2, close - 1 } end
            end
            at = (close or stop) + 1
        end
        local caption = after or before
        if caption then passages[#passages + 1] = Anchor.passage(source, caption[1], caption[2]) end
    end
    return passages
end

--- What to look for in the PDF for a comment on a piece of source: only its
-- beginning when it is very long, or when it ends in a figure or after one it
-- begins in. The PDF may have a figure far from the text.
-- @return passage or nil, captions or nil
function Comments.toFind(source, first, last)
    if last - first >= MOST then
        last = first + MOST - 1 - #source:sub(first, first + MOST - 1):match("%S*$")
    end
    local at = first
    while true do
        local from, stop, kind, name = source:find("\\(%a+)%s*{([%a%*]+)}", at)
        if not from or from > last then break end
        at = stop + 1
        if kind == "begin" and isFloat(name) then
            local _, close = source:find("\\end%s*{" .. name:gsub("%*", "%%*") .. "}", at)
            if not close or close >= last or not hasWords(Anchor.passage(source, close + 1, last)) then
                local before = Anchor.passage(source, first, from - 1)
                if hasWords(before) then return before end
            end
            at = close and close + 1 or at
        elseif kind == "end" and isFloat(name) then -- it begins in this one
            local inside = Anchor.passage(source, first, from - 1)
            if hasWords(inside) then return inside end
        end
    end
    local passage = Anchor.passage(source, first, last)
    return passage, not hasWords(passage) and captionsAround(source, first, last) or nil
end

--- Those not found in the PDF first, as they can only be seen in the list;
-- then the others by position in the PDF, and last those whose text was
-- deleted on Overleaf, which are often done. Otherwise by position in the source.
function Comments.sort(list)
    local function rank(comment)
        return comment.page and 2 or comment.quoted == "" and 3 or 1
    end
    table.sort(list, function(a, b)
        if rank(a) ~= rank(b) then return rank(a) < rank(b) end
        if a.page and b.page and a.page ~= b.page then return a.page < b.page end
        if a.page and b.page and a.rects[1] and b.rects[1] and a.rects[1].y ~= b.rects[1].y then
            return a.rects[1].y < b.rects[1].y
        end
        if a.doc_index ~= b.doc_index then return a.doc_index < b.doc_index end
        return a.offset < b.offset
    end)
end

--- A page's words without the line numbers that review copies have in the
-- margin: at least 5 numbers counting up, right below each other.
function Comments.withoutLineNumbers(page_words)
    local by_number = {}
    for _, w in ipairs(page_words) do
        local number = w.word:match("^%d+$") and tonumber(w.word)
        if number then
            by_number[number] = by_number[number] or {}
            table.insert(by_number[number], w)
        end
    end
    local function below(w, number)
        for _, other in ipairs(by_number[number + 1] or {}) do
            if other.y0 > w.y0 and math.min(math.abs(other.x0 - w.x0), math.abs(other.x1 - w.x1)) < 2 then
                return other
            end
        end
    end
    local is_line_number = {}
    for number, list in pairs(by_number) do
        for _, w in ipairs(list) do
            local run, last, n = { w }, w, number
            while #run < 5 and last do
                last = below(last, n)
                n = n + 1
                run[#run + 1] = last
            end
            if #run >= 5 then
                for _, member in ipairs(run) do is_line_number[member] = true end
            end
        end
    end
    if not next(is_line_number) then return page_words end
    local kept = {}
    for _, w in ipairs(page_words) do
        if not is_line_number[w] then kept[#kept + 1] = w end
    end
    return kept
end

--- The first line of a caption, with its "Figure 1:".
local function captionLine(page_words, first, last)
    local function continues(a, b)
        return a and math.abs(a.y0 - b.y0) < (b.y1 - b.y0) / 2 and b.x0 >= a.x1 - 2 and b.x0 - a.x1 < 20
    end
    local from, to = first, first
    while from > first - 2 and continues(page_words[from - 1], page_words[from]) do from = from - 1 end
    while to < last and continues(page_words[to], page_words[to + 1]) do to = to + 1 end
    return from, to
end

--- What to mark of the boxes SyncTeX gives for a source line. It also gives
-- the boxes around them, up to the whole page. An image is there most often,
-- but in its original size, so only its lower left corner is right.
local function usefulBoxes(rects, is_image)
    local function inside(a, b)
        return a.x >= b.x - 1 and a.y >= b.y - 1 and a.x + a.w <= b.x + b.w + 1 and a.y + a.h <= b.y + b.h + 1
    end
    local kept, image, most = {}, nil, 0
    for i, r in ipairs(rects) do
        local innermost, times = true, 0
        for j, other in ipairs(rects) do
            local same = inside(other, r) and inside(r, other)
            if same then times = times + 1 end
            if same and j < i or not same and inside(other, r) then innermost = false end
        end
        if innermost then kept[#kept + 1] = r end
        if times > most then image, most = r, times end
    end
    if is_image and image then kept = { image } end
    for i, r in ipairs(kept) do
        -- Higher than some lines: an image too, by a command of the user's own.
        if is_image or r.h > 40 then
            local h = math.min(r.h, 12)
            kept[i] = { x = r.x, y = r.y + r.h - h, w = math.min(r.w, 100), h = h }
        end
    end
    return kept
end

--- Whether a found passage without words of its own, such as a formula, is
-- surely that: the words right before and after it are there too, or half of
-- what was found is in the formula. Otherwise it is only what the PDF has
-- between some words further away.
local function isSure(passage, words, first, last)
    local tokens, formula = passage.tokens, {}
    for i = passage.a, passage.b do
        local token = tokens[i]
        if token.text or token.wild == "ref" or token.wild == "mark" then return true end
        for word in pairs(token.has or {}) do formula[word] = true end
    end
    local before, after, own, all = nil, nil, 0, 0
    for _, word in ipairs(words) do
        if word.index < first then
            before = word.text
        elseif word.index > last then
            after = after or word.text
        else
            all = all + 1
            if formula[word.text] then own = own + 1 end
        end
    end
    local previous, following = tokens[passage.a - 1], tokens[passage.b + 1]
    if previous and following and previous.text and following.text
        and previous.text == before and following.text == after then
        return true
    end
    return own > 0 and own * 2 >= all
end

--- Finds each comment in a PDF: sets its page, rects and text, and
-- `approximate` when that is only the caption of the figure or table it is in,
-- or the place Overleaf gives for its line.
-- A comment whose text was deleted on Overleaf (quoted is "") has no place.
-- The PDF is searched first, which needs no network. Comparing with SyncTeX on
-- real papers, that also finds more, and does not take one place for another.
-- @param pdf { pages = number of pages, words = function(page) }
-- @param ask optional function(comment) returning what Session:sourceToPdf()
--   does, for the comments that are not found
-- @param progress optional function(step, total)
function Comments.locate(list, pdf, ask, progress)
    local page_words, words = {}, {}
    local function wordsAt(page)
        page_words[page] = page_words[page] or Comments.withoutLineNumbers(pdf.words(page))
        return page_words[page]
    end
    local function wordsOn(page)
        words[page] = words[page] or Anchor.wordsOf(wordsAt(page))
        return words[page]
    end
    --- Marks the passage of a comment, or a caption of the figure or table it
    -- is in.
    -- @param only optional: the page to look on
    -- @return whether it was found
    local function mark(comment, only)
        for _, passage in ipairs(comment.captions or { comment.passage }) do
            local page, first, last = Anchor.findPassage(passage, only and 1 or pdf.pages,
                only and function() return wordsOn(only) end or wordsOn)
            page = page and only or page
            if page and isSure(passage, wordsOn(page), first, last) then
                if comment.captions then
                    first, last = captionLine(wordsAt(page), first, last)
                    comment.approximate = true
                end
                comment.page = page
                comment.rects, comment.text = Comments.wordRects(wordsAt(page), first, last)
                return true
            end
        end
        return false
    end
    for index, comment in ipairs(list) do
        if progress then progress(index, #list) end
        if comment.quoted ~= "" and not mark(comment) and ask then
            local page, rects, code = ask(comment)
            if page and page <= pdf.pages then
                -- What is on several pages, such as a caption in the list of
                -- figures too, may be only once on this one.
                if not mark(comment, page) then
                    comment.page, comment.approximate = page, true
                    comment.rects = usefulBoxes(rects, comment.quoted:find("\\include%a") ~= nil)
                end
            elseif code then
                ask = nil -- Overleaf has discarded this PDF's compile
            end
        end
    end
    Comments.sort(list)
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
