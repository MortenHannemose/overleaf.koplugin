--[[--
Part of the plugin (see main.lua): the project list, and compiling and
downloading PDFs.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DocCache = require("document/doccache")
local DocSettings = require("docsettings")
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
local Notes = require("ol/notes")
local Realtime = require("ol/realtime")
local olutil = require("ol/util")

local Widgets = require("ol/app/widgets")
local failed = Widgets.failed
local notify = Widgets.notify
local showMenu = Widgets.showMenu
local when = Widgets.when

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
    if not self:read("account") then
        self:showProjectMenu()
    elseif not NetworkMgr:isOnline() then
        self:showProjectMenu(_("Overleaf projects (offline)"))
    elseif self:read("listing") then
        self:refreshProjects(self:showProjectMenu(_("Overleaf projects (refreshing…)")))
    else
        self:runOnline(function(progress)
            progress(_("Loading projects…"))
            local session = self:accountSession()
            local projects, err = session:listProjects()
            self:keepSession(session, "account")
            Trapper:clear()
            if projects then self:save("listing", projects) end
            if projects or next(self:read("links") or {}) then self:showProjectMenu() end
            if not projects then
                self:reportFailure(session, "account", _("Could not load the project list: %1"), err,
                    { retry = function() self:showProjects() end })
            end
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
            status = self:hasNewerVersion(id, record) and _("changed on Overleaf")
                or record.downloaded and T(_("downloaded %1"), when(record.downloaded)) or _("downloaded")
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
    local links = {}
    for id, link in pairs(self:read("links") or {}) do
        table.insert(links, { id = id, name = link.name or id })
    end
    table.sort(links, function(a, b) return a.name:lower() < b.name:lower() end)
    for _i, link in ipairs(links) do add(link.id, link.name, true) end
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
        title = T(_("\"%1\" has changed on Overleaf since you downloaded it (%2)."),
            name, when(record.downloaded)),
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
        local function retry() self:chooseMainFile(project_id) end
        local session, key = self:projectSession(project_id, retry)
        if not session then return end
        local channel = self:try(session, key, _("Could not load the project's files: %1"),
            function() return Realtime:connect(session, project_id) end, { retry = retry })
        if not channel then return end
        Trapper:clear()
        local root_id, docs = channel:rootDocId(), channel:docs()
        channel:close()

        local root
        for _i, doc in ipairs(docs) do
            if doc.id == root_id then root = doc.path end
        end
        local current = self:mainFile(project_id)
        if current == root then current = nil end

        local menu
        local function choose(main_file)
            UIManager:close(menu)
            if main_file ~= current then
                self:download(project_id, nil, { main_file = main_file or false })
            end
        end
        local items = { {
            text = root and T(_("As on Overleaf (%1)"), root) or _("As on Overleaf"),
            mandatory = not current and "✓" or nil,
            callback = function() choose(nil) end,
        } }
        for _i, doc in ipairs(docs) do
            if doc.path:match("%.tex$") and doc.path ~= root then
                table.insert(items, {
                    text = doc.path,
                    mandatory = doc.path == current and "✓" or nil,
                    callback = function() choose(doc.path) end,
                })
            end
        end
        menu = showMenu(_("Main LaTeX file"), items)
    end)
end

--- Calls action(plugin) once a project's PDF is on the screen. Opening it
-- starts a new instance of this plugin, and this one must not be used then.
local function onceOpen(project_id, action)
    UIManager:scheduleIn(1, function()
        local reader = require("apps/reader/readerui").instance
        local plugin = reader and reader.overleaf
        if plugin and plugin:currentProject() == project_id then action(plugin) end
    end)
end

--- How to give feedback, and when it is sent. Shown with the first PDF that
-- can be commented on.
function Overleaf:explainNotes()
    notify(_("Welcome! In an Overleaf PDF, you can select text and choose \"Add comment\" or \"Suggest edit\".") .. "\n\n" .. ({
        auto = _("Each note is sent to Overleaf when you save it, if Wi-Fi is on."),
        ask = _("When you close the PDF, you are asked whether to send your notes to Overleaf."),
        manual = _("Your notes stay on this device until you send them from the Overleaf menu."),
    })[self:sending()] .. "\n\n" .. _("You can change this under Overleaf → Settings → Send notes."))
end

--- Before an update, offers to send unsent notes, because a new PDF can move
-- highlights onto the wrong text, and says how many highlights without a note
-- will be removed.
-- @param update function() going on with the update
-- @return true when something was asked
function Overleaf:askBeforeUpdate(project_id, file, update)
    local annotations = self:notesOf(file).annotations
    local pending = #Notes.pendingNotes(annotations)
    local plain = 0
    for _i, item in ipairs(annotations) do
        if Notes.isPlainHighlight(item) then plain = plain + 1 end
    end
    if not self:canComment(project_id) then
        local count = pending + plain
        if count == 0 then return false end
        UIManager:show(ConfirmBox:new{
            text = _("Update this PDF?") .. "\n\n" .. T(N_("Your highlight stays at its place on the page, which may have other text in the new version.",
                "Your %1 highlights stay at their places on the page, which may have other text in the new version.", count), count),
            ok_text = _("Update"),
            ok_callback = update,
        })
        return true
    end
    local about_plain = plain > 0
        and T(N_("1 highlight without a note will be removed.", "%1 highlights without a note will be removed.", plain), plain)
    if pending == 0 then
        if about_plain then
            UIManager:show(ConfirmBox:new{
                text = _("Update this PDF?") .. "\n\n" .. about_plain,
                ok_text = _("Update"),
                ok_callback = update,
            })
        end
        return plain > 0
    end

    local dialog
    local function button(text, action)
        return { {
            text = text,
            callback = function()
                UIManager:close(dialog)
                if action then action() end
            end,
        } }
    end
    local buttons = {
        button(N_("Send it, then update", "Send them, then update", pending), function()
            self:sendNotes(project_id, function(all_sent)
                if all_sent then update() end
            end)
        end),
        button(_("Update anyway"), update),
        button(_("Cancel")),
    }
    dialog = ButtonDialog:new{
        title = T(N_("1 note on this PDF has not been sent to Overleaf. In the new version, its highlight may sit on the wrong text.", "%1 notes on this PDF have not been sent to Overleaf. In the new version, their highlights may sit on the wrong text.", pending), pending)
            .. (about_plain and "\n\n" .. about_plain or ""),
        buttons = buttons,
    }
    UIManager:show(dialog)
    return true
end

--- Where to save a project's PDF when there is none yet: never over another file, be it from
-- a project with the same name or the user's own.
function Overleaf:newFile(project_id, name)
    local dir = self:downloadDir()
    util.makePath(dir)
    local base = dir .. "/" .. util.getSafeFilename(name)
    local file = base .. ".pdf"
    local owner = self:projectForFile(file)
    if lfs.attributes(file, "mode") or owner and owner ~= project_id then
        file = base .. " " .. project_id:sub(-6) .. ".pdf"
    end
    return file
end

--- Compiles a project on Overleaf, inside runOnline(), with a Stop button.
-- @return what Session:compile() does, or nil when it failed or was stopped,
--   which the user has been told
function Overleaf:compile(session, key, project_id, name, main_file, retry, progress)
    local stopped
    local compiled = self:try(session, key, _("Could not get the PDF: %1"), function()
        local result, err = self:runStoppable(session, T(_("Compiling \"%1\" on Overleaf…"), name),
            function(own) return own:compile(project_id, main_file) end)
        stopped = err == "cancelled"
        return result, err
    end, { retry = retry })
    if stopped then
        -- Otherwise Overleaf goes on, and refuses to start another compile.
        progress(_("Stopping…"))
        session:stopCompile(project_id)
        Trapper:clear()
    end
    return compiled
end

--- Shows how much of a PDF has arrived: at most once a second, with a quick
-- e-ink refresh, as refreshing takes time and the download waits for it.
-- @return function(bytes so far) for Session:download()
local function downloadProgress(size, progress)
    local shown, last = 0, os.time()
    return function(bytes)
        local percent = size and size > 0 and math.floor(bytes * 100 / size) or 0
        if percent > shown and percent < 100 and os.time() > last then
            shown, last = percent, os.time()
            progress(T(_("Downloading PDF… %1% of %2 MB"), percent, string.format("%.1f", size / 1e6)), true)
        end
    end
end

--- To be called when a file has got new contents. KOReader keeps the words of
-- a page by the file's name only: selecting text would pick the words of the
-- old PDF until it restarts.
local function forgetWords() DocCache:clear() end

--- The project's open comments with their places in a new PDF.
-- @return list, or nil when that failed or was stopped
function Overleaf:commentsFor(session, project_id, file, compiled)
    local comments = self:fetchComments(session, project_id)
    forgetWords() -- the PDF before this one had the same temporary name
    local document = comments and require("document/documentregistry"):openDocument(file)
    if not document then return nil end
    local done = self:locateComments(session, project_id, comments, document, compiled)
    document:close() -- also tells the registry
    return done and comments or nil
end

--- Highlights belong to the old PDF. The new one starts without anything
-- Overleaf already has, and without highlights that have no note.
-- @param keep_plain true to keep those, when the project takes no comments
-- @param build the compile the old PDF is from, to remember for unsent notes
-- @return true when something that is on Overleaf was removed
function Overleaf:clearSentNotes(file, build, keep_plain)
    if lfs.attributes(file, "mode") ~= "file" then return false end
    local notes = self:notesOf(file)
    local to_remove, removed = {}, false
    local contextFor, closePdf
    for _i, item in ipairs(notes.annotations) do
        if not item.overleaf_sent then
            item.overleaf_held = nil -- the source may have changed: try again
        end
        -- A sent comment with an unsent edit stays until the edit is sent;
        -- that needs only its thread, not its place.
        if item.overleaf_sent and not Notes.isPending(item) then
            table.insert(to_remove, item)
            removed = true
        elseif Notes.isPlainHighlight(item) then
            if not keep_plain then table.insert(to_remove, item) end
        elseif not item.overleaf_build then
            if not contextFor then contextFor, closePdf = self:contextFinder(file, build) end
            item.overleaf_context = contextFor(item) -- to find its passage later
            item.overleaf_build = build
        end
    end
    if closePdf then closePdf() end
    for _i, item in ipairs(to_remove) do notes.remove(item) end
    notes.save()
    return removed
end

--- Downloads the latest PDF and opens it.
-- @param opts optional { asked = true to skip askBeforeUpdate(); main_file =
--   path of the .tex file to build from now on, or false for the project's own }
function Overleaf:download(project_id, name, opts)
    opts = opts or {}
    local function again()
        self:download(project_id, name, { asked = true, main_file = opts.main_file })
    end
    local record = (self:read("projects") or {})[project_id]
    if not opts.asked and record and record.file and lfs.attributes(record.file, "mode") == "file"
        and self:askBeforeUpdate(project_id, record.file, again) then
        return
    end

    self:runOnline(function(progress)
        local projects = self:read("projects") or {}
        record = projects[project_id] or {}
        name = name or record.name or project_id
        local main_file = record.main_file
        if opts.main_file ~= nil then main_file = opts.main_file or nil end

        progress(_("Connecting to Overleaf…"))
        local session, key = self:projectSession(project_id, again)
        if not session then return end
        local started = os.time() -- changes made from now on may not be in it
        local compiled = self:compile(session, key, project_id, name, main_file, again, progress)
        if not compiled then return end

        progress(_("Downloading PDF…"))
        local file = record.file
        if not file or lfs.attributes(file, "mode") ~= "file" then file = self:newFile(project_id, name) end
        local replaces = lfs.attributes(file, "mode") == "file"
        local temp = file:gsub("%.pdf$", "") .. ".new.pdf" -- a name KOReader can open
        local ok, err = session:download(compiled.pdf_url, temp, downloadProgress(compiled.size, progress))
        if not ok then
            Trapper:clear()
            failed(T(_("Could not download the PDF: %1"), err), again)
            return
        end

        local wanted = self:read("auto_comments") == true
        -- Stopping skips the comments but keeps the new PDF.
        local comments = wanted and self:commentsFor(session, project_id, temp, compiled) or nil
        local removed = self:clearSentNotes(file, record.build, not self:canComment(project_id))

        local first = self:canComment(project_id)
        for id in pairs(projects) do
            if self:canComment(id) then first = false end
        end
        record.name = name
        record.file = file
        record.main_file = main_file
        record.build = compiled.build
        record.clsi_server = compiled.clsi_server
        record.sync = nil -- see hintFinder()
        record.downloaded = started
        projects[project_id] = record
        self:save("projects", projects)
        Trapper:clear()

        local by_contents = replaces and G_reader_settings:readSetting("document_metadata_folder") == "hash"
        local function swap() self:replacePdf(temp, file, comments, by_contents) end
        if self.ui.document and self.ui.document.file == file then
            -- The file is open: swap it while the reader is closed.
            self.ui:reloadDocument(swap)
        else
            swap()
            self:openFile(file)
        end
        if by_contents then
            onceOpen(project_id, function() UIManager:askForRestart(_("PDF updated. KOReader is set to keep notes by a file's contents, so it must restart before you add notes to the new PDF. Otherwise they are lost.")) end)
        elseif (removed or wanted) and not comments then
            onceOpen(project_id, function(plugin) plugin:explainMissing(project_id, wanted) end)
        elseif first then
            onceOpen(project_id, function(plugin) plugin:explainNotes() end)
        end
    end)
end

--- Puts a new PDF in the place of the old one, which is not open.
-- @param comments optional, to show on it
-- @param by_contents whether KOReader is set to find a file's notes by its
--   contents. Until it restarts, it goes by what those were when it first saw
--   a file name; so the notes are saved for the new contents too, which it
--   sees under a name of their own.
function Overleaf:replacePdf(temp, file, comments, by_contents)
    local fresh, unseen
    if by_contents then
        unseen = file .. "." .. os.time() .. ".pdf"
        os.rename(temp, unseen)
        fresh = DocSettings:open(unseen)
        fresh.hash_sidecar_dir = fresh:getSidecarDir(unseen, "hash")
        temp = unseen
    end
    os.rename(temp, file)
    forgetWords()
    if comments then self:placeComments(self:notesOf(file, true), comments) end
    if fresh then
        local data = util.tableDeepCopy(DocSettings:open(file).data)
        data.doc_path = file
        fresh:flush(data)
    end
end

--- Why an updated PDF has no comments on it.
-- @param wanted whether they should have been imported
function Overleaf:explainMissing(project_id, wanted)
    if wanted then
        failed(_("The PDF is up to date, but the comments from Overleaf were not imported."),
            function() self:getComments(project_id) end)
    elseif not self:read("update_explained") then
        self:save("update_explained", true)
        notify(_("Updated. Your sent notes are on Overleaf, not on this new PDF. To show all open comments here, including yours: Comments → Import Overleaf comments to PDF."))
    end
end

return Overleaf
