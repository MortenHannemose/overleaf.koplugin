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
    { name = "Firefox", pattern = "Firefox/", tab = "Storage", open = "Shift+F9" },
    { name = "Edge", pattern = "Edg/", tab = "Application", open = "F12" },
    { name = "Opera", pattern = "OPR/", tab = "Application", open = "F12" },
    { name = "Chrome", pattern = "Chrome/", tab = "Application", open = "F12" },
    { name = "Safari", pattern = "Safari/", tab = "Storage", open = "Cmd+Option+I" },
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
<li>Log in to <a href="https://www.overleaf.com/project" target="_blank">overleaf.com</a>
as you normally do, if you are not logged in already.</li>
<li>On the Overleaf page, open the panel with developer tools: press F12, or Cmd+Option+I on
a Mac. In Safari, first turn on <i>Settings &rarr; Advanced &rarr; Show features for web
developers</i>.</li>
<li>At the top of that panel, choose the tab <i>Application</i> (Chrome, Edge, Opera, Brave) or
<i>Storage</i> (Firefox, Safari). It can be hidden under <b>&raquo;</b>.</li>
{{rest}}
</ol>]]

local ONE = [[
<p>In {{name}}:</p>
<ol>
<li>Log in to <a href="https://www.overleaf.com/project" target="_blank">overleaf.com</a>
as you normally do, if you are not logged in already.</li>
<li>On the Overleaf page, press <b>{{open}}</b>. This opens a panel with tools for
developers.{{note}}</li>
<li>At the top of that panel, choose the tab <b>{{tab}}</b>. It can be hidden under
<b>&raquo;</b>.</li>
{{rest}}
</ol>]]

local REST = [[
<li>On the left of the panel, open <i>Cookies</i> and choose <i>https://www.overleaf.com</i>.</li>
<li>Double-click the <i>Value</i> of <b>overleaf_session2</b> and copy it. It starts
with <code>s%3A</code>. You can close the panel now.</li>
<li>Come back to this page, paste it in the box below these steps and send it.</li>]]

local OTHER_WAY = [[
<p>Or, in any browser: in the <i>Network</i> tab, reload the page, right-click the
first row, choose <i>Copy as cURL</i> and paste that in the box below. Only the login cookie in it
is used.</p>]]

local function fill(template, values)
    return (template:gsub("{{(%w+)}}", values))
end

--- The steps as HTML: for the browser that asked, with those for other
-- browsers folded away, or for all browsers when it is not known.
function Browser.loginSteps(user_agent)
    local browser, mac = Browser.detect(user_agent)
    local any = fill(ANY, { rest = REST })
    if not browser then
        return any .. OTHER_WAY
    end
    local open = browser.open
    if mac and open == "F12" then open = "Cmd+Option+I" end
    local note = ""
    if browser.name == "Safari" then
        note = " If nothing opens, first turn on <i>Settings &rarr; Advanced &rarr; Show features for web developers</i>."
    elseif mac and open:find("F%d") then
        note = " On most Mac keyboards, hold <b>fn</b> as well."
    end
    return fill(ONE, { name = browser.name, open = open, tab = browser.tab,
            note = note, rest = REST })
        .. "\n<details><summary>Another browser, or this does not work?</summary>\n" .. any .. OTHER_WAY .. "</details>"
end

return Browser
