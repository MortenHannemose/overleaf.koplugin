-- Drives main.lua with stubbed KOReader modules and a fake Session, to check
-- when the user is told about an ended login. Needs only a Lua interpreter:
--   luajit <repo>/tests/flow.lua <repo>
local repo = arg[1]
package.path = repo .. "/overleaf.koplugin/?.lua;" .. package.path
G_reader_settings = { readSetting=function() end }
local sent_context
local sent_edit
local resolved_threads, remote_threads = {}, {}
local new_pdf = { getPageCount = function() return 1 end, getTextBoxes = function() end }
local fork_fails, meanwhile, pipe
local placement
local press_stop, stopped_compiles = nil, 0
local shown, online, reply = {}, true, "expired"
local function any() local t = {}; return setmetatable(t, {__index=function() return function() end end}) end
local missing = {} -- files that are not there
local later -- when set, collects scheduled functions instead of running them
local function runLater() local list=later; later=nil; for _,f in ipairs(list) do f() end end
local function widget(kind) return { new=function(_, o) o.kind=kind; return o end } end
local gettext = setmetatable({ngettext=function(a,b,n) return n==1 and a or b end},{__call=function(_,s) return s end})
local running = {} -- scheduled functions, which may schedule themselves again
local ui = { show=function(_,w) shown[#shown+1]=w end, nextTick=function(_,f) f() end,
  scheduleIn=function(_,_t,f) if later then later[#later+1]=f elseif not running[f] then running[f]=true f() running[f]=nil end end,
  unschedule=function() end,
  close=function(_,w) w.is_closed=true; if w.onCloseWidget then w:onCloseWidget() end if w.dismiss_callback then w.dismiss_callback() end end, setDirty=function() end, forceRePaint=function() end }
local store
local registered = {}
local file_log = {} -- what was renamed, and when KOReader's cache was cleared
local maps={} -- SyncTeX files
local own_dir=os.tmpname(); os.remove(own_dir); os.execute("mkdir "..own_dir) -- so that several can run at once
local mods = {
 ["document/doccache"]={ clear=function() file_log[#file_log+1]="clear" end },
 dispatcher={ registerAction=function(_,name,o) registered[name]=o end },
 gettext=gettext, ["ui/uimanager"]=ui, ["ui/widget/confirmbox"]=widget("confirm"), ["ui/widget/infomessage"]=widget("info"),  ["ui/widget/buttondialog"]=widget("buttons"),
 ["ui/network/manager"]={ isOnline=function() return online end, isConnected=function() return online end, runWhenOnline=function(_,f) f() end },
 ["ui/trapper"]={ wrap=function(_,f) coroutine.wrap(f)() end, info=function() return true end, clear=function() end, reset=function() end, setPausedText=function() end,
   dismissableRunInSubprocess=function(_,task,dialog) if fork_fails then return false end
     if press_stop then dialog.dismiss_callback=function() end; dialog.buttons[1][1].callback(); return false end
     return true, task() end },
 ["ui/widget/container/widgetcontainer"]={ extend=function(_,o) o.__index=o; return o end },
 device={screen=any(),isTouchDevice=function() return true end}, ["ffi/util"]={ dirname=function(f) return f end,
   runInSubProcess=function(f)
     if fork_fails then return false,"no fork" end
     f(1,1)
     if meanwhile then meanwhile() end
     return 1,1 end,
   writeToFD=function(_,data) pipe=data end, readAllFromFD=function() return pipe end,
   isSubProcessDone=function() return true end, getNonBlockingReadSize=function() return 0 end, terminateSubProcess=function() end,
   template=function(s,...) local a={...}; return (s:gsub("%%(%d)",function(i) return tostring(a[tonumber(i)]) end)) end },
 ["ui/widget/menu"]={ new=function(_,o) o.kind="menu"; o.text=o.title
   o.switchItemTable=function(m,title,items) m.text=title; m.item_table=items end; return o end },
 ["ui/size"]={padding={small=2,large=10}},
 ["ui/elements/reader_menu_order"]={tools={"other"}}, ["ui/elements/filemanager_menu_order"]={tools={"other"}},
 ["ui/widget/textviewer"]={ new=function(_,o) o.kind="viewer"; o.free=function() end; o.scroll_widget={getSinglePageHeight=function() end,scrollToRatio=function(_,r) o.position=r end}
   o.scroll_widget.htmlbox_widget={page_number=1,page_count=1,getPosFromAbsPos=function(_,p) return p end,document={openPage=function() return {close=function() end,getPageLinks=function()
     local l={} for uri in o.text:gmatch("<a href='([^']+)'") do l[#l+1]={uri=uri,x0=0,x1=5,y0=#l*10,y1=#l*10+9} end return l end} end}}; return o end },
 ["ui/widget/notification"]={ notify=function(_,text) shown[#shown+1]={kind="brief",text=text} end },
 ["document/pdfdocument"]={ new=function() return new_pdf end },
 ["ui/widget/inputdialog"]={ input_face={size=20}, new=function(_,o) o.kind="input"; o.onShowKeyboard=function() end; o.onCloseKeyboard=function() end; o.getInputText=function() return o.typed end; return o end }, datastorage={ getSettingsDir=function() return own_dir end, getDataDir=function() return own_dir end },
 ["apps/filemanager/filemanagerutil"]={ abbreviate=function(x) return x end },
 ["libs/libkoreader-lfs"]={ attributes=function(f) if f:find("%.zip$") then return maps[f] and "file" end return not missing[f] and "file" or nil end },
 util={ makePath=function() end, writeToFile=function(data,f) maps[f]=data end, htmlEscape=function(x) return (x:gsub("[&<>]",{["&"]="&amp;",["<"]="&lt;",[">"]="&gt;"})) end, getSafeFilename=function(x) return x end, cleanupSelectedText=function(x) return x end, arrayContains=function(t,x) for _,v in ipairs(t) do if v==x then return true end end end },
 ["ol/client"]={ new=function(_,state)
   local s={state=state,changed=false}
   function s:whoAmI()
     if reply=="ok" then return {id=1,email="e"} end
     if reply=="renewed" then state.cookie="b"; return {id=1,email="e"} end
     if reply=="expired" then self.expired=true end
     if reply=="unreachable" then return nil,"network error: timeout" end
     return nil,"failed" end
   function s:listProjects() if reply=="ok" then return {{id="p",name="n",updated="new"}} end; return nil,"err" end
   function s:postMessage() if reply=="ok" then return {} end return nil,"no answer" end
   function s:resolveThread(_,doc,id) if reply=="ok" then resolved_threads[#resolved_threads+1]=tostring(doc).."/"..id return {} end return nil,"no answer" end
   function s:threads() if reply=="ok" then return remote_threads end return nil,"no answer" end
   function s:ranges() return {{id="docX",ranges={comments={{op={t="Told"}}}}}} end
   function s:requestJson() return nil,"offline" end
   function s:compile() if reply=="ok" then return {build="b2",pdf_url="u",size=1} end return nil,"no pdf" end
   function s:download() return true end
   function s:syncTex() return "map" end
   function s:texFiles() return {"main.tex"} end
   function s:stopCompile() stopped_compiles=stopped_compiles+1; return {} end
   function s:openSharedProject() return nil,"bad link" end
   return s end },
 ["ol/realtime"]={},
 ["ol/comments"]={ load=function() return {{thread_id="t1",doc_id="d1",file="sec/a.tex",line=61,quoted="word",page=1,thread={messages={{content="hi"}}}}} end,
   locate=function(list) for _,c in ipairs(list) do c.rects={{x=1,y=1,w=1,h=1}}; c.text="word" end return true end,
   words=function() return {"word"} end },
 ["ol/feedback"]={ open=function() if reply~="ok" then return nil,"no channel" end
   return { close=function() end, comment=function(_,_t,note,_h,context) sent_context=context; return {thread="T"..note,doc="d1",placement=placement or "exact"} end,
     replace=function(_,_t,r,_h,note) sent_edit={r,note}; return {kind="tracked",doc="d1"} end } end },
 ["ol/util"]={ newObjectId=function() return "id" end, trim=function(x) return x end, parseIsoUtc=function(x) return x=="new" and 1e9 or 0 end, jsonEncode=function(t) return t end, jsonDecode=function(t) return t end, parseCredential=function() return {kind="cookie",value="new"} end },
}
table.insert(package.searchers or package.loaders, 1, function(n)
  if mods[n] then return function() return mods[n] end end
  if not n:match("^ol/") then return function() return any() end end
end)
local P = dofile(repo.."/overleaf.koplugin/main.lua")
local function fresh(opts) maps={}
  opts=opts or {}; shown={}; reply=opts.reply or "expired"
  store={ account={cookie="a",email="e"}, projects={p={file="/x/a.pdf",name="n"}}, sending=opts.auto and "auto" or "ask", line_explained=true }
  local settings={ readSetting=function(_,k) return store[k] end, saveSetting=function(_,k,v) store[k]=v end,
    delSetting=function(_,k) store[k]=nil end, flush=function() end }
  return setmetatable({ settings=settings, ui={ document={file="/x/a.pdf",getPageCount=function() return 1 end}, annotation={annotations={{drawer="x",text="t",note="n",page=1}}}, handleEvent=function() end } }, P)
end
local function last() return shown[#shown] or {} end
local fails,n=0,0
local function check(l,c) n=n+1; if not c then fails=fails+1; print("FAIL "..l); for _,w in ipairs(shown) do print("   shown:",w.kind,w.text) end end end
local function login() return #shown==1 and shown[1].kind=="confirm" and shown[1].text:find("login has ended",1,true) end
local p=fresh(); p:onNetworkConnected(); check("wifi on, expired: silent", #shown==0); check("remembered", store.account.ended==true)
p:onCloseDocument(); check("no reminder on close", store.prompt==nil)
p:sendNotes("p"); check("send reports login", login())
shown={}; p:showProjects(); check("projects reports login", login())
p=fresh{auto=true}; p:onAnnotationsModified({}); check("autosend expired: silent", #shown==0); check("autosend remembered", store.account.ended==true)
check("not stuck busy", not p.busy)
reply="unreachable"; local added,why=p:addCredential("x"); check("no answer is not a rejected cookie", not added and why:find("Could not reach",1,true))
reply="expired"; added,why=p:addCredential("x"); check("rejected cookie", not added and why:find("did not accept",1,true))
reply="ok"; p:addCredential("x"); check("reconnect clears", p:canSend() and not p.auto_send_paused)
p=fresh(); p:onNetworkConnected(); reply="ok"; p:onNetworkConnected(); check("recovery offers to send", store.account.ended==nil and #shown==1 and shown[1].text:find("Wi%-Fi is on"))
p=fresh(); p:onNetworkConnected(); reply="offline"; p:onNetworkConnected(); check("network error keeps state", store.account.ended==true and #shown==0)
p=fresh{auto=true,reply="offline"}; p:onAnnotationsModified({}); check("other autosend failures: brief, once", #shown==1 and shown[1].kind=="brief"); p:onAnnotationsModified({}); check("not after every note", #shown==1)
p:onNetworkConnected(); check("again when Wi-Fi comes back", #shown==2 and shown[2].kind=="brief")
p=fresh(); store.account=nil; p:runOnline(function() p:projectSession("p") end)
check("projectSession message", #shown==1 and shown[1].text=="This project is no longer connected.")
-- The login check in a subprocess
p=fresh{reply="renewed"}; p:onNetworkConnected(); check("renewed cookie kept", store.account.cookie=="b" and store.account.ended==nil)
p=fresh(); fork_fails=true; p:onNetworkConnected(); check("works without a subprocess", store.account.ended==true and #shown==0)
p=fresh{reply="renewed"}; p:onNetworkConnected(); fork_fails=false
check("renewed without a subprocess", store.account.cookie=="b" and not p:accountSession().changed)
p=fresh(); meanwhile=function() store.account={cookie="new"} end; p:onNetworkConnected()
check("new account not touched", store.account.cookie=="new" and store.account.ended==nil)
p=fresh(); meanwhile=function() p:onCloseWidget() end; p:onNetworkConnected(); meanwhile=nil
check("nothing after closing", store.account.ended==nil and #shown==0)
-- The project list: the last known one at once, refreshed behind it
local function listed(r) local q=fresh{reply=r}; store.listing={{id="p",name="n",updated="old"}}; store.projects.p.downloaded=1e6
  q.opened={}; q.openProject=function(o) o.opened[#o.opened+1]=o:hasNewerVersion("p",store.projects.p) end
  later={}; q:showProjects(); return q end
p=listed("ok"); local menu=shown[1]
check("old list shown at once", #shown==1 and menu.kind=="menu" and menu.text:find("refreshing",1,true))
runLater(); check("list refreshed in place", #shown==1 and menu.text=="Overleaf projects" and menu.item_table[1].mandatory=="changed on Overleaf")
menu.item_table[1].callback(); check("opens after refresh", #p.opened==1 and p.opened[1]==true)
p=listed("ok"); shown[1].item_table[1].callback(); check("waits for the refresh", #p.opened==0 and shown[2].kind=="info")
runLater(); check("then notices the change, once", #p.opened==1 and p.opened[1]==true)
p=listed("ok"); shown[1].item_table[1].callback(); ui:close(shown[2]); check("tap opens now", #p.opened==1 and p.opened[1]==false)
runLater(); check("not opened again", #p.opened==1)
p=listed("offline"); runLater(); check("failed refresh in the title", #shown==1 and shown[1].text:find("could not refresh",1,true) and #shown[1].item_table==1)
p=listed("expired"); runLater(); check("list open: login ended reported", #shown==2 and shown[2].text:find("login has ended",1,true))
p=listed("expired"); ui:close(shown[1]); runLater(); check("list closed: silent", #shown==1 and store.account.ended==true)
p=fresh{reply="ok"}; p:showProjects(); check("first time loads the list", #shown==1 and shown[1].kind=="menu" and #shown[1].item_table==1)
-- The menu, with and without an Overleaf PDF open
local function names(items) local t={}; for i,x in ipairs(items) do t[i]=(x.text or x.text_func()):gsub("[:(].*",""):gsub(" $","") end; return table.concat(t,", ") end
p=fresh(); local items=p:menuItems()
check("menu: "..names(items), names(items)=="Projects, Update PDF, Send 1 note, Comments, Main LaTeX file, Settings")
check("comments menu", names(items[4].sub_item_table)=="List comments, Import Overleaf comments to PDF")
p.downloadDir=function() return "x" end
local function menu_is(label, wanted) items=p:menuItems(); check(label..": "..names(items), names(items)==wanted) end
check("account first in settings", names(items[6].sub_item_table_func()):find("^Account and sharing links, Send notes, Import"))
store.projects.p.downloaded=os.time(); check("says how old the PDF is", p:menuItems()[2].text:find("^Update PDF %(yours: %d%d:%d%d%)$"))
p.ui.annotation.annotations={}; items=p:menuItems(); check("nothing to send: grey", items[3].text=="Send notes" and items[3].enabled==false)
store.sending="auto"; menu_is("automatic: no sending", "Projects, Update PDF, Comments, Main LaTeX file, Settings")
p.ui.annotation.annotations={{drawer="x",text="t",note="n",page=1}}; menu_is("automatic: waiting", "Projects, Update PDF, Send 1 waiting note, Comments, Main LaTeX file, Settings")
store.account.ended=true; check("ended login", names(p:menuItems()):find("Login ended",1,true)); store.account.ended=nil
store.listing={{id="p",name="n",access="readOnly"}}; menu_is("read-only collaborator", "Projects, Update PDF, Comments, Main LaTeX file, Settings")
p:sendNotes("p"); check("read-only: told", #shown==1 and shown[1].text:find("not comment on it",1,true))
store.listing=nil; store.links={p={name="n"}}; menu_is("link beside an account", "Projects, Update PDF, Main LaTeX file, Settings")
store.account=nil; menu_is("link only", "Projects, Update PDF, Main LaTeX file, Settings")
store.links=nil; menu_is("not connected, with a PDF", "Connect, Settings")
p.ui.document=nil; menu_is("not connected", "Connect, Settings")
check("no account in settings", names(items[2].sub_item_table_func()):find("^Send notes"))
store.account={cookie="a"}; menu_is("menu without PDF", "Projects, Settings")
-- One setting for sending, also from the two of version 0.1.1
p=fresh(); store.sending=nil; p:explainNotes("p"); check("first PDF: says when notes are sent", last().text:find("when you save it",1,true))
store.sending="manual"; p:explainNotes("p"); check("first PDF: manual", last().text:find("until you send them",1,true))
p=fresh(); store.sending=nil; check("automatic by default", p:sending()=="auto");
p:sendingMenuItems()[3].callback(); check("chosen", p:sending()=="manual")
p:onCloseDocument(); check("manual: no reminder", store.prompt==nil); reply="ok"; p:onNetworkConnected(); check("manual: no question on Wi-Fi", #shown==0)
store.sending="ask"; p:onCloseDocument(); check("ask: reminder", store.prompt~=nil)
-- Automatic: asks about what is left on closing, also without Wi-Fi, but not days later
local function closed(mode, ago) local q=fresh{reply="ok"}; store.sending=mode; online=false; q:onCloseDocument()
  if store.prompt then store.prompt.closed=os.time()-ago end
  q.notesOf=function() return {annotations={{drawer="x",text="t",note="n",page=1}}} end; q.ui.document=nil; q:offerToSendAfterClose(); online=true; return q end
closed("auto",2); check("automatic, no Wi-Fi: asks", #shown==1 and shown[1].kind=="confirm" and shown[1].ok_text=="Send")
closed("ask",2); check("ask, no Wi-Fi: asks", #shown==1 and shown[1].kind=="confirm")
closed("manual",2); check("manual: does not ask", #shown==0)
p=closed("auto",3*86400); check("days later: silent, and forgotten", #shown==0 and store.prompt==nil)
p:onNetworkConnected(); check("also when Wi-Fi comes on", #shown==0)
store.prompt={project_id="p",file="/x/a.pdf"}; p:offerToSendAfterClose(); check("left by an older version: silent", #shown==0)
-- The line under unsent notes is explained once
p=fresh(); store.line_explained=nil; reply="ok"; local first=p.ui.annotation.annotations[1]
p:onAnnotationsModified({{text="plain"}}); check("not for a plain highlight", #shown==0)
p:onAnnotationsModified({first}); check("line explained", #shown==1 and shown[1].text:find("^The line under")); p:onAnnotationsModified({first}); check("once", #shown==1)
p=fresh{auto=true}; store.line_explained=nil; local was=online; online=false; p:explainLine(p.ui.annotation.annotations[1]); check("line: Wi-Fi is the cause", #shown==1 and shown[1].text:find("^Wi%-Fi is off")); online=was
-- Dates
local when=require("ol/app/widgets").when
local now=os.time{year=2026,month=3,day=2,hour=10,min=5}
local function at(...) local y,m,d,h,mi=...; return when(os.time{year=y,month=m,day=d,hour=h,min=mi},now) end
check("today", at(2026,3,2,0,1)=="00:01"); check("yesterday", at(2026,3,1,23,59)=="yesterday 23:59")
check("this week", at(2026,2,24,14,32)=="Tue 14:32"); check("a week ago", at(2026,2,23,14,32)=="23 Feb"); check("last year", at(2025,12,5,9,0)=="5 Dec 2025")
check("clock was wrong", at(2027,1,5,9,0)=="5 Jan 2027")
-- Gestures
p=fresh(); p:onDispatcherRegisterActions()
local calls={}; for _,m in ipairs{"showProjects","sendNotes","download","showComments","getComments"} do p[m]=function(_,id) calls[#calls+1]=m..":"..tostring(id) end end
for _,g in ipairs{"projects","send_notes","update_pdf","comments","get_comments"} do
  local o=registered["overleaf_"..g]; check("gesture "..g, p["on"..o.event](p)==true and (o.general==true)==(g=="projects") and (o.reader==true)==(g~="projects")) end
check("gestures call", table.concat(calls," ")=="showProjects:nil sendNotes:p download:p showComments:p getComments:p")
p.ui.document=nil; calls={}; p:onOverleafSendNotes(); check("gesture without project", #calls==0 and #shown==1)
-- Whole jobs: sending, updating, comments
p=fresh{reply="ok"}; local note=p.ui.annotation.annotations[1]; p:sendNotes("p")
check("note sent", note.overleaf_thread=="Tn" and note.overleaf_sent_note=="n" and #p:pendingNotes()==0 and last().text:find("^Sent 1"))
p=fresh{reply="ok"}; p.ui.document.getTextBoxes=function() return {{{word="see",x0=0,y0=0,x1=9,y1=9},{word="t",x0=10,y0=0,x1=19,y1=9},{word="here",x0=20,y0=0,x1=29,y1=9}}} end
note=p.ui.annotation.annotations[1]; note.pboxes={{x=10,y=0,w=9,h=9}}; p:sendNotes("p")
check("sent with the words around it", sent_context and sent_context.before=="see" and sent_context.after=="here")
note.note="changed"; check("changed note is pending", #p:pendingNotes()==1)
p=fresh{reply="ok"}; p:download("p"); check("update asks about unsent notes", #shown==1 and shown[1].title:find("not been sent",1,true))
p=fresh{reply="ok"}; store.auto_comments=true; note=p.ui.annotation.annotations[1]; note.overleaf_sent=1; note.overleaf_sent_note="n"
local kept,reloaded={drawer="x",text="t2",note="n2",page=1}; p.ui.annotation.annotations[2]=kept
p.ui.bookmark={removeItem=function(_,x) for i,y in ipairs(p.ui.annotation.annotations) do if x==y then table.remove(p.ui.annotation.annotations,i) end end end}
p.ui.reloadDocument=function() reloaded=true end
store.projects.p.build="b1"; p:download("p","n",{asked=true})
check("updated", reloaded and store.projects.p.build=="b2" and #p.ui.annotation.annotations==1 and kept.overleaf_build=="b1")
p=fresh{reply="offline"}; p:download("p","n",{asked=true}); check("failed update reported", last().text=="Could not get the PDF: no pdf" and last().ok_text=="Try again")
reply="ok"; local again_id; p.download=function(_,id,_n,skip) again_id=skip and id end; last().ok_callback(); check("tried again", again_id=="p")
p=fresh{reply="ok"}; press_stop=true; p:download("p","n",{asked=true}); press_stop=nil
check("compile stopped", #shown==1 and shown[1].kind=="buttons" and shown[1].is_closed and stopped_compiles==1 and store.projects.p.build==nil and not p.busy)
fork_fails=true; p:download("p","n",{asked=true}); fork_fails=nil; check("compiles without a subprocess", store.projects.p.build=="b2")
p=fresh{reply="offline"}; p:showProjects(); check("no list: try again", #shown==1 and shown[1].ok_text=="Try again")
store.links={a={name="Zoo"},b={name="ant"}}; shown={}; p:showProjects(); check("links listed below it, sorted", shown[1].kind=="menu" and shown[1].item_table[1].text=="ant" and shown[2].ok_text=="Try again")
p=fresh{reply="offline"}; p:sendNotes("p"); check("sending: try again", last().ok_text=="Try again"); reply="ok"; last().ok_callback(); check("sent then", #p:pendingNotes()==0)
p=fresh{reply="ok"}; p.ui.document.getTextBoxes=function() return {} end
p.ui.annotation.addItem=function(a,x) table.insert(a.annotations,x) end; p:getComments("p")
check("comment imported", #p.ui.annotation.annotations==2 and p.ui.annotation.annotations[2].note=="Someone: hi" and #p:pendingNotes()==1)
p=fresh{reply="ok"}; p:showComments("p"); check("comments listed", last().kind=="menu" and #last().item_table==1)
-- Listing right after importing does not get them again, but later it does
do local C=mods["ol/comments"]; local load,loads=C.load,0; C.load=function(...) loads=loads+1; return load(...) end
  local time,now=os.time,os.time(); os.time=function(t) return t and time(t) or now end
  local function count(f) loads=0; f(); return loads end
  local function import() p:getComments("p") end
  local function list() p:showComments("p") end
  p=fresh{reply="ok"}; p.ui.document.getTextBoxes=function() return {} end; p.ui.annotation.addItem=function(a,x) table.insert(a.annotations,x) end
  p.ui.bookmark={removeItem=function(_,x) for i,y in ipairs(p.ui.annotation.annotations) do if x==y then table.remove(p.ui.annotation.annotations,i) end end end}
  import(); check("list after import: not again", count(list)==0 and last().kind=="menu" and last().item_table[1].mandatory=="p. 1")
  check("listed a second time: live", count(list)==1)
  import(); now=now+61; check("a minute later: live", count(list)==1)
  import(); p:runOnline(function() end); check("after another job: live", count(list)==1)
  import(); p:runInBackground(function() end); check("after a background job: live", count(list)==1)
  import(); store.projects.p.file="/x/other.pdf"; check("with another PDF open: live", count(list)==1); store.projects.p.file="/x/a.pdf"
  import(); check("another project: live", count(function() p:showComments("q") end)==1)
  C.load=load; os.time=time end
-- An approximate highlight: the window says which words it is on, not those marked
do p=fresh{reply="ok"}; p.ui.annotation.addItem=function(a,x) table.insert(a.annotations,x) end
  local function about(quoted) return {thread_id="t9",doc_id="d1",file="a.tex",line=1,quoted=quoted,text="Figure 1: Bees",page=1,rects={{x=1,y=1,w=1,h=1}},approximate=true,thread={messages={{content="hi"}}}} end
  p:placeComments(p:notesOf("/x/a.pdf"),{about("\\includegraphics{bees}")})
  local items=p.ui.annotation.annotations; p:showImported("p",items[#items])
  check("approximate: says which words", last().text:find("“\\includegraphics{bees}” was not found in the PDF",1,true)) end
-- A project one can only read: no answering or resolving
do p=fresh{reply="ok"}; store.listing={{id="p",name="n",access="readOnly"}}
  local function buttons() local t={}; for _,row in ipairs(last().buttons_table or last().buttons) do for _,b in ipairs(row) do t[#t+1]=b.text end end return table.concat(t,", ") end
  p:showComments("p"); last().item_table[1].callback(); check("read-only, from the list", buttons()=="Show on p. 1, Close")
  local item={drawer="x",text="word",note="Someone: hi",page=1,overleaf_imported=true,overleaf_sent=1,overleaf_thread="t1"}
  p:showImported("p",item); check("read-only, from the PDF", buttons()=="Close")
  p:askToResolve("p",{{thread_id="t1"}}); check("read-only, highlight removed", last().kind~="confirm" and last().text:find("^Removed here only"))
  store.listing=nil end
-- What could only be placed roughly is named when the user sends, and said in its thread
placement="line"; p=fresh{reply="ok"}; note=p.ui.annotation.annotations[1]; p:sendNotes("p")
check("rough note named", last().text:find("closest match or the whole line:\n• “t”",1,true) and note.overleaf_rough)
p=fresh{reply="ok",auto=true}; note=p.ui.annotation.annotations[1]; p:onAnnotationsModified({note})
check("automatic: no list", #shown==1 and shown[1].kind=="brief" and shown[1].text=="Sent to Overleaf." and note.overleaf_rough)
p:showImported("p",note); check("but in its thread", last().text:find("could not be placed exactly",1,true)); placement=nil
-- Comments that are not in the PDF
local locate=mods["ol/comments"].locate; mods["ol/comments"].locate=function(list) for _,c in ipairs(list) do c.page=nil end return true end
p=fresh{reply="ok"}; p:showComments("p"); check("marked in the list", last().item_table[1].mandatory=="a.tex, line 61")
last().item_table[1].callback(); check("and in the thread", last().text:find("not found in your PDF",1,true))
check("with all of the words, as the title is one line", last().text:find("“word” in sec/a.tex, line 61",1,true) and not last().title_multilines)
store.projects.p.included={files={"main.tex"},time=5}
do local C,given=mods["ol/comments"],nil; local load=C.load; C.load=function(_,_,_,included) given=included; return load() end
  p:showComments("p"); check("told what the PDF was made from", given==store.projects.p.included); C.load=load end
p.ui.annotation.annotations[2]={drawer="x",text="w",page=7,pboxes={{x=1,y=1,w=1,h=1}},overleaf_thread="t1",overleaf_imported=true,overleaf_sent=1}
p:showComments("p"); check("page of the imported one", last().item_table[1].mandatory=="p. 7"); mods["ol/comments"].locate=locate
-- The first PDF: how to comment. Opening one starts a new instance of the plugin.
local reader={}; package.loaded["apps/reader/readerui"]=reader
local function opens(q) -- like KOReader: the old instance is closed, a new one takes over
  q.downloadDir=function() return "/x" end; mods.util.makePath=function() end
  if not q.ui.document then q.notesOf=function() return {annotations={},save=function() end} end end
  q.openFile=function(s,file) s:onCloseWidget(); s.gone=true; reader.instance={overleaf=setmetatable({settings=s.settings,ui={document={file=file},annotation={annotations={}}}},P)} end
  q.ui.reloadDocument=function(_,swap) swap(); q:openFile("/x/a.pdf") end end
local real_rename=os.rename; os.rename=function() return true end
p=fresh{reply="ok"}; p.ui.document=nil; store.projects={}; opens(p); p:download("p","Paper")
check("first PDF: how to comment", last().text:find('choose "Add comment" or',1,true) and last().text:find("send your notes to Overleaf",1,true))
p=fresh{reply="ok"}; p.ui.document=nil; store.projects={}; store.links={p={name="n"}}; opens(p); p.readerSession=function() return p:accountSession(),"account" end; p:download("p","Paper")
check("first PDF by link: nothing to explain", last().kind~="info")
p=fresh{reply="ok"}; p.ui.document=nil; store.projects={z={file="/x/z.pdf",name="z"}}; store.links={z={name="z"}}; opens(p); p:download("p","Paper")
check("first PDF to comment on, after one by link", last().kind=="info" and last().text:find("send your notes to Overleaf",1,true))
p=fresh{reply="ok"}; p.ui.document=nil; store.projects={z={file="/x/z.pdf",name="z"}}; opens(p); p:download("p","Paper"); check("later PDFs: nothing", last().kind=="buttons")
-- Highlights without a note: named before an update removes them
local function plain() return {drawer="x",text="t",page=1,drawer="lighten"} end
p=fresh{reply="ok"}; p.ui.annotation.annotations={plain(),plain(),{page=2}}; p:download("p","n")
check("plain: asked", last().kind=="confirm" and last().text:find("2 highlights without a note will be removed",1,true))
local kept={}; p.notesOf=function() return {annotations={plain(),{page=2},{drawer="x",text="t",note="n",drawer="lighten"}},remove=function(i) kept[#kept+1]=i end,save=function() end,add=function() end} end
check("plain: nothing removed yet", #kept==0); opens(p); last().ok_callback(); check("plain: only that one removed", #kept==1 and not kept[1].note and kept[1].drawer)
p=fresh{reply="ok"}; table.insert(p.ui.annotation.annotations,plain()); p:download("p","n"); check("plain and unsent: one question", last().kind=="buttons" and last().title:find("1 highlight without a note will be removed",1,true))
-- A PDF from a sharing link is annotated as any other book
p=fresh{reply="ok"}; store.account=nil; store.links={p={token="t",name="n"}}; local own_window=0; local dialog_={}
p.ui.highlight={showHighlightNoteOrDialog=function() own_window=own_window+1 end,removeFromHighlightDialog=function(_,id) return function() return {text=id} end end,addToHighlightDialog=function(_,id,f) dialog_[id]=f end}
p:addThreadOnTap(); p:addHighlightButton(); p:adaptHighlightMenu(); p.ui.highlight:showHighlightNoteOrDialog(1)
check("link: KOReader's note window", own_window==1 and #shown==0)
check("link: KOReader's buttons", dialog_["04_add_note"]().text=="04_add_note" and not dialog_["04_add_note"]().callback and dialog_["02_highlight"]().show_in_highlight_dialog_func() and not dialog_["02_overleaf_suggest"](p.ui.highlight).show_in_highlight_dialog_func())
table.insert(p.ui.annotation.annotations,plain()); p.readerSession=function() return {state={},compile=function() return {pdf_url="u",build="b"} end,download=function() return true end},"guest" end
p:download("p","n"); check("link: told about the places", last().kind=="confirm" and last().text:find("Your 2 highlights stay at their places",1,true))
opens(p); local all=#p.ui.annotation.annotations; last().ok_callback(); check("link: an update keeps all", #p.ui.annotation.annotations==all and all==2)
-- Add comment: a highlight only once there is text
p=fresh(); local made=0; local fake={ onClose=function() end, saveHighlight=function() made=made+1; p.ui.annotation.annotations[2]={text="w"}; return 2 end }
local function press(label,typed) p:addNote(fake,"Add comment"); local d=last(); d.typed=typed; for _,b in ipairs(d.buttons[1]) do if b.text==label then b.callback() end end end
press("Save"," \n"); check("empty comment: no highlight", made==0); press("Cancel","x"); check("cancelled: no highlight", made==0)
press("Save","hi"); check("comment saved", made==1 and p.ui.annotation.annotations[2].note=="hi")
-- Text that LaTeX made is said to be so while the comment is being written
p=fresh{reply="ok"}; fake.selected_text={page=1,pos0={x=1,y=1}}; local from="output.bbl"
p.hintFinder=function() return function() return {file=from,line=3} end end
local delayed; p.inSubprocess=function(_,action,done) delayed=function() done(action({})) end end
local FB0,open0=mods["ol/feedback"],mods["ol/feedback"].open; FB0.NOT_FOUND="nf"; local why0="nf"; FB0.open=function() return {close=function() end,source=function() return nil,why0 end} end
p:addNote(fake,"Add comment"); delayed(); check("reference list: said while writing", last().text:find("reference list",1,true) and not shown[#shown-1].is_closed)
from="main.tex"; p:addNote(fake,"Add comment"); delayed(); check("own text: nothing said", last().kind=="input")
from="output.bbl"; p:addNote(fake,"Add comment"); for _,b in ipairs(last().buttons[1]) do if b.text=="Cancel" then b.callback() end end; local before=#shown; delayed(); check("cancelled: nothing said", #shown==before)
why0=nil; p:addNote(fake,"Add comment"); delayed(); check("a title in the contents: nothing said", last().kind=="input"); FB0.open=open0; FB0.NOT_FOUND=nil
-- KOReader after 2026.07 has to be told the index to remove
p=fresh(); local asked; p.ui.bookmark={removeItem=function(_,_item,index) asked=index end}; p.ui.annotation.annotations={plain(),plain()}
p:notesOf("/x/a.pdf").remove(p.ui.annotation.annotations[2]); check("removes by index", asked==2)
asked=nil; p:notesOf("/x/a.pdf").remove(plain()); check("already gone", asked==nil and not p.removing)
-- Messages after updating the open PDF come from the new instance
p=fresh{reply="ok"}; p.ui.annotation.annotations={}; store.auto_comments=true; opens(p); local load_=mods["ol/comments"].load; mods["ol/comments"].load=function() return nil end
p:download("p","n",{asked=true}); check("says it after the reload", last().text:find("were not imported",1,true)); mods["ol/comments"].load=load_
local asked_on; reader.instance.overleaf.getComments=function(s) asked_on=s end; last().ok_callback(); check("tries again on the new instance", asked_on==reader.instance.overleaf and p.gone)
os.rename=real_rename; reader.instance={overleaf={currentProject=function() return "p" end,getComments=function() end}}
-- The first menu
p=fresh(); store.account=nil; p.ui.document=nil; check("connect menu, new user: "..names(p:connectMenuItems()), names(p:connectMenuItems())=="Connect from a computer or phone, Type a sharing link or login cookie, What are the two ways to connect?")
-- Reply and resolve
-- One's own messages are tapped to edit them.
local function canEdit(w) return w.text:match("<a href='(edit:%d+)'") end
local function tapEdit(w,n) local k=0; for uri in w.text:gmatch("<a href='([^']+)'") do k=k+1; if k==(n or 1) then local box=w.scroll_widget.htmlbox_widget; return box:onTapText(nil,{pos={x=900,y=k*10+3}}) end end end
local function button(w,text) for _,row in ipairs(w.buttons_table or w.buttons) do for _,b in ipairs(row) do if b.text==text then return b.callback end end end end
local function thread()
  local q=fresh{reply="ok"}; local list=q.ui.annotation.annotations
  list[2]={drawer="x",text="word",note="Someone: hi",page=1,overleaf_imported=true,overleaf_sent=1,overleaf_thread="t1"}
  q.ui.bookmark={removeItem=function(_,x) for i,y in ipairs(list) do if x==y then table.remove(list,i) end end end}
  q:showComments("p"); local m=last(); m.item_table[1].callback(); return q,list,m,last() end
local q,list,m,viewer=thread(); button(viewer,"Reply")(); local dialog=last(); dialog.typed="my text"
reply="offline"; button(dialog,"Send")(); check("failed reply keeps the text", not dialog.is_closed and not viewer.is_closed and last().text=="Could not send the reply: no answer")
reply="ok"; button(dialog,"Send")(); check("sent reply shown", dialog.is_closed and viewer.is_closed and last().kind=="viewer" and last().text:find("You.*my text"))
check("reply added on the PDF, not pending", list[2].note=="Someone: hi\nYou: my text" and #q:pendingNotes()==1)
q,list,m,viewer=thread(); button(viewer,"Resolve")(); local ask=last()
check("resolve asks first", ask.kind=="confirm" and #list==2)
reply="offline"; ask.ok_callback(); check("failed resolve changes nothing", #list==2 and #m.item_table==1 and not m.is_closed)
reply="ok"; ask.ok_callback(); check("resolved: gone from PDF and list", #list==1 and list[1].note=="n" and m.is_closed and last().text~="Resolved.")
-- Tapping an imported comment on the PDF
remote_threads={t1={messages={{content="hi"}}}}
q,list=thread(); table.remove(list,2); q.ui.document.getTextBoxes=function() return {} end
q.ui.annotation.addItem=function(a,x) table.insert(a.annotations,x) end; q:getComments("p")
local plain=0; q.ui.highlight={showHighlightNoteOrDialog=function() plain=plain+1 end}; q:addThreadOnTap()
q.ui.highlight:showHighlightNoteOrDialog(1); check("own unsent note: edit or delete", plain==0 and last().kind=="input" and last().input=="n" and button(last(),"Delete"))
q.ui.highlight:showHighlightNoteOrDialog(2); viewer=last(); check("imported comment: thread", plain==0 and viewer.kind=="viewer" and viewer.text:find("hi",1,true))
button(viewer,"Reply")(); dialog=last(); dialog.typed="answer"; button(dialog,"Send")()
remote_threads.t1.messages[2]={content="answer",user={first_name="Me"}}
check("reply from the PDF", list[2].note=="Someone: hi\nYou: answer" and #list[2].overleaf_messages==2 and #q:pendingNotes()==1)
q.ui.highlight:showHighlightNoteOrDialog(2); button(last(),"Resolve")(); last().ok_callback(); check("resolve from the PDF", #list==1)
list[2]={drawer="x",text="w",note="Old: x",overleaf_imported=true}; q.ui.highlight:showHighlightNoteOrDialog(2); check("imported by an older version: normal window", plain==1)
q.ui.highlight={}; q:addThreadOnTap(); check("missing function tolerated", next(q.ui.highlight)==nil)
-- Own comments: the thread, replies fetched behind it, and a window to edit
local function tapper(item)
  local q=fresh{reply="ok"}; q.ui.annotation.annotations={item}; local normal=0
  q.ui.highlight={showHighlightNoteOrDialog=function() normal=normal+1 end}; q:addThreadOnTap(); shown={}
  return q, function() q.ui.highlight:showHighlightNoteOrDialog(1) end, function() return normal end end
local own={drawer="x",text="w",note="my note",page=1,overleaf_sent=1,overleaf_sent_note="my note",overleaf_thread="T1"}
remote_threads={T1={messages={{content="my note",user={first_name="Me"}},{content="I agree",user={first_name="Ann"}}}}}
local tap,normal; q,tap,normal=tapper(own); later={}; tap()
check("own comment shown at once", #shown==1 and last().text:find("You.*my note"))
runLater(); check("then with the reply", #shown==2 and shown[1].is_closed and last().text:find("Ann.*I agree") and own.note=="my note" and #q:pendingNotes()==0)
tap(); check("nothing new: not shown again", #shown==3)
tapEdit(last()); check("own comment can be edited", normal()==0 and last().kind=="input" and last().input=="my note")
last().typed=""; button(last(),"Save")(); check("empty: unchanged", own.note=="my note")
tapEdit(shown[#shown-1]); last().typed="better"; button(last(),"Save")(); check("changed", own.note=="better" and own.overleaf_thread=="T1"); own.note="my note"; own.overleaf_sent_note="my note"
remote_threads.T1.messages[3]={content="more"}; later={}; tap(); button(last(),"Close")(); local count=#shown; runLater(); check("closed: stays closed", #shown==count and #own.overleaf_messages==3)
remote_threads.T1.resolved=true; tap(); check("resolved is said", last().text:find("was resolved",1,true) and not button(last(),"Resolve") and own.overleaf_resolved)
-- Deleting what is on Overleaf
local function deleted(...) local q=fresh{reply="ok"}; resolved_threads={}
  local tick,queue=ui.nextTick,{}; ui.nextTick=function(_,f) queue[#queue+1]=f end
  for _,i in ipairs{...} do q:onAnnotationsModified({i,nb_notes_added=-1,index_modified=-1}) end
  ui.nextTick=tick; for _,f in ipairs(queue) do f() end; return q end
deleted({drawer="x",text="w",note="n",overleaf_sent=1,overleaf_thread="T1",overleaf_doc="d1"}, {drawer="x",text="w",note="n",overleaf_sent=1,overleaf_thread="Told",overleaf_doc="docX"})
check("asked once for two", #shown==1 and shown[1].text:find("the 2 comments",1,true)); shown[1].ok_callback()
check("both resolved", table.concat(resolved_threads," ")=="d1/T1 docX/Told" and last().text~="Resolved.")
deleted({drawer="x",text="w",note="n"}); check("unsent note: no question", #shown==0)
online=false; deleted({drawer="x",text="w",note="n",overleaf_sent=1,overleaf_thread="T1"}); online=true; check("offline: only told", #shown==1 and shown[1].kind=="info")
deleted({drawer="x",text="w",overleaf_replacement="x",note="s",overleaf_sent=1}); check("sent edit: told", #shown==1 and shown[1].kind=="info")
q=fresh{reply="ok"}; local bare={drawer="x",text="w",overleaf_sent=1,overleaf_thread="T1",overleaf_sent_note="n"}; q:onAnnotationsModified({bare,nb_highlights_added=1,nb_notes_added=-1})
bare.note="new"; check("only the note deleted: asks, and a new note is new", last().kind=="confirm" and bare.overleaf_thread==nil and bare.overleaf_sent==nil)
q=fresh{reply="ok"}; q.ui.bookmark={removeItem=function(_,x) q:onAnnotationsModified({x,nb_notes_added=-1,index_modified=-1}) end}
q:notesOf("/x/a.pdf").remove({drawer="x",text="w",note="n",overleaf_sent=1,overleaf_thread="T1"}); check("removed by the plugin: no question", #shown==0)
-- Suggested edits: made, changed, sent
q=fresh{reply="ok"}; local notes=q.ui.annotation.annotations; notes[1]=nil
local hl={saveHighlight=function() notes[1]={drawer="x",text="old",page=1} return 1 end,onClose=function() end}
q:editSuggestion(hl,"old"); dialog=last(); dialog.typed="old"; button(dialog,"Save")(); check("unchanged: said, and stays open", not dialog.is_closed and #notes==0)
dialog.typed="new"; button(dialog,"Save")(); check("suggestion saved", dialog.is_closed and notes[1].overleaf_replacement=="new" and notes[1].note=="Suggested edit: new")
q.ui.highlight={showHighlightNoteOrDialog=function() error("normal window") end}; q:addThreadOnTap()
q.ui.highlight:showHighlightNoteOrDialog(1); dialog=last(); check("tap reopens it", dialog.kind=="input" and dialog.input=="new")
dialog.typed="newer"; button(dialog,"Save")(); check("changed", notes[1].overleaf_replacement=="newer" and notes[1].note=="Suggested edit: newer")
q:sendNotes("p"); check("suggestion sent", sent_edit[1]=="newer" and sent_edit[2]==nil and #q:pendingNotes()==0)
notes[1]={drawer="x",text="old",page=1,overleaf_replacement="",note="Suggested edit: delete this",overleaf_sent=1}; q.ui.highlight:showHighlightNoteOrDialog(1); check("sent edit can be read", last().kind=="viewer" and last().text:find("line-through'>old<",1,true) and #last().buttons_table[1]==1)
check("sent deletion", last().text:find("Delete this text",1,true))
notes[1].overleaf_replacement="old <b>"; q:showSentSuggestion(notes[1]); check("sent edit: old and new apart", last().text:find(">old<.*Suggested .*>old &lt;b&gt;<") and not last().text:find("underline"))
q:editSuggestion(hl,"old"); last().typed=""; button(last(),"Save")(); check("deletion", notes[1].overleaf_replacement=="" and notes[1].note=="Suggested edit: delete this")
-- An unsent note: changed or deleted in the same dialog
p=fresh(); local mine=p.ui.annotation.annotations[1]; p.ui.highlight={}; p:editNote(mine); last().typed="n2"; button(last(),"Save")(); check("unsent note changed", mine.note=="n2")
local gone; p.notesOf=function() return {remove=function(i) gone=i end} end; p:editNote(mine); button(last(),"Delete")(); check("asks before deleting", last().kind=="confirm" and not gone)
last().ok_callback(); check("unsent note deleted", gone==mine)
mine.overleaf_sent=1; p:editNote(mine); check("sent: no delete", not button(last(),"Delete"))
-- From the list: own comments can be edited too, on the PDF or not
p=fresh{reply="ok"}; store.account.email="me"; local written; local load0=mods["ol/comments"].load
mods["ol/comments"].load=function() return {{thread_id="a",doc_id="d",file="a.tex",line=1,quoted="q",thread={messages={{id="m1",content='[On: "q"]\nmine',user={email="me"}}}}},{thread_id="b",doc_id="d",file="a.tex",line=1,quoted="q",thread={messages={{content="theirs",user={email="ann"}}}}}} end
local remote='[On: "q"]\nmine'
p.accountSession=function() return {state={},whoAmI=function() end,threads=function() return {a={messages={remote and {id="m1",content=remote}}}} end,editMessage=function(_,_p,t,m,c) written=t..m..c return {} end} end
p.projectSession=function() return p:accountSession(),"account" end; p:showComments("p"); local list_=last(); list_.item_table[2].callback(); check("list: not theirs", not canEdit(last()))
list_.item_table[1].callback(); tapEdit(last()); check("list: own text", last().input=="mine"); last().typed="better"; button(last(),"Save")()
check("list: changed on Overleaf", written=='am1[On: "q"]\nbetter' and list_.item_table[1].text:find("better",1,true)); mods["ol/comments"].load=load0
-- Changed on Overleaf too: asked first, and the text stays in its window
remote="mine, longer"; written=nil; local said={thread_id="a",doc_id="d",quoted="q",thread={messages={{id="m1",content="mine",user={email="me"}}}}}
p:showThread("p",said,true); tapEdit(last()); local box_=last(); box_.typed="my"; button(box_,"Save")()
check("changed there too: not replaced", written==nil and not box_.is_closed and last().text:find("mine, longer",1,true))
button(box_,"Save")(); check("replaced when saved again", written=="am1my" and box_.is_closed)
remote=nil; written=nil; p:showThread("p",said,true); tapEdit(last()); box_=last(); box_.typed="x"; button(box_,"Save")(); check("deleted there: said, text kept", written==nil and not box_.is_closed and last().text:find("no longer on Overleaf",1,true))
local online_=p.runOnline; p.runOnline=function() end; button(box_,"Save")(); check("Wi-Fi declined: text kept", not box_.is_closed); p.runOnline=online_
-- A reply can be edited as well, and only one's own
p=fresh{reply="ok"}; store.account.email="me"; local changes={}
p.accountSession=function() return {state={},postMessage=function() return {} end,editMessage=function(_,_p,t,m,c) changes[#changes+1]=t..m..c return {} end,
  threads=function() return {a={messages={{id="m1",content="hi",user={email="ann"}},{id="m2",content="yo",user={email="me"}}}}} end} end
local talk={thread_id="a",doc_id="d",quoted="q",thread={messages={{id="m1",content="hi",user={email="ann"}}}}}
p:showThread("p",talk,true); check("nothing of one's own to edit", not canEdit(last()))
button(last(),"Reply")(); last().typed="yo"; button(last(),"Send")(); check("a new reply can be edited", canEdit(last())=="edit:2")
local seen=last(); tapEdit(seen); check("asks for the new text", last().kind=="input" and last().input=="yo" and not seen.is_closed)
last().typed="yes"; button(last(),"Save")(); check("reply changed", changes[1]=="am2yes" and seen.is_closed and last().text:find(">yes<",1,true))
check("a changed reply: same page", last().position==0.5)
-- Only the name line edits; elsewhere a tap turns the page
seen=last(); local box=seen.scroll_widget.htmlbox_widget; box.page_count=4; box.page_number=3; local before=#shown
check("a tap on the text does not edit", not box:onTapText(nil,{pos={x=9,y=28}}) and #shown==before)
tapEdit(seen); check("paged: the name line edits", last().kind=="input"); last().typed="yo"; button(last(),"Save")(); check("paged: same page", last().position==0.625)
button(last(),"Reply")(); last().typed="yo"; button(last(),"Send")(); check("after a reply: last page", last().position==1)
talk.resolved=true; p:showThread("p",talk,true); check("resolved: no editing", not canEdit(last())); talk.resolved=nil
p:showThread("p",talk,false); check("read only: no editing", not canEdit(last()))
talk.edit=false; talk.thread.messages[1].user={email="me"}; p:showThread("p",talk,true); check("a suggested edit is not edited as a comment", canEdit(last())=="edit:2")
check("in the Tools menu once", table.concat(mods["ui/elements/reader_menu_order"].tools," ")=="overleaf other")
-- Names, errors and empty lists
p=fresh(); store.account.email="me"; local meUser={email="me",first_name="Morten",last_name="H"}; local ann={email="ann",first_name="Ann",last_name="B"}
check("own name", p:authorName{user=meUser}=="You" and p:authorName{user=ann}=="Ann B" and p:authorName({user=ann},true)=="Ann")
p.projectSession=function() return {state={}},"account" end; p.loadComments=function() return {} end; p.ui.document.file="/x/a.pdf"
p:getComments("p"); check("nothing to import", last().text=="There are no open comments on this PDF.")
local W=require("ol/app/widgets"); check("network error in words", W.reason("network error: timeout")=="Overleaf did not answer" and W.reason("HTTP 500")=="HTTP 500")
p:reportFailure({state={},expired=false,whoAmI=function() end},"account","Could not send notes: %1","network error: timeout"); check("and what to do", last().text=="Could not send notes: Overleaf did not answer. Check the Wi-Fi and try again.")
p.loadComments=function() return {{},{}} end; local place={2,0}; p.placeComments=function() return place[1],place[2],place[3] or 0 end; shown={}
p:getComments("p"); check("imported: brief", #shown>=1 and last().kind=="brief" and last().text=="Imported 2 comments."); place={0,2}; p:getComments("p"); check("without a place: stays", last().kind~="brief" and last().text:find("^2 comments are on text that was not found")); place={0,1,3}; p:getComments("p"); check("deleted text is said", last().text:find("^3 comments are on text that has been deleted on Overleaf.\n\n1 comment is") and last().text:find("read them"))
-- Suggesting closes KOReader's menu first; removing one asks
local menu_={}; p.editSuggestion=function() end; local h3={highlight_dialog=menu_}; p.accountSession=function() end; p:suggestEdit(h3,"x"); check("highlight menu closed", h3.highlight_dialog==nil and menu_.is_closed)
p=fresh(); local removed_; p.notesOf=function() return {remove=function(i) removed_=i end} end; local sug={drawer="x",text="a",note="n",overleaf_replacement="b"}
p:editSuggestion(nil,"a",nil,nil,sug); button(last(),"Delete")(); check("asks before deleting a suggestion", last().kind=="confirm" and not removed_); last().ok_callback(); check("suggestion deleted", removed_==sug)
-- After an update: a clean PDF, or exactly what is open on Overleaf
local function person(e) return {email=e,first_name=e} end
local function update(auto, load)
  q=fresh{reply="ok"}; store.auto_comments=auto; notes=q.ui.annotation.annotations
  notes[1]={drawer="x",text="a",note="unsent",page=1}
  notes[2]={drawer="x",text="b",note="mine",page=1,overleaf_sent=1,overleaf_sent_note="mine",overleaf_thread="t2"}
  notes[3]={drawer="x",text="c",note="Ann: old",page=1,overleaf_imported=true,overleaf_sent=1,overleaf_thread="t3"}
  q.ui.bookmark={removeItem=function(_,x) for i,y in ipairs(notes) do if x==y then table.remove(notes,i) end end end}
  local placed,real,rename,original={},q.notesOf,os.rename,mods["ol/comments"].load
  q.notesOf=function(s,f,closed) if closed then return {annotations=placed,add=function(i) placed[#placed+1]=i end,remove=function() end,save=function() end} end return real(s,f) end
  mods["ol/comments"].load=load
  file_log={}; os.rename=function() file_log[#file_log+1]="rename" return true end; q.ui.reloadDocument=function(_,swap) swap() end
  reader.instance={overleaf=q}; q:download("p","n",{asked=true}); os.rename=rename; mods["ol/comments"].load=original
  return placed end
local placed=update(nil)
check("clean: only the unsent note stays", #placed==0 and #notes==1 and notes[1].note=="unsent" and last().text:find("not on this new PDF",1,true))
check("the old PDF's words are forgotten", table.concat(file_log," ")=="rename clear")
check("and is explained once", store.update_explained==true and last().timeout==nil)
placed=update(true,function() return {{thread_id="t2",doc_id="d",page=1,quoted="b",thread={messages={{content='[On: "b"]\nmine',user=person("e")},{content="ok",user=person("ann")}}}},
  {thread_id="t4",doc_id="d",page=1,quoted="d",thread={messages={{content="new",user=person("ann")}}}},{thread_id="t5",quoted="gone",thread={messages={{content="x"}}}}} end)
check("all from Overleaf", #notes==1 and #placed==2 and placed[1].note=="mine" and not placed[1].overleaf_imported and #placed[1].overleaf_messages==2 and placed[2].note=="ann: new" and placed[2].overleaf_imported)
q.ui.annotation.annotations=placed; check("nothing fetched is sent back", #q:pendingNotes()==0)
placed[1].note="changed"; check("own fetched comment can be edited", #q:pendingNotes()==1)
-- Tapping: own and fetched comments, on this PDF or from Overleaf, all open their thread
local edits=0; q.ui.highlight={showHighlightNoteOrDialog=function() edits=edits+1 end}; q:addThreadOnTap(); reply="offline"
placed[1].note="mine"; q.ui.highlight:showHighlightNoteOrDialog(1); check("own comment: thread, can be edited", last().kind=="viewer" and button(last(),"Reply") and canEdit(last()))
q.ui.highlight:showHighlightNoteOrDialog(2); check("someone else's: thread", last().kind=="viewer" and button(last(),"Reply") and not canEdit(last()) and edits==0)
placed=update(true,function() return nil,"no" end); check("failed fetch is said", #placed==0 and last().text:find("were not imported",1,true) and last().ok_text=="Try again")
-- The question after closing a PDF waits while another book is open
q=fresh{reply="ok"}; store.prompt={project_id="p",file="/x/a.pdf",closed=os.time()}; q.ui.document.file="/x/novel.epub"
q:offerToSendAfterClose(); check("not in another book", #shown==0 and store.prompt~=nil)
q.notesOf=function() return {annotations={{drawer="x",text="t",note="n"}}} end; q.ui.document=nil
q:offerToSendAfterClose(); check("asked in the file manager", #shown==1 and shown[1].kind=="confirm" and store.prompt==nil)
-- Account and links
q=fresh(); store.account.ended=true; local again; q.pair=function() again=true end; q:connectMenuItems()[1].callback()
check("ended login: connect first", last().kind=="buttons" and last().buttons[1][1].text=="Connect again"); last().buttons[1][1].callback(); check("connects", again and store.account~=nil)
q:connectMenuItems()[1].callback(); button(last(),"Remove from this device")(); check("removal asks", store.account~=nil and last().kind=="confirm"); last().ok_callback(); check("removed", store.account==nil)
q=fresh(); store.links={a={name="Zoo"},b={name="Ant"}}; q:showLinks(); check("links sorted", last().buttons[1][1].text=='Remove "Ant"'); last().buttons[1][1].callback(); check("link removal asks", store.links.b~=nil and last().kind=="confirm")
q=fresh{reply="offline"}; q:typeCredential(); dialog=last(); dialog.typed="x"; button(dialog,"Add")(); check("rejected text stays", not dialog.is_closed and last().text:find("did not accept",1,true))
q=fresh{reply="ok"}; store.account=nil; local opened; q.showProjects=function() opened=true end; q:typeCredential(); dialog=last(); dialog.typed="x"; button(dialog,"Add")(); check("connected: projects", dialog.is_closed and opened)
q=fresh{reply="ok"}; opened=nil; q.showProjects=function() opened=true end; q:typeCredential(); last().typed="x"; button(last(),"Add")(); check("new login: stays here", not opened)
-- A long-press on a single word
local function press(name,doc,text) local q=fresh(); if doc then q.ui.document.file=doc end
  local did; local h={is_word_selection=true,selected_text={text=text or "word"},onShowHighlightMenu=function() did="menu" end}
  h[name]=function(_,x) did="dictionary"..tostring(x) end; q.ui.highlight=h; q:addMenuOnWord(); h[name](h,1); return did,h end
local did,h=press("lookupDictWord"); check("word: menu in an Overleaf PDF", did=="menu" and h.is_word_selection==false)
check("word: older KOReader", press("lookup")=="menu")
check("word: other documents", press("lookupDictWord","/x/book.pdf")=="dictionary1")
check("word: scanned page", press("lookupDictWord",nil,"")=="dictionary1")
-- Links in Overleaf PDFs are not followed, unless wanted
q=fresh(); local followed=0; q.ui.link={onTap=function() followed=followed+1 return true end}; q:ignoreLinks()
check("link ignored", q.ui.link:onTap()==nil and followed==0); store.follow_links=true; check("link followed when wanted", q.ui.link:onTap()==true and followed==1)
store.follow_links=nil; q.ui.document.file="/x/book.pdf"; check("links in other books", q.ui.link:onTap()==true and followed==2)
-- Updates
local offered={version="9.0",tag="v9.0",notes="Faster."}
local installed; local Up=require("ol/updater"); Up.latest=function() return offered end; Up.install=function(_,r) installed=r.tag; return installed~="v0" or nil,"broken" end
p=fresh{reply="expired"}; store.account.ended=true; p:onNetworkConnected()
check("weekly check is silent", #shown==0 and p:availableUpdate()=="9.0" and store.account.ended==true)
items=p:menuItems(); check("update in the menu", items[#items].text:find("9.0",1,true)); offered={version="9.1",tag="v9.1",notes=""}
p:onNetworkConnected(); check("not again within a week", p:availableUpdate()=="9.0")
p=fresh(); store.account=nil; p:checkForUpdateQuietly(); check("works without an account", p:availableUpdate()=="9.1")
p=fresh(); store.check_updates=false; p:checkForUpdateQuietly(); check("can be turned off", store.update==nil)
p:checkForUpdate(); check("asks before installing", last().kind=="confirm" and installed==nil); last().ok_callback(); check("then installs", installed=="v9.1")
offered={version="0.1",tag="v0.1",notes=""}; p=fresh(); p:checkForUpdate(); check("newest already", last().text:find("newest version",1,true))
-- Nothing connected
p=fresh(); store.account=nil; local paired; p.pair=function() paired=true end; p:showProjects(); last().ok_callback(); check("offers to connect", paired)
-- SyncTeX: Overleaf is asked while it has the compile
p=fresh{reply="ok"}; store.projects.p.build="b1"; local asked,spot=nil,{page=1,pos0={x=1,y=1}}
local sync={ pdfToSource=function(_,_p,_pg,_h,_v,c) asked=c.build; return {file="a.tex",line=7} end }
check("place from Overleaf", p:hintFinder(sync,"p",store.projects.p)(spot).line==7 and asked=="b1")
-- With the PDF's own SyncTeX file, Overleaf is not asked
do local T=require("ol/synctex"); local open=T.open; T.open=function(path) return function() return {file=maps[path],line=3} end end
  p=fresh{reply="ok"}; p.ui.reloadDocument=function() end; p:download("p","n",{asked=true}); asked=nil
  check("place from the SyncTeX file", p:hintFinder(sync,"p",store.projects.p)(spot).file=="map" and asked==nil)
  check("not for notes from an older PDF", p:hintFinder(sync,"p",store.projects.p)({page=1,pos0={x=1,y=1},overleaf_build="b0"})==nil)
  maps={}; T.open=open end
-- Falling back to the PDF's own text says why
p=fresh(); pcall(p.suggestEdit, p, {}, "word")
check("suggest edit says login ended", last().kind=="input" and last().description:find("login has ended",1,true))
p=fresh(); online=false; pcall(p.suggestEdit, p, {}, "word"); online=true
check("suggest edit says no wifi", last().kind=="input" and last().description:find("Wi-Fi is off",1,true))
p=fresh{reply="offline"}; pcall(p.suggestEdit, p, {}, "word")
check("suggest edit gives other reason", last().kind=="input" and last().description:find("no channel",1,true))
-- Offline, the project list says so
p=fresh(); store.listing={{id="p",name="n",updated="old"}}; online=false; p:showProjects(); online=true
check("offline list says so", last().kind=="menu" and last().text:find("(offline)",1,true))
-- Choosing the main file
local connect=mods["ol/realtime"].connect
mods["ol/realtime"].connect=function() return {rootDocId=function() return "a" end,close=function() end,
  docs=function() return {{id="a",path="main.tex"},{id="b",path="other.tex"},{id="c",path="x.bib"}} end} end
local compiled, chosen
local function choosing(main_file,dont) p=fresh{reply="ok"}; store.projects.p.main_file=main_file; compiled=0
  if not dont then p.download=function(_,_id,_n,o) compiled=compiled+1; chosen=o.main_file end end; p:chooseMainFile("p"); return last().item_table end
local files=choosing(); check("main file listed once", #files==2 and files[1].text=="As on Overleaf (main.tex)" and files[2].text=="other.tex")
files[1].callback(); check("same main file: nothing", compiled==0)
files=choosing(); files[2].callback(); check("other main file: downloads", compiled==1 and chosen=="other.tex")
files=choosing("other.tex"); check("ticks the chosen one", files[2].mandatory=="✓" and not files[1].mandatory)
files[2].callback(); check("chosen again: nothing", compiled==0)
files[1].callback(); check("back to Overleaf's", compiled==1 and chosen==false)
files=choosing("main.tex"); check("chosen the same as Overleaf's", files[1].mandatory=="✓")
-- It counts only once there is a PDF of it
files=choosing(nil,true); files[2].callback(); check("asks about unsent notes first", last().kind=="buttons" and store.projects.p.main_file==nil)
press_stop=true; last().buttons[2][1].callback(); press_stop=nil; check("stopped: main file not changed", store.projects.p.main_file==nil)
files=choosing(nil,true); files[2].callback(); last().buttons[2][1].callback(); check("updated: main file changed", store.projects.p.main_file=="other.tex" and store.projects.p.build=="b2")
files=choosing("other.tex",true); files[1].callback(); last().buttons[2][1].callback(); check("updated: back to Overleaf's", store.projects.p.main_file==nil)
mods["ol/realtime"].connect=connect
-- A subprocess can change the message
p=fresh{reply="ok"}; local titles={}; local real=mods["ui/trapper"].dismissableRunInSubprocess
mods["ui/trapper"].dismissableRunInSubprocess=function(_,task,dialog) dialog.setTitle=function(_,t) titles[#titles+1]=t end
  local answer=task(); runLater(); return true,answer end
p:runOnline(function() later={}; p:runStoppable(p:accountSession(),"start",function(_,report) report("file 3 of 12") return {} end) end)
mods["ui/trapper"].dismissableRunInSubprocess=real; check("shows the count", #titles==1 and titles[1]=="file 3 of 12")
check("no file left behind", io.open("./overleaf.progress")==nil)
-- The first PDF of a project is never saved over another file
p=fresh(); store.download_dir="/books"; missing={["/books/Thesis.pdf"]=true}
check("own name when free", p:newFile("0123456789","Thesis")=="/books/Thesis.pdf")
store.projects.p.file="/books/Thesis.pdf"; check("not over another project", p:newFile("0123456789","Thesis")=="/books/Thesis 456789.pdf")
store.projects={}; missing={}; check("not over the user's file", p:newFile("0123456789","Thesis")=="/books/Thesis 456789.pdf")
-- A PDF that was moved in KOReader is still the project's
local function opened(file,noted) p=fresh(); p.ui.document.file=file; local kept={overleaf_project=noted}
  p.ui.doc_settings={readSetting=function(_,k) return kept[k] end,saveSetting=function(_,k,v) kept[k]=v end}; p:recognizeMovedFile(); return kept end
check("project noted with the PDF", opened("/x/a.pdf").overleaf_project=="p")
missing={["/x/a.pdf"]=true}; opened("/y/b.pdf","p"); check("moved PDF recognized", p:currentProject()=="p")
missing={}; opened("/y/b.pdf","p"); check("a copy is not", p:currentProject()==nil and store.projects.p.file=="/x/a.pdf")
opened("/y/b.pdf"); check("other books are not", p:currentProject()==nil)
-- The words around a note made on an older PDF are not those around it now
p=fresh(); local boxes={{x=0,y=0,w=1,h=1}}
p.ui.document.getTextBoxes=function() return {{{word="w",x0=0,y0=0,x1=1,y1=1},{word="next",x0=2,y0=0,x1=3,y1=1}}} end
local contextFor=p:contextFinder("/x/a.pdf","b2")
check("words around a note", contextFor({page=1,pboxes=boxes})~=nil); check("none for an older PDF", contextFor({page=1,pboxes=boxes,overleaf_build="b1"})==nil)
-- Nothing to edit: says so, instead of an editing window
p=fresh{reply="ok"}; local FB=mods["ol/feedback"]; local open=FB.open; FB.NOT_FOUND,FB.UNCLEAR,FB.NO_WORDS="nf","uc","nw"
local why; FB.open=function() return {close=function() end,source=function() return nil,why end} end
local closed=0; local hl={selected_text={},onClose=function() closed=closed+1 end}
why="nf"; p:suggestEdit(hl,"word"); check("not in the source", last().kind=="info" and last().text:find("not found in the project's LaTeX files",1,true) and closed==1)
why="uc"; p:suggestEdit(hl,"word"); check("unclear which words", last().kind=="confirm" and last().text:find("more than once",1,true) and last().ok_text=="Add comment")
last().ok_callback(); check("a comment instead", last().kind=="input" and last().title=="Add comment" and closed==1)
why="nw"; p:suggestEdit(hl,"word"); check("only its line is known", last().kind=="confirm" and last().text:find("nothing to edit",1,true)); last().cancel_callback(); check("or not", closed==2)
FB.open=open
-- What people write is not taken for HTML
p:showThread("p",{quoted="a passage",thread_id="t",thread={messages={{user={first_name="A <b>"},content="x < y & z\nnew line",timestamp=1000}}}},true)
check("text is escaped", last().text:find("x &lt; y &amp; z<br/>new line",1,true) and last().text:find("A &lt;b&gt;",1,true) and last().title=="“a passage”")
os.execute("rm -r "..own_dir); print(n.." checks, "..fails.." failed"); os.exit(fails==0 and 0 or 1)
