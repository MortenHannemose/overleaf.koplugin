--[[--
HTTP client for overleaf.com.

Overleaf has no public API; this talks to the same endpoints the web editor
uses. A Session is either a logged-in session (built from a session cookie
the user supplied) or an anonymous one (which gains access to individual
projects through their sharing links).

No dependency on KOReader's UI.
]]

local http = require("socket.http")
local https = require("ssl.https")
local ltn12 = require("ltn12")
local SyncTex = require("ol/synctex")
local util = require("ol/util")

local BASE_URL = "https://www.overleaf.com"
local USER_AGENT = "KOReader-Overleaf-Plugin/0.1"

-- KOReader's timeout helper needs a running device; do without it when the
-- code runs from the command line.
local has_socketutil, socketutil = pcall(require, "socketutil")

-- KOReader comes with the list of certificate authorities, but does not use it
-- by itself. Without the list, connections are not checked.
local CA_FILE = "data/ca-bundle.crt"
local ca_list = io.open(CA_FILE)
if ca_list then ca_list:close() end

--- Whether a certificate is for this host, by the names in it.
local function isFor(certificate, host)
    for _, extension in pairs(certificate and certificate:extensions() or {}) do
        for _, name in ipairs(type(extension) == "table" and extension.dNSName or {}) do
            name = name:lower()
            if name == host or name:sub(1, 2) == "*." and name:sub(2) == host:match("^[^.]+(%..+)$") then return true end
        end
    end
    return false
end

--- A connection for socket.http that makes sure who answers. LuaSec checks
-- the certificate, but not whether it is for this host.
local function newConnection()
    local conn = https.tcp(ca_list and { verify = "peer", cafile = CA_FILE } or nil)()
    local connect = conn.connect
    if ca_list then
        function conn:connect(host, port)
            local ok, err = connect(self, host, port)
            if ok and not isFor(self.sock:getpeercertificate(), host:lower()) then
                self.sock:close()
                return nil, "certificate is for another site"
            end
            return ok, err
        end
    end
    return conn
end

local Session = {}
Session.__index = Session
Session._isFor = isFor

--- @param state table persisted between runs: { cookie = "<value>", gclb = "<value>",
--   csrf = the token that writes need, valid as long as the cookie is }
--   An empty table gives a fresh anonymous session.
function Session:new(state)
    local o = setmetatable({}, self)
    o.state = state or {}
    o.base_url = BASE_URL
    o.changed = false -- set when the state table needs saving again
    -- Set later: expired (Overleaf ended the login), connection, reused and
    -- answered (see keptConnection()), timeout (seconds, instead of 30), and
    -- pause, an optional function called before each request.
    return o
end

function Session:cookieHeader()
    local parts = {}
    if self.state.cookie then
        parts[#parts + 1] = "overleaf_session2=" .. self.state.cookie
    end
    if self.state.gclb then
        parts[#parts + 1] = "GCLB=" .. self.state.gclb
    end
    if #parts > 0 then
        return table.concat(parts, "; ")
    end
end

function Session:rememberCookies(response_headers)
    local set_cookie = response_headers and response_headers["set-cookie"]
    if not set_cookie then return end
    local session_value = set_cookie:match("overleaf_session2=([^;,%s]+)")
    if session_value and session_value ~= self.state.cookie then
        self.state.cookie = session_value
        self.changed = true
    end
    local gclb = set_cookie:match("GCLB=([^;,%s]+)")
    if gclb and gclb ~= self.state.gclb then
        self.state.gclb = gclb
        self.changed = true
    end
end

--- A `create` function for socket.http that reuses the open connection to
-- Overleaf, so each request does not pay for a new TLS handshake (about half
-- a second on an e-reader). socket.http closes its connection after every
-- request; here closing is left to sendRequest().
function Session:keptConnection()
    return function()
        local conn = self.connection
        if conn then
            self.reused = true
        else
            conn = newConnection()
            self.connection = conn
            self.reused = false
        end
        self.answered = false
        return setmetatable({
            connect = function(_self, host, port)
                if self.reused then return 1 end
                return conn:connect(host, port)
            end,
            close = function() return 1 end,
            receive = function(_self, ...)
                local data, err, partial = conn:receive(...)
                if data or (partial and partial ~= "") then self.answered = true end
                return data, err, partial
            end,
        }, { __index = function(_t, name)
            return function(_self, ...) return conn[name](conn, ...) end
        end })
    end
end

--- Closes the kept connection, if any.
function Session:closeConnection()
    -- The socket itself: before the TLS handshake, `connection` has no close().
    local sock = self.connection and self.connection.sock
    if sock then pcall(sock.close, sock) end
    self.connection = nil
end

--- Sends a last request without waiting for the answer, and closes the
-- connection. Without a connection there is nobody to tell: Overleaf notices
-- by itself after a while.
function Session:sendAndLeave(path, body)
    local conn = self.connection
    if not conn then return end
    local lines = {
        "POST " .. path .. " HTTP/1.1",
        "Host: " .. self.base_url:gsub("^%a+://", ""),
        "User-Agent: " .. USER_AGENT,
        "Content-Type: text/plain;charset=UTF-8",
        "Content-Length: " .. #body,
        "Connection: close",
    }
    local cookies = self:cookieHeader()
    if cookies then lines[#lines + 1] = "Cookie: " .. cookies end
    if self.state.csrf then lines[#lines + 1] = "X-Csrf-Token: " .. self.state.csrf end
    pcall(function() conn:send(table.concat(lines, "\r\n") .. "\r\n\r\n" .. body) end)
    self:closeConnection()
end

--- Whether a URL is on Overleaf itself, so the session's cookies belong there.
function Session:isOwnSite(url)
    return url:sub(1, #self.base_url + 1) == self.base_url .. "/"
end

--- Sends one request on the kept connection (or a new one for other
-- sites). Overleaf drops idle connections, so a request that fails on a
-- reused connection before any answer arrived is sent again on a new one:
-- a request on a connection that turns out to be closed has almost certainly
-- not reached Overleaf. After a timeout it may have, so then it is not.
local function wasDropped(err)
    err = tostring(err):lower()
    return err == "closed" or err:find("reset") ~= nil or err:find("broken pipe") ~= nil
        or err:find("unexpected eof") ~= nil
end

local function sendRequest(session, request, body)
    local function send()
        request.source = body and ltn12.source.string(body) -- used up by each attempt
        return http.request(request)
    end
    if not session:isOwnSite(request.url) then
        if request.url:find("^https:") then request.create = newConnection end
        return send()
    end
    request.create = session:keptConnection()
    request.headers["Connection"] = "keep-alive"
    local ok, code, headers = send()
    if not ok and session.reused and not session.answered and wasDropped(code) then
        session:closeConnection()
        request.create = session:keptConnection()
        ok, code, headers = send()
    end
    -- Reuse only after a complete answer: socket.http leaves the rest of
    -- some answers (408, 1xx, no headers) unread, and an answer that does not
    -- say how long it is ends only when the server closes the connection.
    if not ok or not headers or type(code) ~= "number" or code < 200
        or not (headers["content-length"] or headers["transfer-encoding"] or code == 204 or code == 304)
        or (headers.connection or ""):lower():find("close") then
        session:closeConnection()
    end
    return ok, code, headers
end

--- Performs one HTTP request.
-- @param opts { json = table, body = string, content_type = string,
--   file = path to save the response to, timeout = seconds, no_cookies = bool,
--   received = function(bytes so far), called as the response arrives }
-- @return status code (or nil), response body (or error message), headers
function Session:request(method, url, opts)
    if self.pause then
        self.pause() -- lets a job running in the background give way
    end
    opts = opts or {}
    if url:sub(1, 1) == "/" then
        url = self.base_url .. url
    end
    local headers = {
        ["User-Agent"] = USER_AGENT,
        ["Accept"] = "application/json, text/plain, */*",
    }
    if not opts.no_cookies then
        headers["Cookie"] = self:cookieHeader()
    end
    local body = opts.body
    if opts.json then
        body = util.jsonEncode(opts.json)
        headers["Content-Type"] = "application/json"
    elseif body then
        headers["Content-Type"] = opts.content_type or "text/plain;charset=UTF-8"
    end
    if method ~= "GET" then
        headers["Content-Length"] = tostring(body and #body or 0)
        if self.state.csrf then
            headers["X-Csrf-Token"] = self.state.csrf
        end
    end

    local chunks = {}
    local sink, file
    if opts.file then
        local err
        file, err = io.open(opts.file, "wb")
        if not file then
            return nil, "cannot write " .. opts.file .. ": " .. tostring(err)
        end
        sink = ltn12.sink.file(file)
    else
        sink = ltn12.sink.table(chunks)
    end
    if opts.received then
        local bytes, inner = 0, sink
        sink = function(chunk, err)
            if chunk then
                bytes = bytes + #chunk
                opts.received(bytes)
            end
            return inner(chunk, err)
        end
    end

    local timeout = opts.timeout or self.timeout or 30
    if has_socketutil then
        socketutil:set_timeout(timeout, timeout * 2)
    else
        http.TIMEOUT = timeout
        https.TIMEOUT = timeout
    end
    local request = {
        url = url,
        method = method,
        headers = headers,
        sink = sink,
        redirect = false,
    }
    local ok, code, response_headers = sendRequest(self, request, body)
    if has_socketutil then
        socketutil:reset_timeout()
    end

    if not ok or type(code) ~= "number" then
        if opts.file then os.remove(opts.file) end
        return nil, "network error: " .. tostring(code)
    end
    if not opts.no_cookies then
        self:rememberCookies(response_headers)
        -- A logged-in session that is sent to the login page has expired.
        local location = response_headers and response_headers.location
        if self.state.cookie and (code == 401
            or (code == 302 and location and location:find("/login", 1, true))) then
            self.expired = true
        end
    end
    return code, table.concat(chunks), response_headers
end

--- Like request(), but expects a 2xx JSON answer.
-- @return decoded table, or nil + error message + status code
function Session:requestJson(method, url, opts)
    local code, body = self:request(method, url, opts)
    if not code then
        return nil, body
    end
    if code == 302 or code == 401 or code == 403 then
        return nil, "not allowed (session expired or no access)", code
    end
    if code < 200 or code > 299 then
        return nil, "Overleaf answered with HTTP " .. code, code
    end
    if body == "" then
        return {}
    end
    local data, err = util.jsonDecode(body)
    if not data then
        return nil, "unexpected answer from Overleaf: " .. err, code
    end
    return data
end

--- Fetches the anti-forgery token every write request needs.
function Session:refreshCsrf()
    local code, body = self:request("GET", "/dev/csrf")
    if code ~= 200 or body == "" or #body > 200 then
        return nil, code and ("could not get a request token (HTTP " .. code .. ")") or body
    end
    self.state.csrf = body
    self.changed = true
    return true
end

function Session:ensureCsrf()
    if self.state.csrf then return true end
    return self:refreshCsrf()
end

--- Sends a write request, fetching a fresh token and retrying once if
-- Overleaf rejects the one we have.
function Session:write(method, url, opts)
    local ok, err = self:ensureCsrf()
    if not ok then return nil, err end
    local data, write_err, code = self:requestJson(method, url, opts)
    if not data and code == 403 then
        ok, err = self:refreshCsrf()
        if not ok then return nil, err end
        data, write_err, code = self:requestJson(method, url, opts)
    end
    return data, write_err, code
end

--- Who is logged in. Returns nil for an anonymous or expired session.
-- @param timeout optional, in seconds
function Session:whoAmI(timeout)
    local data, err = self:requestJson("GET", "/user/personal_info", { timeout = timeout })
    if not data or not data.id then
        return nil, err or "not logged in"
    end
    return data
end

--- All projects of the logged-in user, most recently changed first.
function Session:listProjects()
    local data, err = self:write("POST", "/api/project", { json = {
        filters = {},
        page = { size = 1000 },
        sort = { by = "lastUpdated", order = "desc" },
    } })
    if not data then return nil, err end
    local projects = {}
    for _, p in ipairs(data.projects or {}) do
        if not p.trashed and not p.archived then
            projects[#projects + 1] = {
                id = p.id,
                name = p.name,
                access = p.accessLevel,
                updated = p.lastUpdated,
            }
        end
    end
    return projects
end

--- Uses a sharing-link token to give this session access to one project.
-- Only call this on an anonymous session: on a logged-in one it would be
-- the first step of permanently joining the project.
function Session:openSharedProject(project_id, token)
    local data, err = self:write("POST", "/project/" .. project_id .. "/share/validate",
        { json = { token = token } })
    if not data then return nil, err end
    if not data.valid then
        return nil, "this sharing link is no longer valid"
    end
    return true
end

--- Reads the project's name from its editor page. Also a cheap test of
-- whether this session can open the project at all.
function Session:projectName(project_id)
    local code, body = self:request("GET", "/project/" .. project_id)
    if not code then return nil, body end
    if code ~= 200 then
        return nil, "no access to this project (HTTP " .. code .. ")"
    end
    local name = body:match('<meta name="ol%-projectName"[^>]-content="([^"]*)"')
    if not name then
        return nil, "no access to this project"
    end
    -- One pass, so "&amp;lt;" becomes "&lt;" and not "<".
    name = name:gsub("&#?%w+;", { ["&quot;"] = '"', ["&#x27;"] = "'", ["&#39;"] = "'",
        ["&lt;"] = "<", ["&gt;"] = ">", ["&amp;"] = "&" })
    return name
end

--- Stops a compile that is running.
function Session:stopCompile(project_id)
    return self:write("POST", "/project/" .. project_id .. "/compile/stop", { timeout = 10, json = {} })
end

--- Asks Overleaf to compile the project.
-- @param main_file optional path of a .tex file to build instead of the
--   project's main file, for this compile only
-- @return { pdf_url, files_url, sync_url, size, build, clsi_server } or nil
--   + message
function Session:compile(project_id, main_file)
    local data, err = self:write("POST", "/project/" .. project_id .. "/compile", {
        timeout = 300,
        json = {
            check = "silent",
            draft = false,
            incrementalCompilesEnabled = false,
            stopOnFirstError = false,
            rootResourcePath = main_file,
        },
    })
    if not data then return nil, err end
    local pdf, files, sync
    for _, output in ipairs(data.outputFiles or {}) do
        if output.path == "output.pdf" then
            pdf = output
        elseif output.path == "output.fls" then
            files = output
        elseif output.path == "output.synctex.gz" then
            sync = output
        end
    end
    if not pdf then
        local reasons = {
            failure = "the LaTeX compile failed and produced no PDF",
            timedout = "the compile timed out",
            ["too-recently-compiled"] = "compiled too recently; try again in a moment",
            ["compile-in-progress"] = "a compile is already running; try again in a moment",
        }
        return nil, reasons[data.status] or ("compile did not produce a PDF (" .. tostring(data.status) .. ")")
    end
    local domain = data.pdfDownloadDomain
    if util.isNull(domain) or domain == "" then
        domain = self.base_url
    end
    local server = util.isNull(data.clsiServerId) and "" or "?clsiserverid=" .. util.urlEncode(data.clsiServerId)
    return {
        pdf_url = domain .. pdf.url .. server,
        -- Not from the download domain, which refuses the SyncTeX file.
        files_url = files and self.base_url .. files.url .. server,
        sync_url = sync and self.base_url .. sync.url .. server,
        size = tonumber(pdf.size), -- bytes, when Overleaf says
        build = pdf.build,
        clsi_server = not util.isNull(data.clsiServerId) and data.clsiServerId or nil,
    }
end

--- The project's .tex files that a compile read, from LaTeX's own list.
-- @return list of paths, or nil when that is not known
function Session:texFiles(compiled)
    if not compiled.files_url then return nil end
    local code, body = self:request("GET", compiled.files_url, { timeout = 15 })
    return code == 200 and util.texFiles(body) or nil
end

--- The SyncTeX file of a compile, as SyncTex.open() reads it, or nil.
function Session:syncTex(compiled)
    if not compiled.sync_url then return nil end
    local code, body = self:request("GET", compiled.sync_url, { timeout = 15 })
    return code == 200 and SyncTex.toZip(body) or nil
end

--- Downloads a compiled file to disk.
-- @param received optional function(bytes so far), called as it arrives
function Session:download(url, path, received)
    local code, err = self:request("GET", url, { file = path, timeout = 120,
        no_cookies = not self:isOwnSite(url), received = received })
    if not code then return nil, err end
    if code ~= 200 then
        os.remove(path)
        return nil, "download failed (HTTP " .. code .. ")"
    end
    return true
end

--- Maps a point on a PDF page back to the LaTeX source (SyncTeX).
-- @param page 1-based page number; h, v in PDF points from the top-left corner
-- @param compiled what compile() returned for the PDF being looked at
-- @return { file = "main.tex", line = 12 } or nil + message
function Session:pdfToSource(project_id, page, h, v, compiled)
    local query = string.format("page=%d&h=%.2f&v=%.2f&buildId=%s&editorId=%s",
        page, h, v, util.urlEncode(compiled.build), util.uuid())
    if compiled.clsi_server then
        query = query .. "&clsiserverid=" .. util.urlEncode(compiled.clsi_server)
    end
    local data, err = self:requestJson("GET", "/project/" .. project_id .. "/sync/pdf?" .. query)
    if not data then return nil, err end
    local hit = data.code and data.code[1]
    if not hit or util.isNull(hit.file) then
        return nil, "no source location for this spot"
    end
    return { file = hit.file, line = hit.line }
end

--- Maps a place in the LaTeX source to the PDF (SyncTeX).
-- @param line 1-based line number; column 0-based
-- @return page number and a list of rectangles { x, y, w, h } in PDF points
--   from the top-left corner, or nil + message + HTTP status
--   (the status only when Overleaf answered with an error, e.g. because it
--   discarded the compile)
function Session:sourceToPdf(project_id, file, line, column, compiled)
    local query = string.format("file=%s&line=%d&column=%d&buildId=%s&editorId=%s",
        util.urlEncode(file), line, column or 0, util.urlEncode(compiled.build), util.uuid())
    if compiled.clsi_server then
        query = query .. "&clsiserverid=" .. util.urlEncode(compiled.clsi_server)
    end
    local data, err, code = self:requestJson("GET", "/project/" .. project_id .. "/sync/code?" .. query)
    if not data then return nil, err, code end
    local page, rects = nil, {}
    for _, box in ipairs(data.pdf or {}) do
        page = page or box.page
        if box.page == page then
            rects[#rects + 1] = { x = box.h, y = box.v - box.height, w = box.width, h = box.height }
        end
    end
    if not page then
        return nil, "no place in the PDF for this source line"
    end
    return page, rects
end

--- All comment threads of a project: { [thread_id] = { messages = {...}, resolved = bool } }
function Session:threads(project_id)
    return self:requestJson("GET", "/project/" .. project_id .. "/threads")
end

--- Where comments are attached, per file:
-- { { id = doc_id, ranges = { comments = { { id, op = { c, p, t } } } } } }
function Session:ranges(project_id)
    return self:requestJson("GET", "/project/" .. project_id .. "/ranges")
end

--- Adds a message to a comment thread (creating the thread if it is new).
function Session:postMessage(project_id, thread_id, content)
    return self:write("POST", "/project/" .. project_id .. "/thread/" .. thread_id .. "/messages",
        { json = { content = content } })
end

--- Changes the text of a message; only the author's own messages can be changed.
function Session:editMessage(project_id, thread_id, message_id, content)
    return self:write("POST", "/project/" .. project_id .. "/thread/" .. thread_id
        .. "/messages/" .. message_id .. "/edit", { json = { content = content } })
end

function Session:resolveThread(project_id, doc_id, thread_id)
    return self:write("POST", "/project/" .. project_id .. "/doc/" .. doc_id
        .. "/thread/" .. thread_id .. "/resolve", { json = {} })
end

return Session
