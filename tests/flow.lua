-- Drives main.lua with stubbed KOReader modules and a fake Session, to check
-- when the user is told about an ended login. Needs only a Lua interpreter:
--   luajit <repo>/tests/flow.lua <repo>
local repo = arg[1]
package.path = repo .. "/overleaf.koplugin/?.lua;" .. package.path
G_reader_settings = { readSetting=function() end }
local sent_context
local fork_fails, meanwhile, pipe
local shown, online, reply = {}, true, "expired"
local function any() local t = {}; return setmetatable(t, {__index=function() return function() end end}) end
local later -- when set, collects scheduled functions instead of running them
local function runLater() local list=later; later=nil; for _,f in ipairs(list) do f() end end
local function widget(kind) return { new=function(_, o) o.kind=kind; return o end } end
local gettext = setmetatable({ngettext=function(a,b,n) return n==1 and a or b end},{__call=function(_,s) return s end})
local ui = { show=function(_,w) shown[#shown+1]=w end, nextTick=function(_,f) f() end,
  scheduleIn=function(_,_t,f) if later then later[#later+1]=f else f() end end,
  close=function(_,w) w.is_closed=true; if w.onCloseWidget then w:onCloseWidget() end if w.dismiss_callback then w.dismiss_callback() end end, setDirty=function() end, forceRePaint=function() end }
local store
local registered = {}
local mods = {
 dispatcher={ registerAction=function(_,name,o) registered[name]=o end },
 gettext=gettext, ["ui/uimanager"]=ui, ["ui/widget/confirmbox"]=widget("confirm"), ["ui/widget/infomessage"]=widget("info"),  ["ui/widget/buttondialog"]=widget("buttons"),
 ["ui/network/manager"]={ isOnline=function() return online end, isConnected=function() return online end, runWhenOnline=function(_,f) f() end },
 ["ui/trapper"]={ wrap=function(_,f) coroutine.wrap(f)() end, info=function() return true end, clear=function() end, reset=function() end, setPausedText=function() end },
 ["ui/widget/container/widgetcontainer"]={ extend=function(_,o) o.__index=o; return o end },
 device={screen=any()}, ["ffi/util"]={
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
 ["ui/widget/textviewer"]=widget("viewer"),
 ["ui/widget/inputdialog"]={ new=function(_,o) o.kind="input"; o.onShowKeyboard=function() end; o.onCloseKeyboard=function() end; o.getInputText=function() return o.typed end; return o end }, datastorage={ getSettingsDir=function() return "." end },
 ["ol/pairing"]={ share=function(_,_t,_text,_f,remark) shown[#shown+1]={kind="share",text=remark} return true end },
 ["apps/filemanager/filemanagerutil"]={ abbreviate=function(x) return x end },
 ["libs/libkoreader-lfs"]={ attributes=function() return "file" end },
 util={ getSafeFilename=function(x) return x end, cleanupSelectedText=function(x) return x end, arrayContains=function(t,x) for _,v in ipairs(t) do if v==x then return true end end end },
 ["ol/client"]={ new=function(_,state)
   local s={state=state,changed=false}
   function s:whoAmI()
     if reply=="ok" then return {id=1,email="e"} end
     if reply=="renewed" then state.cookie="b"; return {id=1,email="e"} end
     if reply=="expired" then self.expired=true end
     return nil,"failed" end
   function s:listProjects() if reply=="ok" then return {{id="p",name="n",updated="new"}} end; return nil,"err" end
   function s:postMessage() if reply=="ok" then return {} end return nil,"no answer" end
   s.resolveThread=s.postMessage
   function s:requestJson() return nil,"offline" end
   function s:compile() if reply=="ok" then return {build="b2",pdf_url="u",size=1} end return nil,"no pdf" end
   function s:download() return true end
   function s:openSharedProject() return nil,"bad link" end
   return s end },
 ["ol/realtime"]={},
 ["ol/comments"]={ load=function() return {{thread_id="t1",quoted="word",page=1,thread={messages={{content="hi"}}}}} end,
   words=function() return {"word"} end, findOnPage=function() return {{x=1,y=1,w=1,h=1}},"word" end },
 ["ol/feedback"]={ open=function() if reply~="ok" then return nil,"no channel" end
   return { close=function() end, comment=function(_,_t,note,_h,context) sent_context=context; return {thread="T"..note,placement="exact"} end } end },
 ["ol/util"]={ parseIsoUtc=function(x) return x=="new" and 1e9 or 0 end, jsonEncode=function(t) return t end, jsonDecode=function(t) return t end, parseCredential=function() return {kind="cookie",value="new"} end },
}
table.insert(package.searchers or package.loaders, 1, function(n)
  if mods[n] then return function() return mods[n] end end
  if not n:match("^ol/") then return function() return any() end end
end)
local P = dofile(repo.."/overleaf.koplugin/main.lua")
local function fresh(opts)
  opts=opts or {}; shown={}; reply=opts.reply or "expired"
  store={ account={cookie="a",email="e"}, projects={p={file="/x/a.pdf",name="n"}}, auto_send=opts.auto }
  local settings={ readSetting=function(_,k) return store[k] end, saveSetting=function(_,k,v) store[k]=v end,
    delSetting=function(_,k) store[k]=nil end, flush=function() end }
  return setmetatable({ settings=settings, ui={ document={file="/x/a.pdf"}, annotation={annotations={{text="t",note="n",page=1}}}, handleEvent=function() end } }, P)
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
reply="ok"; p:addCredential("x"); check("reconnect clears", p:canSend() and not p.auto_send_paused)
p=fresh(); p:onNetworkConnected(); reply="ok"; p:onNetworkConnected(); check("recovery offers to send", store.account.ended==nil and #shown==1 and shown[1].text:find("Wi%-Fi is on"))
p=fresh(); p:onNetworkConnected(); reply="offline"; p:onNetworkConnected(); check("network error keeps state", store.account.ended==true and #shown==0)
p=fresh{auto=true,reply="offline"}; p:onAnnotationsModified({}); check("other autosend failures still shown", #shown==1 and shown[1].kind=="info")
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
runLater(); check("list refreshed in place", #shown==1 and menu.text=="Overleaf projects" and menu.item_table[1].mandatory=="changed")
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
check("menu: "..names(items), names(items)=="Projects, Update this PDF, Send notes to Overleaf, Export notes, Comments, Connect, Settings")
check("comments menu", names(items[5].sub_item_table)=="List comments, Import Overleaf comments to PDF")
p.downloadDir=function() return "x" end
check("main file in settings", names(items[7].sub_item_table_func()):find("Download folder, Main LaTeX file",1,true))
p.ui.document=nil; items=p:menuItems(); check("menu without PDF", names(items)=="Projects, Connect, Settings")
check("no main file without PDF", not names(items[3].sub_item_table_func()):find("Main LaTeX",1,true))
-- Gestures
p=fresh(); p:onDispatcherRegisterActions()
local calls={}; for _,m in ipairs{"showProjects","sendNotes","download","showComments","getComments","exportNotes"} do p[m]=function(_,id) calls[#calls+1]=m..":"..tostring(id) end end
for _,g in ipairs{"projects","send_notes","update_pdf","comments","get_comments","export_notes"} do
  local o=registered["overleaf_"..g]; check("gesture "..g, p["on"..o.event](p)==true and (o.general==true)==(g=="projects") and (o.reader==true)==(g~="projects")) end
check("gestures call", table.concat(calls," ")=="showProjects:nil sendNotes:p download:p showComments:p getComments:p exportNotes:p")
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
local kept,reloaded={text="t2",note="n2",page=1}; p.ui.annotation.annotations[2]=kept
p.ui.bookmark={removeItem=function(_,x) for i,y in ipairs(p.ui.annotation.annotations) do if x==y then table.remove(p.ui.annotation.annotations,i) end end end}
p.ui.reloadDocument=function() reloaded=true end
store.projects.p.build="b1"; p:download("p","n",true)
check("updated", reloaded and store.projects.p.build=="b2" and #p.ui.annotation.annotations==1 and kept.overleaf_build=="b1")
p=fresh{reply="offline"}; p:download("p","n",true); check("failed update reported", #shown==1 and shown[1].text=="Could not get the PDF: no pdf")
p=fresh{reply="ok"}; p.ui.document.getTextBoxes=function() return {} end
p.ui.annotation.addItem=function(a,x) table.insert(a.annotations,x) end; p:getComments("p")
check("comment imported", #p.ui.annotation.annotations==2 and p.ui.annotation.annotations[2].note=="Someone: hi" and #p:pendingNotes()==1)
p=fresh{reply="ok"}; p:showComments("p"); check("comments listed", last().kind=="menu" and #last().item_table==1)
-- Reply and resolve
local function button(w,text) for _,row in ipairs(w.buttons_table or w.buttons) do for _,b in ipairs(row) do if b.text==text then return b.callback end end end end
local function thread()
  local q=fresh{reply="ok"}; local list=q.ui.annotation.annotations
  list[2]={text="word",note="Someone: hi",page=1,overleaf_imported=true,overleaf_sent=1,overleaf_thread="t1"}
  q.ui.bookmark={removeItem=function(_,x) for i,y in ipairs(list) do if x==y then table.remove(list,i) end end end}
  q:showComments("p"); local m=last(); m.item_table[1].callback(); return q,list,m,last() end
local q,list,m,viewer=thread(); button(viewer,"Reply")(); local dialog=last(); dialog.typed="my text"
reply="offline"; button(dialog,"Send")(); check("failed reply keeps the text", not dialog.is_closed and not viewer.is_closed and last().text=="That did not work: no answer")
reply="ok"; button(dialog,"Send")(); check("sent reply shown", dialog.is_closed and viewer.is_closed and last().kind=="viewer" and last().text:find("You.*my text"))
check("reply added on the PDF, not pending", list[2].note=="Someone: hi\nYou: my text" and #q:pendingNotes()==1)
q,list,m,viewer=thread(); button(viewer,"Resolve")(); local ask=last()
check("resolve asks first", ask.kind=="confirm" and #list==2)
reply="offline"; ask.ok_callback(); check("failed resolve changes nothing", #list==2 and #m.item_table==1 and not m.is_closed)
reply="ok"; ask.ok_callback(); check("resolved: gone from PDF and list", #list==1 and list[1].note=="n" and m.is_closed and last().text=="Resolved.")
-- Tapping an imported comment on the PDF
q,list=thread(); table.remove(list,2); q.ui.document.getTextBoxes=function() return {} end
q.ui.annotation.addItem=function(a,x) table.insert(a.annotations,x) end; q:getComments("p")
local plain=0; q.ui.highlight={showHighlightNoteOrDialog=function() plain=plain+1 end}; q:addThreadOnTap()
q.ui.highlight:showHighlightNoteOrDialog(1); check("own note: normal window", plain==1)
q.ui.highlight:showHighlightNoteOrDialog(2); viewer=last(); check("imported comment: thread", plain==1 and viewer.kind=="viewer" and viewer.text:find("hi",1,true))
button(viewer,"Reply")(); dialog=last(); dialog.typed="answer"; button(dialog,"Send")()
check("reply from the PDF", list[2].note=="Someone: hi\nYou: answer" and #list[2].overleaf_messages==2 and #q:pendingNotes()==1)
q.ui.highlight:showHighlightNoteOrDialog(2); button(last(),"Resolve")(); last().ok_callback(); check("resolve from the PDF", #list==1)
list[2]={text="w",note="Old: x",overleaf_imported=true}; q.ui.highlight:showHighlightNoteOrDialog(2); check("imported by an older version: normal window", plain==2)
q.ui.highlight={}; q:addThreadOnTap(); check("missing function tolerated", next(q.ui.highlight)==nil)
-- Account and links
q=fresh(); store.account.ended=true; local again; q.pair=function() again=true end; q:connectMenuItems()[1].callback()
check("ended login: connect first", last().kind=="buttons" and last().buttons[1][1].text=="Connect again"); last().buttons[1][1].callback(); check("connects", again and store.account~=nil)
q:connectMenuItems()[1].callback(); button(last(),"Remove from this device")(); check("removal asks", store.account~=nil and last().kind=="confirm"); last().ok_callback(); check("removed", store.account==nil)
q=fresh(); store.links={a={name="Zoo"},b={name="Ant"}}; q:showLinks(); check("links sorted", last().buttons[1][1].text=='Remove "Ant"'); last().buttons[1][1].callback(); check("link removal asks", store.links.b~=nil and last().kind=="confirm")
q=fresh{reply="offline"}; q:typeCredential(); dialog=last(); dialog.typed="x"; button(dialog,"Add")(); check("rejected text stays", not dialog.is_closed and last().text:find("did not accept",1,true))
q=fresh{reply="ok"}; store.account=nil; local opened; q.showProjects=function() opened=true end; q:typeCredential(); dialog=last(); dialog.typed="x"; button(dialog,"Add")(); check("connected: projects", dialog.is_closed and opened)
q=fresh{reply="ok"}; opened=nil; q.showProjects=function() opened=true end; q:typeCredential(); last().typed="x"; button(last(),"Add")(); check("new login: stays here", not opened)
-- A long-press on a single word
local function press(name,setting,doc,text) local q=fresh(); store.menu_on_word=setting; if doc then q.ui.document.file=doc end
  local did; local h={is_word_selection=true,selected_text={text=text or "word"},onShowHighlightMenu=function() did="menu" end}
  h[name]=function(_,x) did="dictionary"..tostring(x) end; q.ui.highlight=h; q:addMenuOnWord(); h[name](h,1); return did,h end
local did,h=press("lookupDictWord"); check("word: menu in an Overleaf PDF", did=="menu" and h.is_word_selection==false)
check("word: older KOReader", press("lookup")=="menu")
check("word: turned off", press("lookupDictWord",false)=="dictionary1")
check("word: other documents", press("lookupDictWord",nil,"/x/book.pdf")=="dictionary1")
check("word: scanned page", press("lookupDictWord",nil,nil,"")=="dictionary1")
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
-- SyncTeX: compiles again only when asked to, and once
p=fresh{reply="ok"}; store.projects.p.build="b1"
local compiles, asked=0,0
local sync={ pdfToSource=function(_,_p,_pg,_h,_v,c) asked=asked+1; if c.build=="b1" then return nil,"gone",404 end return {file="a.tex",line=7} end,
  compile=function() compiles=compiles+1; return {build="b2"} end }
local hintFor=p:hintFinder(sync,"p",store.projects.p); local spot={page=1,pos0={x=1,y=1}}
local h1,h2=hintFor(spot),hintFor(spot)
check("discarded compile: no new one yet", h1.later and h2.later and compiles==0 and asked==1)
check("compiles when needed", h1.later().line==7 and h2.later().line==7 and compiles==1 and store.projects.p.sync.build=="b2")
check("then uses it", hintFor(spot).line==7 and compiles==1)
-- Falling back to the PDF's own text says why
p=fresh(); pcall(p.suggestEdit, p, {}, "word")
check("suggest edit says login ended", last().kind=="input" and last().description:find("login has ended",1,true))
p=fresh(); online=false; pcall(p.suggestEdit, p, {}, "word"); online=true
check("suggest edit says no wifi", last().kind=="input" and last().description:find("no Wi-Fi",1,true))
p=fresh{reply="offline"}; pcall(p.suggestEdit, p, {}, "word")
check("suggest edit gives other reason", last().kind=="input" and last().description:find("no channel",1,true))
local dir=os.tmpname(); os.remove(dir); os.execute("mkdir "..dir)
p=fresh(); store.projects.p.file=dir.."/a.pdf"; p.ui.document.file=dir.."/a.pdf"; p:exportNotes("p")
check("export says login ended", last().kind=="share" and last().text:find("login has ended",1,true))
online=false; p:exportNotes("p"); online=true
check("export says no wifi", last().kind=="share" and last().text:find("no Wi-Fi",1,true))
os.remove(dir.."/n - notes.txt"); os.remove(dir)
print(n.." checks, "..fails.." failed"); os.exit(fails==0 and 0 or 1)
