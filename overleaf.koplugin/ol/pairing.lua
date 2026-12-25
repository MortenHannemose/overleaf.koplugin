--[[--
Moves text between the e-reader and a phone or computer on the same Wi-Fi
network, so nothing long has to be typed on the e-reader:

- Pairing:start() receives a sharing link or session cookie.
- Pairing:share() hands notes to the phone, to copy, download or email.

While its screen is open, the reader serves a small web page on the local
network. The page's address contains a random key and is shown as a QR code.

The connection is plain HTTP, so it should only be used on a network the
user trusts.
]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local QRWidget = require("ui/widget/qrwidget")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local logger = require("logger")
local socket = require("socket")
local Browser = require("ol/browser")
local util = require("ol/util")
local _ = require("gettext")
local Screen = Device.screen

local PORT = 8475
-- The key in the page's address keeps others on the network out. It is
-- short, to be easy to type, and has no look-alike characters (0/o, 1/l/i).
local KEY_ALPHABET = "abcdefghjkmnpqrstuvwxyz23456789"
local KEY_LENGTH = 4
local MAX_WRONG = 5

-- Pages -----------------------------------------------------------------------

--- Replaces {{name}} with values[name], which must already be HTML-safe.
local function fill(template, values)
    return (template:gsub("{{(%w+)}}", function(name) return values[name] or "" end))
end

local function htmlPage(body)
    return fill([[<!DOCTYPE html>
<html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Overleaf for KOReader</title>
<style>
body { font-family: sans-serif; max-width: 40em; margin: 0 auto; padding: 16px; line-height: 1.45; }
textarea { width: 100%; box-sizing: border-box; font-size: 16px; }
button, .button { display: inline-block; font-size: 18px; padding: 10px 20px; margin: 12px 8px 12px 0;
  border: 1px solid #555; border-radius: 6px; background: #eee; color: #000; text-decoration: none; }
.msg { padding: 12px; border: 1px solid #888; border-radius: 6px; margin-bottom: 16px; }
h3 { margin-top: 28px; } li { margin-bottom: 8px; } code { word-break: break-all; }
.small { font-size: 90%; color: #444; }
</style></head><body>
{{body}}
</body></html>]], { body = body })
end

local ACCOUNT = [[
<h3>Your Overleaf account (needs a computer)</h3>
<p>Gives the reader all your projects, and lets you send comments and suggested edits.
For this, the reader needs a copy of the cookie that keeps your browser logged in to Overleaf.</p>
]]

local ON_PHONE = [[
<p><b>Phone browsers cannot show this cookie. Open this page on a computer instead:</b><br>
<code>{{url}}</code></p>
<details><summary>Show the steps anyway</summary>
{{cookie}}</details>
]]

local COOKIE = [[
<p class="msg"><b>Do this at home, not on public Wi-Fi.</b> The cookie gives full access to your
Overleaf account, and others on the same network could read it while it is sent to the reader.</p>
{{steps}}
<form method="post" action="/{{key}}/add">
<p><label for="cookie"><b>Overleaf login cookie:</b></label></p>
<textarea id="cookie" name="v" rows="4"></textarea>
<button type="submit">Send cookie to e-reader</button>
</form>
<p class="small">The reader then shares the login of this browser. Using Overleaf in either one
keeps both logged in; without any use, Overleaf ends the login after 5 days. <b>If you log out
of Overleaf in this browser, the reader is disconnected too.</b> You can remove the cookie from
the reader in its Overleaf menu, under Settings.</p>
]]

local LINK = [[
<h3>One project, by its sharing link</h3>
<p>Gives read-only access to one project; you can read it and export your notes.
The project owner opens the project on overleaf.com, chooses <i>Share</i>,
turns on link sharing and copies the <i>view</i> link.</p>
<form method="post" action="/{{key}}/add">
<p><label for="link"><b>Sharing link:</b></label></p>
<textarea id="link" name="v" rows="2"></textarea>
<button type="submit">Send link to e-reader</button>
</form>
]]

local DONE = [[
<h2>Done</h2>
{{msg}}
<p>You can close this page.</p>
]]

local SHARE = [[
<h2>{{title}}</h2>
<p><button id="copy" type="button">Copy</button>
<a class="button" href="/{{key}}/{{file}}" download>Download</a>
<a class="button" href="{{mailto}}">Email</a></p>
<textarea id="notes" rows="22" readonly>{{text}}</textarea>
<script>
document.getElementById("copy").onclick = function () {
  var t = document.getElementById("notes");
  t.focus(); t.select(); t.setSelectionRange(0, t.value.length);
  var ok = false;
  try { ok = document.execCommand("copy"); } catch (e) {}
  this.textContent = ok ? "Copied" : "Select the text and copy it";
};
</script>
]]

-- The screen with the QR code ------------------------------------------------

local PairingScreen = InputContainer:extend{
    modal = true,
    url = nil,
    address_text = nil, -- shown above the address
    qr_text = nil, -- shown above the QR code
    address_first = false, -- with a small QR code below it, instead of a large one on top
    dismiss_callback = nil,
}

function PairingScreen:init()
    if Device:hasKeys() then
        self.key_events.AnyKeyPressed = { { Device.input.group.Any } }
    end
    if Device:isTouchDevice() then
        self.ges_events.TapClose = {
            GestureRange:new{
                ges = "tap",
                range = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() },
            }
        }
    end
    local size = math.floor(math.min(Screen:getWidth(), Screen:getHeight()) * (self.address_first and 0.3 or 0.4))
    local text_width = math.floor(Screen:getWidth() * 0.85)
    local face = Font:getFace("infofont")
    local function text(content, bold)
        return TextBoxWidget:new{ text = content, face = face, bold = bold, width = text_width, alignment = "center" }
    end
    local function gap(lines)
        return VerticalSpan:new{ width = lines * Size.span.vertical_large }
    end
    local address = { text(self.address_text), gap(1), text(self.url, true) }
    local code = { text(self.qr_text), gap(2), QRWidget:new{ text = self.url, width = size, height = size } }
    local group = VerticalGroup:new{ align = "center" }
    for _i, part in ipairs(self.address_first and { address, code } or { code, address }) do
        for _j, widget in ipairs(part) do table.insert(group, widget) end
        table.insert(group, gap(4))
    end
    table.insert(group, text(_("Keep this screen open until you are done. Tap to close it.")))
    self.frame = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        padding = Size.padding.fullscreen,
        group,
    }
    self[1] = CenterContainer:new{ dimen = Screen:getSize(), self.frame }
end

function PairingScreen:onShow()
    UIManager:setDirty(self, function() return "ui", self.frame.dimen end)
    return true
end

function PairingScreen:onCloseWidget()
    UIManager:setDirty(nil, function() return "ui", self.frame.dimen end)
    if self.dismiss_callback then
        local callback = self.dismiss_callback
        self.dismiss_callback = nil
        callback()
    end
end

function PairingScreen:onTapClose()
    UIManager:close(self)
    return true
end
PairingScreen.onAnyKeyPressed = PairingScreen.onTapClose

-- The web server -------------------------------------------------------------

local Pairing = {}

--- This device's address on the local network, or nil when not connected.
local function localAddress()
    local udp = socket.udp()
    if not udp then return nil end
    -- Connecting a UDP socket sends nothing; it only selects the interface.
    udp:setpeername("192.0.2.1", 9)
    local address = udp:getsockname()
    udp:close()
    if address and address ~= "0.0.0.0" and not address:match("^127%.") then
        return address
    end
end

local function openFirewall(action)
    -- Kindles block incoming connections by default.
    if Device:isKindle() then
        os.execute(string.format("iptables -%s INPUT -p tcp --dport %d -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT", action, PORT))
        os.execute(string.format("iptables -%s OUTPUT -p tcp --sport %d -m conntrack --ctstate ESTABLISHED -j ACCEPT", action, PORT))
    end
end

local function respond(server, client, status, content, content_type)
    server:send(table.concat({
        "HTTP/1.0 " .. status,
        "Content-Type: " .. (content_type or "text/html; charset=utf-8"),
        "Content-Length: " .. #content,
        "Cache-Control: no-store",
        "Connection: close",
        "",
        content,
    }, "\r\n"), client)
end

--- Serves pages under a random key while a screen shows their address.
-- @param handler function(method, path, body, url, key, user_agent) returning
--   status, content [, content_type, finished];
--   `path` is the part after the key ("/" for the page itself).
--   When `finished` is true, the screen closes after the answer is sent.
-- @param texts { address = , qr = , address_first = }, see PairingScreen
-- @param on_close function() called once after the screen closed
-- @return true, or nil + error message
local function serve(handler, texts, on_close)
    local address = localAddress()
    if not address then
        return nil, _("Not connected to a local network.")
    end
    local key = util.secretString(KEY_ALPHABET, KEY_LENGTH)
    local url = string.format("http://%s:%d/%s", address, PORT, key)
    local screen
    local wrong = 0

    local server
    server = require("ui/message/simpletcpserver"):new{
        host = "*",
        port = PORT,
        receiveCallback = function(data, client)
            -- `data` holds the request line and headers. In KOReader after
            -- 2026.07 the body follows, after an empty line.
            local method, uri = data:match("^(%u+) ([^ ?]*)")
            local path = uri and uri:match("^/" .. key .. "(/?.*)$")
            if not path then
                respond(server, client, "404 Not Found", "Not found", "text/plain")
                -- Close after a few wrong addresses, so the short key cannot
                -- be guessed. (Browsers ask for the icon by themselves.)
                if uri and not uri:match("^/favicon") then
                    wrong = wrong + 1
                    if wrong == MAX_WRONG then
                        UIManager:close(screen)
                        UIManager:show(InfoMessage:new{
                            text = _("The page was closed after several attempts to open it with a wrong address. Open it again to get a new address."),
                        })
                    end
                end
                return
            end
            -- Someone is using the page: keep the reader from going to sleep.
            UIManager.event_hook:execute("InputEvent")
            local body
            if method == "POST" then
                local length = tonumber(data:lower():match("\ncontent%-length:%s*(%d+)"))
                local err, partial = "too long", nil
                local received = data:match("\r\n\r\n(.*)$") or ""
                if length and length <= 65536 then
                    if #received == length then
                        body = received
                    else -- not there yet: KOReader only waits 0.1 seconds
                        client:settimeout(5, "t")
                        body, err, partial = client:receive(length)
                    end
                end
                if not body then
                    -- Without the text itself, which may be a login.
                    logger.warn("Overleaf: form did not arrive:", err, #(partial or ""), "of", length, "bytes")
                    return respond(server, client, "400 Bad Request", htmlPage(
                        "<h2>The text did not arrive completely</h2>\n<p>Go back to the previous page and send it again.</p>"))
                end
            end
            local status, content, content_type, finished = handler(method, path == "" and "/" or path, body, url, key,
                data:match("\n[Uu][Ss][Ee][Rr]%-[Aa][Gg][Ee][Nn][Tt]:[ \t]*([^\r\n]*)"))
            respond(server, client, status, content, content_type)
            if finished then
                UIManager:nextTick(function() UIManager:close(screen) end)
            end
        end,
    }
    -- start() reports nothing on success in older versions, so check for the socket.
    local ran, err = pcall(server.start, server)
    if not ran or not server.server then
        logger.warn("Overleaf: local web page failed to start", err)
        return nil, _("Could not start the local web page.")
    end
    openFirewall("A")
    local queue = UIManager:insertZMQ(server)
    UIManager:preventStandby()

    screen = PairingScreen:new{
        url = url,
        address_text = texts.address,
        qr_text = texts.qr,
        address_first = texts.address_first,
        dismiss_callback = function()
            UIManager:removeZMQ(queue)
            server:stop()
            openFirewall("D")
            UIManager:allowStandby()
            Pairing.screen = nil
            if on_close then on_close() end
        end,
    }
    Pairing.screen = screen
    UIManager:show(screen)
    return true
end

--- Shows the pairing screen and serves the page until something valid is
-- submitted or the user cancels.
-- @param on_submit function(text) -> success (bool), message shown on the page
-- @param on_done function(success, message) called once after the screen closed
-- @return true, or nil + error message when the page cannot start
function Pairing:start(on_submit, on_done)
    local outcome
    return serve(function(method, path, body, url, key, user_agent)
        local function connectPage(msg)
            local values = { key = key, url = util.htmlEscape(url), steps = Browser.loginSteps(user_agent) }
            local _browser, _mac, mobile = Browser.detect(user_agent)
            values.cookie = fill(COOKIE, values)
            local account = ACCOUNT .. (mobile and fill(ON_PHONE, values) or values.cookie)
            local link = fill(LINK, values)
            -- What works on this device comes first.
            return "200 OK", htmlPage("<h2>Connect your e-reader to Overleaf</h2>\n" .. (msg or "")
                .. "<p>There are two ways: with your account, or with a project's sharing link. "
                .. "You can use either or both.</p>\n"
                .. (mobile and link .. account or account .. link))
        end
        if method == "GET" and path == "/" then
            return connectPage()
        end
        -- The form is posted, so the cookie does not end up in the browser's
        -- history or in KOReader's log of request lines.
        if method ~= "POST" or path ~= "/add" then
            return "404 Not Found", "Not found", "text/plain"
        end
        local value = ("&" .. body):match("&v=([^&]*)")
        if not value then
            return "400 Bad Request", "Bad request", "text/plain"
        end
        local ok, message = on_submit(util.urlDecode(value))
        local note = '<div class="msg">' .. util.htmlEscape(message) .. "</div>"
        if not ok then
            return connectPage(note)
        end
        outcome = { ok = true, message = message }
        return "200 OK", htmlPage(fill(DONE, { msg = note })), nil, true
    end,
    {
        address = _("To connect your Overleaf account, type this address into the browser of a computer on the same Wi-Fi network, and follow the steps there:"),
        qr = _("Do you only have a sharing link? Then you can also scan this code with your phone:"),
        address_first = true,
    },
    function()
        if on_done then
            on_done(outcome ~= nil, outcome and outcome.message)
        end
    end)
end

--- Offers a text to a phone or computer, to copy, download or email.
-- @param title shown on the page and used as the email subject
-- @param text the text
-- @param filename name for the download, e.g. "Paper - notes.txt"
-- @param remark optional extra line for the screen
-- @return true, or nil + error message
function Pairing:share(title, text, filename, remark)
    local file = util.urlEncode(filename)
    local mailto = "mailto:?subject=" .. util.urlEncode(title) .. "&body=" .. util.urlEncode(text)
    return serve(function(method, path, _body, _url, key)
        if method == "GET" and path == "/" then
            return "200 OK", htmlPage(fill(SHARE, {
                title = util.htmlEscape(title), key = key, file = file,
                mailto = util.htmlEscape(mailto), text = util.htmlEscape(text),
            }))
        end
        if method == "GET" and path == "/" .. file then
            return "200 OK", text, "text/plain; charset=utf-8"
        end
        return "404 Not Found", "Not found", "text/plain"
    end,
    {
        qr = (remark and remark .. "\n\n" or "")
            .. _("To copy, download or email your notes, scan this code with a phone on the same Wi-Fi network:"),
        address = _("Or type this address into the browser of a computer on that network:"),
    })
end

return Pairing
