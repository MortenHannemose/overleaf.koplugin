--[[--
Part of the plugin (see main.lua): the project list, and compiling and
downloading PDFs.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local ffiutil = require("ffi/util")
local T = ffiutil.template
local _ = require("gettext")
local N_ = _.ngettext
local Comments = require("ol/comments")
local Notes = require("ol/notes")
local Realtime = require("ol/realtime")
local olutil = require("ol/util")

local Widgets = require("ol/app/widgets")
local commentProgress = Widgets.commentProgress
local notify = Widgets.notify
local showMenu = Widgets.showMenu

local Overleaf = {}

-- Project list ---------------------------------------------------------------

function Overleaf:showProjects()
    if not self:read("account") and not next(self:read("links") or {}) then
        UIManager:show(ConfirmBox:new{
            text = _("Nothing connected yet.\n\nConnect now, with a sharing link or your account?"),
            ok_text = _("Connect"),
            ok_callback = function() self:pair() end,
        })
        return
    end
    if not (self:read("account") and NetworkMgr:isOnline()) then
        self:showProjectMenu()
    elseif self:read("listing") then
        self:refreshProjects(self:showProjectMenu(_("Overleaf projects (refreshing…)")))
    else
        self:runOnline(function(progress)
            progress(_("Loading projects…"))
            local projects, ended = self:try(self:accountSession(), "account",
                _("Could not load the project list: %1"),
                function(session) return session:listProjects() end, { timeout = 4 })
            if ended then return end
            Trapper:clear()
            if projects then self:save("listing", projects) end
            self:showProjectMenu()
        end)
    end
end

--- Refreshes the project list while the last known one is shown.
-- @param list what showProjectMenu() returned
function Overleaf:refreshProjects(list)
    list.refreshing = true
    self:inSubprocess(function(session)
        local projects, err = session:listProjects()
        if not projects and not session.expired then session:whoAmI(10) end
        return projects, err
    end, function(projects, err, ended)
        list.refreshing = false
        if projects then
            self:save("listing", projects)
        else
            logger.info("Overleaf: could not refresh the project list:", err)
        end
        if list.shown then
            list.update(projects and _("Overleaf projects") or _("Overleaf projects (could not refresh)"))
            -- Only while the list is there: otherwise the user has moved on.
            if ended then self:loginEnded() end
        end
        if list.on_refreshed then list.on_refreshed() end
    end)
end

--- True when Overleaf reports changes made after the copy was downloaded.
function Overleaf:hasNewerVersion(project_id, record)
    local listed = self:listedProject(project_id)
    local updated = listed and olutil.parseIsoUtc(listed.updated)
    return updated ~= nil and record.downloaded ~= nil and updated > record.downloaded + 60
end

--- The project list as menu items.
-- @param choose function(id, name, whether there is a downloaded copy)
function Overleaf:projectItems(choose)
    local downloaded = self:read("projects") or {}
    local items, seen = {}, {}
    local function add(id, name, via_link)
        if seen[id] then return end
        seen[id] = true
        local record = downloaded[id]
        local have_file = record and record.file and lfs.attributes(record.file, "mode") == "file"
        local status = ""
        if have_file then
            status = self:hasNewerVersion(id, record) and _("changed")
                or os.date("%d %b", record.downloaded)
        end
        if via_link then
            status = status .. (status ~= "" and " · " or "") .. _("link")
        end
        table.insert(items, {
            text = name,
            mandatory = status,
            callback = function() choose(id, name, have_file) end,
        })
    end
    for id, link in pairs(self:read("links") or {}) do
        add(id, link.name, true)
    end
    for _i, project in ipairs(self:read("listing") or {}) do
        add(project.id, project.name)
    end
    return items
end

--- @return { shown = whether it is still open, update = function(title)
--   listing the projects anew }; see refreshProjects() for the other fields
function Overleaf:showProjectMenu(title)
    local list = { shown = true }
    local menu
    local function choose(id, name, have_file)
        UIManager:close(menu)
        local function open()
            self:openProject(id, name, have_file and self:read("projects")[id])
        end
        if have_file and list.refreshing then
            self:afterRefresh(list, open)
        else
            open()
        end
    end
    menu = showMenu(title or _("Overleaf projects"), self:projectItems(choose))
    local on_close_widget = menu.onCloseWidget
    menu.onCloseWidget = function(...)
        list.shown = false
        if on_close_widget then return on_close_widget(...) end
    end
    list.update = function(new_title)
        menu:switchItemTable(new_title, self:projectItems(choose), -1) -- -1: stay on this page
    end
    return list
end

--- Calls open() once the list is refreshed, so that a changed project is
-- noticed, or as soon as the user taps the message.
function Overleaf:afterRefresh(list, open)
    local opened = false
    local function openOnce()
        if opened then return end
        opened = true
        list.on_refreshed = nil
        UIManager:nextTick(open) -- once the message has closed
    end
    local message = InfoMessage:new{
        text = _("Checking for changes on Overleaf…\n\nTap to open your copy now."),
        dismiss_callback = openOnce,
    }
    list.on_refreshed = function() UIManager:close(message) openOnce() end
    UIManager:show(message)
end

--- Opens the downloaded copy, or downloads one. Only asks when Overleaf
-- says the project changed since the copy was made.
function Overleaf:openProject(project_id, name, record)
    if not record then
        return self:download(project_id, name)
    end
    if not self:hasNewerVersion(project_id, record) then
        return self:openFile(record.file)
    end
    local dialog
    dialog = ButtonDialog:new{
        title = T(_("\"%1\" has changed on Overleaf since your copy from %2."),
            name, os.date("%d %b %H:%M", record.downloaded)),
        buttons = {
            { {
                text = _("Download the latest version"),
                callback = function()
                    UIManager:close(dialog)
                    self:download(project_id, name)
                end,
            } },
            { {
                text = _("Open my copy"),
                callback = function()
                    UIManager:close(dialog)
                    self:openFile(record.file)
                end,
            } },
        },
    }
    UIManager:show(dialog)
end

function Overleaf:openFile(file)
    if self.ui.document then
        if self.ui.document.file ~= file then
            self.ui:switchDocument(file)
        end
    else
        require("apps/reader/readerui"):showReader(file)
    end
end

-- Compile and download -------------------------------------------------------

--- The file chosen to build on this reader, or nil for the project's own.
function Overleaf:mainFile(project_id)
    local record = (self:read("projects") or {})[project_id]
    return record and record.main_file
end

--- Lets the user pick which .tex file this reader builds, then rebuilds.
function Overleaf:chooseMainFile(project_id)
    self:runOnline(function(progress)
        progress(_("Loading the project's files…"))
        local session, key = self:projectSession(project_id)
        if not session then return end
        local channel = self:try(session, key, _("Could not load the project's files: %1"),
            function() return Realtime:connect(session, project_id) end)
        if not channel then return end
        Trapper:clear()
        local root_id, docs = channel:rootDocId(), channel:docs()
        channel:close()

        local menu
        local function choose(main_file)
            UIManager:close(menu)
            local projects = self:read("projects")
            projects[project_id].main_file = main_file
            self:save("projects", projects)
            self:download(project_id)
        end
        local items = { {
            text = _("As on Overleaf"),
            mandatory = not self:mainFile(project_id) and "✓" or nil,
            callback = function() choose(nil) end,
        } }
        for _i, doc in ipairs(docs) do
            if doc.path:match("%.tex$") then
                table.insert(items, {
                    text = doc.path,
                    mandatory = (doc.path == self:mainFile(project_id) and "✓")
                        or (doc.id == root_id and _("Overleaf's")) or nil,
                    callback = function() choose(doc.path) end,
                })
            end
        end
        menu = showMenu(_("Main LaTeX file"), items)
    end)
end

--- Downloads the latest PDF. If the existing copy has unsent notes, first
-- offers to send them, because a new PDF can move highlights onto the
-- wrong text.
function Overleaf:download(project_id, name, skip_check)
    local record = (self:read("projects") or {})[project_id]
    if not skip_check and record and record.file and lfs.attributes(record.file, "mode") == "file" then
        local pending = Notes.pendingNotes(self:notesOf(record.file).annotations)
        if #pending > 0 then
            local dialog
            local buttons = {}
            if self:read("account") then
                table.insert(buttons, { {
                    text = _("Send them, then update"),
                    callback = function()
                        UIManager:close(dialog)
                        self:sendNotes(project_id, function(all_sent)
                            if all_sent then self:download(project_id, name, true) end
                        end)
                    end,
                } })
            end
            table.insert(buttons, { {
                text = _("Update anyway"),
                callback = function()
                    UIManager:close(dialog)
                    self:download(project_id, name, true)
                end,
            } })
            table.insert(buttons, { {
                text = _("Cancel"),
                callback = function() UIManager:close(dialog) end,
            } })
            dialog = ButtonDialog:new{
                title = T(N_("1 note on this PDF has not been sent to Overleaf. In the new version, its highlight may sit on the wrong text.", "%1 notes on this PDF have not been sent to Overleaf. In the new version, their highlights may sit on the wrong text.", #pending), #pending),
                buttons = buttons,
            }
            UIManager:show(dialog)
            return
        end
    end

    self:runOnline(function(progress)
        local projects = self:read("projects") or {}
        record = projects[project_id] or {}
        name = name or record.name or project_id

        progress(T(_("Compiling \"%1\" on Overleaf…"), name))
        local session, key = self:projectSession(project_id)
        if not session then return end
        local compiled = self:try(session, key, _("Could not get the PDF: %1"), function()
            return session:compile(project_id, self:mainFile(project_id))
        end)
        if not compiled then return end

        local file = record.file
        if not file then
            local dir = self:downloadDir()
            util.makePath(dir)
            file = dir .. "/" .. util.getSafeFilename(name) .. ".pdf"
            -- Two projects can share a name; keep their files apart.
            for other_id, other in pairs(projects) do
                if other_id ~= project_id and other.file == file then
                    file = dir .. "/" .. util.getSafeFilename(name) .. " " .. project_id:sub(-6) .. ".pdf"
                end
            end
        end

        progress(_("Downloading PDF…"))
        local temp = file:gsub("%.pdf$", "") .. ".new.pdf" -- a name KOReader can open
        local size, shown, last = compiled.size, 0, os.time()
        local function received(bytes)
            -- At most once a second, with a quick e-ink refresh: refreshing
            -- takes time, and the download waits for it.
            local percent = size and size > 0 and math.floor(bytes * 100 / size) or 0
            if percent > shown and percent < 100 and os.time() > last then
                shown, last = percent, os.time()
                progress(T(_("Downloading PDF… %1% of %2 MB"), percent,
                    string.format("%.1f", size / 1e6)), true)
            end
        end
        local ok, err = session:download(compiled.pdf_url, temp, received)
        if not ok then
            Trapper:clear()
            notify(T(_("Could not download the PDF: %1"), err))
            return
        end

        local comments
        local wanted = self:read("auto_comments") == true
        if wanted then
            -- Cancelling skips the comments but keeps the new PDF.
            comments = Comments.load(session, project_id, commentProgress)
            local document = comments and require("document/documentregistry"):openDocument(temp)
            if document then
                if not self:locateComments(session, project_id, comments, document, compiled) then comments = nil end
                document:close() -- also tells the registry
            else
                comments = nil
            end
        end

        -- Highlights belong to the old PDF. The new one starts clean, without
        -- anything Overleaf already has, or with the comments just fetched.
        -- Remember which compile the unsent notes were made on.
        local removed = false
        if lfs.attributes(file, "mode") == "file" then
            local notes = self:notesOf(file)
            local to_remove = {}
            for _i, item in ipairs(notes.annotations) do
                -- A sent comment with an unsent edit stays until the edit is
                -- sent; that needs only its thread, not its place.
                if item.overleaf_sent and not Notes.isPending(item) then
                    table.insert(to_remove, item)
                elseif not item.overleaf_build then
                    item.overleaf_build = record.build
                end
            end
            for _i, item in ipairs(to_remove) do
                notes.remove(item)
                removed = true
            end
            notes.save()
        end

        record.name = name
        record.file = file
        record.build = compiled.build
        record.clsi_server = compiled.clsi_server
        record.sync = nil -- see hintFinder()
        record.downloaded = os.time()
        projects[project_id] = record
        self:save("projects", projects)
        Trapper:clear()

        local function swap()
            os.rename(temp, file)
            if comments then self:placeComments(self:notesOf(file, true), comments) end
        end
        if self.ui.document and self.ui.document.file == file then
            -- The file is open: swap it while the reader is closed.
            self.ui:reloadDocument(swap)
        else
            swap()
            self:openFile(file)
        end
        if (removed or wanted) and not comments then
            UIManager:scheduleIn(1, function()
                notify(wanted
                    and _("The PDF is up to date, but the comments were not fetched. To try again: Comments → Import Overleaf comments to PDF.")
                    or _("Updated. Notes that are already on Overleaf are not shown on the new PDF. To see them here: Comments → Import Overleaf comments to PDF."), 5)
            end)
        end
    end)
end

return Overleaf
