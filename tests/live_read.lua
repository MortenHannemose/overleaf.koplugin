-- Live, read-only check of the network layer.
-- Usage (from the KOReader directory):
--   ./luajit <repo>/tests/live_read.lua <repo> <cookie-file> <project-id> [share-project-id share-token]
require("setupkoenv")
local repo = arg[1]
package.path = repo .. "/overleaf.koplugin/?.lua;" .. package.path
math.randomseed(os.time())
local util = require("ol/util")
local Session = require("ol/client")
local Realtime = require("ol/realtime")

local function check(label, value, err)
    print((value and "ok   " or "FAIL ") .. label .. (value and "" or (": " .. tostring(err))))
    if not value then os.exit(1) end
    return value
end

local cookie = util.parseCredential(io.open(arg[2]):read("*a"))
local session = Session:new{ cookie = cookie.value }
local me = check("whoAmI", session:whoAmI())
local projects = check("listProjects", session:listProjects())
print("     projects: " .. #projects)
local project_id = arg[3]
print("     name: " .. check("projectName", session:projectName(project_id)))
local compiled = check("compile", session:compile(project_id))
local pdf = os.tmpname()
check("download", session:download(compiled.pdf_url, pdf))
print("     pdf bytes: " .. io.open(pdf):seek("end")); os.remove(pdf)
local where = check("pdfToSource", session:pdfToSource(project_id, 1, 150, 200, compiled))
print("     -> " .. where.file .. ":" .. where.line)
check("threads", session:threads(project_id))
check("ranges", session:ranges(project_id))

local rt = check("realtime connect", Realtime:connect(session, project_id))
print("     permissions: " .. tostring(rt.permissions) .. ", track changes: " .. tostring(rt:hasTrackChanges()))
for _, doc in ipairs(rt:docs()) do
    local joined = check("joinDoc " .. doc.path, rt:joinDoc(doc.id))
    print("     version " .. joined.version .. ", " .. #joined.text .. " bytes")
    print(joined.text)
    check("leaveDoc", rt:leaveDoc(doc.id))
end
rt:close()

if arg[4] then
    local anon = Session:new{}
    check("anonymous openSharedProject", anon:openSharedProject(arg[4], arg[5]))
    print("     name: " .. check("anonymous projectName", anon:projectName(arg[4])))
    local c = check("anonymous compile", anon:compile(arg[4]))
    local f = os.tmpname()
    check("anonymous download", anon:download(c.pdf_url, f)); os.remove(f)
    local art = check("anonymous realtime", Realtime:connect(anon, arg[4]))
    print("     permissions: " .. tostring(art.permissions) .. ", docs: " .. #art:docs())
    art:close()
end
