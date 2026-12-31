-- Синхронизация с приложением Яндекс Музыки. Источник аудио выбирает SNR93.
ynison = (function()
  local APP_VERSION = "1.4.11"
  local session =
    { state = "idle", retry = 0, failures = 0, applied = 0, skipped = 0, frames = 0, updates = 0, loads = 0 }
  local now, json = jarvis.now, jarvis.json

  local function str(x) return (type(x) == "string" or type(x) == "number") and tostring(x) or "" end

  local function obj(t) return type(t) == "table" and t or {} end

  local function num(x) return tonumber(str(x)) or 0 end

  local function digits(x) return #x <= 22 and x:match("^%d+$") ~= nil end

  local function hex(n)
    local s = ""
    for _ = 1, n do
      s = s .. string.format("%04x", jarvis.random(0, 65535))
    end
    return s
  end

  local function uuid()
    return hex(2)
      .. "-"
      .. hex(1)
      .. "-4"
      .. hex(1):sub(2)
      .. "-"
      .. string.format("%x", jarvis.random(8, 11))
      .. hex(1):sub(2)
      .. "-"
      .. hex(3)
  end

  local function title()
    local name = trim(jarvis.settings.ynison_name)
    return name ~= "" and #name <= 96 and name or "YaJarvis"
  end

  local function account()
    if current_track and playback_access_token then
      for _, a in ipairs(account_sessions) do
        if a.token == playback_access_token then return a.token end
      end
      return nil
    end
    return account_sessions[1] and account_sessions[1].token
  end

  local function enabled() return jarvis.settings.ynison_enabled == true end

  -- Перенаправление приходит от сервера. Проверяем адрес до отправки OAuth-заголовка.
  local function valid_host(host)
    if type(host) ~= "string" or #host > 253 then return false end
    host = host:gsub(":443$", "")
    if not (host:match("%.music%.yandex%.ru$") or host:match("%.music%.yandex%.net$")) then return false end
    if host:sub(1, 1) == "." or host:find("..", 1, true) then return false end
    for part in host:gmatch("[^.]+") do
      if #part > 63 or not part:match("^[a-zA-Z0-9%-]+$") then return false end
    end
    return true
  end

  local function snapshot()
    if not current_track then return { track = "", paused = true, pos = 0, dur = 0, generation = 0 } end
    local audio = not is_paused and jarvis.audio.state()
    if audio and not audio_generation_matches(audio) then
      return { track = "", paused = true, pos = 0, dur = 0, generation = 0 }
    end
    local pos = is_paused and paused_position or audio.pos
    local phone = not wave_mode and session.phone_queue == playback_queue
    local prev = playback_history[#playback_history] or (phone and playback_queue[playback_index - 1])
    local data = {
      track = str(current_track.ID),
      album = str(current_track.AlbumId),
      prev = str(prev and prev.ID),
      paused = is_paused,
      generation = active_generation,
      pos = math.floor(math.max(0, num(pos)) * 1000),
      dur = math.floor(math.max(0, num(current_track.Duration)) * 1000),
      kind = phone and session.kind or nil,
      entity = phone and session.entity or nil,
      items = {},
      albums = {},
    }
    if prev then data.albums[data.prev] = str(prev.AlbumId) end
    for i = playback_index + 1, math.min(playback_index + (wave_mode and 128 or 10), #playback_queue) do
      local item = playback_queue[i]
      local id = str(item.ID)
      if digits(id) and id ~= data.track and (not wave_mode or item.ManualNext or not wave_seen_ids[id]) then
        data.items[#data.items + 1] = id
        data.albums[id] = str(item.AlbumId)
      end
    end
    data.repeatMode = order.mode
    -- Вписываемся в лимит WebSocket ядра 256 КиБ. В памяти плеера сохраняем хвост.
    if not wave_mode and playback_queue[playback_index] and str(playback_queue[playback_index].ID) == data.track then
      local first = math.min(math.max(1, playback_index - 128), math.max(1, #playback_queue - 1535))
      local last = math.min(#playback_queue, first + 1535)
      local seq = order.seq()
      data.list, data.index, data.start = {}, playback_index - first, first
      for i = first, last do
        local entry = playback_queue[i]
        local id = str(entry.ID)
        if not digits(id) then
          data.list = nil
          break
        end
        data.list[#data.list + 1] = id
        data.albums[id] = str(entry.AlbumId)
      end
      if data.list then
        if seq then
          data.shuffle = {}
          for _, i in ipairs(seq) do
            if i >= first and i <= last then data.shuffle[#data.shuffle + 1] = i - first end
          end
        end
        data.key = table.concat(
          {
            data.kind or "",
            data.entity or "",
            data.index,
            order.mode,
            table.concat(data.list, ","),
            table.concat(data.shuffle or {}, ","),
          },
          "/"
        )
        return data
      end
    end
    data.key = table.concat(
      { data.kind or "", data.entity or "", order.mode, data.prev, data.track, table.concat(data.items, ",") },
      "/"
    )
    return data
  end

  -- Передаём только идентификаторы очереди и позицию, без ссылок на потоки.
  local function state(player)
    local from = ({ PLAYLIST = "user-playlist", ALBUM = "user-album", VARIOUS = "user-track" })[player.kind]
      or (player.list and "user-track" or "user-onyourwave")
    local list = empty_array()

    local function add(id, album)
      local t = { playableId = id, playableType = "TRACK", from = from }
      if digits(album or "") then t.albumIdOptional = album end
      list[#list + 1] = t
    end
    local idx = -1
    if player.list then
      for _, id in ipairs(player.list) do
        add(id, player.albums[id])
      end
      idx = player.index
    elseif player.track ~= "" then
      for _, id in ipairs(player.past or {}) do
        add(id)
      end
      if digits(player.prev) and player.prev ~= player.track then add(player.prev, player.albums[player.prev]) end
      idx = #list
      add(player.track, player.album)
      for _, id in ipairs(player.items) do
        add(id, player.albums[id])
      end
    end
    local v = { deviceId = session.id, version = "0", timestampMs = "0" }
    if idx >= 0 then
      v.version = tostring(jarvis.random(1, 999999999999999999))
      v.timestampMs = tostring(now())
    end
    return {
      playerQueue = {
        entityType = player.kind or "VARIOUS",
        entityId = player.entity or "",
        fromOptional = from,
        entityContext = "BASED_ON_ENTITY_BY_DEFAULT",
        currentPlayableIndex = idx,
        playableList = list,
        options = { repeatMode = player.repeatMode or "NONE" },
        shuffleOptional = player.shuffle and { playableIndices = player.shuffle } or nil,
        version = v,
      },
      status = {
        progressMs = tostring(math.min(player.pos, player.dur)),
        durationMs = tostring(player.dur),
        paused = player.paused,
        playbackSpeed = 1.0,
        version = v,
      },
    }
  end

  local function send(op, data, action, claim)
    local msg = {
      [op] = data,
      rid = uuid(),
      playerActionTimestampMs = action and tostring(now()) or "0",
      activityInterceptionType = claim and "INTERCEPT_IF_NO_ONE_ACTIVE" or "DO_NOT_INTERCEPT_BY_DEFAULT",
    }
    assert(jarvis.ws.send(session.socket, json.encode(msg)))
  end

  -- Громкость имеет собственную версию. Не меняем ни очередь, ни активный плеер.
  local function volumeEnabled()
    return jarvis.settings.ynison_volume ~= false
      and type(jarvis.audio.speaker_volume) == "function"
      and type(jarvis.audio.sync_volume) == "function"
  end

  local function readVolume()
    if not volumeEnabled() then return end
    local ok, pct, steps = pcall(jarvis.audio.speaker_volume)
    if ok and type(pct) == "number" and pct >= 0 and pct <= 100 and (steps == 10 or steps == 20) then
      return pct, steps
    end
  end

  local function volumeInfo(v)
    v.localAt = now()
    return {
      volume = v.pct / 100,
      version = {
        deviceId = session.id,
        version = tostring(jarvis.random(1, 999999999999999999)),
        timestampMs = tostring(v.localAt),
      },
    }
  end

  local function registerVolume()
    local pct, steps = readVolume()
    local v = {
      enabled = volumeEnabled(),
      pct = pct,
      steps = steps or 0,
      recent = {},
      versions = {},
      started = now(),
      check = now() + 1000,
      sent = 0,
      received = 0,
    }
    session.volume = v
    if pct then
      if jarvis.log then jarvis.log("[SNR93 volume] ready steps=" .. steps .. " level=" .. pct) end
      return steps, volumeInfo(v)
    end
    -- На старом ядре или при неизвестном уровне пульт не предлагаем.
    return 0, { volume = 0 }
  end

  local function reportVolume(v, pct)
    v.pct, v.ack = pct, false
    send("updateVolumeInfo", { deviceId = session.id, volumeInfo = volumeInfo(v) }, true, false)
    v.sent = v.sent + 1
    if v.sent <= 3 and jarvis.log then jarvis.log("[SNR93 volume] sent level=" .. pct) end
  end

  local function receiveVolume(m, first, who)
    local v = session.volume
    if not v or not v.pct or not volumeEnabled() then return end
    local device
    for _, d in ipairs(obj(m.devices)) do
      if obj(obj(d).info).deviceId == session.id then
        device = d
        break
      end
    end
    if not device or device.isOffline then return end
    local info = obj(device.volumeInfo)
    local ver = obj(info.version)
    local origin, rev, ts = str(ver.deviceId), str(ver.version), num(ver.timestampMs)
    local value = info.volume
    if value == nil then value = device.volume end
    -- В protobuf нулевой уровень может быть опущен.
    if value == nil and rev ~= "" and origin ~= "" then value = 0 end
    if type(value) ~= "number" or not (value >= 0 and value <= 1) then return end
    local pct = math.floor(value * 100 + 0.5)
    local prior = v.server
    v.server = pct
    if origin == session.id then
      if pct == v.pct then
        if not v.ack and v.sent <= 3 and jarvis.log then
          jarvis.log(
            "[SNR93 volume] confirmed level=" .. pct .. " steps=" .. num(obj(device.capabilities).volumeGranularity)
          )
        end
        v.ack = true
      end
      return
    end
    local stamp = num(m.timestampMs)
    if stamp <= 0 then stamp = now() end
    local versioned = origin ~= "" and rev ~= "" and rev ~= "0"
    if versioned then
      local key = origin .. "/" .. rev
      if v.versions[key] then return end
      v.versions[key] = true
      v.recent[#v.recent + 1] = key
      if #v.recent > 64 then v.versions[table.remove(v.recent, 1)] = nil end
      if ts > 0 and (ts < (v.lastRemote or 0) or ts < v.started - 1000 or math.abs(stamp - ts) > 15000) then return end
      if ts > 0 then v.lastRemote = ts end
    elseif not v.ack or prior == nil or pct == prior or now() - v.localAt < 1600 or not session.remote then
      return
    end
    -- Старый снимок при подключении и события другого проигрывателя не применяем.
    if first or who ~= session.id or pct == v.pct then return end
    if ts > 0 and ts + 250 < v.localAt then return end
    local target = math.floor(value * v.steps + 0.5) * 100 // v.steps
    local ok, applied = pcall(jarvis.audio.sync_volume, target, v.pct)
    if not ok or type(applied) ~= "number" or not (applied >= 0 and applied <= 100) then
      v.check = now() + 650
      return
    end
    v.received = v.received + 1
    if v.received <= 4 and jarvis.log then
      jarvis.log("[SNR93 volume] remote level=" .. pct .. " applied=" .. applied)
    end
    v.pct, v.check = applied, now() + 1200
    if applied ~= pct then reportVolume(v, applied) end
  end

  local function tickVolume(t)
    local v = session.volume
    if not v or not v.enabled or t < v.check then return end
    v.check = t + ((session.active and session.remote) and 650 or (session.remote and 1950 or 5200))
    local pct, steps = readVolume()
    if not pct then return end
    if not v.pct or steps ~= v.steps then return "register" end
    if pct ~= v.pct then reportVolume(v, pct) end
  end

  local function publish(player, claim, passive)
    local s = state(player)
    send("updatePlayerState", { playerState = s }, not passive, claim)
    if wave_mode and session.lastCount ~= #player.items then
      session.lastCount = #player.items
      jarvis.log("[SNR93 wave] sent future=" .. #player.items .. " queue=" .. #playback_queue)
    end
    session.updates = session.updates + 1
    session.ack = false
    session.ack_ms = nil
    session.awaiting = s.playerQueue.version.version
    session.advertised = player.track
    session.write_at = now()
  end

  local function contains(list, id)
    for _, v in ipairs(list or {}) do
      if v == id then return true end
    end
    return false
  end

  local function remember(player, old)
    player.past = {}
    if player.track == "" or old.track == "" or old.kind ~= player.kind or old.entity ~= player.entity then return end
    if player.track == old.track and player.prev == old.prev then
      player.past = old.past or {}
    elseif player.prev == old.track and contains(old.items, player.track) then
      player.past = old.past or {}
      if digits(old.prev) and old.prev ~= old.track then player.past[#player.past + 1] = old.prev end
      if #player.past > 12 then table.remove(player.past, 1) end
    elseif player.track == old.prev and old.past and old.past[#old.past] == player.prev then
      player.past = old.past
      table.remove(player.past)
    end
  end

  -- При обычном обновлении позиции сохраняем ревизию очереди. Иначе телефон заново загружает трек.
  local function sync(player, remote)
    local old = session.last
    remember(player, old)
    local t = now()
    if player.track ~= old.track then
      session.repair = nil
      session.repairs = 0
    end
    if player.track == "" then
      if session.active and old.track ~= "" then
        old.paused = true
        publish(old, false)
        send("updateActiveDevice", {}, false, false)
      end
      session.advertised = nil
    else
      local claim = not player.paused and (old.track == "" or old.paused or player.track ~= old.track) and not remote
      local changed = player.key ~= old.key
      local transition = changed or player.paused ~= old.paused or player.generation ~= old.generation
      local repair = session.repair
        and t >= session.repair
        and not player.paused
        and not transition
        and t >= (session.busy_until or 0)
      local seek = player.paused and old.paused and math.abs(player.pos - old.pos) > 3000
      if
        (transition or repair or seek or (not player.paused and t - session.write_at >= 25000))
        and (session.active or claim)
      then
        if changed or not session.advertised or not session.active or repair then
          publish(player, claim and not session.active)
          if repair then
            session.repairs = session.repairs + 1
            session.repair = nil
          end
        else
          send("updatePlayingStatus", { playingStatus = state(player).status }, false, false)
          session.write_at = t
        end
      end
    end
    session.last = player
  end

  local function track_id(item)
    item = obj(item)
    local k = str(item.playableType)
    if k ~= "" and k ~= "1" and k ~= "TRACK" then return nil end
    local id = str(item.playableId)
    if digits(id) then return id end
    local a, b = id:match("^(%d+):(%d+)$")
    if a and digits(a) and digits(b) then return a end
  end

  local function external(v)
    local id = str(v.deviceId)
    return id ~= "" and id ~= session.id and not id:match("^server%-")
  end

  local function incoming(q, idx)
    local items = obj(q.playableList)
    if not track_id(items[idx]) or #items > 4096 then return end
    local ids, seq = {}, nil
    for i, t in ipairs(items) do
      ids[i] = track_id(t)
      if not ids[i] then return end
    end
    local indices = obj(obj(q.shuffleOptional).playableIndices)
    if #indices > 0 then
      if #indices ~= #items then return end
      local used = {}
      seq = {}
      for i, n in ipairs(indices) do
        local j = math.tointeger(str(n))
        if not j or j < 0 or j >= #items or used[j] then return end
        used[j], seq[i] = true, j + 1
      end
    end
    return ids, idx, seq
  end

  local function repeat_mode(q)
    local r = str(obj(q.options).repeatMode)
    return ({ ONE = "ONE", ALL = "ALL", NONE = "NONE", ["1"] = "NONE", ["2"] = "ONE", ["3"] = "ALL" })[r]
  end

  local function install_queue(cmd)
    local q = {}
    local byId = {}
    if cmd.edit then
      for _, it in ipairs(playback_queue) do
        byId[it.ID] = it
      end
    end
    for i, id in ipairs(cmd.ids) do
      q[i] = byId[id] or { kind = "track", ID = id, Title = "", Duration = 0, Author = "" }
    end
    q[cmd.index] = current_track
    playback_queue, playback_index, playback_history = q, cmd.index, {}
    order.set(cmd.shuffled ~= nil, cmd.shuffled)
    order.mode = cmd.mode or (cmd.edit and order.mode or "NONE")
    session.phone_queue, session.kind, session.entity = q, cmd.kind, cmd.entity
    session.expand = not cmd.edit and not cmd.sourceIndex and cmd.kind == "PLAYLIST" and not cmd.shuffled
    session.input, session.inputIndex = cmd.signature, cmd.sourceIndex or cmd.index
  end

  -- В сессии волны playableList часто заканчивается обложкой первого
  -- рекомендованного трека. Остальное приходит отдельно от основной очереди.
  local function radio(q)
    local wave = obj(obj(q.queue).waveQueue or q.waveQueue)
    local meta = obj(obj(wave.entityOptions).waveEntityOptional)
    local legacy = obj(obj(q.addingOptionsOptional).radioOptions)
    local sid = str(meta.sessionId)
    if sid == "" then sid = str(legacy.sessionId) end
    if #sid > 512 or sid:find("[%c/]") or sid == ".." or sid == "." then sid = "" end
    local rec = obj(wave.recommendedPlayableList)
    local kind = str(q.entityType)
    local seed = str(obj(meta.seeds)[1])
    if seed == "" and (kind == "RADIO" or kind == "4") then seed = str(q.entityId) end
    local marker = str(q.fromOptional)
    if
      sid == ""
      and seed == ""
      and #rec == 0
      and kind ~= "RADIO"
      and kind ~= "4"
      and marker ~= "user-onyourwave"
      and marker ~= "user-onyourwave-radio"
    then
      return
    end
    if #seed > 128 or not seed:match("^[%w_%-]+:[%w_:%-]+$") then seed = WAVE_STATION end
    return { seed = seed, sid = sid ~= "" and sid or nil, rec = rec }
  end

  local function wave_request(q, idx, target, pos, meta)
    local selected = obj(q.playableList)[idx]
    local queue, seen = {}, {}
    local function append(t, manual)
      local id = track_id(t)
      if not id or seen[id] or #queue >= 128 then return end
      if #queue > 0 and not manual and wave_seen_ids[id] then return end
      seen[id] = true
      local album = str(t.albumIdOptional)
      local batch = str(obj(t.trackInfo).batchIdOptional)
      queue[#queue + 1] = {
        ID = id,
        Title = str(t.title),
        Author = "",
        Duration = 0,
        kind = "track",
        AlbumId = album,
        RotorID = digits(album) and (id .. ":" .. album) or id,
        WaveBatchId = batch ~= "" and batch or nil,
        ManualNext = manual,
      }
    end
    append(selected, false)
    local preview = track_id(meta.rec[1])
    for n = idx + 1, #q.playableList do
      if n ~= #q.playableList or track_id(q.playableList[n]) ~= preview then
        append(q.playableList[n], #meta.rec > 0)
      end
    end
    for _, t in ipairs(meta.rec) do
      append(t, false)
    end
    if not queue[1] then return end
    return { op = "radio", target = target, pos = pos, tracks = queue, meta = meta, mode = repeat_mode(q) }
  end

  local function start_radio(c)
    local item = playlist_track_by_id(c.target)
    if not item or item.available == false or str(item.id):match("^([^:]+)") ~= c.target then return false end
    local saved = { rotor, wave_mode, wave_session_seen, wave_batch_id, wave_last_track_id, wave_speaker_id }
    local draft = {}
    for k, v in pairs(rotor) do
      draft[k] = v
    end
    rotor = draft
    rotor.reset(session.token, c.meta.seed)
    if rotor.mode ~= "station" then rotor.sid = c.meta.sid end
    rotor.stats.api = rotor.sid and "session" or (rotor.mode == "session" and "awaiting" or "station")
    rotor.awaiting = rotor.mode == "session" and not rotor.sid
    local entry = c.tracks[1]
    wave_mode, wave_session_seen, wave_batch_id, wave_last_track_id, wave_speaker_id =
      true, {}, entry.WaveBatchId, nil, nil
    local pos = c.pos < num(item.durationMs) and c.pos / 1000 or 0
    local ok, started =
      pcall(play_track, item, pos, { skip_history = true, rotor_id = entry.RotorID, wave_batch_id = entry.WaveBatchId })
    if not ok or not started then
      rotor, wave_mode, wave_session_seen, wave_batch_id, wave_last_track_id, wave_speaker_id =
        table.unpack(saved, 1, 6)
      return false
    end
    session.expand, session.phone_queue, session.input, session.inputIndex = false, nil, nil, nil
    c.tracks[1] = current_track
    playback_queue, playback_index, playback_history = c.tracks, 1, {}
    order.set(false)
    order.mode = c.mode == "ONE" and "ONE" or "NONE"
    session.loads = session.loads + 1
    jarvis.log("[SNR93 wave] import queued=" .. #playback_queue .. " rec=" .. #c.meta.rec .. " api=" .. rotor.stats.api)
    return true
  end

  local function load_phone(cmd)
    local t = playlist_track_by_id(cmd.target)
    if not t or t.available == false or str(t.id):match("^([^:]+)") ~= cmd.target then return false end
    local pos = cmd.pos
    if pos >= num(t.durationMs) then pos = 0 end
    local old = wave_mode
    wave_mode = false
    local ok, msg = pcall(
      play_track,
      t,
      pos / 1000,
      { skip_history = true, reason = session.phone_queue and cmd.entity == session.entity and "skip" or "other_track" }
    )
    if not ok or not msg then
      wave_mode = old
      return false
    end
    wave_last_track_id, wave_batch_id, wave_speaker_id, wave_session_seen = nil, nil, nil, {}
    install_queue(cmd)
    session.loads = session.loads + 1
    return true
  end

  -- Дополняем плейлист из каталога, только если полученная последовательность встречается один раз.
  local function expand()
    session.expand = false
    if session.phone_queue ~= playback_queue or wave_mode then return end
    local owner, kind = playlist_id_parts(session.entity)
    if not owner then return end
    local full = playlist_items(owner, kind)
    if not full or #full <= #playback_queue then return end
    local offset
    for first = 1, #full - #playback_queue + 1 do
      if full[first].ID == playback_queue[1].ID then
        local matches = true
        for j, e in ipairs(playback_queue) do
          if full[first + j - 1].ID ~= e.ID then
            matches = false
            break
          end
        end
        if matches then
          if offset then return end
          offset = first - 1
        end
      end
    end
    if not offset then return end
    playback_index = playback_index + offset
    full[playback_index] = current_track
    playback_queue, session.phone_queue = full, full
    played_set = { [playback_index] = true }
  end

  local function pause(pos)
    if not is_paused then
      paused_position = tonumber(jarvis.audio.state().pos) or 0
      history.pause()
      is_paused = true
      jarvis.audio.stop()
      pcm_released = true
    end
    if pos then paused_position = pos end
    return true
  end

  local function apply(c, player)
    if advancing_queue or player.generation ~= (active_generation or 0) then return false end
    if c.op == "radio" then return start_radio(c) end
    if c.op == "wave_edit" then
      local known, updated = {}, { current_track }
      for j = playback_index + 1, #playback_queue do
        known[playback_queue[j].ID] = playback_queue[j]
      end
      for _, id in ipairs(c.future) do
        updated[#updated + 1] = known[id] or { ID = id, kind = "track", Title = "", Duration = 0, Author = "", ManualNext = true }
      end
      -- Телефон вправе прислать только текущий и один следующий элемент.
      -- Список рекомендаций принадлежит Rotor, порядок ручных вставок — телефону.
      local present = { [current_track.ID] = true }
      for _, t in ipairs(updated) do
        present[t.ID] = true
      end
      for j = playback_index + 1, #playback_queue do
        local t = playback_queue[j]
        if not present[t.ID] and not t.ManualNext and #updated < 128 then updated[#updated + 1] = t end
      end
      playback_queue, playback_index = updated, 1
      if not c.follow then return true end
      c = c.follow
    end
    if c.op == "edit" then
      install_queue(c)
      if not c.follow then return true end
      c = c.follow
    end
    if c.op == "repeat" then
      order.mode = c.mode
      return true
    end
    if c.op == "load" then
      if not load_phone(c) then return false end
      if c.paused then pause(c.pos / 1000) end
      return true
    end
    if not current_track then return false end
    if c.op == "pause" then
      if not session.active then
        history.before()
        history.close("other_track")
      end
      return pause()
    end
    if c.op == "resume" or c.op == "seek" then
      local pos = paused_position
      if c.op == "resume" and c.pos and c.pos > 0 and c.pos < player.dur then pos = c.pos / 1000 end
      if c.op == "seek" and player.dur > 0 then
        pos = math.max(0, math.min(c.pos, player.dur - 250)) / 1000
        if is_paused then return pause(pos) end
      end
      local tr = playlist_track_by_id(current_track.ID)
      return tr and play_track(tr, pos, { skip_history = true, resume = true }) ~= nil
    elseif c.op == "prev" then
      if not play_previous_track() then return false end
    elseif c.op == "select" then
      local idx
      for i = playback_index + 1, math.min(#playback_queue, playback_index + (wave_mode and 128 or 10)) do
        if playback_queue[i].ID == c.target then
          idx = i
          break
        end
      end
      if not idx or (wave_mode and not playback_queue[idx].ManualNext and wave_seen_ids[c.target]) then return false end
      if wave_mode then
        send_wave_feedback(
          "skip",
          current_track.RotorID or current_track.ID,
          player.pos / 1000,
          current_track.WaveBatchId
        )
        if not play_wave_non_ai(playback_queue, idx, nil) then return false end
      elseif not play_queue_index(playback_queue, idx, nil, nil) then
        return false
      end
    else
      return false
    end
    if c.paused then pause(0) end
    return true
  end

  local function command(m, player, wasActive, who, q, status, idx, target)
    if not session.active then
      if
        wasActive
        and who ~= ""
        and player.track ~= ""
        and not player.paused
        and (session.advertised == player.track or session.ack)
      then
        return { op = "pause" }
      end
      return
    end
    if not target or type(status) ~= "table" then return end
    local queueVersion, statusVersion = obj(q.version), obj(status.version)
    local remoteQueue, remoteStatus = external(queueVersion), external(statusVersion)
    if remoteStatus and session.lastStatus == str(statusVersion.deviceId) .. "/" .. str(statusVersion.version) then
      remoteStatus = false
    end
    if remoteQueue and session.lastQueue then
      if session.lastQueue == str(queueVersion.deviceId) .. "/" .. str(queueVersion.version) then
        remoteQueue = false
      end
    end
    if not remoteQueue and not remoteStatus then return end
    local stamp =
      math.max(remoteQueue and num(queueVersion.timestampMs) or 0, remoteStatus and num(statusVersion.timestampMs) or 0)
    if wasActive and stamp > 0 and num(m.timestampMs) - stamp > 20000 then return end
    local kind, entity = str(q.entityType), str(q.entityId)
    if (kind == "PLAYLIST" or kind == "2") and playlist_id_parts(entity) then
      kind = "PLAYLIST"
    elseif (kind == "ALBUM" or kind == "3") and digits(entity) then
      kind = "ALBUM"
    else
      kind, entity = "VARIOUS", ""
    end
    if
      remoteQueue
      and num(queueVersion.timestampMs) > 0
      and num(m.timestampMs) - num(queueVersion.timestampMs) > 20000
    then
      remoteQueue = false
      if not remoteStatus or target ~= player.track then return end
    end
    local pos = math.max(0, math.min(86400000, num(status.progressMs)))
    local paused = status.paused == true
    local meta = remoteQueue and radio(q)
    if
      meta
      and not paused
      and (
        not wave_mode
        or (meta.sid and rotor.sid and meta.sid ~= rotor.sid)
        or (target ~= player.track and target ~= player.prev and not contains(player.items, target))
      )
    then
      return wave_request(q, idx, target, pos, meta)
    end
    if remoteQueue and not wave_mode then
      local ids, i, seq = incoming(q, idx)
      if not ids then return end
      local mode = repeat_mode(q)
      local signature = table.concat({ kind, entity, table.concat(ids, ","), table.concat(seq or {}, ",") }, "/")
      local cmd = {
        op = "load",
        target = target,
        ids = ids,
        index = i,
        shuffled = seq,
        pos = pos,
        kind = kind,
        entity = entity,
        mode = mode,
        signature = signature,
      }
      if target ~= player.track or (entity ~= "" and player.entity ~= entity) then
        if paused then return end
        if signature == session.input and session.phone_queue == playback_queue and #ids < #playback_queue then
          local j = playback_index + i - (session.inputIndex or i)
          if playback_queue[j] and playback_queue[j].ID == target then
            cmd.ids, cmd.index, cmd.sourceIndex = {}, j, i
            for k, t in ipairs(playback_queue) do
              cmd.ids[k] = t.ID
            end
          end
        end
        return cmd
      end
      -- На командах паузы телефон может вернуть исходную часть расширенного плейлиста.
      -- Не обрезаем его и не теряем вручную добавленные элементы.
      if signature ~= session.input or (session.inputIndex and i ~= session.inputIndex) then
        cmd.op, cmd.edit = "edit", true
        if
          player.list
          and #playback_queue > 1536
          and #ids <= 1536
          and not seq
          and not player.shuffle
          and i == player.index + 1
          and player.list[1] == ids[1]
        then
          local merged = {}
          for j = 1, player.start - 1 do
            merged[#merged + 1] = playback_queue[j].ID
          end
          for _, v in ipairs(ids) do
            merged[#merged + 1] = v
          end
          for j = player.start + #player.list, #playback_queue do
            merged[#merged + 1] = playback_queue[j].ID
          end
          cmd.ids, cmd.index = merged, player.start + i - 1
        end
        if remoteStatus and paused ~= player.paused then
          cmd.follow = { op = paused and "pause" or "resume", pos = pos }
        elseif remoteStatus and player.dur > 0 and math.abs(pos - player.pos) > 3000 then
          cmd.follow = { op = "seek", pos = pos }
        end
        return cmd
      end
      if mode then order.mode = mode end
    end
    if remoteQueue and wave_mode and target == player.track and entity == "" then
      local ids, i, seq = incoming(q, idx)
      if not ids then return end
      local mode = repeat_mode(q)
      if mode and mode ~= "ALL" then order.mode = mode end
      local future, found = {}, false
      for k = 1, #ids do
        local j = seq and seq[k] or k
        if found then future[#future + 1] = ids[j] end
        if j == i then found = true end
      end
      local count = #future
      if count < #player.items then
        local prefix = true
        for n = 1, count do
          if player.items[n] ~= future[n] then prefix = false end
        end
        if prefix then future = player.items end
      end
      if #future <= 128 and table.concat(future, ",") ~= table.concat(player.items, ",") then
        local c = { op = "wave_edit", future = future }
        if remoteStatus and paused ~= player.paused then
          c.follow = { op = paused and "pause" or "resume" }
        elseif remoteStatus and math.abs(pos - player.pos) > 3000 then
          c.follow = { op = "seek", pos = pos }
        end
        return c
      end
    end
    if
      (remoteQueue and entity ~= "" and entity ~= player.entity)
      or (target ~= player.track and target ~= player.prev and not contains(player.items, target))
    then
      if paused or (not remoteQueue and wasActive and player.track ~= "" and not contains(player.past, target)) then
        return
      end
      local ids, i, shuffled = incoming(q, idx)
      if ids then
        return {
          op = "load",
          target = target,
          ids = ids,
          index = i,
          shuffled = shuffled,
          pos = pos,
          kind = kind,
          entity = entity,
        }
      end
      return
    end
    if player.track == "" or session.advertised ~= player.track or not (wasActive or target == player.track) then
      return
    end
    if target ~= player.track then
      return { op = target == player.prev and "prev" or "select", target = target, paused = paused }
    end
    if not remoteStatus then
      if remoteQueue and repeat_mode(q) then return { op = "repeat", mode = order.mode } end
      return
    end
    if paused ~= player.paused then return { op = paused and "pause" or "resume", pos = pos } end
    if player.dur > 0 and math.abs(pos - player.pos) > 3000 then return { op = "seek", pos = pos } end
  end

  -- В снимках Ynison встречаются как имена DeviceType, так и номера.
  -- Android TV и Wear не являются мобильными пультами.
  local function mobile_platform(kind)
    local k = str(kind):upper()
    if k == "ANDROID" or k == "2" then return "android" end
    if k == "IOS" or k == "3" then return "ios" end
  end

  local aliases = {
    ["айфон"] = "ios",
    ["айфоне"] = "ios",
    ["айфона"] = "ios",
    iphone = "ios",
    ["андроид"] = "android",
    ["андроиде"] = "android",
    ["андроида"] = "android",
    android = "android",
    ["телефон"] = "mobile",
    ["телефоне"] = "mobile",
    ["телефона"] = "mobile",
    ["смартфон"] = "mobile",
    ["смартфона"] = "mobile",
    ["мак"] = "mac",
    ["мака"] = "mac",
    ["маке"] = "mac",
    ["компьютер"] = "desktop",
    ["компьютера"] = "desktop",
  }

  local function matches_device(d, name, wanted)
    local alias = aliases[wanted]
    local platform = mobile_platform(d.type)
    if alias == "mobile" then return platform ~= nil end
    if alias == "android" or alias == "ios" then return alias == platform end
    return name:find(wanted, 1, true)
      or (alias and name:find(alias, 1, true))
      or (alias == "desktop" and (d.type == "WEB" or d.type == "DESKTOP" or d.type == "WEB_DESKTOP"))
  end

  -- Передаём только активное воспроизведение. Пока сервер не сменил владельца,
  -- не останавливаем текущий звук и не запускаем его на этой колонке.
  local function transfer(query, take)
    if
      not enabled()
      or session.state ~= "connected"
      or not session.socket
      or session.token ~= account()
      or session.token ~= request_access_token
    then
      return "Нет подключения Ynison для этого аккаунта."
    end
    if session.handoff and session.handoff.untilAt > now() then return "Перенос уже запрошен." end
    local wanted = norm_cmd(query)
    local matches, names, exact = {}, {}, {}
    for _, d in ipairs(session.devices or {}) do
      names[#names + 1] = d.title
      local n = norm_cmd(d.title)
      if wanted ~= "" and matches_device(d, n, wanted) then
        if n == wanted and not aliases[wanted] then exact[#exact + 1] = d end
        matches[#matches + 1] = d
      end
    end
    if wanted == "" and not take then
      return #names == 0 and "Других доступных плееров нет."
        or "Доступны " .. table.concat(names, ", ") .. "."
    end
    if #exact > 0 then matches = exact end
    if not take or wanted ~= "" then
      if #matches ~= 1 then
        if #matches > 1 then return "Уточни полное название устройства." end
        return "Не вижу такой плеер в Яндекс Музыке."
      end
    end
    local destination
    if take then
      if session.active then return "Музыка уже на этой колонке." end
      if
        not session.incoming
        or (matches[1] and matches[1].id ~= session.who)
        or session.incoming.who ~= session.who
        or session.incoming.paused
      then
        return "На выбранном устройстве нет активного трека."
      end
      destination = session.id
    else
      local player = snapshot()
      if not session.active or player.track == "" or player.paused then
        return "Сейчас на колонке ничего не играет."
      end
      if not pcall(publish, player, false) then return "Не удалось передать очередь." end
      destination = matches[1].id
    end
    if not pcall(send, "updateActiveDevice", { deviceIdOptional = destination }, true, false) then
      return "Не удалось отправить запрос переноса."
    end
    session.handoff = { id = destination, untilAt = now() + 8000 }
    return take and "Запросил перенос сюда."
      or "Запросил перенос на " .. matches[1].title .. "."
  end

  -- Одна публикация очереди для всех новых мобильных клиентов.
  -- Проверяем активность повторно, чтобы не перебить команду с телефона.
  local function joinTick(t, player)
    local join = session.join
    if not join then return end
    if
      t > join.expires
      or player.paused
      or player.track == ""
      or session.handoff
      or (session.who ~= "" and not session.active)
      or player.generation ~= join.generation
    then
      session.join = nil
      return
    end
    if t < join.due or not session.active then return end
    if session.lastJoinWrite and t - session.lastJoinWrite < 3000 then return end
    session.join = nil
    if not session.last or session.last.track ~= player.track or session.advertised ~= player.track then return end
    local platforms = {}
    for key in pairs(join.keys) do
      local platform = session.phones[key]
      if platform then platforms[platform] = true end
    end
    if not next(platforms) then return end
    session.lastJoinWrite = t
    publish(player, false, true)
    session.joinRevision = session.awaiting
    session.joinWrites = (session.joinWrites or 0) + 1
    for platform in pairs(platforms) do
      local metric = platform .. "_resyncs"
      session[metric] = (session[metric] or 0) + 1
    end
    jarvis.log("[SNR93 mobile] sent queue=" .. (player.list and #player.list or #player.items + 1))
  end

  local function presence(devices, player, first)
    if type(devices) ~= "table" then return end
    local phones, joined = {}, {}
    session.devices = {}
    session.remote, session.ios, session.android, session.player = false, "absent", "absent", "absent"
    for _, d in ipairs(devices) do
      local info, caps = obj(d.info), obj(d.capabilities)
      local remote = caps.canBeRemoteController == true
      local device = str(info.deviceId)
      if device == session.id then
        session.player = d.isOffline and "offline" or "ready"
      elseif not d.isOffline then
        if caps.canBePlayer == true and device ~= "" and #session.devices < 48 then
          local label = str(info.title):gsub("[%c]", " ")
          if label == "" or #label > 120 then label = str(info.type) end
          if label ~= "" then
            session.devices[#session.devices + 1] = { id = device, title = label, type = str(info.type) }
          end
        end
        if remote then session.remote = true end
        local platform = mobile_platform(info.type)
        if platform and device ~= "" then
          if session[platform] ~= "remote" then session[platform] = remote and "remote" or "online" end
          local key = device .. "/" .. str(obj(d.session).id)
          phones[key] = platform
          if not (session.phones and session.phones[key]) then joined[key] = true end
        end
      end
    end
    if
      not first
      and next(joined)
      and not player.paused
      and player.track ~= ""
      and (session.active or session.who == "")
    then
      local t = now()
      if session.join and session.join.generation == player.generation then
        for key in pairs(session.join.keys) do
          if phones[key] then joined[key] = true end
        end
      end
      session.join = { keys = joined, generation = player.generation, due = t + 1200, expires = t + 6500 }
    elseif not next(phones) then
      session.join = nil
    end
    session.phones = phones
  end

  -- Начальный снимок и повторные уведомления не должны запускать воспроизведение.
  local function receive(m)
    if type(m.devices) ~= "table" and type(m.playerState) ~= "table" and m.activeDeviceIdOptional == nil then return end
    local first = session.state == "register"
    local player = snapshot()
    player.past = session.last and session.last.past or {}
    local wasActive, who = session.active, str(m.activeDeviceIdOptional)
    if m.activeDeviceIdOptional == nil and m.playerState == nil and wasActive then who = session.id end
    session.active = who == session.id
    session.who = who
    local handoff = session.handoff
    if handoff and now() >= handoff.untilAt then
      session.handoff = nil
      handoff = nil
    end
    if handoff and who == handoff.id then
      session.handoff = nil
      if session.active and session.incoming and not m.playerState then m.playerState = session.incoming.playerState end
    else
      handoff = nil
    end
    session.frames = session.frames + 1
    presence(m.devices, player, first)
    receiveVolume(m, first, who)
    if not first and m.playerState == nil and session.active == wasActive then return end
    local p = obj(m.playerState)
    local q, status = obj(p.playerQueue), p.status
    local idx = math.tointeger(str(q.currentPlayableIndex)) or (q.currentPlayableIndex == nil and 0 or -1)
    idx = idx + 1
    local target = track_id(obj(q.playableList)[idx])
    if not session.active and who ~= "" and target and type(status) == "table" then
      session.incoming = { who = who, playerState = p, paused = status.paused == true, at = now() }
    elseif not session.active and session.incoming and session.incoming.who ~= who then
      session.incoming = nil
    end
    local rev = str(obj(q.version).version)
    local key = table.concat(
      {
        who,
        str(obj(q.version).deviceId),
        rev,
        str(obj(obj(status).version).deviceId),
        str(obj(obj(status).version).version),
        target or "",
        tostring(obj(status).paused == true),
      },
      ":"
    )
    session.ack = session.active and player.track ~= "" and target == player.track
    if session.ack and session.awaiting == rev then
      session.ack_ms = now() - session.write_at
      if session.joinRevision == rev then
        session.joinRevision = nil
        jarvis.log("[SNR93 mobile] server_ack ms=" .. session.ack_ms)
      end
      session.awaiting = nil
    end
    local duplicate = key == session.seen
    session.seen = key
    if first then
      session.state, session.failures, session.last, session.write_at = "connected", 0, player, now()
      jarvis.log("[SNR93 Ynison] connected peers=" .. #(session.devices or {}) .. " mode=" .. rotor.preference())
      if not player.paused and (session.active or who == "" or obj(status).paused == true) then
        publish(player, true)
      end
      return
    end
    local c
    if handoff and session.active and target and type(status) == "table" and not status.paused then
      local ids, i, seq = incoming(q, idx)
      if ids then
        local drift = 0
        if session.incoming and p == session.incoming.playerState then
          drift = math.max(0, now() - session.incoming.at)
        end
        c = {
          op = "load",
          target = target,
          ids = ids,
          index = i,
          shuffled = seq,
          pos = num(status.progressMs) + drift,
          kind = str(q.entityType),
          entity = str(q.entityId),
          mode = repeat_mode(q),
        }
      end
    elseif not duplicate then
      c = command(m, player, wasActive, who, q, status, idx, target)
    end
    if session.active then session.incoming = nil end
    if c and c.op == "load" and not c.paused and radio(q) then c = wave_request(q, idx, target, c.pos, radio(q)) end
    if c and (c.op == "load" or c.op == "radio") and session.diag ~= rev then
      session.diag = rev
      local t = str(q.entityType)
      if not t:match("^[A-Z_0-9]+$") or #t > 24 then t = "other" end
      jarvis.log("[SNR93 queue] type=" .. t .. " count=" .. #obj(q.playableList) .. " action=" .. c.op)
    end
    if c then
      session.join = nil
      session.busy_until, session.repair, session.op = now() + 5000, nil, c.op
      local prev = request_access_token
      request_access_token = session.token
      local ok, done = pcall(apply, c, player)
      request_access_token = prev
      if ok and done then
        local sv = obj(obj(status).version)
        if external(sv) then session.lastStatus = str(sv.deviceId) .. "/" .. str(sv.version) end
        if external(obj(q.version)) then session.lastQueue = str(q.version.deviceId) .. "/" .. rev end
        session.applied = session.applied + 1
        local updated = snapshot()
        if updated.generation ~= player.generation then updated.pos = math.floor(paused_position * 1000) end
        sync(updated, true)
      else
        session.skipped = session.skipped + 1
      end
    elseif not wasActive and session.active and not session.advertised and player.track ~= "" then
      publish(player, false)
    elseif not session.active or player.paused or target == player.track then
      session.repair = nil
    elseif session.advertised and target and session.repairs < 2 and not session.repair then
      session.repair = now() + (session.repairs == 0 and 1500 or 6000)
    end
  end

  local function disconnect(reason, retry)
    local sid = session.socket
    session.volume = nil
    session.join, session.phones, session.joinRevision, session.lastJoinWrite = nil, nil, nil, nil
    session.handoff, session.devices, session.incoming, session.who = nil, nil, nil, nil
    session.lastQueue, session.lastStatus, session.input, session.inputIndex = nil, nil, nil, nil
    session.socket, session.last, session.seen, session.awaiting, session.advertised, session.repair =
      nil, nil, nil, nil, nil, nil
    session.active, session.remote, session.ack, session.repairs = false, false, false, 0
    session.ios, session.android, session.player, session.ack_ms, session.busy_until = nil, nil, nil, nil, nil
    session.state, session.retry = reason, 0
    if sid then pcall(jarvis.ws.close, sid) end
    if retry then
      session.failures = math.min(session.failures + 1, 6)
      session.retry = now() + math.min(60000, 1000 * 2 ^ session.failures)
      if session.failures <= 2 then jarvis.log("[SNR93 Ynison] " .. reason) end
    else
      session.failures, session.token = 0, nil
    end
  end

  -- В ответах встречаются и snake_case, и lowerCamelCase.
  local function normalize(o)
    if type(o) ~= "table" then return end
    local changes
    for k, v in pairs(o) do
      if type(k) == "string" and k:find("_", 1, true) then
        changes = changes or {}
        changes[#changes + 1] = k
      end
      normalize(v)
    end
    if not changes then return end
    for _, k in ipairs(changes) do
      local new = k:gsub("_(%l)", string.upper)
      if new ~= k then
        o[new], o[k] = o[k], nil
      end
    end
  end
  local event

  local function dial(host, redirect)
    if not valid_host(host) then return disconnect("host", true) end
    local headers = {
      ["Ynison-Device-Id"] = session.id,
      ["Ynison-Device-Info"] = json.encode({
        type = "1",
        app_name = "YaJarvis",
        app_version = APP_VERSION,
      }),
    }
    local path = "redirector.YnisonRedirectService/GetRedirectToYnison"
    if redirect then
      if type(redirect.redirectTicket) ~= "string" or redirect.redirectTicket == "" then
        return disconnect("ticket", true)
      end
      headers["Ynison-Redirect-Ticket"] = redirect.redirectTicket
      headers["Ynison-Session-Id"] = str(redirect.sessionId)
      path = "ynison_state.YnisonStateService/PutYnisonState"
    end
    session.state = redirect and "register" or "redirect"
    session.deadline = now() + 16000
    local sid = jarvis.ws.open("wss://" .. host .. "/" .. path, {
      headers = {
        Authorization = "OAuth " .. session.token,
        Origin = "https://music.yandex.ru",
        ["Sec-WebSocket-Protocol"] = "Bearer, v2, " .. jarvis.urlencode(json.encode(headers)),
      },
    }, event)
    session.socket = sid
  end

  local function handle(e)
    session.rx = now()
    if e.type == "open" and session.state == "register" then
      local steps, volume = registerVolume()
      send("updateFullState", {
        isCurrentlyActive = false,
        playerState = state({ track = "", pos = 0, dur = 0, paused = true }),
        device = {
          info = {
            deviceId = session.id,
            type = "WEB",
            title = session.title,
            appName = "YaJarvis",
            appVersion = APP_VERSION,
          },
          capabilities = { canBePlayer = true, canBeRemoteController = true, volumeGranularity = steps },
          volume = volume.volume,
          volumeInfo = volume,
        },
      }, false, false)
    elseif e.type == "error" or e.type == "close" then
      disconnect(session.state .. "_" .. (e.error or "closed") .. "_" .. str(e.status or e.code), true)
    elseif e.type == "text" or e.type == "binary" then
      local m = json.decode(e.data)
      if type(m) ~= "table" then return end
      normalize(m)
      if session.state == "redirect" then
        local sid = session.socket
        session.socket = nil
        jarvis.ws.close(sid)
        local sec = num(obj(m.keepAliveParams).keepAliveTimeSeconds)
        session.ping = 1000 * (sec > 0 and math.min(30, math.max(5, sec)) or 15)
        session.next_ping = now() + session.ping
        dial(m.host, m)
      else
        receive(m)
      end
    end
  end
  event = function(e)
    if e.id ~= session.socket then return end
    if not enabled() or account() ~= session.token or title() ~= session.title then
      return disconnect("changed", false)
    end
    if not pcall(handle, e) then disconnect("event_" .. e.type, true) end
  end

  local function tick()
    local access = account()
    if not access or access == "" then
      if session.state ~= "signed_out" then disconnect("signed_out", false) end
      return
    end
    if session.token ~= access or session.title ~= title() then
      disconnect("changed", false)
      session.token, session.title = access, title()
    end
    local t = now()
    if t < session.retry then return end
    if not session.socket then
      if not session.id then
        session.id = jarvis.store.get("ynison_device_id")
        if type(session.id) ~= "string" or #session.id ~= 32 or not session.id:match("^%x+$") then
          session.id = hex(8)
          jarvis.store.set("ynison_device_id", session.id)
        end
      end
      dial("ynison.music.yandex.ru")
    elseif session.state ~= "connected" then
      if t > session.deadline then disconnect("timeout", true) end
    else
      if t - session.rx > session.ping * 3 + 5000 then return disconnect("ping_timeout", true) end
      if t >= session.next_ping then
        assert(jarvis.ws.send(session.socket, "", "ping"))
        session.next_ping = t + session.ping
      end
      if tickVolume(t) == "register" then return disconnect("volume_ready", false) end
      if session.phone_queue and session.phone_queue ~= playback_queue then
        session.phone_queue, session.input, session.inputIndex = nil, nil, nil
        session.expand = false
      end
      if session.expand then
        local prev = request_access_token
        request_access_token = access
        pcall(expand)
        request_access_token = prev
      end
      if current_track or session.last.track ~= "" then
        local current = snapshot()
        sync(current, false)
        joinTick(t, current)
      end
    end
  end

  local function run()
    if not pcall(tick) then disconnect("sync_failed", true) end
  end

  local function stats()
    if not enabled() then return nil end
    return {
      state = session.state,
      applied = session.applied,
      skipped = session.skipped,
      metrics = {
        player = session.player,
        ios = session.ios,
        android = session.android,
        remote = session.remote,
        active = session.active,
        ack = session.ack,
        ack_ms = session.ack_ms,
        last = session.op,
        frames = session.frames,
        updates = session.updates,
        loads = session.loads,
        volume_percent = session.volume and session.volume.pct,
        volume_sent = session.volume and session.volume.sent,
        volume_received = session.volume and session.volume.received,
        volume_ack = session.volume and session.volume.ack,
        ios_resyncs = session.ios_resyncs or 0,
        android_resyncs = session.android_resyncs or 0,
        mobile_resyncs = session.joinWrites or 0,
        available_players = #(session.devices or {}),
        phone_size = session.phone_queue and #session.phone_queue or 0,
      },
    }
  end

  local function label()
    local status = ({
      connected = "Подключено",
      redirect = "Подключение",
      register = "Регистрация",
      signed_out = "Войдите в Яндекс",
      unsupported = "Нужно ядро с jarvis.ws",
      disabled = "Выключено",
      idle = "Ожидание",
    })[session.state] or ("Повтор подключения (" .. session.state .. ")")
    local v = session.volume
    local suffix = ""
    if v and v.pct then
      suffix = " · Громкость " .. v.pct .. "%"
    elseif jarvis.settings.ynison_volume ~= false and not volumeEnabled() then
      suffix = " · Ядро без управления громкостью"
    end
    if history.stats.http then
      suffix = suffix .. " · История " .. history.stats.sent .. " (HTTP " .. history.stats.http .. ")"
    end
    return status .. " · " .. title() .. suffix
  end
  local timer

  local function configure()
    history.configure()
    if not enabled() or not jarvis.ws then
      if timer then
        jarvis.timers.cancel(timer)
        timer = nil
      end
      disconnect(enabled() and "unsupported" or "disabled", false)
      session.phone_queue, session.expand = nil, false
      return
    end
    if not timer then timer = jarvis.timers.every(650, run) end
    if
      session.socket
      and (
        session.title ~= title()
        or session.token ~= account()
        or (session.volume and session.volume.enabled ~= volumeEnabled())
      )
    then
      disconnect("changed", false)
    end
  end
  return {
    configure = configure,
    stats = stats,
    label = label,
    transfer = transfer,
    edited = function()
      session.expand, session.input, session.inputIndex = false, nil, nil
    end,
  }
end)()
