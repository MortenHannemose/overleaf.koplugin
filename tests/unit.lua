-- Offline unit tests. Usage (from the KOReader directory):
--   ./luajit <repo>/tests/unit.lua <repo>
require("setupkoenv")
package.path = arg[1] .. "/overleaf.koplugin/?.lua;" .. package.path
local util = require("ol/util")
local Anchor = require("ol/anchor")
local Realtime = require("ol/realtime")

local failures, count = 0, 0
local function eq(label, got, want)
    count = count + 1
    if got ~= want then
        failures = failures + 1
        print("FAIL " .. label .. "\n  got:  " .. tostring(got) .. "\n  want: " .. tostring(want))
    end
end

-- Credentials
local c = util.parseCredential("https://www.overleaf.com/project/5ed0e5181065a40001661f38/share#e065df20fe88")
eq("link kind", c.kind, "link"); eq("link id", c.project_id, "5ed0e5181065a40001661f38"); eq("link token", c.token, "e065df20fe88")
c = util.parseCredential('-H ^"Cookie: overleaf_session2=s^%^3Aabc.def^%^2Bx; GCLB=CM6H^" ^')
eq("curl cookie", c.value, "s%3Aabc.def%2Bx")
c = util.parseCredential("Cookie: a=b; overleaf_session2=s%3Aabc.def; GCLB=x")
eq("header cookie", c.value, "s%3Aabc.def")
eq("bare cookie", util.parseCredential("  s%3Aabc.def-_x \n").value, "s%3Aabc.def-_x")
eq("raw cookie", util.parseCredential("s:abc.d+f/g=").value, "s%3Aabc.d%2Bf%2Fg%3D")
eq("firefox row", util.parseCredential('overleaf_session2:"s%3Aabc.def%2Bx"').value, "s%3Aabc.def%2Bx")
eq("chrome row", util.parseCredential("overleaf_session2\ts%3Aabc.def\t.overleaf.com\t/\t2027").value, "s%3Aabc.def")
eq("row with raw cookie", util.parseCredential('overleaf_session2: "s:abc.d+f"').value, "s%3Aabc.d%2Bf")
eq("name only", util.parseCredential("overleaf_session2"), nil)
eq("garbage", util.parseCredential("hello world"), nil)

-- Instructions for the browser at hand
local Browser = require("ol/browser")
local WIN, MAC = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) ", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
eq("fn key on a Mac", Browser.loginSteps("(Macintosh) Firefox/140.0"):find("<b>fn</b>", 1, true) ~= nil, true)
eq("no fn key elsewhere", Browser.loginSteps("(X11; Linux) Firefox/140.0"):find("<b>fn</b>", 1, true), nil)
local KIT = "AppleWebKit/537.36 (KHTML, like Gecko) "
for _, case in ipairs({
    { "Firefox", "Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0", "Shift+F9", "Storage" },
    { "Firefox", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:140.0) Gecko/20100101 Firefox/140.0", "Shift+F9", "Storage" },
    { "Chrome", WIN .. KIT .. "Chrome/140.0.0.0 Safari/537.36", "F12", "Application" },
    { "Chrome", MAC .. KIT .. "Chrome/140.0.0.0 Safari/537.36", "Cmd+Option+I", "Application" },
    { "Edge", WIN .. KIT .. "Chrome/140.0.0.0 Safari/537.36 Edg/140.0.0.0", "F12", "Application" },
    { "Opera", WIN .. KIT .. "Chrome/140.0.0.0 Safari/537.36 OPR/120.0.0.0", "F12", "Application" },
    { "Safari", MAC .. "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", "Cmd+Option+I", "Storage" },
}) do
    local own = Browser.loginSteps(case[2]):match("^(.-)<details>")
    for i = 1, #case do
        if i ~= 2 then eq(case[1] .. " steps have " .. case[i], own:find(case[i], 1, true) ~= nil, true) end
    end
    eq(case[1] .. " steps filled", own:find("{{", 1, true), nil)
end
for _, phone in ipairs({ "Mozilla/5.0 (Linux; Android 15) " .. KIT .. "Chrome/140.0.0.0 Mobile Safari/537.36",
    "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Version/18.0 Mobile/15E148 Safari/604.1" }) do
    eq("phone recognised", select(3, Browser.detect(phone)), true)
end
for _, unknown in ipairs({ "", "curl/8" }) do
    eq("all browsers when unknown", Browser.loginSteps(unknown):find("(Firefox, Safari)", 1, true) ~= nil, true)
end
eq("no user agent", Browser.loginSteps(nil), Browser.loginSteps(""))

-- Encoding
eq("utf16 ascii", util.utf16Length("abc"), 3)
eq("utf16 accents", util.utf16Length("é€"), 2)
eq("utf16 emoji", util.utf16Length("a😀b"), 4)
eq("byteToUtf16", util.byteToUtf16("é😀x", 7), 3)
eq("decode bytes", util.decodeByteString("caf\195\131\194\169"), "café")
eq("decode ascii", util.decodeByteString("plain"), "plain")
eq("uuid shape", util.uuid():match("^%x+%-%x+%-4%x+%-[89ab]%x+%-%x+$") ~= nil, true)
eq("object id", #util.newObjectId(), 24)

-- Packets
local M = "\239\191\189"
local packets = Realtime._splitPackets(M .. "3" .. M .. "2::" .. M .. "5" .. M .. "5:::é")
eq("packet count", #packets, 2); eq("packet 1", packets[1], "2::"); eq("packet 2", packets[2], "5:::é")
eq("single packet", Realtime._splitPackets("1::")[1], "1::")

-- Anchoring
local src = table.concat({
    "\\section{Intro}",                                   -- 1
    "We study the problem of anchoring. The method is",   -- 2
    "simple and \\emph{very} effective in practice.",      -- 3
    "% a comment",                                        -- 4
    "The method is simple, as Figure~\\ref{fig:a} shows.", -- 5
    "Na\\\"ive users find the efficient workflow useful.", -- 6
    "The method is repeated here. The method is repeated here.", -- 7
}, "\n")
local function span(m) return m and src:sub(m.first, m.last) end

local m = Anchor.find(src, "problem of anchoring. The method is simple and")
eq("exact across newline", span(m), "problem of anchoring. The method is\nsimple and"); eq("exact flag", m.exact, true)
do -- a displayed formula is one piece, whichever part of it is selected
    local display = "The preference is\n\\begin{equation}\np = \\frac{n_\\text{round}}{n_\\text{star}},\n\\end{equation}\nwhich is low when the bees do not care."
    for _, selected in ipairs{ "p = nround nstar ,", "nround" } do
        local f = Anchor.find(display, selected, 3, { before = "The preference is", after = "(1) which is low when the bees" })
        eq("whole formula: " .. selected, f and display:sub(f.first, f.last):match("^\\begin{equation}.*\\end{equation}$") ~= nil, true)
    end
    local f = Anchor.find(display, "preference is p = nround nstar , which is low", 3)
    eq("words and formula", f and display:sub(f.first, f.last):match("^preference.*low$") ~= nil, true)
end
m = Anchor.find(src, "simple and very effective in practice")
eq("fuzzy through \\emph", span(m), "simple and \\emph{very} effective in practice"); eq("fuzzy flag", m.exact, false)
m = Anchor.find(src, "the eﬃcient workﬂow useful")
eq("ligatures", span(m), "the efficient workflow useful")
m = Anchor.find(src, "The method is", 5)
eq("hint picks line 5", m.first, src:find("The method is simple,", 1, true)); eq("not unique", m.unique, false)
m = Anchor.find(src, "The method is", 2)
eq("hint picks line 2", m.first, src:find("The method is", 1, true))
-- A coauthor added 40 lines above after the PDF was compiled, so SyncTeX's
-- line number (from the old compile) is 40 lines too small.
local added = string.rep("New paragraph.\n", 40)
local shifted = added .. src
m = Anchor.find(shifted, "simple and very effective in practice", 3)
eq("shifted source: found by text", m and shifted:sub(m.first, m.last), "simple and \\emph{very} effective in practice")
m = Anchor.find(shifted, "The method is simple, as", 5)
eq("shifted source: exact", m and m.first, shifted:find("The method is simple,", 1, true))
m = Anchor.find(src, "anchor- ing. The method")
eq("dehyphenate", span(m), "anchoring. The method")
m = Anchor.find(src, "as Figure 1 shows")
eq("ref becomes number", span(m) ~= nil, true)
eq("not found", Anchor.find(src, "completely unrelated words here"), nil)
eq("empty", Anchor.find(src, "  "), nil)
m = Anchor.line(src, 3)
eq("line fallback", span(m), "simple and \\emph{very} effective in practice.")
eq("line out of range", Anchor.line(src, 99), nil)
local words_src = "Not every result, but very nice."
m = Anchor.find(words_src, "very")
eq("whole word preferred in source", m and words_src:sub(m.first - 1, m.last + 1), " very ")
eq("part of a word still found", (function() local w = Anchor.find("everything", "very") return w and w.first end)(), 2)
m = Anchor.find(src, "and very effective")
eq("command names are not words", span(m), "and \\emph{very} effective")

-- Commands that read differently in the PDF, and the words around a highlight
local cites = table.concat({
    "\\newcommand{\\ours}{Our Method}",                                                     -- 1
    "As \\cref{sec:a} shows, \\ours{} beats earlier work~\\citep[see][p.~3]{smith2020,li} by far. % old \\cite{x}", -- 2
    "The gain $g > 0$ is small \\cite{b}, but \\ours is fast \\cite{c}, and the gain grows.",  -- 3
}, "\n")
local function hit(selection, line, before, after)
    local found_match = Anchor.find(cites, selection, line, before and { before = before, after = after } or nil)
    return found_match and cites:sub(found_match.first, found_match.last), found_match
end
eq("starts with a reference", hit("Section 3.2 shows, Our Method beats", 2), "\\cref{sec:a} shows, \\ours{} beats")
eq("ends with a citation", hit("beats earlier work (see Smith et al., 2020, p. 3; Li, 2021)", 2), "beats earlier work~\\citep[see][p.~3]{smith2020,li}")
eq("formula inside", hit("The gain g > 0 is small", 3), "The gain $g > 0$ is small")
eq("only a citation: no guessing", hit("[7]", 3), nil)
eq("only a citation, with context", hit("[7]", 3, "but Our Method is fast", ", and the gain"), "\\cite{c}")
eq("only a macro, with context", hit("Our Method", 3, "is small [6], but", "is fast [7]"), "\\ours")
local again, again_match = hit("gain", 3, "is fast [7], and the", "grows.")
eq("repeated word, with context", again_match and again_match.first, cites:find("gain grows", 1, true)); eq("still exact", again_match and again_match.exact, true)
eq("not ambiguous with context", again_match and again_match.ambiguous, false)
again, again_match = hit("gain", 3); eq("ambiguous without context", again_match and again_match.ambiguous, true)
eq("comments are not text", hit("old [9]", 2), nil)
eq("hyphenated in the PDF", hit("beats ear- lier work", 2), "beats earlier work")
-- In a caption, the words around it on the page belong to other text.
local caption = "Deep models are slow.\n\\caption{Results on COCO. See also Table~\\ref{tab:b} for better results.}\nTraining deep models takes time."
local in_caption = Anchor.find(caption, "Table 9 for better results.", 3, { before = "on COCO. See also", after = "deep models are slow. Training deep models takes" })
eq("caption next to other text", in_caption and caption:sub(in_caption.first, in_caption.last), "Table~\\ref{tab:b} for better results")
-- Commands whose text is partly hidden, or not what the source says
local commands = "\\newcommand{\\ours}{Our \\emph{New} Method}\nSee \\href{http://x.org/page}{the project page} and \\textcolor{red}{this part} of \\gls{api} docs. \\todo{ask Bob}Then \\ours wins."
local function shows(selection)
    local at = Anchor.find(commands, selection, 2)
    return at and commands:sub(at.first, at.last)
end
eq("link text", shows("See the project page and"), "See \\href{http://x.org/page}{the project page} and")
eq("inside a link", shows("project page"), "project page"); eq("coloured text", shows("and this part of"), "and \\textcolor{red}{this part} of")
eq("glossary entry", shows("part of application programming interface docs"), "part} of \\gls{api} docs")
eq("hidden note", shows("docs. Then"), "docs. \\todo{ask Bob}Then")
eq("own command, looked up", shows("Our New Method"), "\\ours"); eq("own command, in a sentence", shows("Then Our New Method wins"), "Then \\ours wins")
eq("command that uses itself", Anchor.find("\\def\\a{\\a b}\nword \\a here", "word b here", 2) ~= nil, true)

-- Footnotes: a mark in the sentence, the text elsewhere
local noted = "It is easy to train\\footnote{With a rate of 0.1, it \\emph{starts} at once.} and fast.\nMore text."
local function noteAt(selection)
    local at = Anchor.find(noted, selection, 1)
    return at and noted:sub(at.first, at.last)
end
eq("across a footnote", noteAt("easy to train5 and fast"), "easy to train\\footnote{With a rate of 0.1, it \\emph{starts} at once.} and fast")
eq("before a footnote", noteAt("easy to train"), "easy to train"); eq("in a footnote", noteAt("it starts at once"), "it \\emph{starts} at once")
eq("start of a footnote", noteAt("5With a rate of 0.1"), "With a rate of 0.1")

-- Letters written as commands, and source or PDF text that the other side lacks
local function foundIn(text, selection)
    text = "Some words come before it.\n\n" .. text .. "\n\nOther words come after it."
    local at = Anchor.find(text, selection, 3)
    return at and text:sub(at.first, at.last)
end
eq("accent", foundIn("by Schr\\\"odinger we know", "Schrödinger"), "Schr\\\"odinger")
eq("accent apart in the PDF", foundIn("by Schr\\\"odinger we know", "Schr¨odinger we"), "Schr\\\"odinger we")
eq("accent in braces", foundIn("by Fran\\c{c}ois and Poincar{\\'e} here", "François and Poincaré"), "Fran\\c{c}ois and Poincar{\\'e}")
eq("Danish letters", foundIn("in \\AA rhus eat sm\\o rrebr\\o d daily", "Århus eat smørrebrød"), "\\AA rhus eat sm\\o rrebr\\o d")
eq("letter in braces", foundIn("in K{\\o}benhavn now", "København"), "K{\\o}benhavn")
eq("a line break is no accent", foundIn("it ends\\\\other line", "ends other line"), "ends\\\\other line")
eq("hyphenation hint", foundIn("our hyper\\-parameter is cheap", "hyperparameter"), "hyper\\-parameter")
eq("hidden remark", foundIn("results are strong \\note{Bob: are they really that strong?} and stable", "results are strong and stable"),
    "results are strong \\note{Bob: are they really that strong?} and stable")
eq("shown argument", foundIn("results are \\note{really very strong} and stable", "are really very strong and"), "are \\note{really very strong} and")
eq("iffalse", foundIn("paper \\iffalse old remark \\fi reads well now", "paper reads well now"), "paper \\iffalse old remark \\fi reads well now")
eq("comment environment", foundIn("paper\n\\begin{comment}\nold remark\n\\end{comment}\nreads well now", "paper reads well now"),
    "paper\n\\begin{comment}\nold remark\n\\end{comment}\nreads well now")
eq("figure in the source", foundIn("the page ends\n\\begin{figure}\\caption{All the many parts of our method}\\end{figure}\nand goes on here", "the page ends and goes on here"),
    "the page ends\n\\begin{figure}\\caption{All the many parts of our method}\\end{figure}\nand goes on here")
eq("figure in the PDF", foundIn("the page ends right here and continues on the next one",
    "ends right here Figure 3. Overview of our big method with all its parts. and continues on the next"), "ends right here and continues on the next")

local around = Anchor.context({ { word = "a", x0 = 0, y0 = 0, x1 = 8, y1 = 8 }, { word = "b", x0 = 10, y0 = 0, x1 = 18, y1 = 8 },
    { word = "c", x0 = 20, y0 = 0, x1 = 28, y1 = 8 } }, { { x = 9, y = 0, w = 10, h = 8 } })
eq("context before", around.before, "a"); eq("context after", around.after, "c")
eq("no context without a box", Anchor.context({}, nil), nil)

-- Widening a source range to whole {...} groups
local function widened(source, from, to)
    local first, last = Anchor.widen(source, source:find(from, 1, true), select(2, source:find(to, 1, true)))
    return source:sub(first, last)
end
local w = "a \\emph{very} big \\textbf{bold} end"
eq("widen closing brace", widened(w, "very", "big"), "\\emph{very} big")
eq("widen opening brace", widened(w, "big", "\\textbf{bo"), "big \\textbf{bold}")
eq("widen both", widened(w, "very", "bo"), "\\emph{very} big \\textbf{bold}")
eq("widen balanced", widened(w, "\\emph", "big"), "\\emph{very} big")
eq("widen plain", widened(w, "big", "big"), "big")
eq("widen escaped", widened("x \\} y", "}", "y"), "} y")
eq("widen after line break", widened("\\emph{a\\\\} b", "a", "b"), "\\emph{a\\\\} b")
local broken = "line one\\\\next line here"
m = Anchor.find(broken, "one next line")
eq("word after line break", m and broken:sub(m.first, m.last), "one\\\\next line")

local off, del, ins = Anchor.minimalEdit("recieve", "receive")
eq("minimal off", off, 3); eq("minimal del", del, "ie"); eq("minimal ins", ins, "ei")
off, del, ins = Anchor.minimalEdit("the cat", "the big cat")
eq("insert only", del, ""); eq("insert text", ins, "big "); eq("insert off", off, 4)
off, del, ins = Anchor.minimalEdit("naïve", "naève")
eq("multibyte del", del, "ï"); eq("multibyte ins", ins, "è")
off, del, ins = Anchor.minimalEdit("same", "same")
eq("no change", del .. ins, "")

off, del, ins = Anchor.minimalEdit("will recieve\nconfirmation", "will receive confirmation")
eq("keeps line break off", off, 8); eq("keeps line break del", del, "ie"); eq("keeps line break ins", ins, "ei")
off, del, ins = Anchor.minimalEdit("End. Start", "End.\n\nStart")
eq("new paragraph", off .. "|" .. del .. "|" .. ins, "4| |\n\n")
off, del, ins = Anchor.minimalEdit("End.\n\nStart", "End.\n \n\nStart now")
eq("same paragraph break", off .. "|" .. del .. "|" .. ins, "11|| now")
off, del, ins = Anchor.minimalEdit("a  b", "a b c")
eq("append del", del, ""); eq("append ins", ins, " c"); eq("append off", off, 4)
off, del, ins = Anchor.minimalEdit("one two three", "one three")
eq("delete word", ("one two three"):sub(1, off) .. ins .. ("one two three"):sub(off + #del + 1), "one three"); eq("delete word ins", ins, "")
off, del, ins = Anchor.minimalEdit("aaa", "aa")
eq("repeat del", #del, 1); eq("repeat ins", ins, "")

-- Dates
eq("iso utc", util.parseIsoUtc("1970-01-02T00:00:00.000Z"), 86400)
eq("iso bad", util.parseIsoUtc("yesterday"), nil)

-- Comments
local Comments = require("ol/comments")
local l, col = Comments._lineAndColumn("ab\ncdé\nfg", 7)
eq("comment line", l, 3); eq("comment column", col, 0)
l, col = Comments._lineAndColumn("ab\ncdé\nfg", 4)
eq("comment line 2", l, 2); eq("comment column 2", col, 1)
do -- order of the list
    local list = { { id = "deleted", quoted = "", offset = 1, doc_index = 1 }, { id = "p2", quoted = "a", page = 2, rects = {}, offset = 2, doc_index = 1 },
        { id = "missing", quoted = "b", offset = 9, doc_index = 1 }, { id = "p1", quoted = "c", page = 1, rects = {}, offset = 5, doc_index = 1 } }
    Comments.sort(list)
    eq("list order", list[1].id .. " " .. list[2].id .. " " .. list[3].id .. " " .. list[4].id, "missing p1 p2 deleted")
end
do -- line numbers in the margin of review copies
    local lines, table_ = {}, {}
    for i = 1, 6 do
        lines[#lines + 1] = { word = "word", x0 = 50, x1 = 80, y0 = i * 10, y1 = i * 10 + 8 }
        lines[#lines + 1] = { word = tostring(97 + i), x0 = i < 3 and 305 or 300, x1 = 315, y0 = i * 10, y1 = i * 10 + 8 }
        table_[#table_ + 1] = { word = tostring(i < 5 and i or 9), x0 = 50, x1 = 55, y0 = i * 10, y1 = i * 10 + 8 }
    end
    lines[#lines + 1] = { word = "100", x0 = 60, x1 = 70, y0 = 30, y1 = 38 }
    local kept = Comments.withoutLineNumbers(lines)
    eq("line numbers left out", #kept, 7); eq("other numbers stay", kept[7].word, "100")
    eq("short columns stay", #Comments.withoutLineNumbers(table_), 6)
end
local alphabet = "abcdefghjkmnpqrstuvwxyz23456789"
local k1, k2 = util.secretString(alphabet, 4), util.secretString(alphabet, 4)
eq("key length", #k1, 4)
eq("key alphabet", k1:match("^[a-hjkmnp-z2-9]+$") ~= nil, true)
eq("keys differ", k1 ~= k2 or util.secretString(alphabet, 4) ~= k1, true)

-- Text helpers
eq("url round trip", util.urlDecode(util.urlEncode("a b&c=d/é+")), "a b&c=d/é+")
eq("url plus is space", util.urlDecode("a+b%2B"), "a b+")
eq("html escape", util.htmlEscape('<a href="x">&</a>'), "&lt;a href=&quot;x&quot;&gt;&amp;&lt;/a&gt;")
eq("trim", util.trim("  a b \n"), "a b")
eq("skip utf16 pair", util.skipUtf16("😀x", 1, 2), 5)
eq("skip utf16 short", util.skipUtf16("éx", 1, 1), 3)
eq("decode wide char", util.decodeByteString("caf\195\131\226\130\172"), "caf\195\131\226\130\172")
eq("decode truncated", util.decodeByteString("ab\195"), "ab\195")
local emoji = Realtime._splitPackets(M .. "4" .. M .. "5:😀")
eq("packet with emoji", emoji[1], "5:😀")

-- More widening
local nested = "\\a{x \\b{y} z} w"
eq("widen nested", widened(nested, "y", "z"), "\\b{y} z")
eq("widen to outer group", widened(nested, "y", "z}"), "\\a{x \\b{y} z}")
eq("widen unclosed at start", widened("y} z", "y", "z"), "y} z")
eq("widen unclosed at end", widened("a \\b{c", "a", "c"), "a \\b{c")
eq("widen starred command", widened("\\section*{Intro} text", "Intro", "text"), "\\section*{Intro} text")

-- Realtime messages
local sent = {}
local channel = setmetatable({ acks = {}, url = "/socket.io/x",
    session = { request = function(_s, _m, _u, opts) sent[#sent + 1] = opts.body; return 200, "" end } }, Realtime)
channel:handlePacket('5:::{"name":"joinProjectResponse","args":[{"permissionsLevel":"review","project":{'
    .. '"features":{"trackChanges":true},"rootDoc_id":"d1","rootFolder":[{"docs":[{"name":"main.tex","_id":"d1"}],'
    .. '"folders":[{"name":"sec","docs":[{"name":"intro.tex","_id":"d2"}],"folders":[]}]}]}}]}')
eq("project received", channel:rootDocId(), "d1")
local docs = channel:docs()
eq("docs walked", #docs, 2); eq("nested doc path", docs[2].path, "sec/intro.tex")
-- Which files a PDF was made from
eq("LaTeX's list of files", table.concat(util.texFiles("PWD /compile/sub\nINPUT /usr/share/x.tex\nINPUT m.tex\nINPUT ./b c.tex\nINPUT b c.tex\n"
    .. "INPUT ../top.tex\nINPUT fig.pdf\nINPUT /compile/sec/a.tex\nOUTPUT o.tex"), "|"), "sub/m.tex|sub/b c.tex|top.tex|sec/a.tex")
eq("no list", util.texFiles("PWD /compile\nINPUT /usr/share/x.tex\n"), nil)
do
    local function leftOut(files, names)
        local list = {}
        for name, made in pairs(names) do list[#list + 1] = { name = name, _id = string.format("%08x", made) .. ("0"):rep(16) } end
        local rt = setmetatable({ project = { rootFolder = { { docs = list } } } }, Realtime)
        local out = {}
        for _, doc in ipairs(rt:docs(files and { files = files, time = 1000 })) do if doc.left_out then out[#out + 1] = doc.path end end
        table.sort(out)
        return table.concat(out, " ")
    end
    local names = { ["main.tex"] = 10, ["old.tex"] = 20, ["new.tex"] = 2000, ["refs.bib"] = 30 }
    eq("left out: not newer files or others than .tex", leftOut({ "main.tex" }, names), "old.tex")
    eq("left out: not known", leftOut(nil, names), "")
    eq("left out: unsure after a file was renamed", leftOut({ "main.tex", "gone.tex" }, names), "")
end
eq("review can comment", channel:canComment(), true); eq("review cannot edit", channel:canEdit(), false)
eq("track changes", channel:hasTrackChanges(), true)
channel:handlePacket("6:::3+[null,7]"); eq("ack with data", channel.acks[3][2], 7)
channel:handlePacket("6:::4"); eq("ack without data", #channel.acks[4], 0)
channel:handlePacket("6:::5+[garbage"); eq("unreadable ack", channel.acks[5][1], "unreadable answer")
channel:handlePacket("2::"); eq("heartbeat answered", sent[#sent], "2::")
channel:handlePacket('5:::{"name":"connectionRejected","args":[{"message":"no"}]}')
eq("rejected", channel.closed, true); eq("rejected reason", channel.close_reason, "Overleaf refused the connection: no")

-- SyncTeX: from the file to a line of the source
do
    local SyncTex = require("ol/synctex")
    local gz = "\031\139\008\000\000\000\000\000\004\003\109\143\079\011\194\048\012\197\239\249\020\122\083\040\107\211\177\173\203\213\147\039\005\069\004\241\176\205\042\003\215\013\215\193\068\252\238\214\063\155\138\146\075\120\239\151\151\100\113\054\217\082\175\007\043\125\170\243\210\016\194\212\084\141\037\036\158\149\069\149\031\053\247\120\145\228\198\179\186\125\121\242\237\213\077\202\061\143\215\058\227\201\032\125\048\179\198\222\161\106\183\135\073\105\172\054\150\096\024\195\005\097\131\012\073\176\048\136\020\070\161\160\174\233\021\038\096\132\044\120\026\170\147\201\151\042\022\074\189\184\167\046\161\253\037\225\032\089\212\197\246\226\072\050\069\232\099\016\250\129\236\067\191\040\229\054\183\146\197\063\024\140\093\109\225\138\238\126\121\063\206\023\239\015\254\100\056\224\227\069\055\123\117\099\243\178\182\073\145\030\053\193\013\138\236\146\026\111\001\000\000"
    local path = os.tmpname()
    eq("not gzip", SyncTex.toZip("<html>"), nil)
    local data = SyncTex.toZip(gz)
    local f = io.open(path, "wb"); f:write(data); f:close()
    local source = SyncTex.open(path)
    local function at(...) local s = source(...) return s and s.file .. ":" .. s.line end
    eq("nearest in the line", at(1, 12, 98), "main.tex:5"); eq("another file", at(1, 95, 98), "sec/a b.tex:7")
    eq("the smallest box", at(1, 210, 98), "sec/a b.tex:9"); eq("page 12, not 1", at(12, 5, 98), "main.tex:31")
    eq("beside the text", at(1, 12, 300), nil); eq("no such page", at(2, 12, 98), nil)
    f = io.open(path, "wb"); f:write("broken"); f:close(); eq("broken file", SyncTex.open(path), nil)
    os.remove(path)
end

-- Suggested edits: tracked change or comment
local Feedback = require("ol/feedback")
local function fakeFeedback(text, opts)
    opts = opts or {}
    local log = { ops = nil, posted = nil }
    local fake_channel = {
        canEdit = function() return opts.edit ~= false end,
        hasTrackChanges = function() return opts.track ~= false end,
        joinDoc = function() return { text = text, version = 1 } end,
        applyUpdate = function(_c, _id, _v, ops) if ops[1].t == nil then log.ops = ops end return true end,
    }
    local fake_session = { postMessage = function(_s, _p, _t, content) log.posted = content; return true end }
    return setmetatable({ channel = fake_channel, session = fake_session, project_id = "p",
        docs = { { path = "main.tex", id = "d1" } }, texts = {} }, Feedback), log
end
local function applied(text, ops)
    for _, op in ipairs(ops or {}) do
        if op.d then text = text:sub(1, op.p) .. text:sub(op.p + #op.d + 1) end
        if op.i then text = text:sub(1, op.p) .. op.i .. text:sub(op.p + 1) end
    end
    return text
end
-- Comments in files that the PDF leaves out are not even read
do
    local connect, asked = Realtime.connect, nil
    Realtime.connect = function()
        return { docs = function(_c, included) return { { path = "a.tex", id = "a" }, { path = "old.tex", id = "old", left_out = included ~= nil or nil } } end,
            joinDocs = function(_c, ids)
                asked = table.concat(ids, " ")
                local texts = {}
                for i, id in ipairs(ids) do texts[i] = { text = "Some words.", ranges = { comments = { { op = { p = 5, c = "words", t = id } } } } } end
                return texts
            end, close = function() end }
    end
    local function thread(id) return { messages = { { content = id } } } end
    local session = { threads = function() return { a = thread("a"), old = thread("old") } end, ranges = function() end }
    eq("all comments", #Comments.load(session, "p"), 2)
    local list = Comments.load(session, "p", nil, { files = { "a.tex" }, time = 1 })
    eq("only those of the PDF's files", #list == 1 and list[1].file .. " " .. asked, "a.tex a")
    Realtime.connect = connect
end
-- An old copy of a section that the PDF leaves out
do
    local function placed(left_out, all_files)
        local fb = fakeFeedback("")
        fb.docs = { { path = "old.tex", id = "old", left_out = left_out }, { path = "new.tex", id = "new" } }
        fb.channel.joinDoc = function(_c, id) return { text = id == "old" and "Bees like round flowers." or "Bees like round flowers. More.", version = 1 } end
        fb.all_files = all_files
        local doc = fb:locate("round flowers", nil, { before = "Bees like", after = "" })
        return doc and doc.id
    end
    eq("a copy: not known that it is one", placed(nil), "old")
    eq("a copy that is left out", placed(true), "new")
    eq("for a note from an older PDF it counts", placed(true, true), "old")
end
local tex = "Intro.\nIt is \\emph{very} effective, $x^2$ here.\n"
local source = { file = "main.tex", line = 2, text = "\\emph{very} effective, $x^2$", before = "Intro.\nIt is ", after = " here.\n" }
local fb, log = fakeFeedback(tex)
local result = fb:replace("very effective, x2", "\\emph{really} effective, $x^3$", nil, nil, source)
eq("source edit tracked", result.kind, "tracked")
eq("source edit result", applied(tex, log.ops), "Intro.\nIt is \\emph{really} effective, $x^3$ here.\n")
fb, log = fakeFeedback("Intro.\nIt is \\emph{quite} effective, $x^2$ here.\n")
result = fb:replace("It is quite effective", "\\emph{really} effective", nil, nil, source)
eq("changed source becomes comment", result and result.kind, "comment")
eq("changed source reason", result and result.reason, "the LaTeX source of the passage has changed since")
fb, log = fakeFeedback(tex, { track = false })
result = fb:replace("very effective, x2", "\\emph{really} effective", nil, nil, source)
eq("no track changes becomes comment", result and result.kind, "comment")
fb, log = fakeFeedback(tex, { edit = false })
eq("no edit access becomes comment", fb:replace("Intro.", "Start.").kind, "comment")
fb, log = fakeFeedback(tex)
result = fb:replace("Intro.", "Start.")
eq("plain text edit tracked", result.kind, "tracked"); eq("plain text edit", applied(tex, log.ops):sub(1, 6), "Start.")
fb, log = fakeFeedback(tex)
eq("no change", fb:replace("Intro.", "Intro.").reason, "it changes nothing but spaces")
fb, log = fakeFeedback(tex)
result = fb:replace("Intro.", "Intro 😀.")
eq("emoji: a comment, not an edit", result.kind == "comment" and log.ops == nil and log.posted, "Suggested replacement: Intro 😀.")
fb, log = fakeFeedback("same words. same words.")
eq("ambiguous without hint becomes comment", fb:replace("same words.", "other words.").kind, "comment")
fb, log = fakeFeedback("same words. same words.")
eq("ambiguous on one line becomes comment", fb:replace("same words.", "other words.", { file = "main.tex", line = 1 }).kind, "comment")
fb, log = fakeFeedback("one same words. two same words.")
result = fb:replace("same words.", "other words.", { file = "main.tex", line = 1 }, nil, nil, { before = "words. two", after = "" })
eq("context decides which", applied("one same words. two same words.", log.ops), "one same words. two other words.")

fb, log = fakeFeedback("Daniel Ziegler and others wrote this.")
eq("a hint in the reference list: no edit of the text", fb:replace("Daniel", "Dan", { file = "output.bbl", line = 9 }, nil, nil, { before = "", after = "Ziegler and others. 2019" }).kind, "comment")

local function page(text) local w = {}; for word in text:gmatch("%S+") do w[#w + 1] = { word = word, x0 = 0, y0 = 0, x1 = 1, y1 = 1 } end return w end

-- Finding comments in a PDF: searched first, Overleaf asked about the rest
local function located(source, quoted, texts, ask)
    local first, last = source:find(quoted, 1, true)
    local comment = { quoted = quoted, doc_index = 1, offset = 0 }
    comment.passage, comment.captions = Comments.toFind(source, first, last)
    local pdf = { pages = #texts, words = function(p) return page(texts[p]) end }
    Comments.locate({ comment }, pdf, ask)
    return comment
end
local src = "We follow \\citet{he} and train a \\emph{very big} model $x$ on the data. Then we train a small model on it."
local asked = 0
local function ask() asked = asked + 1; return 2, { { x = 5, y = 5, w = 9, h = 9 } } end
local pages = { "Title and abstract of it", "We follow He et al. and train a very big model x on the data. Then we train a small model on it." }
local c = located(src, "\\emph{very big} model", pages, ask)
eq("searched first", c.page .. " " .. c.text .. " " .. asked, "2 very big model 0")
eq("the right one of two", located(src, "small model", pages, ask).text, "small model")
eq("on two pages: not guessed", located(src, "small model", { pages[2], pages[2] }).page, nil)
eq("formula: between the words around it", located(src, "$x$", pages, ask).text, "x")
eq("citation", located(src, "\\citet{he}", { pages[1], "In this work we always follow He et al. and train a very big model x on the data." }, ask).text, "He et al.")
local cited = "Residual networks are easy to train \\citep{he} and they win every contest we know of."
local in_pdf = { "Residual networks are easy to train [12, 41] and they win every contest we know of." }
eq("citation between words", located(cited, "\\citep{he}", in_pdf).text, "[12, 41]")
eq("words with a citation", located(cited, "train \\citep{he}", in_pdf).text, "train [12, 41]")
eq("citation the PDF does not show", located(cited, "\\citep{he}", { "Residual networks are easy to train and they win every contest we know of." }).page, nil)
eq("Overleaf not asked for these", asked, 0)
c = located(src, "small model", { pages[1], "Everything here was rewritten since then" }, ask)
eq("rewritten: marked approximate", c.approximate, true)
asked = 0
local gone = function() asked = asked + 1; return nil, "gone", 404 end
local two = {}
for i = 1, 2 do two[i] = { quoted = "$y$", passage = nil, doc_index = 1, offset = i } end
Comments.locate(two, { pages = 1, words = function() return page("a b") end }, gone)
eq("compile discarded: asked once", asked, 1)

-- A word from an image or the reference list, that is in the text too
do
    local tex = "More bees came in the evening than expected.\nBatch processing of visits took a day.\n% old remark\n\n\n\n\\centering\n\\includegraphics{plot.pdf}\n\\caption{Counts over the day.}\n\\label{fig:tulips}"
    local function find(selection, line, before, after)
        local match = Anchor.find(tex, selection, line, { before = before, after = after })
        return match and tostring(match.ambiguous or not match.exact) or "none"
    end
    eq("word of an image", find("evening", 8, "Visits per hour Morning", "Figure 1: Counts over the day."), "true")
    eq("word of an image and its caption", find("Counts", 8, "Season Tent Morning", "Visits Hours Species"), "true")
    eq("word of the reference list", find("Batch", nil, "[1] Sergey Ioffe.", "normalization. ICML, 2015."), "true")
    eq("the text itself", find("Batch", nil, "came in the evening than expected.", "processing of visits took a day."), "false")
    eq("on the line SyncTeX gives", find("Batch", 2, "x y z", "p q r"), "false")
    eq("only in a comment", find("old remark", 8, "x y z", "p q r"), "none")
    eq("only in a label", find("tulips", 8, "x y z", "p q r"), "none")
end

-- Figures: the caption is marked, never words of the text around it
local paper = [[The width of the figure is the same as before.
\begin{figure}[t]
  \begin{subfigure}{.5\linewidth}\includegraphics[width=\linewidth]{a.png}\caption{Left.}\end{subfigure}
  % \caption{An older caption that nobody sees any more.}
  \includegraphics{b.png}
  \caption[Short]{Visits to round flowers during the day.}\label{fig:a}
\end{figure}
More text about the width follows. \includegraphics[height=1cm]{logo.png}]]
local function captioned(quoted, texts, ask)
    return located(paper, quoted, texts, ask)
end
local shown_paper = { "The width of the figure is the same as before. More text about the width follows.", "Figure 1: Visits to round flowers during the day." }
for _, quoted in ipairs({ "\\includegraphics{b.png}", "\\includegraphics[width=\\linewidth]{a.png}", "b.png", "width=\\linewidth", "\\begin{figure}[t]", "\\label{fig:a}" }) do
    c = captioned(quoted, shown_paper)
    eq("figure: " .. quoted, tostring(c.page) .. " " .. tostring(c.approximate) .. " " .. tostring(c.text):match("^%S+"), "2 true Figure")
end
eq("a caption's own words", captioned("round flowers", shown_paper).approximate, nil)
local function boxes() return 1, { { x = 72, y = 235, w = 229, h = 9 }, { x = 72, y = 100, w = 467, h = 500 },
    { x = 72, y = 152, w = 300, h = 150 }, { x = 72, y = 152, w = 300, h = 150 } } end
c = captioned("\\includegraphics[height=1cm]{logo.png}", shown_paper, boxes)
eq("image without a caption: its lower edge", #c.rects .. " " .. c.rects[1].y .. " " .. c.rects[1].w .. " " .. c.rects[1].h, "1 290 100 12")
c = located(src, "small model", { "Everything here was rewritten since then" }, boxes)
eq("boxes around others are left out", #c.rects .. " " .. c.rects[1].y, "1 235")
c = captioned("b.png", { "List of Figures 1 Visits to round flowers during the day.", "Figure 1: Visits to round flowers during the day." }, function() return 2, { { x = 0, y = 0, w = 9, h = 9 } } end)
eq("not in the list of figures", c.page .. " " .. tostring(c.approximate) .. " " .. tostring(c.text):match("^%S+"), "2 true Figure")

-- An image by a command of one's own, and the column around a listing
local function column() return 1, { { x = 72, y = 197, w = 229, h = 9 }, { x = 311, y = 125, w = 229, h = 548 } } end
c = located("Before it. \\pic After it.", "\\pic", { "Something else entirely is here." }, column)
eq("no box over the text", c.rects[1].h .. " " .. c.rects[2].y .. " " .. c.rects[2].h, "9 661 12")
-- What has no words of its own is not taken for what the PDF has there
local algorithm = [[We count the bees with a loop over all flowers.
\begin{algorithm}\caption{Counting bees}
\For{each flower} \State $n \gets n+1$ \EndFor \State \Return $n$
\end{algorithm}
\begin{table}\centering\caption{Species in the tent}
\begin{tabular}{lr}\toprule Species & Count \\ \midrule Bombus & 14 \\ Apis & 122 \\ \bottomrule\end{tabular}\end{table}]]
local counted = { "We count the bees with a loop over all flowers. Algorithm 1 Counting bees 1: for each flower do 2: n ←n + 1 3: end for 4: return n Table 1: Species in the tent Species Count Bombus 14 Apis 122" }
for _, quoted in ipairs({ "\\Return $n$", "\\EndFor", "$n \\gets n+1$" }) do
    c = located(algorithm, quoted, counted)
    eq("not sure: " .. quoted, c.page and c.text, nil)
end
eq("words in an algorithm", located(algorithm, "each flower", counted).text, "each flower")
eq("formula in the letters of unicode-math", located("We count visits, where $x$ is the number of bees and $y$ the number of flowers.", "$x$",
    { "We count visits, where 𝑥is the number of bees and 𝑦the number of flowers." }).text, "𝑥is")
eq("formula between words", located("The rate $\\lambda$ of insects was high in the tent.", "$\\lambda$", { "The rate λ of insects was high in the tent." }).text, "λ")
-- Text and a figure that the PDF has far from it; and long comments
local flowers = "Bees like rewarding flowers.\n\\begin{figure}[b]\\includegraphics{a}\\caption{Visits to round flowers.}\\end{figure}\nThe tent was large and green."
local apart = { "Bees like rewarding flowers. The tent was large and green. Figure 1: Visits to round flowers." }
eq("text and the figure after it", located(flowers, flowers:match("rewarding.*\\end{figure}"), apart).text, "rewarding flowers.")
eq("figure and the text after it", located(flowers, flowers:match("\\caption.*green%."), apart).text, "Visits to round flowers.")
eq("text on both sides", located(flowers, flowers:match("rewarding.*green%."), apart).text, "rewarding flowers. The tent was large and green.")
local many = {}
for i = 1, 600 do many[i] = "word" .. string.char(97 + i % 26, 97 + math.floor(i / 26)) end
many = table.concat(many, " ")
c = located(many, many, { many })
eq("long comment: its beginning", c.text and many:find(c.text, 1, true) == 1 and #c.text > 1400 and #c.text <= 1500, true)

-- What reads differently in the PDF, or is not there
local function placed(source, quoted, ...) return located(source, quoted, { ... }).text end
eq("accents", placed([[This was shown by Schr\"odinger and Fran\c{c}ois in one paper long ago.]], [[Schr\"odinger]], "This was shown by Schrödinger and François in one paper long ago."), "Schrödinger")
eq("split word", placed([[We tune every hyper\-parameter of the model by hand here.]], [[hyper\-parameter]], "We tune every hyper- parameter of the model by hand here."), "hyper- parameter")
eq("hidden note inside", placed([[All results are strong \note{Bob: are they really that strong?} and stable over many runs.]], [[strong \note{Bob: are they really that strong?} and stable]], "All results are strong and stable over many runs."), "strong and stable")
local noted = [[This claim is well known.\footnote{See the older books for a proof.} It also holds in general for all cases.]]
eq("across a footnote", placed(noted, [[known.\footnote{See the older books for a proof.} It also]], "This claim is well known.1 It also holds in general for all cases. 1See the older books for a proof."), "known.1 It also")
eq("inside a footnote", placed(noted, "older books", "This claim is well known.1 It also holds in general for all cases. 1See the older books for a proof."), "older books")
local figure = "The sentence starts right here\n\\begin{figure}\\caption{Overview of our big method with all of its many parts.}\\end{figure}\nand goes on after the picture was placed."
eq("figure in the source", placed(figure, figure:match("right.*goes on"), "The sentence starts right here and goes on after the picture was placed. Figure 1: Overview of our big method with all of its many parts."), "right here and goes on")
eq("figure in the PDF", placed("The sentence starts right here and goes on after the picture was placed.", "right here and goes on after", "The sentence starts right here Figure 1: Overview of our big method with all of its many parts. and goes on after the picture was placed."):match("^right here Figure.*goes on after$") ~= nil, true)
eq("figure is no context", placed("We compare it with the small one.\n\\begin{figure}\\caption{Overview of our big method with all of its many parts.}\\end{figure}\n", "small one", "Overview of our big method with all of its many parts. We compare it with the small one."), "small one.")
c = located("Our long sentence begins on one page and it ends on the next page of the paper.", "one page and it ends on", { "Our long sentence begins on one page and", "it ends on the next page of the paper." })
eq("across pages: marked on the first", c.page .. " " .. c.text, "1 one page and")
eq("not in this PDF", placed("Our old text is here. This whole new sentence was only added yesterday evening. Then more old text.", "only added yesterday", "Our old text is here. Then more old text."), nil)

-- Several files: reading each one once
local function fakeProject(files)
    local feedback, log = fakeFeedback("")
    log.reads = 0
    feedback.docs = {}
    for i, text in ipairs(files) do feedback.docs[i] = { path = "f" .. i .. ".tex", id = i } end
    feedback.channel.joinDoc = function(_c, id) log.reads = log.reads + 1; return { text = files[id], version = 1 } end
    return feedback, log
end
local files = { "First chapter about birds.", "Second one.\nHere $a_i = 3$ is shown.\nThe quick brown fox jumps.", "Third chapter about fish.", "Old copy: third chapter about fish." }
fb, log = fakeProject(files)
for _ = 1, 3 do result = fb:comment("zz qq", "n", { file = "f2.tex", line = 2 }) end
eq("not found goes to the line", result.placement .. result.file, "linef2.tex"); eq("other files read once", log.reads, 6)
fb = fakeProject(files)
result = fb:comment("quick brown fox", "n")
eq("found by text alone", result.placement .. result.file, "exactf2.tex")
files[2] = "Second one.\nHere it changed.\nNew line. The quick brown fox jumps."
eq("place comes from the current text", select(3, fb:locate("quick brown fox")).first, files[2]:find("quick", 1, true))
fb = fakeProject(files)
eq("in two files: not sure", fb:comment("chapter about fish", "n").placement, "approximate")
eq("nowhere", select(2, fb:comment("zz qq", "n")), Feedback.NOT_FOUND)
fb = fakeProject(files)
fb.channel.joinDoc = function() return nil, "no network" end
eq("network error reported", select(2, fb:comment("quick", "n")), "no network")
fb = fakeProject({ "same words. same words." })
eq("not sure: no edit", fb:replace("same words.", "other words.").kind, "comment")

-- Kept connection: reuse, and sending again only when nothing was answered
local scripts, made = {}, 0
local certificate_name = "*.overleaf.com"
local function fakeConnection()
    made = made + 1
    local script = table.remove(scripts, 1) or {}
    local conn = { sock = { close = function() end }, buffer = "", requests = 0 }
    function conn.connect() return 1 end
    function conn.sock.getpeercertificate()
        return { extensions = function() return { { dNSName = { certificate_name } } } end }
    end
    function conn.settimeout() return 1 end
    function conn.close() return 1 end
    function conn:send(data)
        if data:match("^%u+ %S+ HTTP/1%.1\r\n") then
            self.requests = self.requests + 1
            local answer = table.remove(script, 1) or { fail = "closed" }
            if type(answer) == "string" then answer = { text = answer } end
            self.buffer, self.fail = answer.text or "", answer.fail or "closed"
        end
        return #data
    end
    function conn:receive(pattern, prefix)
        local out
        pattern = pattern or "*l"
        if pattern == "*a" then
            out, self.buffer = self.buffer, ""
        elseif pattern == "*l" then
            local line, rest = self.buffer:match("^(.-)\r?\n(.*)$")
            if not line then
                local partial = self.buffer; self.buffer = ""
                return nil, self.fail, partial
            end
            out, self.buffer = line, rest
        else
            if #self.buffer < pattern then
                local partial = self.buffer; self.buffer = ""
                return nil, self.fail, partial
            end
            out, self.buffer = self.buffer:sub(1, pattern), self.buffer:sub(pattern + 1)
        end
        return (prefix or "") .. out
    end
    return conn
end
package.loaded["ssl.https"] = { tcp = function() return fakeConnection end, TIMEOUT = 60 }
package.loaded["ol/client"] = nil
local Session = require("ol/client")
local OK = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
local function run(connection_scripts, requests)
    scripts, made = connection_scripts, 0
    local session = Session:new({})
    local results = {}
    for i = 1, requests do
        local code, body = session:request("POST", "/x", { body = "data", no_cookies = true })
        results[i] = tostring(code) .. ":" .. tostring(body)
    end
    return table.concat(results, " "), made, session
end
local results, connections = run({ { OK, OK } }, 2)
eq("reused", results, "200:ok 200:ok"); eq("reused one connection", connections, 1)
results, connections = run({ { OK, { fail = "closed" } }, { OK } }, 2)
eq("dropped connection sent again", results, "200:ok 200:ok"); eq("dropped connection replaced", connections, 2)
results, connections = run({ { OK, { text = "HTTP/1.1 2", fail = "closed" } }, { OK } }, 2)
eq("partial answer not sent again", results, "200:ok nil:network error: closed"); eq("partial answer one try", connections, 1)
results, connections = run({ { OK, { fail = "timeout" } }, { OK } }, 2)
eq("timeout not sent again", results, "200:ok nil:network error: timeout"); eq("timeout one try", connections, 1)
results, connections = run({ { OK, { fail = "wantread" } }, { OK } }, 2) -- what a timeout is called on a secure connection
eq("secure timeout not sent again", results, "200:ok nil:network error: wantread"); eq("secure timeout one try", connections, 1)
results, connections = run({ { { fail = "closed" } }, { OK } }, 1)
eq("new connection not sent again", results, "nil:network error: closed"); eq("new connection one try", connections, 1)
local _r, _c, closing = run({ { "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\n\r\nok" } }, 1)
eq("connection close honoured", closing.connection, nil)
_r, _c, closing = run({ { "HTTP/1.1 408 Request Timeout\r\n\r\n" } }, 1)
eq("incomplete answer not reused", closing.connection, nil)
_r, _c, closing = run({ { "HTTP/1.1 200 OK\r\n\r\nok" } }, 1)
eq("answer without a length not reused", _r .. " " .. tostring(closing.connection), "200:ok nil")
_r, _c = run({ { "HTTP/1.1 204 No Content\r\n\r\n", OK } }, 2)
eq("reused after an answer without a body", _r .. " " .. _c, "204: 200:ok 1")
local ca_list = io.open("data/ca-bundle.crt") -- only there inside KOReader
if ca_list then
    ca_list:close()
    certificate_name = "example.org"
    eq("another site's certificate", run({ { OK } }, 1), "nil:network error: certificate is for another site")
    certificate_name = "*.overleaf.com"
end

scripts = { { "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n0123456789" } }
local counted = 0
Session:new({}):request("GET", "/x", { no_cookies = true, received = function(bytes) counted = bytes end })
eq("bytes received reported", counted, 10)

-- Cookies
local cookies = Session:new({ cookie = "a" })
cookies:rememberCookies({ ["set-cookie"] = "overleaf_session2=b; Path=/; HttpOnly, GCLB=c; path=/" })
eq("session cookie updated", cookies.state.cookie, "b"); eq("load balancer cookie", cookies.state.gclb, "c")
eq("cookies changed", cookies.changed, true); eq("cookie header", cookies:cookieHeader(), "overleaf_session2=b; GCLB=c")
eq("own site", cookies:isOwnSite("https://www.overleaf.com/project"), true)
eq("lookalike site", cookies:isOwnSite("https://www.overleaf.com.example/x"), false)

-- Updates
local meta = assert(io.open(arg[1] .. "/overleaf.koplugin/_meta.lua")):read("*a")
eq("version in _meta.lua", meta:match('version = "([^"]+)"'), require("ol/version"))
package.loaded["libs/libkoreader-lfs"] = package.loaded["libs/libkoreader-lfs"] or require("libs/libkoreader-lfs")
local Updater = require("ol/updater")
eq("newer", Updater.isNewer("v1.10.0", "1.9.3"), true); eq("same", Updater.isNewer("1.0", "1.0.0"), false); eq("older", Updater.isNewer("1.2", "1.10"), false)
local root = os.tmpname(); os.remove(root); os.execute("mkdir -p " .. root .. "/p.koplugin")
local folder = root .. "/p.koplugin"
local function write(path, text) local f = assert(io.open(path, "w")); f:write(text); f:close() end
local function read(path) local f = io.open(path); if not f then return nil end local text = f:read("*a"); f:close(); return text end
write(folder .. "/main.lua", "return 1")
local remote = { ["main.lua"] = "return 2", ["ol/a.lua"] = "return 3" }
local tree = { { type = "blob", path = "README.md", size = 1, sha = "x" }, { type = "tree", path = "overleaf.koplugin/ol" } }
for path, text in pairs(remote) do tree[#tree + 1] = { type = "blob", path = "overleaf.koplugin/" .. path, size = #text, sha = "sha:blob " .. #text .. "\0" .. text } end
local fake = { requestJson = function() return { tree = tree } end,
    request = function(_s, _m, url) local text = remote[url:match("/v2/overleaf%.koplugin/(.*)$")]; return text and 200 or 404, text or "" end }
local tools = { sha1 = function(text) return "sha:" .. text end, purge = function(path) os.execute("rm -r " .. path) end }
local function install() return Updater.install(fake, { tag = "v2" }, folder, tools) end
remote["ol/a.lua"] = "return 4"; local done, why = install()
eq("damaged file refused", done, nil); eq("damaged file named", why, "ol/a.lua did not arrive intact"); eq("still the old version", read(folder .. "/main.lua"), "return 1"); eq("nothing left over", read(folder .. ".new/main.lua"), nil)
remote["ol/a.lua"] = "return 3"; eq("installed", install(), true)
eq("new version in place", read(folder .. "/main.lua") .. read(folder .. "/ol/a.lua"), "return 2return 3"); eq("old version kept", read(folder .. ".old/main.lua"), "return 1")
eq("installed again", install(), true)
tree[#tree + 1] = { type = "blob", path = "overleaf.koplugin/../evil.lua", size = 1, sha = "x" }
eq("no files outside the folder", install(), nil)
os.execute("rm -r " .. root)

-- Text without plain a-z words, and where a passage ends in the PDF.
do
    local function both(name, source, passage, pdf, expected)
        local first, last = source:find(passage, 1, true)
        local m = Anchor.find(source, expected, 1)
        eq(name .. ": sent", m and source:sub(m.first, m.last), passage)
        local words = {}
        for word in pdf:gmatch("%S+") do words[#words + 1] = { word = word, x0 = 0, y0 = 0, x1 = 1, y1 = 1 } end
        local page, from, to = Anchor.findPassage(Anchor.passage(source, first, last), 1,
            function() return Anchor.wordsOf(words) end)
        local shown = {}
        for i = from or 1, page and to or 0 do shown[#shown + 1] = words[i].word end
        eq(name .. ": imported", table.concat(shown, " "), expected)
    end
    both("verb", "Please call \\verb|a{b$c%d| now and then go on.", "call \\verb|a{b$c%d| now",
        "Please call a{b$c%d now and then go on.", "call a{b$c%d now")
    both("Chinese, a word per character", "我们提出了一种新的方法来解决问题", "新的方法",
        "我 们 提 出 了 一 种 新 的 方 法 来 解 决 问 题", "新 的 方 法")
    local chinese = "模型 $f$ 很好。\n我们的方法使用学习模型。这个模型的参数很少，效果好。"
    local function find(selection, before, after)
        local m = Anchor.find(chinese, selection, nil, { before = before, after = after })
        return m and (m.exact and "exact " or "rough ") .. chinese:sub(m.first, m.last) .. chinese:sub(m.last + 1, m.last + 3)
    end
    eq("Chinese: not only where a space is beside it", find("模型", "使 用 学 习", "。 这 个"), "exact 模型。")
    eq("Chinese over two lines", find("参数很 少，效果", "模 型 的", "好 。"), "exact 参数很少，效果好")
    both("Cyrillic capitals", "Здесь \\textsc{Быстрая} модель учится хорошо сегодня.", "модель учится",
        "ЗДЕСЬ БЫСТРАЯ МОДЕЛЬ УЧИТСЯ ХОРОШО СЕГОДНЯ.", "МОДЕЛЬ УЧИТСЯ")
    both("reference before a heading", "This is explained in Section~\\ref{a}.\n\\section{Results of the test}\nHere they are.",
        "explained in Section~\\ref{a}", "This is explained in Section 5.2. 5.3 Results of the test Here they are.",
        "explained in Section 5.2.")
end

-- Several documents in one request, answered in any order
do
    local posted, polls, left = {}, {}, nil
    local function open(...)
        polls, posted = { ... }, {}
        return setmetatable({ acks = {}, url = "/x?a", next_ack_id = 1, session = {
            request = function(_s, method, _u, opts)
                if method == "POST" then posted[#posted + 1] = opts.body return 200, "1" end
                if not polls[1] then return nil, "network error: closed" end
                return 200, table.remove(polls, 1)
            end,
            sendAndLeave = function(_s, _path, body) left = body end,
        } }, Realtime)
    end
    local function ack(id, text) return "6:::" .. id .. '+[null,["' .. text .. '"],1,[],{}]' end
    local rt = open(Realtime._joinPackets({ ack(2, "b"), "2::" }), ack(1, "a"))
    local seen = {}
    local got = rt:joinDocs({ "d1", "d2" }, function(count) seen[#seen + 1] = count end)
    eq("documents in the order asked for", got[1].text .. got[2].text, "ab")
    eq("asked for in one request", #Realtime._splitPackets(posted[1]), 2)
    eq("progress", table.concat(seen, " "), "0 1")
    eq("nothing to ask", #open():joinDocs({}), 0)
    local _none, why = open('6:::1+[{"message":"no"}]', '6:::3+[{"message":"no"}]'):joinDocs({ "d1", "d2" })
    eq("refused twice", why, "Overleaf rejected the request: no")
    local tries = 0
    local flaky = open()
    flaky.callAll = function()
        tries = tries + 1
        if tries == 1 then return nil, "Overleaf rejected the request: no" end
        return { { { "x" }, 1, {}, {} } }
    end
    eq("asked once more when refused", flaky:joinDocs({ "d1" })[1].text, "x")
    rt:close(); eq("says goodbye", left, "0::")

    -- Whether a change was applied is said after the answer to it
    local function change(...) local channel = open(...); return channel, channel:applyUpdate("d1", 1, {}) end
    local function event(name, args) return '5:::{"name":"' .. name .. '","args":' .. args .. '}' end
    local applied = event("otUpdateApplied", '[{"v":2,"doc":"d1"}]')
    local channel, ok = change("6:::1+[null]", applied)
    eq("applied", ok, true); eq("waited for it", #polls, 0); eq("and heard it", channel.no_verdicts, nil)
    channel, ok = change(Realtime._joinPackets({ applied, "6:::1+[null]" }))
    eq("applied, before the answer", ok and channel.no_verdicts, nil)
    channel, ok, why = change("6:::1+[null]", "7:::1+0")
    eq("refused", ok, nil); eq("refused: why", why, "Overleaf did not accept the change")
    channel, ok = change("7:::1+0"); eq("refused at once", ok, nil)
    channel, ok = change("6:::1+[null]", event("otUpdateApplied", '[{"v":2,"doc":"d1","op":[]}]'), applied)
    eq("not a collaborator's change", ok and #polls, 0)
    channel, ok = change("6:::1+[null]") -- then nothing: the connection fails
    eq("nothing said: taken as applied", ok and channel.no_verdicts, true)
end

-- Whether a certificate is for the site
do
    local isFor = require("ol/client")._isFor
    local certificate = { extensions = function() return { ["2.5.29.17"] = { dNSName = { "overleaf.com", "*.overleaf.com" } } } end }
    eq("its name", isFor(certificate, "overleaf.com"), true)
    eq("wildcard", isFor(certificate, "www.overleaf.com"), true)
    eq("wildcard: one level", isFor(certificate, "a.b.overleaf.com"), false)
    eq("another site", isFor(certificate, "overleaf.com.example.org"), false)
    eq("similar name", isFor(certificate, "notoverleaf.com"), false)
    eq("no certificate", isFor(nil, "overleaf.com"), false)
end

-- The token for writes is kept, and replaced when Overleaf rejects it
do
    local session, asked = require("ol/client"):new({ csrf = "old" }), {}
    session.request = function(self, _m, url)
        asked[#asked + 1] = url
        if url == "/dev/csrf" then return 200, "new" end
        return self.state.csrf == "new" and 200 or 403, "{}"
    end
    eq("write with a rejected token", session:write("POST", "/w", {}) ~= nil, true)
    eq("asked for a new one", table.concat(asked, " "), "/w /dev/csrf /w")
    eq("and keeps it", session.state.csrf .. tostring(session.changed), "newtrue")
    asked = {}; session:write("POST", "/w", {}); eq("no asking first", #asked, 1)
end

print(string.format("%d checks, %d failed", count, failures))
os.exit(failures == 0 and 0 or 1)
