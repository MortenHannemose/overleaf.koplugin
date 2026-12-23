--[[--
Small UI helpers for the plugin.
]]

local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local Screen = require("device").screen
local T = require("ffi/util").template
local _ = require("gettext")

local Widgets = {}

function Widgets.notify(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout })
end

--- Progress for Comments.load inside runOnline: the one step that can be
-- stopped. Returns false when the user tapped the message and chose Stop.
function Widgets.commentProgress(kind, step, total)
    local text = kind == "file"
        and T(_("Getting comments: reading file %1 of %2…"), step, total)
        or T(_("Getting comments: finding comment %1 of %2 in the PDF…"), step, total)
    return Trapper:info(text .. "\n\n" .. _("Tap to stop."), step > 1)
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
