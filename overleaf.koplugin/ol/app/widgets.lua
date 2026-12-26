--[[--
Small UI helpers for the plugin.
]]

local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local TextViewer = require("ui/widget/textviewer")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local Screen = require("device").screen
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

--- Lines naming some notes by the start of their passage.
-- @param notes list of { text = , reason = optional }
function Widgets.nameNotes(notes)
    local lines = {}
    for i, note in ipairs(notes) do
        if i > 5 then
            table.insert(lines, T(_("• and %1 more"), #notes - 5))
            break
        end
        local text = (note.text or ""):gsub("%s+", " ")
        if #text > 40 then
            -- Without cutting a character in half.
            text = text:sub(1, 40):gsub("[\192-\255][\128-\191]*$", "") .. "…"
        end
        table.insert(lines, "• “" .. text .. "”" .. (note.reason and ": " .. note.reason or ""))
    end
    return table.concat(lines, "\n")
end

--- Progress for Comments.load inside runOnline: the one step that can be
-- stopped. Returns false when the user tapped the message and chose Stop.
-- Shown at most once a second: drawing it takes longer than most steps.
local last_progress
function Widgets.commentProgress(kind, step, total)
    if step > 1 and os.time() == last_progress then return true end
    last_progress = os.time()
    local text = kind == "file"
        and T(_("Getting comments: reading file %1 of %2…"), step, total)
        or T(_("Getting comments: finding comment %1 of %2 in the PDF…"), step, total)
    return Trapper:info(text .. "\n\n" .. _("Tap to stop."), step > 1)
end

--- A window with a text, as high as the text needs. KOReader's own fills the
-- screen unless it is given a height, so this one is made twice.
-- @param buttons list of rows
-- @return the window, not shown yet
function Widgets.textWindow(title, text, buttons)
    local function make(height)
        return TextViewer:new{ title = title, text = text, buttons_table = buttons, height = height }
    end
    local window = make()
    local box = window.box_widget
    local spare = box and box:getVisLineCount() - box:getAllLineCount() or 0
    if spare <= 0 then return window end
    local height = window.height - spare * box:getLineHeight()
    window:free()
    return make(height)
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
