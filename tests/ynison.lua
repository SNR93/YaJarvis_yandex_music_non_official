-- Lua 5.4. Проверяем собранный плагин без сети, реального аккаунта и аудиоустройств.
local json = json or dofile("tests/codec.lua")

local function track(id) return { id = id, title = "T", durationMs = 210000, albums = { { id = "66" } } } end
local function fetch(url)
  local function ok(v) return { ok = true, status = 200, body = json.encode(v) } end
  if url:match("/download%-info") then
    return ok({ result = { { codec = "mp3", downloadInfoUrl = "https://audio.example.org/info" } } })
  elseif url:match("^https://audio%.example%.org/info") then
    return ok({ host = "audio.example.org", path = "/file", ts = "42", s = "sample" })
  elseif url:match("/users/44/playlists/42") then
    return ok({ result = { tracks = { track("10"), track("11"), track("12"), track("13"), track("14") } } })
  end
  local id = url:match("/tracks/(%d+)$")
  if id and id ~= "999" then return ok({ result = { track(id) } }) end
  return { ok = false, status = 404 }
end
local now, serial, gen, pos = 1700000000000, 0, 0, 0
local calls, closed, out, store, timers = {}, {}, {}, { access_token = "test-only" }, {}
jarvis = {
  json = json,
  fetch = fetch,
  md5 = function() return "dummy" end,
  now = function() return now end,
  random = math.random,
  normalize = function(s) return s end,
  norm = function(s) return s end,
  settings = {},
  urlencode = function(s) return s end,
  log = print,
  status = function() end,
  audio = {
    state = function() return { generation = gen, pos = pos, playing = true } end,
    play = function(url, opt)
      gen = gen + 1
      pos = opt.start_sec
      return { ok = true, generation = gen }
    end,
    stop = function() end,
  },
  timers = {
    every = function(t, f)
      timers[t] = f
      return t
    end,
    after = function() end,
    cancel = function(t) timers[t] = nil end,
  },
  store = { get = function(k) return store[k] end, set = function(k, v) store[k] = v end },
  ws = {
    open = function(url, h, cb)
      serial = serial + 1
      calls[serial] = { url = url, h = h.headers, cb = cb }
      return serial
    end,
    send = function(id, s, k)
      assert(id == serial and not closed[id])
      if k ~= "ping" then out[#out + 1] = json.decode(s) end
      return true
    end,
    close = function(id) closed[id] = true end,
  },
}

store.accounts_json = json.encode({
  { uid = "101", token = "test-only", label = "Первый" },
  { uid = "102", token = "test-second", label = "Второй" },
})
local plugin = dofile("main.lua")
plugin.init()
assert(not timers[650] and serial == 0)
local ws = jarvis.ws
jarvis.settings.ynison_enabled = true
jarvis.ws = nil
plugin.configure()
assert(not timers[650] and plugin.music({ op = "state" }).state.ynison.state == "unsupported")
assert(not plugin.music({ op = "play_id", args = { id = "40" } }).error)
assert(plugin.music({ op = "state" }).state.track.ID == "40")
assert(not plugin.music({ op = "stop" }).error)
gen = 0
jarvis.ws = ws
plugin.configure()
plugin.configure()
assert(plugin.page_render().fields.ynison_status.value:find("YaJarvis", 1, true))
local function tick()
  now = now + 650
  timers[650]()
end
local function evt(kind, m, sid)
  sid = sid or serial
  calls[sid].cb({ type = kind, id = sid, data = m and json.encode(m) })
end
local function get() return plugin.music({ op = "state" }).state end
tick()
assert(serial == 1 and calls[1].h.Authorization == "OAuth test-only")
evt("text", { host = "music.yandex.ru.unauthorized.example.org", redirectTicket = "test" })
assert(serial == 1 and closed[1] and get().ynison.state == "host")
now = now + 10000
tick()
evt("text", { host = "server.music.yandex.net:443", redirect_ticket = "test", session_id = "42" })
assert(closed[2] and serial == 3)
evt("open")
local hello = out[#out].updateFullState
assert(hello.device.capabilities.volumeGranularity == 0)
assert(hello.isCurrentlyActive == false and json.encode(hello.playerState.playerQueue.playableList) == "[]")
local id = hello.device.info.deviceId
local n = 0
local function frame(ids, idx, paused, position)
  n = n + 1
  local q = {
    entityType = "PLAYLIST",
    entityId = "44:42",
    playableList = {},
    currentPlayableIndex = idx - 1,
    version = { deviceId = "iphone", version = tostring(n), timestampMs = now },
  }
  for _, v in ipairs(ids) do
    q.playableList[#q.playableList + 1] = { playableId = v, playableType = "TRACK" }
  end
  return {
    devices = {
      { info = { deviceId = id } },
      { info = { deviceId = "i", type = "IOS" }, capabilities = { canBeRemoteController = true } },
    },
    activeDeviceIdOptional = id,
    timestampMs = now,
    playerState = {
      playerQueue = q,
      status = { version = q.version, paused = paused, progressMs = position or 0 },
    },
  }
end
local m = frame({ "11", "12", "13" }, 2, false)
evt("text", m)
evt("text", m)
assert(gen == 0 and get().ynison.state == "connected", "must not play at registration")
for _, mode in ipairs({ "station", "session", "auto" }) do
  local draft = plugin.page_render({ values = { wave_mode = mode } }).fields.wave_mode
  assert(draft.value == nil and draft.hint:find("следующем запуске", 1, true))
  jarvis.settings.wave_mode = mode
  plugin.configure()
  assert(serial == 3 and not closed[3] and get().ynison.state == "connected")
end
m = frame({ "11", "12", "13" }, 2, false, 4000)
evt("text", m)
assert(gen == 1 and get().track.ID == "12" and pos == 4 and get().ynison.metrics.loads == 1)
evt("text", m)
assert(gen == 1)
tick()
assert(get().ynison.metrics.phone_size == 5)
evt("text", frame({ "11", "12", "13" }, 2, true))
assert(get().paused)
evt("text", frame({ "11", "12", "13" }, 2, false))
assert(not get().paused)
evt("text", frame({ "11", "12", "13" }, 2, false, 30000))
assert(pos == 30)
evt("text", frame({ "11", "12", "13" }, 3, false))
assert(get().track.ID == "13")
evt("text", frame({ "11", "12", "13" }, 2, false))
assert(get().track.ID == "12")
evt("text", frame({ "11", "12", "13" }, 3, false))
assert(get().track.ID == "13")
assert(not plugin.music({ op = "next" }).error)
tick()
local published = out[#out].updatePlayerState.playerState
local q = published.playerQueue
assert(q.playableList[q.currentPlayableIndex + 1].playableId == "14")
evt("text", { activeDeviceIdOptional = id, playerState = published })
assert(get().ynison.metrics.ack)
local stale = frame({ "15" }, 1, false)
stale.timestampMs = now + 25000
evt("text", stale)
assert(get().track.ID == "14")
local bad = frame({ "11", "17" }, 2, false)
bad.playerState.playerQueue.shuffleOptional = { playableIndices = { 1, 1 } }
evt("text", bad)
assert(get().track.ID == "14")
evt("text", frame({ "999" }, 1, false))
assert(get().track.ID == "14")
evt("text", frame({ "18" }, 1, false))
assert(get().track.ID == "18")

-- При отключении даже запоздавшие события старого сокета не должны менять трек.
jarvis.settings.ynison_enabled = false
plugin.configure()
assert(closed[3] and not timers[650] and get().ynison == nil)
evt("text", frame({ "11" }, 1, false), 3)
assert(get().track.ID == "18")
jarvis.settings.ynison_enabled = true
jarvis.settings.ynison_name = "Гостиная"
plugin.configure()
tick()
evt("text", { host = "test.music.yandex.ru", redirectTicket = "ok" })
evt("open")
local info = out[#out].updateFullState.device.info
assert(info.deviceId == id and info.title == "Гостиная")
evt("error")
local attempts = serial
tick()
assert(serial == attempts)
now = now + 60000
tick()
assert(serial == attempts + 1)
-- Смена аккаунта завершает старое соединение. Поздний ответ с прежнего сокета игнорируется.
local previous = serial
plugin.panel_action({ action = "disconnect", step = "disconnect-account", value = "101" })
tick()
assert(closed[previous] and serial == previous + 1)
assert(calls[serial].h.Authorization == "OAuth test-second")
evt("text", { host = "test.music.yandex.ru", redirectTicket = "old" }, previous)
assert(serial == previous + 1)
evt("text", { host = "test.music.yandex.ru", redirectTicket = "new" })
evt("open")
evt("text", frame({ "15" }, 1, false))
assert(not get().active)
local ids = {}
for i = 1, 640 do
  ids[i] = tostring(i + 1000)
end
evt("text", frame(ids, 602, false))
assert(get().track.ID == "1602" and get().ynison.metrics.phone_size == 640)
local shuffled = frame({ "22", "23", "24" }, 3, false)
shuffled.playerState.playerQueue.shuffleOptional = { playableIndices = { 1, 2, 0 } }
evt("text", shuffled)
assert(get().track.ID == "24")
assert(not plugin.music({ op = "next" }).error and get().track.ID == "22")
print("Ynison OK")
dofile("tests/player_cases.lua")({
  plugin = plugin,
  event = evt,
  frame = frame,
  tick = tick,
  get = get,
  id = id,
  last = function() return out[#out] end,
  gen = function() return gen end,
  pos = function() return pos end,
  advance = function(delta, position)
    now = now + delta
    pos = position
  end,
  watch = function() timers[1500]() end,
})
-- Large incoming queue and boundaries of the WebSocket representation.
local large = {}
for i = 1, 2000 do
  large[i] = tostring(3000 + i)
end
evt("text", frame(large, 1800, false))
assert(get().track.ID == "4800")
local largeMsg = out[#out]
local exposed = largeMsg.updatePlayerState.playerState.playerQueue
assert(#exposed.playableList == 1536 and #json.encode(largeMsg) < 256 * 1024)
assert(exposed.playableList[exposed.currentPlayableIndex + 1].playableId == "4800")
local invalid = frame({ "22", "24" }, 1, false)
invalid.playerState.playerQueue.playableList[1].playableType = "VIDEO"
evt("text", invalid)
assert(get().track.ID == "4800")
local beforegen = gen
assert(not plugin.music({ op = "pause" }).error)
assert(not plugin.music({ op = "seek", args = { abs = true, delta = 26 } }).error)
assert(get().paused and get().pos == 26 and gen == beforegen)
assert(not plugin.music({ op = "resume" }).error and pos == 26)
print("Large list, unsupported media and paused seek OK")
local oldfetch = jarvis.fetch
local calls, fields = 0, {}
jarvis.settings.play_history = true
jarvis.date = function(ms)
  ms = ms or now
  return { offset = 180, iso = os.date("!%Y-%m-%dT%H:%M:%S", ms // 1000 + 10800) .. "+03:00" }
end
jarvis.fetch = function(url, req)
  if url:find("/plays?", 1, true) then
    calls = calls + 1
    local entry = json.decode(req.body).plays[1]
    assert(#entry.playId == 36 and entry.timestamp:sub(1, 19) == os.date("!%Y-%m-%dT%H:%M:%S", now // 1000))
    return { ok = false, status = 400 }
  end
  if url:find("/play-audio", 1, true) then
    fields[#fields + 1] = req.body
    return { ok = true, status = 200, body = json.encode({ result = "ok" }) }
  end
  return oldfetch(url, req)
end
plugin.music({ op = "play_id", args = { id = "321" } })
now = now + 4000
pos = 4
timers[1500]()
plugin.music({ op = "stop" })
timers[1500]()
timers[1500]()
timers[1500]()
assert(calls == 1 and #fields == 2 and fields[1]:find("track-id=321", 1, true))
assert(fields[2]:find("total-played-seconds=4", 1, true))
assert(get().play_history.http == 200 and get().play_history.sent == 6)
print("UTC, plays 400, single delivery and no duplicate events OK")
-- New and legacy radio snapshots from an iPhone. The first recommended
-- item is duplicated in playableList as a preview. It must play once.
jarvis.settings.wave_mode = "session"
jarvis.settings.play_history = false
plugin.configure()
local batches = 0
local old = oldfetch
jarvis.fetch = function(url, req)
  if url:find("/feedback", 1, true) then return { ok = true, status = 204 } end
  if url:find("/rotor/session/", 1, true) then
    batches = batches + 1
    local items = {}
    for i = 1, 5 do
      items[i] = { track = track(tostring(8000 + batches * 10 + i)) }
    end
    return { ok = true, status = 200, body = json.encode({
      result = { sequence = items, batchId = "fresh", radioSessionId = "fromServer" },
    }) }
  end
  return old(url, req)
end
local function radioFrame(first, second)
  local m = frame({ first, second }, 1, false)
  local q = m.playerState.playerQueue
  q.entityType, q.entityId = "RADIO", "user:onyourwave"
  return m, q
end
local radio1, w1 = radioFrame("500", "501")
w1.queue = {
  waveQueue = {
    entityOptions = { waveEntityOptional = { sessionId = "fromPhone", seeds = { "user:onyourwave" } } },
    recommendedPlayableList = { { playableId = "501" }, { playableId = "502" }, { playableId = "503" } },
  },
}
evt("text", radio1)
assert(get().wave and #get().next == 3 and get().next[2].ID == "502")
timers[1500]()
tick()
assert(batches == 1 and #get().next == 8)
local short, qshort = radioFrame("500", "501")
qshort.entityType, qshort.entityId = "VARIOUS", ""
evt("text", short)
assert(#get().next == 8, "phone preview trimmed wave")
for _, id in ipairs({ "501", "502", "503", "8011" }) do
  assert(not plugin.music({ op = "next" }).error and get().track.ID == id)
  tick()
end
local normal = frame({ "901", "902" }, 1, false)
evt("text", normal)
assert(not get().wave and get().track.ID == "901")
local legacy = radioFrame("504", "505")
evt("text", legacy)
timers[1500]()
tick()
assert(get().wave and #get().next > 2 and get().rotor.api == "session")
assert(plugin.command("включи мою волну"))
timers[1500]()
tick()
local keep = #get().next
local tiny, tq = radioFrame(get().track.ID, get().next[1].ID)
tq.entityType, tq.entityId = "VARIOUS", ""
evt("text", tiny)
assert(keep >= 4 and #get().next == keep)
print(
  "iPhone and local radio: two-item previews, separate recommendations, continuous next, legacy and normal playlist OK"
)
-- Мобильные клиенты получают свежую очередь без перезапуска трека.
local function mobile(kind, sid, device)
  return {
    info = { deviceId = device or "phone", type = kind },
    session = { id = sid },
    capabilities = { canBePlayer = true, canBeRemoteController = true },
  }
end
local function devices(...)
  evt("text", { activeDeviceIdOptional = id, devices = { { info = { deviceId = id } }, ... } })
end
local function step(n)
  for _ = 1, n do
    tick()
  end
end
local function metrics() return get().ynison.metrics end
local function check_join(name, kind, number)
  devices()
  step(5)
  local oldGen, start = gen, metrics()[name .. "_resyncs"]
  local function count() return metrics()[name .. "_resyncs"] - start end
  devices(mobile(kind, 2))
  tick()
  devices(mobile(number, 2))
  pos = 17
  tick()
  assert(count() == 1 and metrics()[name] == "remote")
  local refresh = out[#out]
  assert(refresh.activityInterceptionType == "DO_NOT_INTERCEPT_BY_DEFAULT" and refresh.playerActionTimestampMs == "0")
  local sync = refresh.updatePlayerState.playerState
  assert(tonumber(sync.status.progressMs) == 17000 and #sync.playerQueue.playableList >= keep + 1 and gen == oldGen)
  evt("text", { playerState = sync, activeDeviceIdOptional = id })
  assert(metrics().ack)
  for _ = 1, 6 do
    devices(mobile(kind, 2))
    tick()
  end
  assert(count() == 1)
  devices(mobile(number, 3))
  step(2)
  assert(count() == 2 and gen == oldGen)
  devices(mobile(kind, 4))
  devices()
  step(6)
  assert(count() == 2)
  devices(mobile(kind, 5))
  plugin.music({ op = "pause" })
  step(2)
  assert(count() == 2 and get().paused)
  plugin.music({ op = "resume" })
  tick()
  devices(mobile(kind, 6))
  evt("text", { activeDeviceIdOptional = "phone" })
  step(2)
  assert(count() == 2 and get().paused)
  plugin.music({ op = "resume" })
  tick()
  print(kind .. " first open, session replacement, ack, no repeats, pause and remote priority OK")
end
check_join("ios", "IOS", 3)
check_join("android", "ANDROID", 2)
local total = metrics().mobile_resyncs
devices(mobile("ANDROID_TV", 7, "tv"), mobile("ANDROID_WEAR", 8, "watch"), mobile(6, 9), mobile(8, 10))
step(6)
assert(metrics().mobile_resyncs == total and metrics().android == "absent")
devices(mobile("IOS", 11), mobile("ANDROID", 12, "second"))
step(2)
assert(metrics().mobile_resyncs == total + 1)
devices(mobile("IOS", 11), mobile("ANDROID", 13, "second"))
step(2)
assert(metrics().mobile_resyncs == total + 1)
step(4)
assert(metrics().mobile_resyncs == total + 2)
print("Mixed phones, delayed second join, Android TV and Wear exclusion OK")
