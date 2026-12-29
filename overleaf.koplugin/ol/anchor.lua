--[[--
Finds where a piece of text copied from the PDF sits in the LaTeX source.

The PDF text never matches the source exactly: line breaks move, ligatures
and quotes are typeset differently, commands such as \emph{...} are invisible
in the PDF, and citations, references and formulas read differently. So:

 1. The words of the highlight, and some around it, are aligned with those of
    the source. Citations, references, formulas and unknown commands can stand
    for words that cannot be known from the source.
 2. If the highlighted text also appears literally there, ignoring only
    differences in whitespace, the match is "exact". Only such a match is
    safe to edit.

When the text occurs more than once, the words around it decide, and then
the distance to `hint_line` (the line SyncTeX reported for the highlight).

No dependency on KOReader's UI.
]]

local Anchor = {}

local LIGATURES = {
    ["\239\172\128"] = "ff", ["\239\172\129"] = "fi", ["\239\172\130"] = "fl",
    ["\239\172\131"] = "ffi", ["\239\172\132"] = "ffl",
    ["\194\160"] = " ", -- no-break space
    ["\194\173"] = "",  -- soft hyphen
}

-- Chinese and Japanese have no spaces: each character counts as a word.
local IDEOGRAPH = "[\227-\233][\128-\191][\128-\191]"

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

-- Pass 1: literal match, ignoring whitespace differences --------------------

--- Collapses whitespace runs to one space.
-- @return the collapsed text, and a function giving the place in `source` of
--   a byte of it
local function collapse(source)
    local parts, starts, origins = {}, {}, {} -- per run of other characters
    local length = 0
    for first, run in source:gmatch("()(%S+)") do
        parts[#parts + 1] = run
        starts[#starts + 1] = length + 1
        origins[#origins + 1] = first
        length = length + #run + 1
    end
    return table.concat(parts, " "), function(i)
        local part = lineOf(starts, i) -- the last run that starts at or before i
        return origins[part] + i - starts[part]
    end
end

--- Remembers a function's answers for the last source, as several notes are
-- usually looked up in the same file.
local function rememberLast(compute)
    local last_source, a, b
    return function(source)
        if source ~= last_source then
            a, b = compute(source)
            last_source = source
        end
        return a, b
    end
end

local collapsedSource = rememberLast(collapse)

--- Every place where the selection appears literally, as { first, last };
-- only whole words if there are any ("very", not "every").
local function findLiteral(source, selection)
    local collapsed, origin = collapsedSource(source)
    local needles = { selection }
    -- The PDF may have split a word across lines: "exam- ple".
    local joined = selection:gsub("(%a)%- (%a)", "%1%2")
    -- And KOReader puts a space at the end of each line, also in Chinese.
    joined = joined:gsub("([\227-\233\239][\128-\191][\128-\191]) ()", function(character, after)
        return joined:find("^[\227-\233\239]", after) and character or nil
    end)
    if joined ~= selection then
        needles[#needles + 1] = joined
    end
    local function isWord(i) return collapsed:sub(i, i):match("[%w\128-\255]") ~= nil end
    for _, needle in ipairs(needles) do
        local candidates, whole = {}, {}
        local from = 1
        while true do
            local first, last = collapsed:find(needle, from, true)
            if not first then break end
            local candidate = { first = origin(first), last = origin(last) }
            candidates[#candidates + 1] = candidate
            if not (isWord(first) and isWord(first - 1)) and not (isWord(last) and isWord(last + 1)) then
                whole[#whole + 1] = candidate
            end
            from = first + 1
        end
        if #whole > 0 and not needle:find(IDEOGRAPH) then return whole end
        if #candidates > 0 then return candidates end
    end
    return {}
end

-- Pass 2: align the words ----------------------------------------------------

-- Letters with accents, and the like, as plain ones: the source may say \"o or
-- \o, and the PDF may have the accent as a character of its own.
local PLAIN = {}
for plain, letters in ([[A ÀÁÂÃÄÅĀĂĄ a àáâãäåāăą AE Æ ae æ C ÇĆĈĊČ c çćĉċč D ĎĐ d ďđ E ÈÉÊËĒĔĖĘĚ e èéêëēĕėęě
    G ĜĞĠĢ g ĝğġģ H ĤĦ h ĥħ I ÌÍÎÏĨĪĬĮİ i ìíîïĩīĭįı J Ĵ j ĵȷ K Ķ k ķ L ĹĻĽĿŁ l ĺļľŀł N ÑŃŅŇ n ñńņň
    O ÒÓÔÕÖØŌŎŐ o òóôõöøōŏő OE Œ oe œ R ŔŖŘ r ŕŗř S ŚŜŞŠȘ s śŝşšș ss ß T ŢŤŦȚ t ţťŧț
    U ÙÚÛÜŨŪŬŮŰŲ u ùúûüũūŭůűų W Ŵ w ŵ Y ÝŶŸ y ýÿŷ Z ŹŻŽ z źżž]]):gmatch("(%a+) (%S+)") do
    for letter in letters:gmatch("[\194-\244][\128-\191]+") do PLAIN[letter] = plain end
end
for accent in ("¨ ´ ¸ ˆ ˇ ˘ ˙ ˚ ˛ ˜ ˝"):gmatch("%S+") do PLAIN[accent] = "" end
-- lower() only knows A to Z: Greek and Cyrillic capitals.
for i = 145, 169 do PLAIN["\206" .. string.char(i)] = i < 160 and "\206" .. string.char(i + 32) or "\207" .. string.char(i - 32) end
for i = 144, 175 do PLAIN["\208" .. string.char(i)] = i < 160 and "\208" .. string.char(i + 32) or "\209" .. string.char(i - 32) end
for i = 128, 191 do PLAIN["\204" .. string.char(i)] = "" end -- combining accents
for i = 128, 175 do PLAIN["\205" .. string.char(i)] = "" end

local function plainLetters(text)
    if not text:find("[\128-\255]") then return text end
    return (text:gsub("[\194-\244][\128-\191]+", PLAIN))
end

-- Commands that are a letter.
local LETTERS = { o = "o", O = "O", l = "l", L = "L", i = "i", j = "j", ss = "ss", ae = "ae", AE = "AE",
    oe = "oe", OE = "OE", aa = "a", AA = "A" }

--- Whether the character at byte i follows an odd run of backslashes: a
-- command name or escaped character, not a word after a line break (\\).
local function isEscaped(text, i)
    local run = 0
    while text:byte(i - run - 1) == 92 do run = run + 1 end
    return run % 2 == 1
end

-- Commands whose arguments do not appear in the text.
local HIDDEN = {}
for name in ([[label begin end input include includegraphics vspace hspace vskip hskip bibliography
    bibliographystyle usepackage documentclass setlength addtolength setcounter addtocounter pagestyle
    thispagestyle color phantomsection index nocite newcommand renewcommand providecommand def]]):gmatch("%S+") do
    HIDDEN[name] = true
end

-- Commands without arguments that show nothing.
local LAYOUT = {}
for name in ([[centering raggedright raggedleft noindent par toprule midrule bottomrule hline hfill vfill
    smallskip medskip bigskip newline linebreak pagebreak newpage clearpage cleardoublepage protect relax
    tiny scriptsize footnotesize small normalsize large Large LARGE huge Huge normalfont bfseries mdseries
    itshape scshape upshape rmfamily sffamily ttfamily em bf it tt sf sc rm]]):gmatch("%S+") do
    LAYOUT[name] = true
end

-- Commands whose first argument does not appear in the text, but the next does.
local FIRST_HIDDEN = { href = true, hyperref = true, hyperlink = true, hypertarget = true, textcolor = true }

--- Whether a command with arguments shows something else than those: citations,
-- references and glossary entries (\gls, \acp).
local function isReference(name)
    return name:find("ref$") or name:lower():find("cite", 1, true)
        or name:find("^[Gg][Ll][Ss]") or name:find("^[Aa]c[slf]?p?$")
end

-- Commands whose argument is shown elsewhere on the page, with a mark here.
local NOTES = { footnote = true, footnotetext = true, thanks = true, marginpar = true }

-- Environments shown somewhere else than between the text around them.
local FLOATS = {}
for name in ("figure table algorithm wrapfigure wraptable"):gmatch("%S+") do
    FLOATS[name], FLOATS[name .. "*"] = true, true
end

-- Environments where \, $ and % are only characters.
local VERBATIM = { verbatim = true, ["verbatim*"] = true, lstlisting = true, minted = true }

local MATH_ENVIRONMENTS = {}
for name in ("equation align gather multline eqnarray displaymath math alignat flalign"):gmatch("%S+") do
    MATH_ENVIRONMENTS[name], MATH_ENVIRONMENTS[name .. "*"] = true, true
end

--- The letters and numbers in a formula, as a set.
local function mathWords(formula)
    local has = {}
    formula = formula:gsub("\\label%s*%b{}", " "):gsub("\\%a+%*?", " ")
    for word in formula:gmatch("%a+") do has[word:lower()] = true end
    for number in formula:gmatch("%d+") do has[number] = true end
    return has
end

--- Splits LaTeX source into what the PDF shows: { text, first, last }, with
-- the byte range of each. Words are lowercase. What cannot be known from the
-- source has no text but a `wild` kind: "ref" for a citation or reference,
-- "mark" for a footnote's, "math" for a formula, whose letters and numbers it
-- `has`, "macro" for a command without arguments.
-- `glued` is set when no space separates a word from the one before. Nothing
-- can match across a token with `barrier`, which starts a footnote's text.
-- `skips` lists tokens: all from there up to this one may not be shown here
-- (\note{...} of the authors, or a figure).
-- @param macros used inside: the source's own commands, see below
local sourceTokens
function sourceTokens(source, macros)
    local list = {}
    local notes = {} -- the tokens of footnotes, which go after the rest
    if not macros then
        -- \newcommand{\name}{text} and the like, without parameters.
        macros = {}
        for name, body in source:gmatch("\\%a+command%*?{?\\(%a+)}?(%b{})") do macros[name] = body end
        for name, body in source:gmatch("\\def\\(%a+)(%b{})") do macros[name] = body end
    end
    local n, i = #source, 1
    local glued = false
    local function add(token)
        if token.wild == "math" then token.has = mathWords(source:sub(token.first, token.last)) end
        list[#list + 1] = token
        i = token.last + 1
    end
    local groups = {} -- open groups that may not be shown: { from (index in list), stop (byte) }
    local function closeGroups()
        while groups[1] and i > groups[#groups].stop do
            local from = groups[#groups].from
            groups[#groups] = nil
            local token = list[#list]
            if #list > from then -- a single word is no trouble
                token.skips = token.skips or {}
                table.insert(token.skips, list[from])
                list[from].skipped_from = true
            end
        end
    end
    --- A letter written as a command: \"o, \'{\i}, \c{c}, \o, {\ss}
    -- @return the plain letter, where the source goes on, and its last byte
    local letterCommand
    function letterCommand(at)
        if source:byte(at) == 123 then -- {
            if source:byte(at + 1) ~= 92 then return nil end
            local letter, after = letterCommand(at + 1)
            if letter and source:byte(after) == 125 then return letter, after + 1, after end
            return nil
        end
        local name = source:match("^%a+", at + 1)
        local letter, after
        if not name then
            if not source:find("^[\"'`^~=.]", at + 1) then return nil end
            letter, after = source:match("^%s?{\\?(%a)}()", at + 2)
            if not letter then letter, after = source:match("^\\?([ij])%f[%A]()", at + 2) end
            if not letter then letter, after = source:match("^(%a)()", at + 2) end
        elseif #name == 1 and name:find("[Hcvudbkrt]") then
            letter, after = source:match("^%s?{(%a%a?)}()", at + 2)
            if not letter then letter, after = source:match("^ (%a)()", at + 2) end
        end
        if letter then return letter, after, after - 1 end
        if not name or not LETTERS[name] or macros[name] then return nil end
        after = at + 1 + #name
        if source:find("^{}", after) then return LETTERS[name], after + 2, after + 1 end
        return LETTERS[name], source:match("^[ \t]*\n?[ \t]*()", after), after - 1
    end
    --- Adds the words from here up to `stop` as they are, as in \verb.
    local function addLiteral(stop)
        while i <= stop do
            local word = source:match("^%d+", i) or source:match("^" .. IDEOGRAPH, i)
                or source:match("^[%a\128-\255]+", i)
            if word then
                word = word:sub(1, (word:find(IDEOGRAPH, 2) or 0) - 1)
                add{ text = plainLetters(word):lower(), first = i, last = i + #word - 1, glued = glued }
            else
                i = i + 1
            end
            glued = word ~= nil
        end
    end
    --- Adds the word that starts here, if one does.
    local function addWord()
        local plain, following = source:match("^(%a+)()", i)
        if plain then
            local c = source:byte(following) or 32
            if c < 128 and c ~= 92 and c ~= 123 then -- as nearly always
                add{ text = plain:lower(), first = i, last = following - 1, glued = glued }
                glued = true
                return true
            end
        end
        local text, at, last = "", i, nil
        while true do
            local letters = source:match("^[%a\128-\255]+", at)
            local c = source:byte(at)
            if letters then
                text, last = text .. letters, at + #letters - 1
                at = last + 1
            elseif c ~= 92 and c ~= 123 then
                break
            elseif last and source:byte(at + 1) == 45 and c == 92 then
                at = at + 2 -- \-, where the word may be split
            else
                local letter, after, letter_last = letterCommand(at)
                if not letter then break end
                text, at, last = text .. letter, after, letter_last
            end
        end
        if not last then return false end
        if text:find(IDEOGRAPH) then
            addLiteral(last)
            return true
        end
        add{ text = plainLetters(text):lower(), first = i, last = last, glued = glued }
        i, glued = at, true
        return true
    end
    --- A command without arguments: what it shows, if it is defined here.
    local function addMacro(name, first, last)
        local shown = {}
        if macros[name] then
            local others = setmetatable({ [name] = false }, { __index = macros }) -- not itself again
            shown = sourceTokens(macros[name], others)
        end
        for _, token in ipairs(shown) do
            list[#list + 1] = { text = token.text, wild = token.wild, has = token.has, first = first, last = last }
        end
        if #shown == 0 then list[#list + 1] = { wild = "macro", first = first, last = last } end
        i, glued = last + 1, false
    end
    --- A footnote: a mark in the text, and the note's own text apart from it.
    -- @param at where its arguments start
    local function addNote(first, at)
        local open, stop = source:match("^%s*%b[]()", at) or at, nil
        open, stop = source:find("^%b{}", open)
        if not open then i = at return end
        notes[#notes + 1] = { barrier = true }
        for _, token in ipairs(sourceTokens(source:sub(open + 1, stop - 1), macros)) do
            if not token.barrier then
                token.first, token.last = token.first + open, token.last + open
            end
            notes[#notes + 1] = token
        end
        add{ wild = "mark", first = first, last = stop }
        glued = false
    end
    local function skipArguments(at)
        while true do
            local _, stop = source:find("^%s*%b[]", at)
            if not stop then _, stop = source:find("^%b{}", at) end
            if not stop then return at end
            at = stop + 1
        end
    end
    while i <= n do
        if groups[1] then closeGroups() end
        local c = source:byte(i)
        if (c == 92 or c == 123) and addWord() then -- luacheck: ignore 542
            -- \"Uber, {\O}rsted
        elseif c == 37 then -- % comment
            i = (source:find("\n", i, true) or n) + 1
        elseif c == 36 then -- $ formula
            local mark = source:byte(i + 1) == 36 and "$$" or "$"
            local stop = i + #mark
            repeat
                stop = source:find(mark, stop, true)
                if stop and isEscaped(source, stop) then stop = stop + 1 else break end
            until false
            -- An unpaired $ must not swallow the rest of the file.
            if stop and stop - i < 3000 then
                add{ wild = "math", first = i, last = stop + #mark - 1 }
            else
                i = i + 1
            end
            glued = false
        elseif c == 92 then -- \ command
            local name = source:match("^%a+", i + 1)
            if name then
                local after = i + 1 + #name
                if source:byte(after) == 42 then after = after + 1 end -- *
                if FIRST_HIDDEN[name] then
                    local _, stop = source:find("^%b[]", after)
                    if not stop then _, stop = source:find("^%b{}", after) end
                    i = (stop or after - 1) + 1
                elseif name == "iffalse" then
                    i = source:match("\\fi%f[%A]()", after) or after
                    i = math.min(i, source:match("\\else%f[%A]()", after) or i)
                elseif name == "verb" or (name == "lstinline" and source:find("^[^%a%s%[]", after)) then
                    local mark = source:sub(after, after)
                    local stop = source:find(mark == "{" and "}" or mark, after + 1, true)
                    i, glued = after + 1, false
                    if stop then addLiteral(stop - 1) end
                elseif name == "begin" and VERBATIM[source:match("^{([^}]*)}", after) or ""] then
                    local environment = source:match("^{([^}]*)}", after)
                    local stop = source:find("\\end{" .. environment .. "}", after, true)
                    i, glued = skipArguments(after), false
                    if stop then addLiteral(stop - 1) end
                elseif name == "begin" and source:find("^{comment}", after) then
                    i = source:match("\\end{comment}()", after) or after
                elseif name == "begin" and FLOATS[source:match("^{([^}]*)}", after) or ""] then
                    local environment = source:match("^{([^}]*)}", after)
                    local stop = source:find("\\end{" .. environment .. "}", after, true)
                    if stop then groups[#groups + 1] = { from = #list + 1, stop = stop - 1 } end
                    i = skipArguments(after)
                elseif name == "begin" and MATH_ENVIRONMENTS[source:match("^{([^}]*)}", after) or ""] then
                    local environment = source:match("^{([^}]*)}", after)
                    local _, stop = source:find("\\end{" .. environment .. "}", after, true)
                    add{ wild = "math", first = i, last = stop or after }
                    glued = false
                elseif HIDDEN[name] then
                    -- \newcommand\name{...}: the name comes first.
                    i = skipArguments(source:match("^\\%a+()", after) or after)
                elseif LAYOUT[name] and not macros[name] then
                    i, glued = after, false
                elseif NOTES[name] then
                    addNote(i, after)
                elseif isReference(name) then
                    local stop = skipArguments(after)
                    if stop > after then
                        add{ wild = "ref", first = i, last = stop - 1 }
                    else
                        i = after
                    end
                    glued = false
                elseif source:find("^{}", after) then
                    addMacro(name, i, after + 1) -- \name{}
                elseif source:find("^%s*[{%[]", after) then
                    -- \emph{...}: its argument is shown, but a \note{...} may not be.
                    groups[#groups + 1] = { from = #list + 1, stop = skipArguments(after) - 1 }
                    -- Not \section[short]{...}, which is for the table of contents.
                    i = name ~= "item" and source:match("^%b[]%s*(){", after) or after
                else
                    addMacro(name, i, after - 1)
                end
            elseif source:find("^\\[%(%[]", i) then
                local close = source:byte(i + 1) == 40 and "\\)" or "\\]"
                local _, stop = source:find(close, i + 2, true)
                add{ wild = "math", first = i, last = stop or i + 1 }
                glued = false
            else
                i = i + 2
                glued = false
            end
        else
            if c >= 48 and c <= 57 then
                local number = source:match("^%d+", i)
                add{ text = number, first = i, last = i + #number - 1, glued = glued }
                glued = true
            elseif c >= 128 or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) then
                addWord()
            else
                -- Braces do not separate: {\em over}fitting.
                if c ~= 123 and c ~= 125 then glued = false end
                i = i + 1
            end
        end
    end
    i = n + 1
    closeGroups()
    for _, token in ipairs(notes) do list[#list + 1] = token end
    return list
end

local tokensOf = rememberLast(function(source)
    local tokens = sourceTokens(source)
    -- Captions, to tell where one ends: a figure is not between the same words
    -- in the PDF as in the source.
    local captions = {}
    for after in source:gmatch("\\%a*caption%*?()%s*[{%[]") do
        local open = source:match("^%s*%b[]%s*()", after) or after
        local first, last = source:find("^%s*%b{}", open)
        if first then captions[#captions + 1] = { first = first, last = last } end
    end
    local k = 1
    for _, token in ipairs(tokens) do
        if token.first then
            while captions[k] and captions[k].last < token.first do k = k + 1 end
            if captions[k] and token.first >= captions[k].first then token.caption = k end
        end
        if token.wild and token.wild ~= "macro" then
            -- What follows tells where it ends in the PDF: \ref{x}. or $a.$
            local inside = token.wild == "math" and source:sub(token.first, token.last):match("([.:])%s*%$+$") or ""
            local ending = inside .. source:match("^[%)%]}.:]*", token.last + 1):gsub("}", "")
            if ending ~= "" then token.ending = ending end
        end
    end
    return tokens
end)

-- The letters and digits of formulas in the fonts of unicode-math (U+1D400 to
-- U+1D7FF), as plain ones: bold, italic, script and so on, one after the other.
local MATH_LETTERS = {}
for i = 0, 1023 do
    local letter = i % 52
    local plain = i < 676 and string.char(letter < 26 and 65 + letter or 71 + letter)
        or i >= 974 and tostring((i - 974) % 10) or nil
    MATH_LETTERS["\240\157" .. string.char(144 + math.floor(i / 64), 128 + i % 64)] = plain
end

--- Appends the lowercase words of text from the PDF to `list`.
local function addWords(list, text)
    -- These, and emoji, stick to the word beside them.
    text = text:gsub("[\240-\244][\128-\191]+", function(character)
        return " " .. (MATH_LETTERS[character] or character) .. " "
    end)
    -- Quotes, dashes, minus and the like are not words.
    text = text:gsub("\226\128[\128-\191]", " "):gsub("\226\136\146", " ")
    -- Arrows and the like (U+2100 to U+2BFF) stick to the word beside them.
    text = text:gsub("\226[\132-\175][\128-\191]", " %0 ")
    text = plainLetters(text):gsub(IDEOGRAPH, " %0 ")
    -- Digits are apart from letters, as a footnote's mark sticks to the word.
    text = text:gsub("(%d)([%a\128-\255])", "%1 %2"):gsub("([%a\128-\255])(%d)", "%1 %2")
    for word in text:gmatch("[%w\128-\255]+") do
        list[#list + 1] = word:lower()
    end
end

-- Scores of the alignment.
local GAP = -1.2       -- a word that only one side has
local MISMATCH = -2    -- two different words
local SKIP_GROUP = -1  -- words of the source that may not be shown, see `skips`
local INSERT = -5      -- any number of words in the middle of the selection: a figure
local CONTEXT = 10       -- words around a passage of the source, see Anchor.passage()
local LEAST_AROUND = 0.5 -- how much of the words around a passage has to fit
local INSERT_FROM = math.floor(INSERT / -GAP) - 1
local SKIP_WILD = { ref = -0.5, mark = -0.5, math = -0.5, macro = 0 } -- something unknown that shows nothing

local function matchScore(word)
    return 1 + math.min(#word, 6) / 6
end

-- What a word of the PDF scores as the first and as a later word of something
-- unknown. ("Section", or a name in a citation, is a long word.)
local WILD_SCORE = {
    ref = { number = { 0.7, 0.1 }, short = { 0.2, -0.2 }, long = { 0.2, -0.2 } },
    mark = { number = { 0.7, -math.huge }, short = { 0.2, -math.huge }, long = { 0.2, -math.huge } },
    math = { number = { 0.3, -0.1 }, short = { 0.4, 0 }, long = { -0.4, -0.4 }, own = { 0.7, 0.15 } },
    macro = { number = { -0.2, -0.7 }, short = { -0.2, -0.7 }, long = { -0.2, -0.7 } },
}
local ENDING = 2.5 -- for ending with the same punctuation; more than two GAPs, as in "5.1"

local function kindOf(word)
    if word:find("^%d") then return "number" end
    local _, letters = word:gsub("[^\128-\191]", "")
    return letters <= 3 and "short" or "long"
end

--- Whether a word of the PDF is where something unknown ends, by the
-- punctuation after it in the source.
local function isEnding(ending, page_word)
    if page_word:sub(-#ending) ~= ending then return false end
    -- "5.2." or "C.", but not "al."
    return ending ~= "." or page_word:find("[%d%)%]]%.$") ~= nil or page_word:find("^%a%.$") ~= nil
end

--- The best place to go on from after words left out in the middle, see INSERT.
-- @return how many words back, or nil when none is better than `least`
local function insertedFrom(scores, first, from, to, least)
    local best
    for k = from, to do
        if first[k] > 0 and scores[k] > least then least, best = scores[k], k end
    end
    return best
end

--- Aligns words from the PDF with the source: all selected words, anywhere in
-- the source, allowing for words that only one side has. (Smith-Waterman, but
-- with the whole selection; Emacs's pdf-tools finds a clicked word in a
-- similar way.) The words around the selection count only as far as they fit:
-- next to a caption, or at the end of a column, they are from another place.
-- @param wanted list of words; a, b: the part of it that was selected, the
--   rest being the text around it
-- @return list of { first, last (token indexes), score }, best first, not
--   overlapping
local function align(tokens, wanted, a, b)
    local m = #wanted
    local scores, pairs_of, kinds = {}, {}, {}
    for i = 1, m do
        scores[i], kinds[i] = matchScore(wanted[i]), kindOf(wanted[i])
        pairs_of[i] = i > 1 and wanted[i - 1] .. wanted[i] or false -- "signifi- cant"
    end
    -- For each number i of words used: best score, and the first and last
    -- token matched with the selected part (0: none yet).
    local function newRow() return { s = {}, first = {}, last = {} } end
    local before, previous, row = newRow(), newRow(), newRow()
    -- (The rows are arguments, not upvalues, to keep the loop below fast.)
    local function restart(last_row, row_before)
        for i = 0, m do
            last_row.s[i], last_row.first[i], last_row.last[i] = math.max(0, i - a + 1) * GAP, 0, 0
            row_before.s[i], row_before.first[i], row_before.last[i] = -math.huge, 0, 0
        end
    end
    restart(previous, before)
    local saved = {} -- rows from before the tokens that others skip back to
    local found = {}
    for j, token in ipairs(tokens) do
        if token.barrier then
            restart(previous, before)
            goto continue
        end
        local text, wild = token.text, token.wild
        local s, first, last = row.s, row.first, row.last
        local ps, pfirst, plast = previous.s, previous.first, previous.last
        s[0], first[0], last[0] = 0, 0, 0
        local joined = token.glued and tokens[j - 1].text and tokens[j - 1].text .. text
        if token.skipped_from then
            local copy = newRow()
            for i = 0, m do copy.s[i], copy.first[i], copy.last[i] = ps[i], pfirst[i], plast[i] end
            saved[token] = copy
        end
        local wild_score, has = wild and WILD_SCORE[wild], token.has
        local run, run_first, run_last = -math.huge, 0, 0 -- inside a wild token
        for i = 1, m do
            -- Leave out this token, or this word.
            local best, f, l = ps[i] + (wild and SKIP_WILD[wild] or GAP), pfirst[i], plast[i]
            if s[i - 1] + GAP > best then best, f, l = s[i - 1] + GAP, first[i - 1], last[i - 1] end
            local selected = i >= a and i <= b
            if wild then
                local score = wild_score[has and has[wanted[i]] and "own" or kinds[i]]
                local more, start = run + score[2], ps[i - 1] + score[1]
                if start >= more then
                    run, run_first, run_last = start, pfirst[i - 1], plast[i - 1]
                else
                    run = more
                end
                if selected then
                    if run_first == 0 then run_first = j end
                    run_last = j
                end
                if run > best then best, f, l = run, run_first, run_last end
            else
                local from, from_row, back
                if text == wanted[i] then
                    from, from_row, back = ps[i - 1] + scores[i], previous, 1
                    if selected and i + INSERT_FROM >= a then
                        local k = insertedFrom(ps, pfirst, a, i + INSERT_FROM, ps[i - 1] - INSERT)
                        if k then from, back = ps[k] + INSERT + scores[i], i - k end
                    end
                else
                    from, from_row, back = ps[i - 1] + MISMATCH, previous, 1
                    if text == pairs_of[i] and ps[i - 2] + scores[i] > from then
                        from, back = ps[i - 2] + scores[i], 2
                    end
                end
                if joined == wanted[i] and before.s[i - 1] + scores[i] > from then
                    from, from_row, back = before.s[i - 1] + scores[i], before, 1
                end
                if from >= best then
                    best, f, l = from, from_row.first[i - back], from_row.last[i - back]
                    if selected or (back == 2 and i - 1 >= a and i - 1 <= b) then
                        if f == 0 then f = from_row == before and j - 1 or j end
                        l = j
                    end
                end
            end
            if i < a and best < 0 then best = 0 end -- leaves out the words before
            s[i], first[i], last[i] = best, f, l
        end
        local stop = b -- leaves out the words after this one
        for i = b + 1, m do
            if s[i] > s[stop] then stop = i end
        end
        if first[stop] > 0 and s[stop] > 0 then
            found[#found + 1] = { first = first[stop], last = last[stop], score = s[stop] }
        end
        if token.skips then
            for _, start in ipairs(token.skips) do
                local copy = saved[start]
                for i = 1, m do
                    if copy.s[i] + SKIP_GROUP > s[i] then
                        s[i], first[i], last[i] = copy.s[i] + SKIP_GROUP, copy.first[i], copy.last[i]
                    end
                end
            end
        end
        before, previous, row = previous, row, before
        ::continue::
    end
    table.sort(found, function(x, y)
        if x.score ~= y.score then return x.score > y.score end
        return x.first < y.first
    end)
    local kept, taken = {}, {}
    for _, candidate in ipairs(found) do
        local free = true
        for j = candidate.first, candidate.last do
            if taken[j] then free = false break end
        end
        if free then
            kept[#kept + 1] = candidate
            for j = candidate.first, candidate.last do taken[j] = true end
        end
    end
    return kept
end

--- Picks, among candidates about as good as the best one, the nearest to
-- the hinted line.
-- @return the candidate, whether it is the only one, and whether another one
--   is just as near
local function choose(candidates, starts, hint_line)
    local good = {}
    for _, candidate in ipairs(candidates) do
        if candidate.score >= candidates[1].score - 1 then good[#good + 1] = candidate end
    end
    if not hint_line then return good[1], #good == 1, #good > 1 end
    local best, best_distance, ambiguous = nil, math.huge, false
    for _, candidate in ipairs(good) do
        local distance = math.abs(lineOf(starts, candidate.first) - hint_line)
        if distance < best_distance then
            best, best_distance, ambiguous = candidate, distance, false
        elseif distance == best_distance then
            ambiguous = true
        end
    end
    return best, #good == 1, ambiguous
end

--- Locates `selection` (text copied from the PDF) in `source`.
-- @param hint_line optional 1-based line number near which to look
-- @param context optional { before = text, after = text } around the
--   selection in the PDF, to tell repeated passages apart
-- @return { first = byte index, last = byte index, exact = bool,
--   unique = bool, ambiguous = bool, score = number } or nil when the text cannot be found.
--   `exact`: the text appears literally; `ambiguous`: it was not clear which
--   of several places near the hinted line is meant, or that it is this one
function Anchor.find(source, selection, hint_line, context)
    selection = cleanSelection(selection or "")
    if selection == "" then return nil end
    local starts = lineStarts(source)

    local wanted = {}
    if context then addWords(wanted, cleanSelection(context.before or "")) end
    local a = #wanted + 1
    addWords(wanted, selection)
    local b = #wanted
    if context then addWords(wanted, cleanSelection(context.after or "")) end

    local tokens, aligned, fitting = nil, {}, {}
    -- Without a hint this may be the wrong file, so ask for more.
    local least = hint_line and 0.2 or 0.5
    if b >= a then
        tokens = tokensOf(source)
        local possible = 0
        for i = 1, #wanted do possible = possible + matchScore(wanted[i]) end
        for _, candidate in ipairs(align(tokens, wanted, a, b)) do
            local place = { first = tokens[candidate.first].first, last = tokens[candidate.last].last,
                score = candidate.score }
            if candidate.score >= 0.2 * possible then fitting[#fitting + 1] = place end
            if candidate.score >= least * possible then aligned[#aligned + 1] = place end
        end
    end

    -- Literal matches decide the exact range; the alignment decides which.
    local literal = findLiteral(source, selection)
    for _, match in ipairs(literal) do
        match.score = 0
        for _, other in ipairs(fitting) do
            if match.first <= other.last and match.last >= other.first then
                match.score = math.max(match.score, other.score)
            end
        end
    end
    table.sort(literal, function(x, y)
        if x.score ~= y.score then return x.score > y.score end
        return x.first < y.first
    end)
    --- Whether the PDF shows something of it: not in a comment or a \label.
    local function isShown(match)
        for _, token in ipairs(tokens or {}) do
            if token.first and token.first <= match.last and token.last >= match.first then return true end
        end
        return tokens == nil
    end
    local exact, best, unique, ambiguous
    while true do
        exact = #literal > 0
        -- Unless the text around it says that it is somewhere else, where it is
        -- not literal: "ViT" that a macro wrote, say.
        if exact and context and aligned[1] and aligned[1].score > literal[1].score + 1 then
            exact = false
        end
        if not exact and #aligned == 0 then return nil end
        best, unique, ambiguous = choose(exact and literal or aligned, starts, hint_line)
        if not exact or best.score > 0 or isShown(best) then break end
        for i, match in ipairs(literal) do
            if match == best then table.remove(literal, i) break end
        end
    end
    -- One of several citations, say: no guessing.
    if not exact and ambiguous then return nil end
    -- Nothing around it fits: this may be a word from a figure or the reference
    -- list that happens to be here too. Unless SyncTeX says that it is here,
    -- and not in an image.
    if exact and context and best.score == 0 then
        local distance = hint_line and math.abs(lineOf(starts, best.first) - hint_line) or math.huge
        if distance > 3 or distance > 0
            and source:sub(starts[hint_line] or 1, (starts[hint_line + 1] or 0) - 1):find("\\include%a") then
            ambiguous = true
        end
    end
    return { first = best.first, last = best.last, exact = exact, unique = unique, ambiguous = ambiguous,
        score = best.score }
end

--- A passage of the source with the words around it, to find in the PDF with
-- findPassage().
-- @return { tokens = , a = , b = the part of the tokens that is the passage },
--   or nil when it has no words
function Anchor.passage(source, first, last)
    local tokens = tokensOf(source)
    -- The text of footnotes comes after the rest, each behind a barrier. A
    -- passage inside one is there; the text around it only has its mark.
    local a, b
    for i, token in ipairs(tokens) do
        if token.barrier then
            if a then break end
        elseif token.last >= first and token.first <= last
            and not (token.wild == "mark" and token.first < first and token.last > last) then
            a, b = a or i, i
        end
    end
    if not a then return nil end

    -- Takes the words on each side, but no figures and long notes: they may
    -- be elsewhere in the PDF, or not at all.
    local index, group_end = {}, {}
    for i, token in ipairs(tokens) do index[token] = i end
    for i, token in ipairs(tokens) do
        for _, start in ipairs(token.skips or {}) do
            if i - index[start] > 8 then group_end[index[start]] = i end
        end
    end
    local group_start = {}
    for start, stop in pairs(group_end) do
        group_start[stop] = math.min(start, group_start[stop] or start)
    end
    local taken = {}
    for i = a, b do taken[#taken + 1] = i end
    local caption = tokens[a].caption
    local function take(i, step, jumps)
        local count = 0
        while tokens[i] and not tokens[i].barrier and count < CONTEXT
            and (not caption or tokens[i].caption == caption) do
            if jumps[i] then
                i = jumps[i]
            else
                table.insert(taken, step > 0 and #taken + 1 or 1, i)
                if tokens[i].text then count = count + 1 end
            end
            i = i + step
        end
    end
    take(a - 1, -1, group_start)
    local before = #taken - (b - a + 1)
    take(b + 1, 1, group_end)

    local passage = { tokens = {}, a = before + 1, b = before + b - a + 1 }
    local position = {}
    for k, i in ipairs(taken) do
        local token = tokens[i]
        position[token] = k
        local copy = { text = token.text, wild = token.wild, has = token.has, ending = token.ending,
            glued = token.glued and taken[k - 1] == i - 1 }
        for _, start in ipairs(token.skips or {}) do
            if position[start] then
                copy.skips = copy.skips or {}
                table.insert(copy.skips, position[start])
                passage.tokens[position[start]].skipped_from = true
            end
        end
        passage.tokens[k] = copy
    end
    return passage
end

--- The words of a PDF page as findPassage() needs them.
-- @param page_words list of { word, x0, y0, x1, y1 } in reading order
-- @return list of { text, index = in page_words, kind = see WILD_SCORE, raw =
--   the word itself, on the last part of it, split = whether it may go on in
--   the next one }, with `set`, the words that are on it
function Anchor.wordsOf(page_words)
    local list, texts = {}, {}
    for index, page_word in ipairs(page_words) do
        local before = #texts
        addWords(texts, cleanSelection(page_word.word))
        for i = before + 1, #texts do list[i] = { text = texts[i], index = index, kind = kindOf(texts[i]) } end
        if #texts > before then
            list[#texts].raw = page_word.word
            list[#texts].split = page_word.word:find("%-$") ~= nil
        end
    end
    list.set = {}
    for i, word in ipairs(list) do
        list.set[word.text] = true
        if word.split and list[i + 1] then list.set[word.text .. list[i + 1].text] = true end
    end
    return list
end

--- Finds a passage of the source on a page of the PDF: align() the other way
-- around. The whole passage has to be there, except for what the PDF may not
-- show; the words around it count as far as they fit.
-- @param words, following what wordsOf() returned for the page and, if there
--   is one, the next page, where the passage may go on
-- @return list of { first, last (indexes in page_words), score } above the
--   least score that means something, best first, not overlapping; and the best
--   score when nothing on the page is taken for the passage
local function placesOn(passage, words, following)
    local tokens, a, b = passage.tokens, passage.a, passage.b
    local on_page = #words
    local n = on_page + math.min(following and #following or 0, #tokens + 10)
    local text, split, raw, kinds = {}, {}, {}, {}
    for j = 1, n do
        local word = j <= on_page and words[j] or following[j - on_page]
        text[j], split[j], raw[j], kinds[j] = word.text, word.split, word.raw, word.kind
    end
    -- Half of the passage and some of the words around it, or it may be a
    -- similar phrase, when this PDF does not have the passage.
    local least, around = 0, 0
    for i, token in ipairs(tokens) do
        if token.text and i >= a and i <= b then
            least = least + matchScore(token.text) / 2
        elseif token.text then
            around = around + matchScore(token.text)
        end
    end
    least = math.max(least + LEAST_AROUND * around, 3.5) -- two words or more

    -- For each number j of words passed: best score, and the first and last
    -- word matched with the passage (0: none yet).
    local function newRow() return { s = {}, first = {}, last = {} } end
    local before, previous, row = newRow(), newRow(), newRow()
    for j = 0, n do
        previous.s[j], previous.first[j], previous.last[j] = 0, 0, 0
        before.s[j], before.first[j], before.last[j] = -math.huge, 0, 0
    end
    local saved, found, absent = {}, {}, 0
    for i, token in ipairs(tokens) do
        local s, first, last = row.s, row.first, row.last
        local ps, pfirst, plast = previous.s, previous.first, previous.last
        if token.skipped_from then
            local copy = newRow()
            for j = 0, n do copy.s[j], copy.first[j], copy.last[j] = ps[j], pfirst[j], plast[j] end
            saved[i] = copy
        end
        local wild, want, ending = token.wild, token.text, token.ending
        local score = want and matchScore(want)
        local joined = token.glued and tokens[i - 1].text and tokens[i - 1].text .. want
        local inside = i >= a and i <= b
        local missing = wild and SKIP_WILD[wild] or GAP
        local wild_score, has = wild and WILD_SCORE[wild], token.has
        local run, run_first, run_last = -math.huge, 0, 0 -- inside a wild token
        -- A figure, or the end of the page, may come in between; rather
        -- before or after the passage than in the middle of it.
        local other, other_at = -math.huge, 0
        local insert = (i == a or i > b) and INSERT or INSERT - 1
        for j = 0, n do
            -- Leave out this token, or this word.
            local best, f, l = ps[j] + missing, pfirst[j], plast[j]
            if j > 0 then
                if s[j - 1] + GAP > best then best, f, l = s[j - 1] + GAP, first[j - 1], last[j - 1] end
                local from, from_first, from_last, start = -math.huge, 0, 0, j
                if i >= a and ps[j - 1] > other then
                    other, other_at = ps[j - 1], j - 1
                end
                if wild then
                    -- (Without the -0.11 it would go on through a table of numbers.)
                    local word_score = wild_score[has and has[text[j]] and "own" or kinds[j]]
                    local more = run + word_score[2] - 0.11
                    local new = ps[j - 1] + word_score[1]
                    if i == a and other + insert > ps[j - 1] then
                        new = new - ps[j - 1] + other + insert
                    end
                    if new >= more then
                        run, run_first, run_last = new, pfirst[j - 1], plast[j - 1]
                    else
                        run = more
                    end
                    if inside then
                        if run_first == 0 then run_first = j end
                        run_last = j
                    end
                    from, from_first, from_last = run, run_first, run_last
                    if ending and raw[j] and isEnding(ending, raw[j]) then from = from + ENDING end
                else
                    if text[j] == want then
                        from, from_first, from_last = ps[j - 1] + score, pfirst[j - 1], plast[j - 1]
                        if other + insert + score > from then
                            from, from_first, from_last = other + insert + score, pfirst[other_at], plast[other_at]
                        end
                    else
                        from, from_first, from_last = ps[j - 1] + MISMATCH, pfirst[j - 1], plast[j - 1]
                        if j > 1 and split[j - 1] and text[j - 1] .. text[j] == want and ps[j - 2] + score > from then
                            from, from_first, from_last = ps[j - 2] + score, pfirst[j - 2], plast[j - 2]
                            start = j - 1
                        end
                    end
                    if joined == text[j] and before.s[j - 1] + score > from then
                        from, from_first, from_last = before.s[j - 1] + score, before.first[j - 1], before.last[j - 1]
                    end
                    if inside or (joined == text[j] and i - 1 == b) then
                        if from_first == 0 then from_first = start end
                        from_last = j
                    end
                end
                if from >= best then best, f, l = from, from_first, from_last end
            end
            if i < a and best < 0 then best, f, l = 0, 0, 0 end -- leaves out the words before
            s[j], first[j], last[j] = best, f, l
        end
        for _, start in ipairs(token.skips or {}) do
            local copy = saved[start]
            for j = 0, n do
                if copy.s[j] + SKIP_GROUP > s[j] then
                    s[j], first[j], last[j] = copy.s[j] + SKIP_GROUP, copy.first[j], copy.last[j]
                end
            end
        end
        if i >= b then -- leaves out the words after this one
            for j = 1, n do
                if first[j] == 0 then
                    absent = math.max(absent, s[j])
                elseif s[j] >= least and first[j] <= on_page then
                    found[#found + 1] = { first = first[j], last = math.min(last[j], on_page), score = s[j] }
                end
            end
        end
        before, previous, row = previous, row, before
    end
    table.sort(found, function(x, y)
        if x.score ~= y.score then return x.score > y.score end
        if x.first ~= y.first then return x.first < y.first end
        return x.last < y.last
    end)
    local kept = {}
    for _, candidate in ipairs(found) do
        local free = true
        for _, other in ipairs(kept) do
            if candidate.first <= other.to and candidate.last >= other.from then free = false break end
        end
        if free then
            kept[#kept + 1] = { from = candidate.first, to = candidate.last, score = candidate.score,
                first = words[candidate.first].index, last = words[candidate.last].index }
        end
    end
    return kept, absent
end

--- Finds a passage of the source in the PDF.
-- @param passage what passage() returned
-- @param count number of pages
-- @param wordsOn function(page) returning what wordsOf() did for it
-- @return page, index of its first and last word there; nil unless there is
--   one clear place
function Anchor.findPassage(passage, count, wordsOn)
    -- What a page can score at most, to try the likely ones first and stop when
    -- the others cannot come near.
    local pages = {}
    for page = 1, count do
        local set, next_set = wordsOn(page).set, page < count and wordsOn(page + 1).set or {}
        local most = 0
        for _, token in ipairs(passage.tokens) do
            if token.wild then
                most = most + 0.7 + (token.ending and ENDING or 0)
            elseif set[token.text] or next_set[token.text] then
                most = most + matchScore(token.text)
            end
        end
        pages[page] = { page = page, most = most }
    end
    table.sort(pages, function(x, y)
        if x.most ~= y.most then return x.most > y.most end
        return x.page < y.page
    end)
    local best, best_page, second, absent = nil, nil, 0, 0
    for _, candidate in ipairs(pages) do
        if best and candidate.most <= best.score - 1 then break end
        local page = candidate.page
        local places, without = placesOn(passage, wordsOn(page), page < count and wordsOn(page + 1) or nil)
        absent = math.max(absent, without)
        for _, place in ipairs(places) do
            if not best or place.score > best.score then
                best, best_page, second = place, page, best and best.score or 0
            else
                second = math.max(second, place.score)
            end
        end
    end
    -- Two places that are about as good: which one?
    if not best or second > best.score - 1 or absent > best.score then return nil end
    return best_page, best.first, best.last
end

--- The words around a highlight, for find().
-- @param page_words list of { word, x0, y0, x1, y1 } in reading order
-- @param boxes the highlight's rectangles { x, y, w, h } on that page
-- @return { before = text, after = text } or nil when the highlight is not found
function Anchor.context(page_words, boxes)
    local first, last
    for i, word in ipairs(page_words) do
        local x, y = (word.x0 + word.x1) / 2, (word.y0 + word.y1) / 2
        for _, box in ipairs(boxes or {}) do
            if x >= box.x and x <= box.x + box.w and y >= box.y and y <= box.y + box.h then
                first, last = first or i, i
                break
            end
        end
    end
    if not first then return nil end
    local function text(from, to)
        local out = {}
        for i = math.max(1, from), math.min(#page_words, to) do out[#out + 1] = page_words[i].word end
        return table.concat(out, " ")
    end
    return { before = text(first - 8, first - 1), after = text(last + 1, last + 8) }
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
-- as equal to any other, so line breaks in the source are left alone; except
-- that a blank line, which starts a paragraph, is not equal to a space.
-- @return offset of the change within `old` (0-based bytes), removed text, inserted text
function Anchor.minimalEdit(old, new)
    local function isSpace(byte)
        return byte == 32 or (byte >= 9 and byte <= 13)
    end
    local function isContinuation(byte)
        return byte ~= nil and byte >= 0x80 and byte < 0xC0
    end

    -- The other end of the whitespace at i.
    local function past(text, i, step)
        while i >= 1 and i <= #text and isSpace(text:byte(i)) do i = i + step end
        return i
    end
    local function isBlankLine(space) return space:find("\n[^\n]*\n") ~= nil end

    -- i, j: first bytes of old/new that are not part of the common beginning.
    local i, j = 1, 1
    while i <= #old and j <= #new do
        local a, b = old:byte(i), new:byte(j)
        if isSpace(a) and isSpace(b) then
            local after_i, after_j = past(old, i, 1), past(new, j, 1)
            if isBlankLine(old:sub(i, after_i - 1)) ~= isBlankLine(new:sub(j, after_j - 1)) then break end
            i, j = after_i, after_j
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
            local before_p, before_q = past(old, p, -1), past(new, q, -1)
            if isBlankLine(old:sub(before_p + 1, p)) ~= isBlankLine(new:sub(before_q + 1, q)) then break end
            p, q = math.max(before_p, i - 1), math.max(before_q, j - 1)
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
