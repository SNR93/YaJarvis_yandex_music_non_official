-- Run from tests/ynison.lua, using the same offline session.
return function(api)
  local json = jarvis.json
  local event, frame, tick, get, plugin = api.event, api.frame, api.tick, api.get, api.plugin
  local function music(op, args)
    local result = plugin.music({ op = op, args = args })
    assert(not result.error, result.error)
    return result.state
  end
  local function put(m) event("text", m) end
  local function edit(list, idx, mode, shuffle)
    local m = frame(list, idx, false, api.pos() * 1000)
    local q = m.playerState.playerQueue
    q.options = { repeatMode = mode }
    if shuffle then q.shuffleOptional = { playableIndices = shuffle } end
    return m
  end
  local function title(id, name)
    return { info = { deviceId = id, title = name, type = "IOS" }, capabilities = {
      canBePlayer = true,
      canBeRemoteController = true,
    } }
  end
  put(frame({ "21", "22", "23" }, 2, false))
  local generation = api.gen()
  local edited = edit({ "23", "22", "25", "21" }, 2, "ALL")
  put(edited)
  put(edited)
  assert(get().next[1].ID == "25" and get().repeat_mode == "ALL" and generation == api.gen())
  put(edit({ "22", "21", "25" }, 1, "ONE", { 0, 2, 1 }))
  assert(get().shuffle and get().next[1].ID == "25" and generation == api.gen())
  local wire = api.last().updatePlayerState.playerState.playerQueue
  assert(wire.options.repeatMode == "ONE" and wire.shuffleOptional.playableIndices[2] == 2)
  assert(music("next").track.ID == "25")
  assert(music("next").track.ID == "21")
  assert(music("prev").track.ID == "25")
  assert(music("shuffle", { on = false }).shuffle == false)
  assert(music("repeat", { on = false }).repeat_mode == "NONE")
  put(frame({ "22", "27", "22", "26" }, 3, false))
  assert(get().next[1].ID == "26")
  put(edit({ "22", "27", "22", "77" }, 3, "NONE"))
  assert(music("next").track.ID == "77")
  assert(plugin.command("включи повтор очереди") and music("next").track.ID == "22")
  assert(plugin.command("выключи повтор"))
  local fetch = jarvis.fetch
  jarvis.fetch = function(url, opts)
    if url:find("/search?", 1, true) then
      return { ok = true, body = json.encode({ result = { tracks = {
        results = { { id = "55", title = "Test", durationMs = 120000 } },
      } } }) }
    end
    return fetch(url, opts)
  end
  assert(plugin.command("поставь следующим тест"))
  assert(get().next[1].ID == "55" and music("next").track.ID == "55")
  jarvis.fetch = fetch
  tick()
  local function transfer(kind, label, to, from)
    local devices = { title("phone", label), title("other", "Other"), title("tv", "Android TV") }
    devices[1].info.type = kind
    devices[2].info.type = kind
    devices[3].info.type = "ANDROID_TV"
    put({ devices = devices, activeDeviceIdOptional = api.id })
    assert(plugin.command("перенеси музыку на телефон"):find("Уточни"))
    assert(plugin.command(to):find("Уточни"))
    devices[2].isOffline = true
    put({ devices = devices, activeDeviceIdOptional = api.id })
    local before = get().track.ID
    assert(plugin.command(to):find("Запросил"))
    assert(api.last().updateActiveDevice.deviceIdOptional == "phone" and not get().paused)
    local other = frame({ "27", "23" }, 2, false, 8000)
    other.activeDeviceIdOptional, other.devices = "phone", devices
    put(other)
    assert(get().paused and get().track.ID == before)
    assert(plugin.command(from):find("Запросил"))
    assert(api.last().updateActiveDevice.deviceIdOptional == api.id)
    put({ devices = devices, activeDeviceIdOptional = api.id })
    assert(get().track.ID == "23" and api.pos() == 8)
  end
  transfer(
    "IOS",
    "iPhone",
    "перенеси музыку на айфон",
    "продолжи музыку с айфона"
  )
  transfer(
    "ANDROID",
    "Pixel",
    "перенеси музыку на андроид",
    "продолжи музыку с андроида"
  )
  transfer(
    2,
    "Galaxy",
    "перенеси музыку на телефон",
    "продолжи музыку с телефона"
  )
  print("Queue, repeat, shuffle, insert, handoff OK")

  local reports = {}
  jarvis.date = function() return { iso = "2026-12-31T02:23:00+03:00" } end
  local fail = true
  jarvis.fetch = function(url, opts)
    if url:find("/plays?", 1, true) then
      if fail then
        fail = false
        return { ok = false, status = 503 }
      end
      assert(opts.headers.Authorization == "OAuth test-second")
      for _, t in ipairs(json.decode(opts.body).plays) do
        reports[#reports + 1] = t
      end
      return { ok = true, status = 204 }
    end
    return fetch(url, opts)
  end
  music("play_id", { id = "33" })
  api.advance(5000, 5)
  api.watch()
  assert(#reports == 0)
  music("pause")
  api.advance(30000, 5)
  api.watch()
  assert(#reports == 1 and reports[1].totalPlayedSeconds == 0)
  music("resume")
  api.advance(3000, 8)
  music("seek", { abs = true, delta = 75 })
  api.advance(2000, 77)
  music("stop")
  api.watch()
  assert(#reports == 2 and reports[2].playId == reports[1].playId)
  assert(reports[2].totalPlayedSeconds == 10 and reports[2].pause and reports[2].seek)
  music("play_id", { id = "34" })
  music("repeat", { on = true })
  api.advance(210000, 210)
  local state = jarvis.audio.state
  jarvis.audio.state = function() return { ended = true, pos = 210, generation = api.gen() } end
  generation = api.gen()
  api.watch()
  jarvis.audio.state = state
  api.watch()
  assert(api.gen() == generation + 1 and get().track.ID == "34")
  assert(reports[#reports].changeReason == "finish")
  jarvis.settings.play_history = false
  plugin.configure()
  api.advance(3000, 3)
  api.watch()
  music("stop")
  api.watch()
  assert(#reports == 4)
  print("Reports, retry, pause, seek, finish, repeat one, opt-out OK")
end
