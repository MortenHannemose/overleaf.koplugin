-- Runs the real code for sending notes against a small pretend Overleaf, to
-- check that notes are neither lost nor sent twice. Needs only a Lua interpreter:
--   luajit <repo>/tests/send.lua <repo>
package.path = arg[1] .. "/overleaf.koplugin/?.lua;" .. package.path

local fails, count = 0, 0
local function eq(label, got, want)
    count = count + 1
    if got ~= want then
        fails = fails + 1
        print("FAIL " .. label .. "\n  got:  " .. tostring(got) .. "\n  want: " .. tostring(want))
    end
end

-- KOReader --------------------------------------------------------------------

local shown, scheduled = {}, {}
local function anything()
    return setmetatable({}, { __index = function() return function() end end })
end
local function widget(kind)
    return { new = function(_, o)
        o.kind = kind
        o.getInputText = function() return o.typed end
        o.onShowKeyboard = function() end
        return o
    end }
end
local modules = {
    gettext = setmetatable({ ngettext = function(one, many, n) return n == 1 and one or many end },
        { __call = function(_, text) return text end }),
    ["ui/uimanager"] = {
        show = function(_, w) shown[#shown + 1] = w end,
        close = function(_, w) w.closed = true end,
        nextTick = function(_, f) scheduled[#scheduled + 1] = f end,
        scheduleIn = function() end, forceRePaint = function() end, setDirty = function() end,
    },
    ["ui/widget/confirmbox"] = widget("confirm"),
    ["ui/widget/infomessage"] = widget("info"),
    ["ui/widget/inputdialog"] = setmetatable({ input_face = { size = 20 } }, { __index = widget("input") }),
    ["ui/widget/notification"] = { notify = function(_, text) shown[#shown + 1] = { kind = "brief", text = text } end },
    ["ffi/util"] = { template = function(text, ...)
        local values = { ... }
        return (text:gsub("%%(%d)", function(i) return tostring(values[tonumber(i)]) end))
    end },
    device = { screen = anything() },
    json = { util = { null = {} } },
    util = { arrayContains = function(list, x)
        for _, v in ipairs(list) do if v == x then return true end end
    end },
}

-- Overleaf --------------------------------------------------------------------

local server
modules["ui/network/manager"] = { isConnected = function() return server.wifi ~= false end,
    isOnline = function() return server.wifi ~= false and not server.no_internet end }
local util = nil -- the plugin's own, below
local function pause(session) if session.pause then session.pause() end end

local Session = {}
Session.__index = Session
function Session:new(state) return setmetatable({ state = state }, Session) end
function Session:whoAmI() return nil, "network error" end
function Session:threads()
    pause(self)
    if server.down then return nil, "network error: down" end
    return server.threads
end
function Session:pdfToSource()
    if server.compiled then return { file = "main.tex", line = 2 } end
    return nil, "no place", server.discarded and 404 or nil
end
function Session:compile() server.compiled = true return { build = "b2" } end
function Session:postMessage(_project, id, content)
    pause(self)
    server.requests = server.requests + 1
    if server.down then return nil, "network error: down" end
    server.threads[id] = server.threads[id] or { messages = {} }
    table.insert(server.threads[id].messages, { id = "m" .. #server.threads[id].messages + 1, content = content })
    return {}
end
function Session:editMessage(_project, id, _message, content)
    server.threads[id].messages[1].content = content
    return {}
end
modules["ol/client"] = Session

local Channel = {}
Channel.__index = Channel
function Channel:connect(session)
    pause(session)
    if server.down then return nil, "network error: down" end
    server.connections = server.connections + 1
    return setmetatable({ session = session }, Channel)
end
function Channel:docs() return server.docs end
function Channel:canComment() return true end
function Channel:canEdit() return true end
function Channel:hasTrackChanges() return true end
function Channel:close() self.closed = true end
function Channel:joinDocs(ids)
    pause(self.session)
    if self.closed then return nil, "the editing channel was closed" end
    if server.down then return nil, "network error: down" end
    local out = {}
    for i, id in ipairs(ids) do
        for _, doc in ipairs(server.docs) do
            if doc.id == id then out[i] = { text = doc.text, version = 1, ranges = doc.ranges } end
        end
    end
    return out
end
function Channel:joinDoc(id)
    local docs, err = self:joinDocs({ id })
    return docs and docs[1], err
end
function Channel:applyUpdate(id, _version, ops, tracked)
    pause(self.session)
    if server.refuse then
        server.refuse = nil
        self.closed = true
        return nil, "Overleaf did not accept the change"
    end
    for _, doc in ipairs(server.docs) do
        if doc.id == id then
            for _, op in ipairs(ops) do
                if op.c then
                    table.insert(doc.ranges.comments, { op = op })
                else
                    table.insert(doc.ranges.changes, { id = tracked .. "000001", op = op })
                    if op.d then
                        assert(doc.text:sub(op.p + 1, op.p + #op.d) == op.d, "deletes something else")
                        doc.text = doc.text:sub(1, op.p) .. doc.text:sub(op.p + #op.d + 1)
                    else
                        doc.text = doc.text:sub(1, op.p) .. op.i .. doc.text:sub(op.p + 1)
                    end
                end
            end
        end
    end
    if server.lose_answer then
        server.lose_answer = nil
        return nil, "network error: closed"
    end
    return true
end
modules["ol/realtime"] = Channel

table.insert(package.searchers or package.loaders, 1, function(name)
    if modules[name] then return function() return modules[name] end end
    if not name:match("^ol/") then return function() return anything() end end
end)
util = require("ol/util")

-- The plugin --------------------------------------------------------------------

local Feedback = require("ol/feedback")
local Plugin = {}
for _, part in ipairs({ "session", "comments", "notes" }) do
    for name, method in pairs(require("ol/app/" .. part)) do Plugin[name] = method end
end
Plugin.__index = Plugin
function Plugin:read(key) return self.stored[key] end
function Plugin:save(key, value) self.stored[key] = value end
function Plugin:currentProject() return "p", self.stored.projects.p end
function Plugin:runOnline(job)
    self:finishBackground()
    self.busy = true
    job(function() end)
    self.busy = false
end

local function doc(id, text)
    return { id = id, path = id .. ".tex", text = text, ranges = { comments = {}, changes = {} } }
end
local TEXT = "Bees like round flowers. It is a fact that we show here. The model is small.\n"

local function start(annotations, docs)
    server = { docs = docs or { doc("main", TEXT) }, threads = {}, connections = 0, requests = 0 }
    shown, scheduled = {}, {}
    return setmetatable({
        stored = { account = { cookie = "c" }, sending = "manual",
            projects = { p = { file = "/a.pdf", name = "Bees", build = "b1" } } },
        ui = { document = { file = "/a.pdf" }, annotation = { annotations = annotations },
            handleEvent = function() end,
            bookmark = { removeItem = function(_, _item, index) table.remove(annotations, index) end } },
    }, Plugin)
end
local function note(text, content, more)
    local item = { drawer = "lighten", page = 1, text = text, note = content }
    for key, value in pairs(more or {}) do item[key] = value end
    return item
end
local function suggestion(text, replacement, with_source)
    return note(text, "Suggested edit: " .. replacement, { overleaf_replacement = replacement,
        overleaf_source = with_source and { file = "main.tex", line = 1, text = text } or nil })
end
local function last() return shown[#shown] or {} end
local function threadCount()
    local n = 0
    for _ in pairs(server.threads) do n = n + 1 end
    return n
end
local function messages(id) return server.threads[id] and #server.threads[id].messages or 0 end

-- A note, and a suggested edit
local item, edit = note("round flowers", "Which?"), suggestion("It is a fact", "It is true", true)
local p = start({ item, edit })
p:sendNotes("p")
eq("sends both", last().text, "Sent 2 notes to Overleaf.")
eq("the comment", server.threads[item.overleaf_thread].messages[1].content, "Which?")
eq("the edit", server.docs[1].text:find("It is true that", 1, true) ~= nil, true)
eq("nothing waits", #p:pendingNotes() .. tostring(item.overleaf_attempt or edit.overleaf_attempt), "0nil")

-- A paragraph split in two
edit = suggestion("flowers. It is", "flowers.\n\nIt is", true)
p = start({ edit })
p:sendNotes("p")
eq("new paragraph", server.docs[1].text:sub(1, 33), "Bees like round flowers.\n\nIt is a")

-- The answer gets lost: not sent again
item, edit = note("round flowers", "Which?"), suggestion("It is a fact", "It is true", true)
for _, one in ipairs({ item, edit }) do
    p = start({ one })
    server.lose_answer = true
    p:sendNotes("p")
    eq("lost answer: still waits", #p:pendingNotes(), 1)
    p:sendNotes("p")
    eq("lost answer: then sent", #p:pendingNotes(), 0)
    eq("lost answer: only once", #server.docs[1].ranges.comments + (server.docs[1].text:find("true", 1, true) and 1 or 0), 1)
    eq("lost answer: one thread at most", threadCount() <= 1, true)
end
eq("and is an edit, not a comment", threadCount(), 0)

-- The same, and the note is changed before the next try
item = note("round flowers", "Which?")
p = start({ item })
server.lose_answer = true
p:sendNotes("p")
item.note = "Which ones?"
p:sendNotes("p"); p:sendNotes("p")
eq("changed after a lost answer", server.threads[item.overleaf_thread].messages[1].content, "Which ones?")
eq("in one thread", threadCount(), 1)

-- Overleaf refuses a change: the others are still sent, and it can be tried again
item = note("round flowers", "Which?")
local other = note("a fact", "Really?")
p = start({ item, other })
server.refuse = true
p:sendNotes("p")
eq("refused: only that one waits", #p:pendingNotes() == 1 and p:pendingNotes()[1] == item, true)
p:sendNotes("p")
eq("then sent", #p:pendingNotes(), 0)
eq("with its message once", messages(item.overleaf_thread), 1)

-- No connection: one try, not one for each note
local many = {}
for i = 1, 5 do many[i] = note("round flowers", "Note " .. i) end
p = start(many)
local post = Session.postMessage
Session.postMessage = function(...) server.down = true return post(...) end
p:sendNotes("p")
Session.postMessage = post
eq("stops at the first failure", server.requests, 1)
eq("all five wait", #p:pendingNotes(), 5)
eq("offers to try again", last().ok_text, "Try again")

-- Words that are there more than once
item = note("the model", "Which?")
p = start({ item }, { doc("main", "First the model is small. Later the model is big.\n"), doc("b", "Again the model.\n") })
p:sendNotes("p")
eq("unclear place: says so", item.overleaf_rough, true)
eq("unclear place: with its words", server.threads[item.overleaf_thread].messages[1].content, '[On: "the model"]\nWhich?')
item = note("the model", "Which?", { pboxes = { { x = 0, y = 0, w = 1, h = 1 } },
    overleaf_build = "b0", overleaf_context = { before = "small. Later", after = "is big." } })
p = start({ item }, { doc("main", "First the model is small. Later the model is big.\n"), doc("b", "Again the model.\n") })
p:sendNotes("p")
eq("older PDF: the words around it then", server.docs[1].ranges.comments[1].op.p, 32)
eq("and that is exact", item.overleaf_rough, nil)

-- A replacement written without the source
for typed, sent in pairs({ ["50% of A&B"] = "50\\% of A\\&B", ["a $x_1$ here"] = "a $x_1$ here",
    ["costs $5"] = "costs \\$5", ["5\\% more"] = "5\\% more", ["\\emph{so}"] = "\\emph{so}" }) do
    p = start({ suggestion("round flowers", typed) })
    p:sendNotes("p")
    eq("LaTeX of " .. typed, server.docs[1].text, (TEXT:gsub("round flowers", function() return sent end)))
end

-- Changed on Overleaf too
item = note("round flowers", "Which?")
p = start({ item })
p:sendNotes("p")
local message = server.threads[item.overleaf_thread].messages[1]
message.content, item.note = "Which kind?", "Which ones?"
p.stored.sending = "auto"
p:sendNotes("p", function() end, true)
while p.background do p:resumeBackground() end
eq("in the background: not replaced", message.content, "Which kind?")
p:sendNotes("p")
eq("tells first", message.content == "Which kind?" and last().text:find("Which kind?", 1, true) ~= nil, true)
last().ok_callback()
eq("then replaces it", message.content, "Which ones?")

-- A suggestion changed while it is on its way
edit = suggestion("It is a fact", "It is true", true)
p = start({ edit })
p:sendNotes("p", function() end, true)
p:resumeBackground(); p:resumeBackground()
p:editSuggestion(nil, edit.text, edit.overleaf_source, nil, edit)
local dialog = last()
dialog.typed = "It is known"
dialog.buttons[1][3].callback()
eq("says it was sent", last().text:find("just been sent", 1, true) ~= nil, true)
eq("keeps what was sent", edit.overleaf_replacement, "It is true")
eq("and what was typed", dialog.closed, nil)

-- A bookmark is not a note on the text
eq("bookmark", #(function() p = start({ { page = 1, text = "in Results", note = "private" } }) return p:pendingNotes() end)(), 0)

-- In the background, until there is nothing left to do
local function runAll(plugin)
    for _ = 1, 500 do
        if plugin.background then plugin:resumeBackground()
        elseif scheduled[1] then table.remove(scheduled, 1)()
        else return end
    end
    error("never ends")
end
local function startAuto(annotations, docs)
    local plugin = start(annotations, docs)
    plugin.stored.sending, plugin.stored.line_explained = "auto", true
    return plugin
end
local function said(text)
    local n = 0
    for _, w in ipairs(shown) do if (w.text or ""):find(text, 1, true) then n = n + 1 end end
    return n
end

-- A suggestion made on the source changes the word that was selected
local MODELS = "We test the model on text. The method is new. Then the model is small.\n"
local function suggestSecond(replacement)
    start({}, { doc("main", MODELS) })
    local source = Feedback:open(Session:new(), "p", true):source("model", nil, { before = "is new. Then the", after = "is small." })
    return note("model", "Suggested edit: " .. replacement, { overleaf_replacement = replacement, overleaf_source = source })
end
edit = suggestSecond("network")
p = start({ edit }, { doc("main", MODELS) })
p:sendNotes("p")
eq("second of two", server.docs[1].text, (MODELS:gsub("Then the model", "Then the network")))
p = start({ suggestSecond("network") }, { doc("main", "New first line.\nThe model.\n" .. MODELS) })
p:sendNotes("p")
eq("second of two, moved", server.docs[1].text, "New first line.\nThe model.\n" .. (MODELS:gsub("Then the model", "Then the network")))
p = start({ suggestSecond("network") }, { doc("main", "We test the model on text. The method is new.\n") })
p:sendNotes("p")
eq("gone: the other one stays", server.docs[1].text, "We test the model on text. The method is new.\n")
eq("gone: a comment instead", threadCount(), 1)
start({}, { doc("main", "the model, the model, the model\n") })
eq("unclear which: no source", select(2, Feedback:open(Session:new(), "p", true):source("model")), Feedback.UNCLEAR)
edit = suggestion("It is a fact", "It is true", true) -- from 0.2.4: without the source around it
p = start({ edit })
p:sendNotes("p")
eq("older suggestion", server.docs[1].text:find("It is true that", 1, true) ~= nil, true)

-- One note that cannot be placed does not hold up the others
local lost_note, good = note("Smith and Jones, Journal of Things", "Wrong year"), note("round flowers", "Which?")
local list = { lost_note }
p = startAuto(list)
p:autoSend(); runAll(p)
eq("says which and why", said("Smith and Jones, Journal of Things”: could not find this passage"), 1)
list[2] = good
p:autoSend(); runAll(p)
eq("the next one is sent", good.overleaf_sent ~= nil, true)
eq("said once", said("could not find this passage"), 1)
lost_note.note = "Wrong year?"
p:autoSend(); runAll(p)
eq("changed: tried again", said("could not find this passage"), 2)
eq("still offered by hand", #p:pendingNotes(), 1)

-- No connection: reported once, and only then paused
p = startAuto({ note("round flowers", "Which?") })
server.down = true
p:autoSend(); runAll(p)
p:autoSend(); runAll(p)
eq("no connection: said once", said("Some notes are not on Overleaf yet"), 1)

-- A comment deleted while it is being sent
for steps = 1, 6 do
    item = note("round flowers", "Oops")
    list = { item }
    p = startAuto(list)
    p.asked = 0
    p.askToResolve = function(self) self.asked = self.asked + 1 end
    p:autoSend()
    for _ = 1, steps do if p.background then p:resumeBackground() end end
    if steps % 2 == 0 and not item.overleaf_sent then
        p:editNote(item)
        last().buttons[1][2].callback() -- Delete
        last().ok_callback()
    else -- in KOReader's own list of bookmarks
        table.remove(list, 1)
        p:onAnnotationsModified({ item, index_modified = -1, nb_notes_added = -1 })
    end
    runAll(p)
    eq("deleted after step " .. steps, p.asked, #server.docs[1].ranges.comments)
end

-- A place that needs a compile: in the background, the note waits for it
item = note("the model", "Which?", { pos0 = { page = 1, x = 1, y = 1 }, pos1 = { page = 1, x = 2, y = 1 },
    pboxes = { { x = 1, y = 1, w = 1, h = 1 } } })
other = note("small", "How small?")
p = startAuto({ item, other }, { doc("main", "First the model is small.\nLater the model is big.\n") })
server.discarded = true
local compile
p.inSubprocess = function(_, action, on_done) compile = function() on_done(action(Session:new())) end end
p:autoSend(); runAll(p)
eq("waits for the compile", compile ~= nil and item.overleaf_sent == nil, true)
eq("without holding up others", other.overleaf_sent ~= nil, true)
compile(); runAll(p)
eq("then sent", item.overleaf_sent ~= nil, true)
eq("to the right place", server.docs[1].ranges.comments[2].op.p, 32)

-- Overleaf does not know the place even after compiling: only one compile
item = note("the model", "Which?", { pos0 = item.pos0, pos1 = item.pos1, pboxes = item.pboxes })
p = startAuto({ item }, { doc("main", "First the model is small.\nLater the model is big.\n") })
server.discarded = true
local compiles = 0
p.inSubprocess = function(_, _, on_done)
    compiles = compiles + 1
    scheduled[#scheduled + 1] = function() on_done({ build = "b2" }) end
end
p:autoSend(); runAll(p)
eq("compiles once", compiles, 1)
eq("then sent, marked as uncertain", item.overleaf_sent ~= nil and item.overleaf_rough, true)

-- Changed on Overleaf too, and the user does not want to replace that
item = note("round flowers", "Which?")
list = { item }
p = start(list)
p:sendNotes("p")
message = server.threads[item.overleaf_thread].messages[1]
message.content, item.note = "Which kind?", "Which ones?"
p:sendNotes("p")
local overleaf = server
p = startAuto(list) -- opened again
server = overleaf
p:autoSend(); runAll(p)
eq("not replaced later", message.content, "Which kind?")
p:sendNotes("p")
eq("replaced by hand", message.content, "Which ones?")

-- Suggest edit without internet, or without Wi-Fi
for _, case in ipairs({ { "no_internet", true, "no internet connection" }, { "wifi", false, "Wi-Fi is off" } }) do
    p = start({})
    server[case[1]] = case[2]
    p:suggestEdit({ onClose = function() end }, "round flowers")
    eq("opens: " .. case[3], last().kind == "input" and last().description:find(case[3], 1, true) ~= nil, true)
end

print(count .. " checks, " .. fails .. " failed")
os.exit(fails == 0 and 0 or 1)
