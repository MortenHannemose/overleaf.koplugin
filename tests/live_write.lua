-- Live test that WRITES to a project: adds sample text (once), two comments
-- and one tracked change. Only ever point this at a throwaway project.
-- Usage (from the KOReader directory):
--   ./luajit <repo>/tests/live_write.lua <repo> <cookie-file> <project-id>
require("setupkoenv")
package.path = arg[1] .. "/overleaf.koplugin/?.lua;" .. package.path
math.randomseed(os.time())
local util = require("ol/util")
local Session = require("ol/client")
local Realtime = require("ol/realtime")
local Feedback = require("ol/feedback")

local function check(label, value, err)
    print((value and "ok   " or "FAIL ") .. label .. (value and "" or (": " .. tostring(err))))
    if not value then os.exit(1) end
    return value
end

local session = Session:new{ cookie = util.parseCredential(io.open(arg[2]):read("*a")).value }
local project_id = arg[3]
local name = check("projectName", session:projectName(project_id))
assert(name == "Koreader Test", "refusing to write to project '" .. name .. "'")

local SAMPLE = table.concat({
    "",
    "\\section{Sample text}",
    "Caf\195\169 na\195\175ve r\195\169sum\195\169 \240\159\152\128 comes first, to test character offsets.",
    "The quick brown fox jumps over the lazy dog. This sentence is",
    "simple and \\emph{very} effective in practice, as we will recieve",
    "confirmation of shortly.",
    "",
}, "\n")

-- Seed the sample text once.
local rt = check("connect", Realtime:connect(session, project_id))
local doc = rt:docs()[1]
local joined = check("joinDoc", rt:joinDoc(doc.id))
if not joined.text:find("\\section{Sample text}", 1, true) then
    local at = joined.text:find("\\end{document}", 1, true)
    check("seed sample text", rt:applyUpdate(doc.id, joined.version,
        { { p = util.byteToUtf16(joined.text, at), i = SAMPLE } }))
end
rt:leaveDoc(doc.id)
rt:close()

local fb = check("Feedback:open", Feedback:open(session, project_id))
local hint = { file = "main.tex", line = 16 }

local r = check("exact comment", fb:comment("lazy dog. This sentence is simple and", "Test comment (exact match) " .. os.date(), hint))
print("     placement: " .. r.placement .. ", thread " .. r.thread)
r = check("fuzzy comment", fb:comment("simple and very effective in practice", "Test comment (through \\emph) " .. os.date(), hint))
print("     placement: " .. r.placement)
r = check("tracked replacement", fb:replace("we will recieve conﬁrmation", "we will receive confirmation", hint))
print("     kind: " .. r.kind .. (r.reason and (" (" .. r.reason .. ")") or ""))
fb:close()

-- Read everything back.
rt = check("reconnect", Realtime:connect(session, project_id))
joined = check("joinDoc", rt:joinDoc(doc.id))
print(joined.text)
for _, comment in ipairs(joined.ranges.comments or {}) do
    local quoted = util.decodeByteString(comment.op.c)
    local at = util.skipUtf16(joined.text, 1, comment.op.p)
    print(string.format("comment at %d: %q  %s", comment.op.p, quoted,
        joined.text:sub(at, at + #quoted - 1) == quoted and "(position correct)" or "(POSITION WRONG)"))
end
for _, change in ipairs(joined.ranges.changes or {}) do
    print("tracked change at " .. change.op.p .. ": " .. (change.op.i and ("insert " .. change.op.i) or ("delete " .. change.op.d)))
end
rt:close()
local threads = check("threads", session:threads(project_id))
local n = 0
for _, thread in pairs(threads) do n = n + 1 end
print("threads: " .. n)
