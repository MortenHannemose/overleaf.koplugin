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
            return nil, "Overleaf did not send the project in time"
        end
        local ok, err = o:poll()
        if not ok then return nil, err end
    end
    return o
end

--- Waits for the next batch of packets and processes them.
function Realtime:poll()
    if self.closed then
        return nil, self.close_reason or "the editing channel was closed"
    end
    local code, body = self.session:request("GET", self.url .. "&t=" .. os.time(), { timeout = 40 })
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

--- Calls a remote function and waits for its answer.
-- @return the answer's argument list (without the leading error slot),
--   or nil + error message
function Realtime:call(name, args)
    local id = self.next_ack_id
    self.next_ack_id = id + 1
    local packet = "5:" .. id .. "+::" .. util.jsonEncode({ name = name, args = args })
    local ok, err = self:send(packet)
    if not ok then return nil, err end

    local deadline = os.time() + 45
    while not self.acks[id] do
        if os.time() > deadline then
            return nil, "Overleaf did not answer in time"
        end
        ok, err = self:poll()
        if not ok then return nil, err end
    end
    local answer = self.acks[id]
    self.acks[id] = nil
    local remote_error = answer[1]
    if not util.isNull(remote_error) then
        local message = type(remote_error) == "table" and remote_error.message or remote_error
        return nil, "Overleaf rejected the request: " .. tostring(message)
    end
    table.remove(answer, 1)
    return answer
end

--- Fetches the current text of a document and starts following it.
-- @return { text = string (lines joined by "\n"), version = number, ranges = table }
function Realtime:joinDoc(doc_id)
    local answer, err = self:call("joinDoc", { doc_id, { encodeRanges = true } })
    if not answer then return nil, err end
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

function Realtime:leaveDoc(doc_id)
    return self:call("leaveDoc", { doc_id })
end

--- Applies a change to a document.
-- @param version the version the positions in `ops` refer to
-- @param ops list of operations: { p = offset, c = quoted, t = thread } for a
--   comment, { p = offset, d = text } to delete, { p = offset, i = text } to insert.
--   Offsets count UTF-16 code units from the start of the document.
-- @param tracked when true, the change is recorded as a tracked change that
--   collaborators can accept or reject
function Realtime:applyUpdate(doc_id, version, ops, tracked)
    local update = { doc = doc_id, op = ops, v = version }
    if tracked then
        update.meta = { tc = util.randomHex(18) }
    end
    local answer, err = self:call("applyOtUpdate", { doc_id, update })
    if not answer then return nil, err end
    return true
end

--- The id of the project's main file.
function Realtime:rootDocId()
    return self.project and self.project.rootDoc_id
end

--- Lists every text document in the project as { path = , id = }.
function Realtime:docs()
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
        self:send("0::")
        self.closed = true
    end
end

return Realtime
