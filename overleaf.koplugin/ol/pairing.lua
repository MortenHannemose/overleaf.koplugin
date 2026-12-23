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

local CONNECT = [[
<h2>Overleaf for KOReader</h2>
{{msg}}
<form method="post" action="/{{key}}/add">
<p>Paste a sharing link or your Overleaf login (see below):</p>
<textarea name="v" rows="5" autofocus></textarea>
<button type="submit">Send to e-reader</button>
</form>

<h3>A project's sharing link (works on a phone)</h3>
<p>Gives read-only access to one project; you can read it and export your notes.
The project owner opens the project on overleaf.com, chooses <i>Share</i>,
turns on link sharing and copies the <i>view</i> link.</p>

<h3>Your Overleaf account (needs a computer, once)</h3>
<p>To send comments and suggested edits, the reader needs a copy of your Overleaf
login. Phones cannot show it, so open this page on a computer:
<code>{{url}}</code></p>
<ol>
<li>Open a private window (Chrome, Edge: Ctrl+Shift+N; Firefox: Ctrl+Shift+P;
Mac: Cmd instead of Ctrl) and log in to overleaf.com there, also with Google
or your institution. A separate login keeps the reader connected when you log
out in your normal browser.</li>
<li>Open the developer tools: F12, or Cmd+Option+I on a Mac. In Safari, first
turn on <i>Settings &rarr; Advanced &rarr; Show features for web developers</i>.</li>
<li>Choose the <i>Network</i> tab and reload the page.</li>
<li>Right-click the first row, <i>www.overleaf.com</i>, and choose
<i>Copy &rarr; Copy as cURL</i> (Firefox: <i>Copy Value &rarr; Copy as cURL</i>).</li>
<li>Paste it in the box above and send it. Only the login cookie in it is used.</li>
<li>Close the private window. Do not log out there: that would disconnect the reader too.</li>
</ol>
<p class="small">The reader stays logged in as long as it reaches Overleaf at least
every 5 days; it does so whenever its Wi-Fi is on. The login gives full access to your
Overleaf account and is sent to the reader unencrypted, so only do this on a network
you trust. You can remove it from the reader under Overleaf &rarr; Connect.</p>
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
    intro = nil,
    outro = nil,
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
    local size = math.floor(math.min(Screen:getWidth(), Screen:getHeight()) * 0.55)
    local text_width = math.floor(math.min(Screen:getWidth(), Screen:getHeight()) * 0.85)
    local face = Font:getFace("infofont")
    self.frame = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        padding = Size.padding.fullscreen,
        VerticalGroup:new{
            align = "center",
            TextBoxWidget:new{ text = self.intro, face = face, width = text_width, alignment = "center" },
            VerticalSpan:new{ width = Size.span.vertical_large },
            QRWidget:new{ text = self.url, width = size, height = size },
            VerticalSpan:new{ width = Size.span.vertical_large },
            TextBoxWidget:new{
                text = self.url, face = face, bold = true, width = text_width, alignment = "center",
            },
            VerticalSpan:new{ width = Size.span.vertical_large },
            TextBoxWidget:new{ text = self.outro, face = face, width = text_width, alignment = "center" },
        },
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
-- @param handler function(method, path, body, url, key) returning
--   status, content [, content_type, finished];
--   `path` is the part after the key ("/" for the page itself).
--   When `finished` is true, the screen closes after the answer is sent.
-- @param intro, outro texts above and below the QR code
-- @param on_close function() called once after the screen closed
-- @return true, or nil + error message
local function serve(handler, intro, outro, on_close)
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
            -- `data` holds the request line and headers only.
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
                client:settimeout(5, "t")
                body = length and length <= 65536 and client:receive(length)
                if not body then
                    return respond(server, client, "400 Bad Request", "Bad request", "text/plain")
                end
            end
            local status, content, content_type, finished = handler(method, path == "" and "/" or path, body, url, key)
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
        intro = intro,
        outro = outro,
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
    return serve(function(method, path, body, url, key)
        if method == "GET" and path == "/" then
            return "200 OK", htmlPage(fill(CONNECT, { key = key, url = util.htmlEscape(url) }))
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
            return "200 OK", htmlPage(fill(CONNECT, { key = key, url = util.htmlEscape(url), msg = note }))
        end
        outcome = { ok = true, message = message }
        return "200 OK", htmlPage(fill(DONE, { msg = note })), nil, true
    end,
    _("Phone: scan this code to add a project by its sharing link."),
    _("To connect your Overleaf account, open this address on a computer on the same Wi-Fi network and follow the steps there.\n\nTap to close."),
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
    _("Scan this code with a phone, or open the address on a computer on the same Wi-Fi network, to copy, download or email your notes."),
    (remark and remark .. "\n\n" or "") .. _("Tap to close."))
end

return Pairing
