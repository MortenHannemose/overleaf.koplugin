--[[--
Overleaf's real-time editing channel.

Reading and changing the text of a document only works through the channel
the web editor uses: socket.io (protocol version 0.9). That protocol can run
over plain HTTP long-polling, which is what this module speaks, so no
WebSocket implementation is needed.

Packet types used: 0 disconnect, 1 connect, 2 heartbeat, 5 event,
6 acknowledgement, 7 error.

No dependency on KOReader's UI.
]]

local util = require("ol/util")

local FRAME_MARKER = "\239\191\189" -- U+FFFD separates packets in one response

-- Seconds to wait for word that a change was applied; it usually takes less than one.
local APPLY_TIMEOUT = 8

local Realtime = {}
Realtime.__index = Realtime

--- Splits a polling response into individual packets.
local function splitPackets(body)
    if body:sub(1, 3) ~= FRAME_MARKER then
        return { body }
    end
    local packets = {}
    local i = 1
    while body:sub(i, i + 2) == FRAME_MARKER do
        local length_end = body:find(FRAME_MARKER, i + 3, true)
        if not length_end then break end
        local units = tonumber(body:sub(i + 3, length_end - 1))
        if not units then break end
        local first = length_end + 3
        local past = util.skipUtf16(body, first, units)
        packets[#packets + 1] = body:sub(first, past - 1)
        i = past
    end
    return packets
end
Realtime._splitPackets = splitPackets

--- The other way around: several packets as the body of one request.
local function joinPackets(packets)
    if #packets == 1 then return packets[1] end
    local parts = {}
    for i, packet in ipairs(packets) do
        parts[i] = FRAME_MARKER .. util.utf16Length(packet) .. FRAME_MARKER .. packet
    end
    return table.concat(parts)
end
Realtime._joinPackets = joinPackets

--- Opens the channel for one project and waits until Overleaf has sent the
-- project description.
-- @return connection, or nil + error message
function Realtime:connect(session, project_id)
    local o = setmetatable({}, self)
    o.session = session
    o.project_id = project_id
    o.next_ack_id = 1
    o.acks = {}

    local query = "projectId=" .. project_id .. "&esh=1&ssp=1&t=" .. os.time()
    local code, body = session:request("GET", "/socket.io/1/?" .. query)
    if not code then return nil, body end
    if code ~= 200 then
        return nil, "could not open the editing channel (HTTP " .. code .. ")"
    end
    local sid = body:match("^([^:]+):")
    if not sid then
        return nil, "could not open the editing channel"
    end
    if not body:find("xhr-polling", 1, true) then
        return nil, "this Overleaf server does not offer the HTTP polling transport"
    end
    o.url = "/socket.io/1/xhr-polling/" .. sid .. "?projectId=" .. project_id

    local deadline = os.time() + 30
    while not o.project do
        if os.time() > deadline then
            return nil, "network error: no project in time"
        end
        local ok, err = o:poll()
        if not ok then return nil, err end
    end
    return o
end

--- Waits for the next batch of packets and processes them.
-- @param timeout optional, in seconds
function Realtime:poll(timeout)
    if self.closed then
        return nil, self.close_reason or "the editing channel was closed"
    end
    local code, body = self.session:request("GET", self.url .. "&t=" .. os.time(), { timeout = timeout or self.session.timeout or 40 })
    if not code then return nil, body end
    if code ~= 200 then
        return nil, "the editing channel failed (HTTP " .. code .. ")"
    end
    for _, packet in ipairs(splitPackets(body)) do
        self:handlePacket(packet)
    end
    if self.closed then
        return nil, self.close_reason or "the editing channel was closed"
    end
    return true
end

function Realtime:handlePacket(packet)
    local kind = packet:sub(1, 1)
    if kind == "2" then
        self:send("2::")
    elseif kind == "5" then
        local event = util.jsonDecode(packet:match("^5:[^:]*:[^:]*:(.*)$") or "")
        if not event then return end
        local args = event.args or {}
        if event.name == "joinProjectResponse" then
            local info = args[1] or {}
            self.project = info.project
            self.permissions = info.permissionsLevel
        elseif event.name == "connectionRejected" then
            self.closed = true
            local reason = args[1] and args[1].message
            self.close_reason = "Overleaf refused the connection"
                .. (reason and (": " .. tostring(reason)) or "")
        elseif event.name == "otUpdateApplied" then
            -- Without `op` it is about a change of our own.
            if args[1] and util.isNull(args[1].op) then self.applied = args[1].doc end
        elseif event.name == "forceDisconnect" then
            self.closed = true
            self.close_reason = "Overleaf closed the editing channel"
        end
    elseif kind == "6" then
        local id, data = packet:match("^6:::(%d+)%+?(.*)$")
        if id then
            local args = data == "" and {} or util.jsonDecode(data)
            self.acks[tonumber(id)] = args or { "unreadable answer" }
        end
    elseif kind == "7" then
        self.closed = true
        self.close_reason = "Overleaf reported an error on the editing channel"
    elseif kind == "0" then
        self.closed = true
    end
end

function Realtime:send(packet)
    local code, body = self.session:request("POST", self.url .. "&t=" .. os.time(), { body = packet })
    if not code then return nil, body end
    if code ~= 200 then
        return nil, "the editing channel failed (HTTP " .. code .. ")"
    end
    return true
end

--- Calls a remote function once for each list of arguments, all in one
-- request, and waits for the answers.
-- @param progress optional function(number of answers so far), called while
--   waiting
-- @return list of the answers' argument lists (without the leading error
--   slot), or nil + error message
function Realtime:callAll(name, calls, progress)
    local packets, ids = {}, {}
    for i, args in ipairs(calls) do
        ids[i] = self.next_ack_id
        self.next_ack_id = ids[i] + 1
        packets[i] = "5:" .. ids[i] .. "+::" .. util.jsonEncode({ name = name, args = args })
    end
    if #packets == 0 then return {} end
    local ok, err = self:send(joinPackets(packets))
    if not ok then return nil, err end

    local answers, count = {}, 0
    local deadline = os.time() + 45
    while true do
        for i, id in ipairs(ids) do
            local answer = self.acks[id]
            if answer then
                self.acks[id] = nil
                local remote_error = answer[1]
                if not util.isNull(remote_error) then
                    local message = type(remote_error) == "table" and remote_error.message or remote_error
                    return nil, "Overleaf rejected the request: " .. tostring(message)
                end
                table.remove(answer, 1)
                answers[i], count = answer, count + 1
                deadline = os.time() + 45
            end
        end
        if count == #calls then return answers end
        if progress then progress(count) end
        if os.time() > deadline then
            return nil, "network error: no answer in time"
        end
        ok, err = self:poll()
        if not ok then return nil, err end
    end
end

--- Calls a remote function and waits for its answer, see callAll().
function Realtime:call(name, args)
    local answers, err = self:callAll(name, { args })
    if not answers then return nil, err end
    return answers[1]
end

--- What joinDocs() returns for one document.
local function joinedDoc(answer)
    local lines, version, ranges = answer[1], answer[2], answer[4]
    if type(lines) ~= "table" or type(version) ~= "number" then
        return nil, "unexpected document format from Overleaf"
    end
    for i, line in ipairs(lines) do
        lines[i] = util.decodeByteString(line)
    end
    return {
        text = table.concat(lines, "\n"),
        version = version,
        ranges = type(ranges) == "table" and ranges or {},
    }
end

--- Fetches the current text of some documents, all at once. (There is no need
-- to tell Overleaf when done with them: its server ignores "leaveDoc".)
-- @param progress optional, see callAll()
-- @return list of { text = string (lines joined by "\n"), version = number,
--   ranges = table }, or nil + error message
function Realtime:joinDocs(doc_ids, progress)
    local calls = {}
    for i, doc_id in ipairs(doc_ids) do calls[i] = { doc_id, { encodeRanges = true } } end
    local answers, err = self:callAll("joinDoc", calls, progress)
    if not answers and err:find("^Overleaf rejected") and not self.closed then
        -- It sometimes fails for many files at once, and then works.
        answers, err = self:callAll("joinDoc", calls, progress)
    end
    if not answers then return nil, err end
    local docs = {}
    for i, answer in ipairs(answers) do
        docs[i], err = joinedDoc(answer)
        if not docs[i] then return nil, err end
    end
    return docs
end

--- Fetches the current text of one document, see joinDocs().
function Realtime:joinDoc(doc_id)
    local docs, err = self:joinDocs({ doc_id })
    if not docs then return nil, err end
    return docs[1]
end

--- Applies a change to a document.
-- @param version the version the positions in `ops` refer to
-- @param ops list of operations: { p = offset, c = quoted, t = thread } for a
--   comment, { p = offset, d = text } to delete, { p = offset, i = text } to insert.
--   Offsets count UTF-16 code units from the start of the document.
-- @param tracked optional: records the change as a tracked change, which
--   collaborators can accept or reject. 18 hex digits that its id starts with
function Realtime:applyUpdate(doc_id, version, ops, tracked)
    local update = { doc = doc_id, op = ops, v = version }
    if tracked then
        update.meta = { tc = tracked }
    end
    self.applied = nil
    local answer, err = self:call("applyOtUpdate", { doc_id, update })
    if not answer then return nil, err end
    return self:waitUntilApplied(doc_id)
end

--- The answer to a change only says that Overleaf received it; whether it was
-- applied comes with it or later. When Overleaf refuses a change, it closes
-- the channel. When nothing comes, the change counts as applied: it nearly
-- always is, and sending it again could make it twice.
-- @return true, or nil + message when Overleaf refused the change
function Realtime:waitUntilApplied(doc_id)
    local deadline = os.time() + APPLY_TIMEOUT
    while self.applied ~= doc_id and not self.no_verdicts do
        local ok = self:poll(APPLY_TIMEOUT)
        if self.closed then return nil, "Overleaf did not accept the change" end
        -- Do not wait again for every other note.
        if not ok or os.time() >= deadline then self.no_verdicts = true end
    end
    return true
end

--- The id of the project's main file.
function Realtime:rootDocId()
    return self.project and self.project.rootDoc_id
end

--- Lists every text document in the project as { path = , id = }.
-- @param included optional { files = , time = }: the .tex files that a PDF was
--   made from, and when. The others get `left_out`: none of their text is in it.
function Realtime:docs(included)
    local found = {}
    local function walk(folder, prefix)
        for _, doc in ipairs(folder.docs or {}) do
            found[#found + 1] = { path = prefix .. doc.name, id = doc._id }
        end
        for _, sub in ipairs(folder.folders or {}) do
            walk(sub, prefix .. sub.name .. "/")
        end
    end
    local root = self.project and self.project.rootFolder and self.project.rootFolder[1]
    if root then
        walk(root, "")
    end
    if not included then return found end
    local read, there = {}, {}
    for _, path in ipairs(included.files) do read[path] = true end
    for _, doc in ipairs(found) do there[doc.path] = true end
    for path in pairs(read) do
        if not there[path] then return found end -- renamed since: which one is it now?
    end
    for _, doc in ipairs(found) do
        -- An id starts with the time it was made: a newer file may have text
        -- that was in another one before.
        local made = tonumber(doc.id:sub(1, 8), 16)
        doc.left_out = doc.path:find("%.tex$") and not read[doc.path] and made and made < included.time or nil
    end
    return found
end

function Realtime:canComment()
    local level = self.permissions
    return level == "owner" or level == "readAndWrite" or level == "review"
end

function Realtime:canEdit()
    local level = self.permissions
    return level == "owner" or level == "readAndWrite"
end

function Realtime:hasTrackChanges()
    local features = self.project and self.project.features
    return features ~= nil and features.trackChanges == true
end

function Realtime:close()
    if not self.closed then
        self.session:sendAndLeave(self.url .. "&t=" .. os.time(), "0::")
        self.closed = true
    end
end

return Realtime
