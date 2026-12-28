--[[--
Part of the plugin (see main.lua): the account and sharing links, and running
network jobs with them.
]]

local DataStorage = require("datastorage")
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local ffiutil = require("ffi/util")
local T = ffiutil.template
local _ = require("gettext")
local Session = require("ol/client")
local olutil = require("ol/util")

local Widgets = require("ol/app/widgets")
local failed = Widgets.failed
local notify = Widgets.notify
local reason = Widgets.reason

-- Someone is waiting for the page in their browser, see addCredential().
local CHECK_TIMEOUT = 10

local Overleaf = {}

-- Sessions ---------------------------------------------------------------------

function Overleaf:accountSession()
    local account = self:read("account")
    if account then
        return Session:new(account)
    end
end

function Overleaf:guestSession()
    return Session:new(self:read("guest") or {})
end

--- Whether notes can be sent, as far as known: there is an account and its
-- login has not ended. For things the plugin does by itself; what the user
-- asks for is always tried, as the login may work after all.
-- @param project_id optional: also whether this project takes comments
function Overleaf:canSend(project_id)
    local account = self:read("account")
    return account ~= nil and not account.ended and (not project_id or self:canComment(project_id))
end

--- Whether the account, if any, is a collaborator of the project, as far as
-- known. Overleaf shows comments to collaborators only.
function Overleaf:isCollaborator(project_id)
    return self:read("account") ~= nil
        and (self:listedProject(project_id) ~= nil or not (self:read("links") or {})[project_id])
end

function Overleaf:canComment(project_id)
    local listed = self:listedProject(project_id)
    return self:isCollaborator(project_id) and not (listed and listed.access == "readOnly")
end

--- When unsent notes are sent: "auto" (in the background, when saved),
-- "ask" (when the PDF is closed, or Wi-Fi comes on) or "manual".
function Overleaf:sending()
    -- Two separate settings up to version 0.1.1.
    return self:read("sending") or (self:read("auto_send") and "auto")
        or (self:read("ask_on_close") == false and "manual") or "auto"
end

--- Writes back session cookies that Overleaf renewed, and whether the
-- account's login has ended.
function Overleaf:keepSession(session, key)
    if session and key == "account" and session.state.ended ~= session.expired then
        session.state.ended = session.expired
        session.changed = true
    end
    -- Not when the account was removed meanwhile (during a background send).
    if session and session.changed and (key ~= "account" or self:read(key)) then
        self:save(key, session.state)
        session.changed = false
    end
end

--- The session to read a project with: the account when it has the
-- project, otherwise the sharing link's session, let into the project.
-- @return session, settings key, link (when going through a sharing link)
--   -- or nil + message
function Overleaf:readerSession(project_id)
    local link = (self:read("links") or {})[project_id]
    local account = self:accountSession()
    if account and (not link or self:listedProject(project_id)) then
        return account, "account"
    end
    if not link then
        return nil, _("This project is no longer connected.")
    end
    local session = self:guestSession()
    local ok, err = session:openSharedProject(project_id, link.token)
    self:keepSession(session, "guest")
    if not ok then return nil, err end
    return session, "guest", link
end

--- readerSession() inside runOnline(), telling the user when the project
-- cannot be reached.
-- @param retry optional function() trying the whole job again
function Overleaf:projectSession(project_id, retry)
    local session, key, link = self:readerSession(project_id)
    if not session then
        Trapper:clear()
        -- key is the message. Without a link there is nothing to try again.
        failed((reason(key)), (self:read("links") or {})[project_id] and retry)
    end
    return session, key, link
end

--- The project as it appeared in the account's last project list.
function Overleaf:listedProject(project_id)
    for _i, project in ipairs(self:read("listing") or {}) do
        if project.id == project_id then return project end
    end
end

-- Network jobs -----------------------------------------------------------------

--- Runs a network job with progress messages. Inside `job`, call
-- progress(text, fast) between steps; fast for a quick e-ink refresh. Only
-- runStoppable() and stoppableProgress() can be stopped.
function Overleaf:runOnline(job)
    self:finishBackground()
    if self.busy then
        -- Running two jobs at once could send the same note twice.
        notify(_("Overleaf is still busy with the previous task."), 2)
        return
    end
    NetworkMgr:runWhenOnline(function()
        -- Mark busy only here: if the user declines turning on Wi-Fi,
        -- this never runs and nothing would clear the flag.
        if self.busy then return end
        self.busy = true
        Trapper:wrap(function()
            local function progress(text, fast)
                Trapper:info(text, fast, true) -- true: tapping does nothing
            end
            local ok, err = pcall(job, progress)
            Trapper:reset()
            self.busy = false
            if not ok then
                logger.err("Overleaf:", err)
                notify(T(_("Something went wrong:\n%1"), tostring(err)))
            end
        end)
    end)
end

--- Runs a network job without holding up the reader: the job's session
-- pauses before each request (see Session.pause), so KOReader handles page
-- turns and taps in between. The job gets a progress function that does
-- nothing. finishBackground() runs the rest at once.
function Overleaf:runInBackground(job)
    if self.busy then return end
    self.busy = true
    local co = coroutine.create(function() job(function() end) end)
    self.background = co
    local function step()
        if self.background ~= co then return end -- finished by finishBackground()
        self:resumeBackground()
        UIManager:nextTick(step)
    end
    UIManager:nextTick(step)
end

function Overleaf:resumeBackground()
    local co = self.background
    local ok, err = coroutine.resume(co)
    if coroutine.status(co) == "dead" then
        self.background = nil
        self.busy = false
        if not ok then
            logger.err("Overleaf:", err)
            notify(T(_("Something went wrong:\n%1"), tostring(err)))
        end
    end
end

--- Runs the rest of a background job now, with a message while the reader waits.
function Overleaf:finishBackground()
    -- Not from inside the job itself: it could never finish there.
    if not self.background or coroutine.running() == self.background then return end
    local message = InfoMessage:new{ text = _("Sending notes to Overleaf…") }
    UIManager:show(message)
    UIManager:forceRePaint()
    while self.background do
        self:resumeBackground()
    end
    UIManager:close(message)
end

--- KOReader saves notes when a PDF is closed, when the device goes to
-- sleep, and every few minutes. A send still running in the background is
-- finished first, so its notes are saved as sent and not sent again; the
-- reader waits for it.
function Overleaf:onSaveSettings()
    self:finishBackground()
end

--- Reports a failed request. When the account's login has run out, says so
-- and offers to connect again instead of showing a technical error.
-- Call from inside runOnline() or runInBackground().
-- @param opts optional { background = true when the user did not ask for the
--   request: an ended login is then only remembered, and reported when they
--   next use the plugin, and other failures are mentioned briefly;
--   retry = function() to offer trying again }
-- @return true when the login has ended
function Overleaf:reportFailure(session, key, message, err, opts)
    opts = opts or {}
    if self:checkLoginEnded(session, key) then
        if not opts.background then self:loginEnded() end
        return true
    end
    logger.info("Overleaf:", T(message, err))
    if opts.background then
        self:notSentNotice()
    else
        local text, network = reason(err)
        failed(T(message, network and text .. ". " .. _("Check the Wi-Fi and try again.") or text), opts.retry)
    end
end

--- Mentions that automatic sending did not work, without being in the way.
function Overleaf:notSentNotice()
    Notification:notify(_("Some notes are not on Overleaf yet; see the Overleaf menu."), Notification.SOURCE_ALWAYS_SHOW)
end

--- After a failed request: whether the account's login has ended. Many
-- failures look alike, so this asks Overleaf when it is not clear yet.
function Overleaf:checkLoginEnded(session, key)
    if key ~= "account" or not session then return false end
    if not session.expired then session:whoAmI() end
    if not session.expired then return false end
    self:keepSession(session, key)
    return true
end

--- Why Overleaf could not be used, for things that carry on without it.
-- Call from inside runOnline().
function Overleaf:failureReason(session, key, err)
    if self:checkLoginEnded(session, key) then
        return _("your Overleaf login has ended; connect again from the Overleaf menu")
    end
    return (reason(err))
end

--- Runs action(session), keeps the session, and reports a failure with
-- `message` (see reportFailure()). The error "cancelled" is not reported: the
-- user stopped it.
-- @return what action returned, or nil + whether the login has ended
function Overleaf:try(session, key, message, action, opts)
    local result, err = action(session)
    self:keepSession(session, key)
    if result then return result end
    Trapper:clear()
    if err == "cancelled" then return nil end
    return nil, self:reportFailure(session, key, message, err, opts)
end

--- Offers to connect again after Overleaf ended the login.
function Overleaf:loginEnded()
    UIManager:show(ConfirmBox:new{
        text = _("Your Overleaf login has ended. Overleaf ends a login after 5 days without use, or when you log out in the browser it was copied from.\n\nConnect again from a computer to send notes. Your notes stay on this device."),
        ok_text = _("Connect"),
        cancel_text = _("Later"),
        ok_callback = function() self:pair() end,
    })
end

--- Runs action(session) in a subprocess, on a copy of the session, as the
-- two must not share its connection. Returns the answer as text, for adopt().
local function runApart(session, action)
    local own = Session:new{ cookie = session.state.cookie, gclb = session.state.gclb, csrf = session.state.csrf }
    local result, err = action(own)
    return olutil.jsonEncode({ result = result, err = err, expired = own.expired == true,
        cookie = own.state.cookie, gclb = own.state.gclb, csrf = own.state.csrf })
end

--- Takes over what happened to the session's copy in runApart().
local function adopt(session, answer)
    if not (answer.result or answer.expired) then return end
    local state = session.state
    if answer.cookie ~= state.cookie or answer.gclb ~= state.gclb or answer.csrf ~= state.csrf then
        state.cookie, state.gclb, state.csrf = answer.cookie, answer.gclb, answer.csrf
        session.changed = true
    end
    session.expired = answer.expired or nil
end

--- A message with a Stop button, which is the only way to close it.
local function stopDialog(text, on_stop)
    return ButtonDialog:new{
        title = text,
        title_align = "center",
        dismissable = false,
        buttons = { { { text = _("Stop"), callback = on_stop } } },
    }
end

--- Such a message for a long job here, inside runOnline().
-- @return show(text), to call often: it shows the text at most once a second,
--   as that takes time, and returns false once stopped; and close()
function Overleaf:stoppableProgress()
    local co = coroutine.running()
    local dialog, stopped, shown_at
    local function close()
        if dialog then UIManager:close(dialog) end
        dialog = nil
    end
    local function show(text)
        if stopped or shown_at == os.time() then return not stopped end
        shown_at = os.time()
        Trapper:clear()
        close()
        dialog = stopDialog(text, function()
            stopped = true
            close() -- also when the job has failed and does not come back
        end)
        UIManager:show(dialog)
        UIManager:forceRePaint()
        -- Let KOReader handle a tap on Stop before going on.
        local handled, waiting = false, false
        UIManager:scheduleIn(0.1, function()
            handled = true
            if waiting then coroutine.resume(co) end
        end)
        if not handled then
            waiting = true
            coroutine.yield()
        end
        return not stopped
    end
    return show, close
end

--- A way for a subprocess to change the text of a message: through a file.
-- @return report(text), for the subprocess; start(dialog) and stop(), here
local function textChannel()
    local path = DataStorage:getSettingsDir() .. "/overleaf.progress"
    local reported_at, shown, dialog
    local function update()
        local f = io.open(path)
        local text = f and f:read("*a"):match("^(.*)\n$") -- all of it is there
        if f then f:close() end
        if text and text ~= shown then
            shown = text
            dialog:setTitle(text)
        end
        UIManager:scheduleIn(1, update)
    end
    return function(text)
        if reported_at == os.time() then return end
        reported_at = os.time()
        local f = io.open(path, "w")
        if f then
            f:write(text, "\n")
            f:close()
        end
    end, function(widget)
        dialog = widget
        os.remove(path)
        UIManager:scheduleIn(1, update)
    end, function()
        UIManager:unschedule(update)
        os.remove(path)
    end
end

--- Runs action(session, report) inside runOnline(), with a message that has a
-- Stop button. report(text) changes the message, at most once a second.
-- @return what action returned, or nil + message ("cancelled" when stopped)
function Overleaf:runStoppable(session, text, action)
    Trapper:clear()
    local dialog, stopped
    dialog = stopDialog(text, function()
        stopped = true
        dialog.dismiss_callback() -- set by Trapper
    end)
    UIManager:show(dialog)
    UIManager:forceRePaint()
    local report, startUpdates, stopUpdates = textChannel()
    local function run()
        return runApart(session, function(own) return action(own, report) end)
    end
    startUpdates(dialog)
    local completed, output = Trapper:dismissableRunInSubprocess(run, dialog, true)
    stopUpdates()
    if not completed and not stopped then
        logger.warn("Overleaf: could not start a subprocess")
        completed, output = true, run()
    end
    dialog.dismiss_callback = nil
    UIManager:close(dialog)
    if stopped then return nil, "cancelled" end
    local answer = output and olutil.jsonDecode(output)
    if not answer then return nil, _("no answer") end
    adopt(session, answer)
    return answer.result, answer.err
end

--- Runs action(session) with the account in a subprocess, so a slow
-- connection does not hold up the reader, and keeps the session afterwards.
-- @param action function(session) returning a result that can be written as
--   JSON, or nil + message
-- @param on_done function(result, message, whether the login has ended),
--   not called when this screen was closed meanwhile
-- @param without_account true to use an empty session, and keep nothing of it
-- @param limit optional: seconds after which it is ended, instead of 60
function Overleaf:inSubprocess(action, on_done, without_account, limit)
    local session = without_account and Session:new{} or self:accountSession()
    local account, cookie = session.state, session.state.cookie

    local function run() return runApart(session, action) end
    local function finish(text)
        if self.closed then return end
        local answer = olutil.jsonDecode(text)
        if not answer then return on_done(nil, "no answer") end
        if without_account then return on_done(answer.result, answer.err) end
        -- Not when the account was removed or replaced meanwhile.
        if self:read("account") ~= account then return on_done(nil, "the account has changed") end
        -- Not when the cookie was renewed meanwhile.
        if (answer.result or answer.expired) and account.cookie == cookie then
            adopt(session, answer)
            self:keepSession(session, "account")
        end
        on_done(answer.result, answer.err, answer.expired)
    end

    local pid, fd = ffiutil.runInSubProcess(function(_pid, child_fd)
        ffiutil.writeToFD(child_fd, run(), true)
    end, true)
    if not pid then
        logger.warn("Overleaf: could not start a subprocess:", fd)
        return finish(run())
    end
    local polls = 0
    local function poll()
        local done = ffiutil.isSubProcessDone(pid)
        -- Read as soon as there is something: a long answer does not fit in
        -- the pipe, and the subprocess waits until it is read.
        if done or (ffiutil.getNonBlockingReadSize(fd) or 0) > 0 then
            local text = ffiutil.readAllFromFD(fd) -- also closes it
            if not done then ffiutil.isSubProcessDone(pid, true) end
            finish(text)
            return
        end
        polls = polls + 1
        if polls == (limit or 60) * 2 then ffiutil.terminateSubProcess(pid) end -- hangs
        UIManager:scheduleIn(0.5, poll)
    end
    UIManager:scheduleIn(0.5, poll)
end

--- Overleaf ends a login after 5 days without use, and copying a new one
-- needs a computer, so use it whenever Wi-Fi comes on. An ended login is
-- only remembered here; the user hears of it when they next use the plugin.
-- @param on_done function() called afterwards, unless this screen was closed
function Overleaf:renewLogin(on_done)
    if self.busy or not self:read("account") then return on_done() end
    self:inSubprocess(function(session) return session:whoAmI(10) end, function() on_done() end)
end

--- The reader or file manager this instance belongs to was closed; the next
-- one has its own instance, whose settings must not be overwritten.
function Overleaf:onCloseWidget()
    self.closed = true
end

-- Connecting -----------------------------------------------------------------

--- Checks and stores a pasted sharing link or cookie.
-- @return success, message for the user
function Overleaf:addCredential(text)
    local credential = olutil.parseCredential(text)
    if not credential then
        return false, _("This is neither an Overleaf sharing link nor an Overleaf login cookie.")
    end

    if credential.kind == "cookie" then
        local state = { cookie = credential.value }
        local session = Session:new(state)
        session.timeout = CHECK_TIMEOUT
        local me, err = session:whoAmI()
        if not me then
            logger.info("Overleaf: could not log in:", err)
            if err and err:find("certificate") then
                return false, T(_("The cookie was not checked: %1."), (reason(err)))
            elseif err and err:find("^network error") then
                return false, _("Could not reach Overleaf from this device, so the cookie was not checked. Check its Wi-Fi and try again.")
            end
            -- s: and 32 characters, a dot and 43 more, where %3A is one.
            if #credential.value:gsub("%%%x%x", " ") < 78 then
                return false, _("Overleaf did not accept this cookie, as a part of it is missing. Copy all of it.")
            end
            return false, _("Overleaf did not accept this cookie. It may have expired; log in again and copy a fresh one.")
        end
        state.email = me.email
        self.settings:delSetting("listing") -- the old account's projects
        self:save("account", state)
        self.auto_send_paused = false -- see autoSend()
        return true, T(_("Connected as %1."), me.email)
    end

    local session = self:guestSession()
    session.timeout = CHECK_TIMEOUT
    local ok, err = session:openSharedProject(credential.project_id, credential.token)
    local name
    if ok then
        name, err = session:projectName(credential.project_id)
    end
    self:keepSession(session, "guest")
    if not name then
        return false, T(_("Could not open this sharing link: %1"), (reason(err)))
    end
    local links = self:read("links") or {}
    links[credential.project_id] = { token = credential.token, name = name }
    self:save("links", links)
    return true, T(_("Added project \"%1\"."), name)
end

--- After connecting: opens the project list, unless this was only a new
-- login for the same reader, which should not take the user away.
local function connected(self, message, had_account)
    if had_account then
        notify(message, 3)
    else
        Notification:notify(message) -- stays on top of the list
        UIManager:nextTick(function() self:showProjects() end)
    end
end

function Overleaf:pair()
    NetworkMgr:runWhenOnline(function()
        local had_account = self:read("account") ~= nil
        local ok, err = require("ol/pairing"):start(
            function(text) return self:addCredential(text) end,
            function(success, message)
                if success then connected(self, message, had_account) end
            end)
        if not ok then notify(err) end
    end)
end

function Overleaf:typeCredential()
    local dialog
    dialog = InputDialog:new{
        title = _("Sharing link or login cookie"),
        input_hint = "https://www.overleaf.com/project/…/share#…",
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = _("Add"),
                is_enter_default = true,
                callback = function()
                    local text = dialog:getInputText()
                    local had_account = self:read("account") ~= nil
                    dialog:onCloseKeyboard()
                    self:runOnline(function(progress)
                        progress(_("Checking with Overleaf…"))
                        local ok, message = self:addCredential(text)
                        Trapper:clear()
                        if ok then
                            UIManager:close(dialog)
                            connected(self, message, had_account)
                        else
                            notify(message) -- the text stays, to correct it
                        end
                    end)
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--- What to do with the connected account.
-- @param on_changed function() called after it was removed
function Overleaf:showAccount(on_changed)
    local account = self:read("account")
    if not account then return self:pair() end
    local dialog
    local function remove()
        UIManager:close(dialog)
        UIManager:show(ConfirmBox:new{
            text = _("Remove the Overleaf account from this device?\n\nDownloaded PDFs are kept. This does not log you out in your browser."),
            ok_text = _("Remove"),
            ok_callback = function()
                self.settings:delSetting("account")
                self.settings:delSetting("listing")
                self.settings:flush()
                if on_changed then on_changed() end
            end,
        })
    end
    local buttons = {
        { { text = _("Remove from this device"), callback = remove } },
        { { text = _("Close"), callback = function() UIManager:close(dialog) end } },
    }
    if account.ended then
        table.insert(buttons, 1, { {
            text = _("Connect again"),
            callback = function()
                UIManager:close(dialog)
                self:pair()
            end,
        } })
    end
    dialog = ButtonDialog:new{
        title = account.ended and T(_("The login of %1 has ended."), account.email or _("your account"))
            or T(_("Connected as %1."), account.email or _("your account")),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function Overleaf:showLinks(on_changed)
    local links = self:read("links") or {}
    local ids = {}
    for id in pairs(links) do table.insert(ids, id) end
    table.sort(ids, function(a, b) return (links[a].name or a) < (links[b].name or b) end)
    local buttons = {}
    local dialog
    for _i, id in ipairs(ids) do
        table.insert(buttons, { {
            text = T(_("Remove \"%1\""), links[id].name),
            callback = function()
                UIManager:close(dialog)
                UIManager:show(ConfirmBox:new{
                    text = T(_("Remove \"%1\" from this device?\n\nA downloaded PDF is kept. To update it you need the sharing link again."), links[id].name),
                    ok_text = _("Remove"),
                    ok_callback = function()
                        links[id] = nil
                        self:save("links", links)
                        if on_changed then on_changed() end
                    end,
                })
            end,
        } })
    end
    table.insert(buttons, { { text = _("Close"), callback = function() UIManager:close(dialog) end } })
    dialog = ButtonDialog:new{ title = _("Projects added by sharing link"), buttons = buttons }
    UIManager:show(dialog)
end

return Overleaf
