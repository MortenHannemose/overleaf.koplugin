--[[--
Small UI helpers for the plugin.
]]

local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local Size = require("ui/size")
local Device = require("device")
local Screen = Device.screen
local util = require("util")
local T = require("ffi/util").template
local _ = require("gettext")

local Widgets = {}

function Widgets.notify(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout })
end

--- Says that something failed.
-- @param retry optional function() doing it again, offered as Try again
function Widgets.failed(text, retry)
    if not retry then return Widgets.notify(text) end
    UIManager:show(ConfirmBox:new{
        text = text,
        icon = "notice-warning",
        ok_text = _("Try again"),
        cancel_text = _("Close"),
        ok_callback = retry,
    })
end

--- The message for an error, without the technical part of a network error.
-- @return message, whether it was a network error
function Widgets.reason(err)
    err = tostring(err)
    if err:find("^network error.*certificate") then
        return _("the connection is not secure. Check this device's date and time, or use another Wi-Fi network"), false
    end
    if err:find("^network error") then return _("Overleaf did not answer"), true end
    return err, false
end

--- A time as people say it: "14:32" today, then "yesterday 14:32",
-- "Mon 14:32" within a week, "12 Dec", and "12 Dec 2025" in other years.
function Widgets.when(time, now)
    now = now or os.time()
    local today = os.date("*t", now)
    local function midnight(days_ago)
        return os.time{ year = today.year, month = today.month, day = today.day - days_ago, hour = 0 }
    end
    if time >= midnight(6) and time < midnight(-1) then
        local clock = os.date("%H:%M", time)
        if time >= midnight(0) then return clock end
        if time >= midnight(1) then return T(_("yesterday %1"), clock) end
        return os.date("%a ", time) .. clock
    end
    local day = os.date("%d %b", time):gsub("^0", "")
    if os.date("*t", time).year ~= today.year then day = day .. os.date(" %Y", time) end
    return day
end

--- The start of a text, on one line.
function Widgets.shorten(text, length)
    text = text:gsub("%s+", " ")
    if #text <= length then return text end
    -- Without cutting a character in half.
    return text:sub(1, length):gsub("[\192-\255][\128-\191]*$", "") .. "…"
end

--- Lines naming some notes by the start of their passage.
-- @param notes list of { text = , reason = optional }
function Widgets.nameNotes(notes)
    local lines = {}
    for i, note in ipairs(notes) do
        if i > 5 then
            table.insert(lines, T(_("• and %1 more"), #notes - 5))
            break
        end
        table.insert(lines, "• “" .. Widgets.shorten(note.text or "", 40) .. "”" .. (note.reason and ": " .. note.reason or ""))
    end
    return table.concat(lines, "\n")
end

--- The height for writing a comment: 4 lines, so that the page stays visible.
-- @return nil for a longer text, which then gets the height it needs
function Widgets.commentHeight(text)
    if text and #text > 150 then return nil end
    return 4 * math.floor(1.3 * InputDialog.input_face.size + 0.5) -- as TextBoxWidget
end

--- Text as HTML.
function Widgets.html(text)
    return (util.htmlEscape(text or ""):gsub("\n", "<br/>"))
end

--- A part of a window's HTML, with a line above it.
-- @param heading HTML, or nil
-- @param link optional name for textWindow()'s on_tap
function Widgets.section(heading, body, link)
    local function linked(html, part)
        return link and "<a href='" .. link .. part .. "' style='color: black; text-decoration: none'>" .. html .. "</a>" or html
    end
    return "<div style='border-top: 1px solid #888; padding: 0.4em 0; margin: 0'>"
        .. (heading and "<div style='font-style: italic; font-size: 0.85em'>" .. linked(heading, "") .. "</div>" or "")
        .. "<div>" .. linked(body, "#body") .. "</div></div>"
end

--- A remark at the end of a window, in gray.
function Widgets.remark(text)
    return Widgets.section("<span style='color: #555'>" .. Widgets.html(text) .. "</span>", "")
end

--- Calls on_tap(link) for a tap beside or on a section with a link. When there
-- are several pages, only its heading counts, as KOReader turns the page for a
-- tap on the text, and a section can fill the whole window. Not with
-- KOReader's own callback for links, which needs a tap on the very words, and
-- does nothing when following links by tapping is turned off for books.
local function onTapSection(box, on_tap)
    box.onTapText = function(_box, _arg, ges)
        local pos = box:getPosFromAbsPos(ges.pos)
        if not pos then return end
        local page = box.document:openPage(box.page_number)
        local links = page:getPageLinks()
        page:close()
        local paged = box.page_count > 1
        local top, bottom = {}, {}
        for _i, link in ipairs(links) do
            local name, part = (link.uri or ""):match("^([^#]+)(.*)$")
            if name and not (paged and part ~= "") then
                -- A single line is hard to hit, so there a bit around it counts too.
                local around = paged and (link.y1 - link.y0) / 2 or 0
                top[name] = math.min(top[name] or math.huge, link.y0 - around)
                bottom[name] = math.max(bottom[name] or 0, link.y1 + around)
            end
        end
        for name in pairs(top) do
            if pos.y >= top[name] and pos.y < bottom[name] then
                on_tap(name)
                return true
            end
        end
    end
end

--- A window with formatted text, as high as that needs. KOReader's own fills
-- the screen unless it is given a height, so this one is made twice. So is one
-- with several pages: a table row is what MuPDF keeps on one page, and without
-- that a name can end up on the page before its message. Not for a long section,
-- which could be higher than a page and would leave an empty one before it.
-- @param html list of sections; the first gets no line, it is under the title
-- @param buttons list of rows
-- @param on_tap optional function(link of the section)
-- @return the window, not shown yet
function Widgets.textWindow(title, html, buttons, on_tap)
    local function make(height, in_rows)
        local parts = {}
        for i, part in ipairs(html) do
            if i == 1 then
                part = part:gsub("border%-top: 1px solid #888; padding: 0.4em 0;", "padding: 0 0 0.4em;", 1)
            elseif in_rows and #part < 1000 then
                part = "<table style='width: 100%; margin: 0'><tr><td>" .. part .. "</td></tr></table>"
            end
            parts[i] = part
        end
        local window = TextViewer:new{ title = title, title_multilines = true,
            show_menu = not Device:isTouchDevice(), -- KOReader 2026.07 needs it to choose buttons with keys
            -- KOReader's margin only beside the text: above and below, it would add
            -- to the space that each section has.
            text = "<div style='padding: 0 0.4em'>" .. table.concat(parts) .. "</div>", text_padding = Size.padding.small,
            text_format = "html", buttons_table = buttons, height = height }
        local content = window.scroll_widget
        if on_tap and content then onTapSection(content.htmlbox_widget, on_tap) end
        return window, content
    end
    local window, content = make()
    local needed = content and content:getSinglePageHeight() -- nil when it has to scroll
    if not needed then
        if #html > 1 then
            window:free()
            window = make(nil, true)
        end
        return window
    end
    -- A little more than needed, or the last line goes to a second page.
    local height = window.height - content.height + needed + Size.padding.large
    if height >= window.height then return window end
    window:free()
    return (make(height))
end

--- Shows a full-screen list.
function Widgets.showMenu(title, items)
    local menu = Menu:new{
        title = title,
        item_table = items,
        is_borderless = true,
        is_popout = false,
        covers_fullscreen = true,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
    }
    UIManager:show(menu)
    return menu
end

--- All words on a PDF page, in reading order.
function Widgets.pageWords(document, page)
    local words = {}
    for _i, line in ipairs(document:getTextBoxes(page) or {}) do
        for _j, word in ipairs(line) do
            table.insert(words, word)
        end
    end
    return words
end

return Widgets
