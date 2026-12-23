--[[--
How to copy the Overleaf login cookie in the browser that opened the
reader's page.

No dependency on KOReader's UI.
]]

local Browser = {}

-- Checked in this order: most browsers also claim to be Chrome or Safari.
-- Other browsers built on Chrome (Brave, Vivaldi) are recognised as Chrome,
-- and work the same.
local BROWSERS = {
    { name = "Firefox", pattern = "Firefox/", tab = "Storage", private = "Ctrl+Shift+P", open = "Shift+F9" },
    { name = "Edge", pattern = "Edg/", tab = "Application", private = "Ctrl+Shift+N", open = "F12" },
    { name = "Opera", pattern = "OPR/", tab = "Application", private = "Ctrl+Shift+N", open = "F12" },
    { name = "Chrome", pattern = "Chrome/", tab = "Application", private = "Ctrl+Shift+N", open = "F12" },
    { name = "Safari", pattern = "Safari/", tab = "Storage", private = "Cmd+Shift+N", open = "Cmd+Option+I" },
}

--- @param user_agent the browser's User-Agent header, or nil
-- @return the browser's entry in BROWSERS or nil when it is not known,
--   whether it runs on a Mac, whether it runs on a phone or tablet
function Browser.detect(user_agent)
    user_agent = user_agent or ""
    local mac = user_agent:find("Macintosh", 1, true) ~= nil
    if user_agent:find("Android", 1, true) or user_agent:find("iPhone", 1, true)
        or user_agent:find("iPad", 1, true) or user_agent:find("Mobile", 1, true) then
        return nil, mac, true
    end
    for _, browser in ipairs(BROWSERS) do
        if user_agent:find(browser.pattern, 1, true) then return browser, mac, false end
    end
    return nil, mac, false
end

local ANY = [[
<ol>
<li>Open a private window and log in to overleaf.com there, also with Google or
your institution.</li>
<li>In that window, open the developer tools: F12, or Cmd+Option+I on a Mac. In
Safari, first turn on <i>Settings &rarr; Advanced &rarr; Show features for web
developers</i>.</li>
<li>Choose the tab <i>Application</i> (Chrome, Edge, Opera, Brave) or
<i>Storage</i> (Firefox, Safari). It can be hidden under <b>&raquo;</b>.</li>
{{rest}}
</ol>]]

local ONE = [[
<p>In {{name}}:</p>
<ol>
<li>Open a private window ({{private}}) and log in to overleaf.com there, also
with Google or your institution.</li>
<li>In that window, press <b>{{open}}</b> and choose the tab <b>{{tab}}</b>. It can be
hidden under <b>&raquo;</b>.{{note}}</li>
{{rest}}
</ol>]]

local REST = [[
<li>On the left, open <i>Cookies</i> and choose <i>https://www.overleaf.com</i>.</li>
<li>Double-click the <i>Value</i> of <b>overleaf_session2</b> and copy it. It starts
with <code>s%3A</code>.</li>
<li>Paste it in the box above and send it.</li>
<li>Close the private window. Do not log out there: that would disconnect the
reader too.</li>]]

local OTHER_WAY = [[
<p>Or, in any browser: in the <i>Network</i> tab, reload the page, right-click the
first row, choose <i>Copy as cURL</i> and paste that. Only the login cookie in it
is used.</p>]]

local function fill(template, values)
    return (template:gsub("{{(%w+)}}", values))
end

--- The steps as HTML: for the browser that asked, with those for other
-- browsers folded away, or for all browsers when it is not known.
function Browser.loginSteps(user_agent)
    local browser, mac, mobile = Browser.detect(user_agent)
    local any = fill(ANY, { rest = REST })
    if mobile then
        return "<p><b>This looks like a phone or tablet. Open this page on a computer.</b></p>\n"
            .. "<details><summary>Steps on a computer</summary>\n" .. any .. OTHER_WAY .. "</details>"
    elseif not browser then
        return any .. OTHER_WAY
    end
    local private, open = browser.private, browser.open
    if mac then
        private = private:gsub("Ctrl", "Cmd")
        if open == "F12" then open = "Cmd+Option+I" end
    end
    local note = browser.name == "Safari"
        and " If nothing opens, first turn on <i>Settings &rarr; Advanced &rarr; Show features for web developers</i>." or ""
    return fill(ONE, { name = browser.name, private = private, open = open, tab = browser.tab,
            note = note, rest = REST })
        .. "\n<details><summary>Another browser, or this does not work?</summary>\n" .. any .. OTHER_WAY .. "</details>"
end

return Browser
