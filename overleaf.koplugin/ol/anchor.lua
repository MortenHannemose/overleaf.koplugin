--[[--
Finds where a piece of text copied from the PDF sits in the LaTeX source.

The PDF text never matches the source exactly: line breaks move, ligatures
and quotes are typeset differently, and commands such as \emph{...} are
invisible in the PDF. So the search runs in two passes:

 1. "exact": the highlighted text appears literally in the source, ignoring
    only differences in whitespace. Only such a match is safe to edit.
 2. "fuzzy": the first and last few words of the highlight are found in the
    source, with anything in between. Good enough to attach a comment to.

When the text occurs more than once, the match closest to `hint_line` (the
line SyncTeX reported for the highlight) wins.

No dependency on KOReader's UI.
]]

local Anchor = {}

local LIGATURES = {
    ["\239\172\128"] = "ff", ["\239\172\129"] = "fi", ["\239\172\130"] = "fl",
    ["\239\172\131"] = "ffi", ["\239\172\132"] = "ffl",
    ["\194\160"] = " ", -- no-break space
    ["\194\173"] = "",  -- soft hyphen
}

--- Cleans up text selected in the PDF.
local function cleanSelection(text)
    for from, to in pairs(LIGATURES) do
        text = text:gsub(from, to)
    end
    text = text:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
    return text
end

--- Byte index at which each line starts.
local function lineStarts(text)
    local starts = { 1 }
    for pos in text:gmatch("\n()") do
        starts[#starts + 1] = pos
    end
    return starts
end

--- 1-based line number containing a byte index.
local function lineOf(starts, byte_index)
    local low, high = 1, #starts
    while low < high do
        local mid = math.floor((low + high + 1) / 2)
        if starts[mid] <= byte_index then
            low = mid
        else
            high = mid - 1
        end
    end
    return low
end

--- Picks the candidate nearest the hinted line (or the first one).
-- @return the candidate, and whether it was the only one
local function nearest(candidates, starts, hint_line)
    if #candidates == 0 then return nil end
    local best = candidates[1]
    if hint_line then
        local best_distance = math.huge
        for _, candidate in ipairs(candidates) do
            local distance = math.abs(lineOf(starts, candidate.first) - hint_line)
            if distance < best_distance then
                best, best_distance = candidate, distance
            end
        end
    end
    return best, #candidates == 1
end

-- Pass 1: literal match, ignoring whitespace differences --------------------

--- Collapses whitespace runs to one space, remembering where each kept
-- byte came from.
local function collapse(source)
    local chars, origin = {}, {}
    local in_space = false
    for i = 1, #source do
        local c = source:sub(i, i)
        if c:match("%s") then
            if not in_space then
                chars[#chars + 1] = " "
                origin[#origin + 1] = i
                in_space = true
            end
        else
            chars[#chars + 1] = c
            origin[#origin + 1] = i
            in_space = false
        end
    end
    return table.concat(chars), origin
end

local function findExact(source, selection, starts, hint_line)
    local collapsed, origin = collapse(source)
    local needles = { selection }
    -- The PDF may have split a word across lines: "exam- ple".
    local joined = selection:gsub("(%a)%- (%a)", "%1%2")
    if joined ~= selection then
        needles[#needles + 1] = joined
    end
    -- Whether a match is not part of a longer word: "very", not "every".
    local function isWord(i) return collapsed:sub(i, i):match("[%w\128-\255]") ~= nil end
    for _, needle in ipairs(needles) do
        local candidates, whole = {}, {}
        local from = 1
        while true do
            local first, last = collapsed:find(needle, from, true)
            if not first then break end
            local candidate = { first = origin[first], last = origin[last] }
            candidates[#candidates + 1] = candidate
            if not (isWord(first) and isWord(first - 1)) and not (isWord(last) and isWord(last + 1)) then
                whole[#whole + 1] = candidate
            end
            from = first + 1
        end
        if #whole > 0 then candidates = whole end
        local best, unique = nearest(candidates, starts, hint_line)
        if best then
            best.exact = true
            best.unique = unique
            return best
        end
    end
end

-- Pass 2: match on the first and last words ---------------------------------

--- Whether the character at byte i follows an odd run of backslashes: a
-- command name or escaped character, not a word after a line break (\\).
local function isEscaped(text, i)
    local run = 0
    while text:byte(i - run - 1) == 92 do run = run + 1 end
    return run % 2 == 1
end

--- Splits text into lowercase words with their byte ranges. Letters,
-- digits and non-ASCII bytes count as word characters. LaTeX command names
-- (\emph) are left out, as the PDF does not show them.
local function words(text)
    local list = {}
    for first, word, past in text:gmatch("()([%w\128-\255]+)()") do
        if not isEscaped(text, first) then
            list[#list + 1] = { text = word:lower(), first = first, last = past - 1 }
        end
    end
    return list
end

local function matchesAt(source_words, at, wanted, wanted_from, count)
    for k = 0, count - 1 do
        local word = source_words[at + k]
        if not word or word.text ~= wanted[wanted_from + k].text then
            return false
        end
    end
    return true
end

local function findFuzzy(source, selection, starts, hint_line)
    local source_words = words(source)
    local wanted = words(selection)
    local n = #wanted
    if n < 2 then return nil end

    -- For each number of words k, where the first k and the last k words occur.
    local function ends(k)
        local heads, tails = {}, {}
        for at = 1, #source_words do
            if matchesAt(source_words, at, wanted, 1, k) then
                heads[#heads + 1] = at
            end
            if matchesAt(source_words, at, wanted, n - k + 1, k) then
                tails[#tails + 1] = at + k - 1
            end
        end
        return heads, tails
    end

    -- First choice: both the beginning and the end are found, a plausible
    -- distance apart.
    local max_span = 2 * n + 10 -- LaTeX commands add words the PDF does not show
    for k = math.min(3, n), 2, -1 do
        local heads, tails = ends(k)
        local candidates = {}
        for _, head in ipairs(heads) do
            local best_tail, best_off
            for _, tail in ipairs(tails) do
                local span = tail - head + 1
                if span >= k and span <= max_span then
                    local off = math.abs(span - n)
                    if not best_off or off < best_off then
                        best_tail, best_off = tail, off
                    end
                end
            end
            if best_tail then
                candidates[#candidates + 1] = {
                    first = source_words[head].first,
                    last = source_words[best_tail].last,
                }
            end
        end
        local best, unique = nearest(candidates, starts, hint_line)
        if best then
            best.exact = false
            best.unique = unique
            return best
        end
    end

    -- Otherwise anchor on just the beginning or just the end, provided
    -- there is no doubt about which occurrence is meant.
    for k = math.min(3, n), 2, -1 do
        local heads, tails = ends(k)
        local partial = {}
        for _, head in ipairs(heads) do
            partial[#partial + 1] = { first = source_words[head].first, last = source_words[head + k - 1].last }
        end
        for _, tail in ipairs(tails) do
            partial[#partial + 1] = { first = source_words[tail - k + 1].first, last = source_words[tail].last }
        end
        local best, unique = nearest(partial, starts, hint_line)
        if best and (unique or hint_line) then
            best.exact = false
            best.unique = unique
            return best
        end
    end
end

--- Locates `selection` (text copied from the PDF) in `source`.
-- @param hint_line optional 1-based line number near which to look
-- @return { first = byte index, last = byte index, exact = bool, unique = bool }
--   or nil when the text cannot be found
function Anchor.find(source, selection, hint_line)
    selection = cleanSelection(selection or "")
    if selection == "" then return nil end
    local starts = lineStarts(source)
    return findExact(source, selection, starts, hint_line)
        or findFuzzy(source, selection, starts, hint_line)
end

--- The byte range of a whole line, without leading/trailing whitespace.
-- Used as a last resort, when only the SyncTeX line is known.
-- @return { first, last } or nil for a blank or missing line
function Anchor.line(source, line)
    local first = lineStarts(source)[line]
    if not first then return nil end
    local content = source:match("^[^\n]*", first)
    local lead = #content:match("^%s*")
    local body = content:match("^%s*(.-)%s*$")
    if body == "" then return nil end
    return { first = first + lead, last = first + lead + #body - 1, exact = false, unique = true }
end

--- Widens a byte range of LaTeX source so it does not start or end inside
-- a {...} group: a group cut open is taken whole, with the command in front
-- of it (\emph{...}). Used before the source is shown for editing.
-- @return first, last
function Anchor.widen(source, first, last)
    -- How many `more` brackets in from..to have no `less` to pair with.
    local function unpaired(from, to, step, more, less)
        local depth = 0
        for i = from, to, step do
            local c = source:sub(i, i)
            if not isEscaped(source, i) then
                if c == more then depth = depth + 1
                elseif c == less and depth > 0 then depth = depth - 1 end
            end
        end
        return depth
    end
    -- Moves from i in direction step past the brackets that pair with them;
    -- stays at i when they never close.
    local function past(i, step, depth, more, less)
        local j = i + step
        while depth > 0 and j >= 1 and j <= #source do
            local c = source:sub(j, j)
            if not isEscaped(source, j) then
                if c == more then depth = depth + 1
                elseif c == less then depth = depth - 1 end
            end
            if depth == 0 then return j end
            j = j + step
        end
        return i
    end
    first = past(first, -1, unpaired(last, first, -1, "}", "{"), "}", "{")
    last = past(last, 1, unpaired(first, last, 1, "{", "}"), "{", "}")
    -- Take the command in front of a group: \emph{ rather than {.
    local command = source:sub(1, first - 1):match("()\\%a+%*?$")
    if command and source:sub(first, first) == "{" then first = command end
    return first, last
end

--- Shrinks a replacement to the part that really changes, so a one-letter
-- typo fix becomes a one-letter tracked change. Any run of whitespace counts
-- as equal to any other, so line breaks in the source are left alone.
-- @return offset of the change within `old` (0-based bytes), removed text, inserted text
function Anchor.minimalEdit(old, new)
    local function isSpace(byte)
        return byte == 32 or (byte >= 9 and byte <= 13)
    end
    local function isContinuation(byte)
        return byte ~= nil and byte >= 0x80 and byte < 0xC0
    end

    -- i, j: first bytes of old/new that are not part of the common beginning.
    local i, j = 1, 1
    while i <= #old and j <= #new do
        local a, b = old:byte(i), new:byte(j)
        if isSpace(a) and isSpace(b) then
            while i <= #old and isSpace(old:byte(i)) do i = i + 1 end
            while j <= #new and isSpace(new:byte(j)) do j = j + 1 end
        elseif a == b then
            i, j = i + 1, j + 1
        else
            break
        end
    end
    -- Never cut through the middle of a multi-byte character.
    while i > 1 and (isContinuation(old:byte(i)) or isContinuation(new:byte(j))) do
        i, j = i - 1, j - 1
    end

    -- p, q: last bytes of old/new that are not part of the common ending.
    local p, q = #old, #new
    while p >= i and q >= j do
        local a, b = old:byte(p), new:byte(q)
        if isSpace(a) and isSpace(b) then
            while p >= i and isSpace(old:byte(p)) do p = p - 1 end
            while q >= j and isSpace(new:byte(q)) do q = q - 1 end
        elseif a == b then
            p, q = p - 1, q - 1
        else
            break
        end
    end
    while p < #old and (isContinuation(old:byte(p + 1)) or isContinuation(new:byte(q + 1))) do
        p, q = p + 1, q + 1
    end

    return i - 1, old:sub(i, p), new:sub(j, q)
end

Anchor.cleanSelection = cleanSelection

--- 1-based line number of a byte index in text.
function Anchor.lineOf(text, byte_index)
    return lineOf(lineStarts(text), byte_index)
end

return Anchor
