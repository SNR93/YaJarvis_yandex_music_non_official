local json = json or dofile("tests/codec.lua")
local now, pos = 1700000000000, 70
local store, events, requests, played, responses = {}, {}, {}, {}, {}
local function track(id) return { id = tostring(id), title = "T", durationMs = 120000 } end
local function supply(sid, bid, first, last)
  local r = { radioSessionId = sid, batchId = bid, sequence = {} }
  for n = first, last do
    r.sequence[#r.sequence + 1] = { track = track(n) }
  end
  responses[#responses + 1] = r
end
local function fail() responses[#responses + 1] = false end
local broken = false
local function fetch(url, opts)
  local data = opts.body and json.decode(opts.body) or {}
  if url:find("/feedback", 1, true) then
    if broken then error("timeout") end
    events[#events + 1] = { url = url, event = data.event or data, batch = data.batchId }
    return { ok = true, status = 204, body = "" }
  end
  requests[#requests + 1] = { url = url, payload = data, owner = opts.headers.Authorization }
  local r = table.remove(responses, 1)
  if not r then return { ok = false, status = 503 } end
  return { ok = true, status = 200, body = json.encode({ result = r }) }
end
jarvis = {
  json = json,
  fetch = fetch,
  urlencode = function(id) return id end,
  now = function() return now end,
  store = {
    get = function(k)
      if k == "access_token" then return "dummy" end
      return store[k]
    end,
    set = function(k, v) store[k] = v end,
  },
  audio = {
    play = function()
      played[#played + 1] = true
      return { ok = true, generation = #played }
    end,
    state = function() return { ended = true, pos = pos, generation = #played } end,
  },
}
local f = assert(io.open("main.lua"))
local text = f:read("a")
f:close()
local prefix = assert(text:match("^(.*)\nreturn {%s*%-%- Обновляемые сведения"))
local function run(code)
  events, requests, played, responses, store, broken, pos = {}, {}, {}, {}, {}, false, 70
  local env = setmetatable({
    track = track,
    supply = supply,
    fail = fail,
    requests = requests,
    events = events,
    played = played,
    tick = function(ms) now = now + ms end,
    zero = function() pos = 0 end,
    disconnect = function() broken = true end,
  }, { __index = _G })
  assert(
    load(
      prefix .. "\nresolve_stream_url=function() return 'dummy' end\nplaylist_track_by_id=track\n" .. code,
      "rotor",
      "t",
      env
    )
  )()
end
run([[
supply("s1","b1",1,6)
assert(start_my_wave())
assert(requests[1].url:match("session/new$") and requests[1].payload.seeds[1]=="user:onyourwave")
assert(rotor.stats.events==2 and #playback_queue==6)
request_access_token="other"
supply("s1","b2",3,24)
rotor.fill(playback_queue)
assert(requests[2].owner=="OAuth dummy")
request_access_token=nil
assert(#playback_queue==11 and playback_queue[11].ID=="11")
assert(table.concat(requests[2].payload.queue,",")=="1,2,3,4,5,6")
rotor.fill(playback_queue)
assert(#requests==2)
assert(advance_wave_or_queue(true))
assert(events[3].event.type=="skip" and events[3].event.totalPlayedSeconds==70)
zero()
for n=3,11 do assert(advance_wave_or_queue(false) and current_track.ID==tostring(n)) end
assert(events[5].event.type=="trackFinished" and events[5].event.totalPlayedSeconds==120)
assert(events[13].batch=="b1" and events[14].batch=="b2")
assert(#events==22 and rotor.stats.failed==0)
-- Background errors must not switch sessions, even when requests are repeated.
fail()
rotor.fill(playback_queue)
rotor.fill(playback_queue)
assert(#requests==3 and rotor.sid=="s1")
fail()
supply("s2","b3",1,15)
assert(advance_wave_or_queue(true))
assert(current_track.ID=="12" and rotor.sid=="s2")
assert(events[23].url:find("s1/feedback") and events[23].batch=="b2")
assert(events[24].event.type=="radioStarted" and events[24].url:find("s2/feedback"))
assert(events[25].batch=="b3")
reset_playback()
assert(not rotor.sid and not rotor.owner)
load_wave_filters()
assert(wave_seen_ids["1"] and wave_seen_ids["12"])
tick(86400001)
prune_wave_history(jarvis.now())
assert(not wave_seen_ids["1"])
]])
run([[
supply("first","a",1,1)
assert(start_my_wave())
supply("first","b",1,1)
fail()
supply(nil,"legacy",1,3)
assert(advance_wave_or_queue(false))
assert(current_track.ID=="2" and not rotor.sid and rotor.stats.api=="station")
assert(events[#events].url:find("station/user:onyourwave/feedback?batch-id=legacy",1,true))
disconnect()
assert(advance_wave_or_queue(true))
assert(rotor.stats.failed==2 and current_track.ID=="3")
]])
run([[
fail()
supply(nil,"legacy",1,2)
assert(start_my_wave())
assert(not rotor.sid and rotor.stats.api=="station")
assert(advance_wave_or_queue(false))
for i=1,4 do supply("same","dup",1,2) end
assert(not advance_wave_or_queue(true))
assert(#played==2 and #requests==6)
]])
run([[
for k=1,30 do supply("long","b"..k,(k-1)*10+1,k*10) end
assert(start_my_wave())
for n=2,300 do
  assert(advance_wave_or_queue(n%2==0))
  assert(current_track.ID==tostring(n) and #playback_queue<=11)
end
assert(#requests==30 and #requests[30].payload.queue==20 and #events==600)
assert(#rotor.recent==20 and #wave_seen_order==300)
]])
run([[
supply("old","A",1,2)
assert(start_my_wave())
assert(advance_wave_or_queue(false))
supply("next","B",1,2)
supply("next","C",1,20)
assert(start_my_wave())
assert(current_track.ID=="3" and #playback_queue==11)
assert(requests[3].url:match("next/tracks$") and table.concat(requests[3].payload.queue,",")=="1,2")
assert(events[#events].batch=="C" and rotor.stats.api=="session")
assert(rotor.stats.events==2)
]])
print("Rotor OK: prefetch, owner, feedback, session recovery, fallback, 24h filter, 300 tracks")
run([[
jarvis.settings={wave_mode="station"}
supply(nil,"s",1,65)
assert(start_my_wave())
assert(rotor.stats.mode=="station" and rotor.stats.api=="station" and #playback_queue==51)
assert(rotor.hint("session"):find("Сейчас работает Station",1,true))
-- A draft or a saved setting must not move pending feedback to another API.
jarvis.settings.wave_mode="session"
assert(advance_wave_or_queue(true))
supply(nil,"s2",50,55)
rotor.fill(playback_queue)
assert(#playback_queue==51 and playback_queue[51].ID=="52" and rotor.mode=="station")
for _,group in ipairs({requests, events}) do
  for _,e in ipairs(group) do assert(e.url:find("/station/",1,true)) end
end
supply("session1","t",1,23)
assert(start_my_wave())
assert(current_track.ID=="3" and #playback_queue==11 and rotor.mode=="session")
assert(rotor.hint("auto"):find("Сейчас работает Rotor Session",1,true))
assert(events[#events].url:find("/session/session1/",1,true))
assert(#rotor.preview()==11 and #requests==3)
]])
run([[
jarvis.settings={wave_mode="session"}
supply("one","x",1,1)
assert(start_my_wave())
fail()
supply("two","y",2,2)
assert(advance_wave_or_queue(false) and rotor.sid=="two")
fail()
fail()
assert(not advance_wave_or_queue(false))
for _,group in ipairs({requests, events}) do
  for _,e in ipairs(group) do assert(e.url:find("/session/",1,true)) end
end
assert(#requests==5)
]])
run([[
jarvis.settings={wave_mode="session"}
fail()
fail()
assert(not start_my_wave() and #requests==2 and #events==0)
assert(not requests[2].url:find("/station/",1,true))
jarvis.settings.wave_mode="station"
fail()
assert(not start_my_wave() and requests[3].url:find("/station/",1,true))
jarvis.settings.wave_mode="auto"
fail()
supply(nil,"fallback",4,17)
assert(start_my_wave() and rotor.mode=="auto" and rotor.stats.api=="station" and #playback_queue==11)
assert(rotor.preference()=="auto")
jarvis.settings.wave_mode="unknown"
assert(rotor.preference()=="auto")
]])
run([[
jarvis.settings={wave_mode="session"}
supply("preview","dummy",1,4)
assert(#rotor.preview()==4 and #events==0 and not rotor.sid and not wave_mode)
assert(requests[1].url:match("session/new$"))
jarvis.settings.wave_mode="station"
supply(nil,"other",1,4)
assert(#rotor.preview()==4 and requests[2].url:find("/station/",1,true))
]])
print("Modes OK: strict API isolation, retry, next launch, preview, fallback and queue limits")
run([[
jarvis.settings={wave_mode="station"}
supply(nil,"s",100,110)
assert(start_my_wave(nil,"genre:rock"))
assert(requests[1].url:find("/station/genre:rock/tracks",1,true))
assert(events[1].url:find("genre:rock/feedback",1,true))
local old=playback_queue
fail()
assert(not start_my_wave(nil,"artist:17"))
assert(wave_mode and rotor.seed=="genre:rock" and playback_queue==old)
jarvis.settings.wave_mode="session"
supply("ss","b",121,132)
assert(start_my_wave(nil,"track:21"))
assert(requests[#requests].payload.seeds[1]=="track:21")
supply("ss2","bb",133,139)
assert(start_my_wave(nil,"artist:8"))
assert(requests[#requests].payload.seeds[1]=="artist:8")
assert(controls.parse("включи волну по этому треку")=="track")
assert(controls.parse("включи волну по исполнителю кино")=="artist")
assert(controls.parse("включи волну в стиле рок")=="genre")
assert(controls.parse("включи мою волну для алисы")==nil)
]])
print("Wave seed routing, rollback and phrases OK")
