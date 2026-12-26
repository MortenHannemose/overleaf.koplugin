--[[--
Part of the plugin (see main.lua): updating the plugin itself.
]]

local ConfirmBox = require("ui/widget/confirmbox")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local ffiutil = require("ffi/util")
local logger = require("logger")
local T = ffiutil.template
local _ = require("gettext")
local Session = require("ol/client")
local Updater = require("ol/updater")
local VERSION = require("ol/version")

local Widgets = require("ol/app/widgets")
local failed = Widgets.failed
local notify = Widgets.notify

local CHECK_EVERY = 7 * 24 * 3600

local Overleaf = {}

--- The version to update to, if a check found one.
function Overleaf:availableUpdate()
    local found = self:read("update")
    if found and found.version and Updater.isNewer(found.version, VERSION) then return found.version end
end

--- Looks for a new version once a week, when Wi-Fi comes on. Only the menu
-- mentions it.
function Overleaf:checkForUpdateQuietly()
    local found = self:read("update") or {}
    if self:read("check_updates") == false or os.time() - (found.checked or 0) < CHECK_EVERY then return end
    self:inSubprocess(Updater.latest, function(release, err)
        if release then
            self:save("update", { checked = os.time(), version = release.version })
        else
            logger.info("Overleaf: could not check for updates:", err)
        end
    end, true)
end

--- Looks for a new version now, and offers to install it.
function Overleaf:checkForUpdate()
    self:runOnline(function(progress)
        progress(_("Checking for updates…"))
        local release, err = Updater.latest(Session:new{})
        Trapper:clear()
        if not release then
            failed(T(_("Could not check for updates: %1"), (Widgets.reason(err))), function() self:checkForUpdate() end)
            return
        end
        self:save("update", { checked = os.time(), version = release.version })
        if not Updater.isNewer(release.version, VERSION) then
            notify(T(_("You have the newest version, %1."), VERSION), 3)
            return
        end
        local text = T(_("Version %1 is available; you have %2."), release.version, VERSION)
        if release.notes ~= "" then text = text .. "\n\n" .. release.notes end
        UIManager:show(ConfirmBox:new{
            text = text,
            ok_text = _("Update"),
            cancel_text = _("Later"),
            ok_callback = function() self:installUpdate(release) end,
        })
    end)
end

function Overleaf:installUpdate(release)
    self:runOnline(function(progress)
        local ok, err = Updater.install(Session:new{}, release, self.path,
            { sha1 = require("ffi/sha2").sha1, purge = ffiutil.purgeDir },
            function(step, total) progress(T(_("Downloading file %1 of %2…"), step, total), step > 1) end)
        Trapper:clear()
        if not ok then
            failed(T(_("Could not update; you still have version %1.\n\n%2"), VERSION, (Widgets.reason(err))),
                function() self:installUpdate(release) end)
            return
        end
        local text = T(_("Updated to version %1. It is used once KOReader has restarted."), release.version)
        if UIManager.askForRestart then
            UIManager:askForRestart(text)
        else
            notify(text)
        end
    end)
end

return Overleaf
