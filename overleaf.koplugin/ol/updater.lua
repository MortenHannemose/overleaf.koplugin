--[[--
Finds and installs new releases of this plugin from GitHub.

No dependency on KOReader's UI.
]]

local lfs = require("libs/libkoreader-lfs")

local REPO = "MortenHannemose/overleaf.koplugin"
local FOLDER = "overleaf.koplugin/" -- the plugin's folder in the repository

local Updater = {}

--- Whether version a ("1.10.0", or "v1.10.0") is newer than b.
function Updater.isNewer(a, b)
    local function parts(version)
        local list = {}
        for number in tostring(version):gmatch("%d+") do list[#list + 1] = tonumber(number) end
        return list
    end
    a, b = parts(a), parts(b)
    for i = 1, math.max(#a, #b) do
        local x, y = a[i] or 0, b[i] or 0
        if x ~= y then return x > y end
    end
    return false
end

--- The newest release.
-- @param session any Session; its cookies are not sent
-- @return { version = "1.2.0", tag = "v1.2.0", notes = text } or nil + message
function Updater.latest(session)
    local data, err = session:requestJson("GET", "https://api.github.com/repos/" .. REPO .. "/releases/latest",
        { no_cookies = true, timeout = 15 })
    if not data then return nil, err end
    local tag = data.tag_name
    -- The tag becomes part of addresses.
    if type(tag) ~= "string" or not tag:match("^v?%d[%d.]*$") then
        return nil, "unexpected release name"
    end
    return { version = tag:gsub("^v", ""), tag = tag, notes = type(data.body) == "string" and data.body or "" }
end

--- The plugin's files in a release: { { path (in the plugin's folder), size, sha } }
local function listFiles(session, tag)
    local data, err = session:requestJson("GET",
        "https://api.github.com/repos/" .. REPO .. "/git/trees/" .. tag .. "?recursive=1", { no_cookies = true })
    if not data then return nil, err end
    if data.truncated == true or type(data.tree) ~= "table" then return nil, "incomplete file list" end
    local files, has_main = {}, false
    for _, entry in ipairs(data.tree) do
        local path = entry.type == "blob" and entry.path:sub(1, #FOLDER) == FOLDER and entry.path:sub(#FOLDER + 1)
        if path then
            if not path:match("^[%w_%-./]+$") or path:find("..", 1, true) or path:sub(1, 1) == "/" then
                return nil, "unexpected file name: " .. path
            end
            files[#files + 1] = { path = path, size = entry.size, sha = entry.sha }
            has_main = has_main or path == "main.lua"
        end
    end
    if not has_main then return nil, "the release has no plugin in it" end
    return files
end

local function makeFolders(root, path)
    lfs.mkdir(root)
    for slash in path:gmatch("()/") do lfs.mkdir(root .. "/" .. path:sub(1, slash - 1)) end
end

--- Downloads a release next to the installed plugin, checks every file, and
-- only then swaps the two folders. The old one is kept as "<folder>.old".
-- @param tools { sha1 = function(text) -> hex, purge = function(folder) }
-- @param progress optional function(step, total)
-- @return true, or nil + message, with the installed plugin unchanged
function Updater.install(session, release, folder, tools, progress)
    local files, err = listFiles(session, release.tag)
    if not files then return nil, err end
    local new, old = folder .. ".new", folder .. ".old"
    if lfs.attributes(new, "mode") then tools.purge(new) end

    local function fail(message)
        if lfs.attributes(new, "mode") then tools.purge(new) end
        return nil, message
    end
    for index, file in ipairs(files) do
        if progress then progress(index, #files) end
        local code, body = session:request("GET",
            "https://raw.githubusercontent.com/" .. REPO .. "/" .. release.tag .. "/" .. FOLDER .. file.path,
            { no_cookies = true })
        if code ~= 200 then return fail(file.path .. ": " .. (code and "HTTP " .. code or body)) end
        -- How git names a file's contents.
        if #body ~= file.size or tools.sha1("blob " .. #body .. "\0" .. body) ~= file.sha then
            return fail(file.path .. " did not arrive intact")
        end
        if file.path:match("%.lua$") and not loadstring(body) then
            return fail(file.path .. " does not work on this version of KOReader")
        end
        makeFolders(new, file.path)
        local out, open_err = io.open(new .. "/" .. file.path, "wb")
        if not out then return fail(open_err) end
        local written, write_err = out:write(body)
        local closed = out:close()
        if not written or not closed then return fail(write_err or "could not write " .. file.path) end
    end

    if lfs.attributes(old, "mode") then tools.purge(old) end
    local ok
    ok, err = os.rename(folder, old)
    if not ok then return fail(err) end
    ok, err = os.rename(new, folder)
    if not ok then
        os.rename(old, folder)
        return fail(err)
    end
    return true
end

return Updater
