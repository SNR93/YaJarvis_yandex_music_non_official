-- Отсеивает уже виденные треки (с безопасным fallback, если батч целиком из повторов)
local function filter_unseen_wave_items(items, allow_seen_fallback)
  if type(items) ~= "table" then return {} end
  local fresh, seen_fallback = {}, {}
  local batch_seen = {}
  for i = 1, #items do
    local item = items[i]
    local id = item and tostring(item.ID or "") or ""
    if id ~= "" and not batch_seen[id] then
      batch_seen[id] = true
      if not wave_seen_ids[id] and not wave_session_seen[id] then
        fresh[#fresh + 1] = item
      elseif allow_seen_fallback then
        seen_fallback[#seen_fallback + 1] = item
      end
    end
  end
  if #fresh > 0 then return fresh end
  return allow_seen_fallback and seen_fallback or {}
end

-- Запрашивает следующую порцию треков для «Моей волны» с фильтрацией повторов
local function fetch_wave_batch(last_track_id, opts)
  opts = type(opts) == "table" and opts or {}
  local path = "/rotor/station/" .. (opts.seed or WAVE_STATION) .. "/tracks"
  if last_track_id and tostring(last_track_id) ~= "" then
    path = path .. "?queue=" .. jarvis.urlencode(tostring(last_track_id))
  else
    path = path .. "?settings2=true"
  end
  local data, err = request_json(path, API_BASE, "GET", nil, nil, opts.timeout_ms, opts.owner)
  if err then return nil, err end
  local result = type(data.result) == "table" and data.result or data
  local batch_id = result.batchId
  local seq = type(result.sequence) == "table" and result.sequence or {}
  local items = {}
  for i = 1, #seq do
    local entry = seq[i]
    local track = type(entry) == "table" and entry.track or nil
    local item = build_track_item(track)
    if item then
      item.WaveBatchId = batch_id
      items[#items + 1] = item
    end
  end
  if #items == 0 then return nil, "Яндекс не вернул треки для «Моей волны»." end
  if opts.filter_seen ~= false then
    local filtered = filter_unseen_wave_items(items, opts.allow_seen_fallback == true)
    if #filtered > 0 then
      items = filtered
    elseif opts.allow_seen_fallback ~= true then
      return {}, nil, batch_id
    end
  end
  return items, nil, batch_id
end

-- Состояние конкретного запуска волны. Просмотр каталога не открывает сессию.
local rotor = { recent = {}, stats = {} }
-- Режим фиксируется на весь запуск, включая фоновую подгрузку и пропуски с телефона.
function rotor.preference()
  local choice = jarvis.settings and jarvis.settings.wave_mode
  if choice == "station" or choice == "session" then return choice end
  return "auto"
end

function rotor.hint(draft)
  local hints = {
    auto = "Сначала Rotor Session. Если нет новых треков или сервис недоступен, подключится Station.",
    station = "Только Station. В очереди до 50 следующих треков.",
    session = "Только Rotor Session. В очереди до 10 следующих треков. Если сессию восстановить не удастся, волна остановится.",
  }
  local hint = hints[draft] or hints[rotor.preference()]
  if wave_mode and current_track and rotor.stats.api ~= "idle" then
    hint = hint
      .. (rotor.sid and " Сейчас работает Rotor Session." or " Сейчас работает Station.")
  end
  return hint .. " Выбор применяется при следующем запуске «Моей волны»."
end

function rotor.reset(owner, seed)
  rotor.seed = seed or WAVE_STATION
  rotor.awaiting, rotor.empty, rotor.rejected = false, 0, {}
  rotor.owner, rotor.sid, rotor.recent, rotor.retry_at = owner, nil, {}, 0
  rotor.mode = rotor.preference()
  rotor.limit = rotor.mode == "station" and 51 or 11
  rotor.stats = { mode = rotor.mode, api = "idle", batches = 0, events = 0, failed = 0, sessions = 0 }
end
rotor.reset()

function rotor.post(path, body, timeout, owner)
  local data, err = request_json(
    "/rotor/" .. path,
    API_BASE,
    "POST",
    jarvis.json.encode(body),
    "application/json",
    timeout,
    owner or rotor.owner
  )
  if not data then return nil, err end
  return type(data.result) == "table" and data.result or data
end

local function send_wave_feedback(kind, track_id, seconds, batch_id)
  if not wave_mode or rotor.awaiting then return end
  local ok, response = pcall(function()
    local event = { type = kind, timestamp = jarvis.date and jarvis.date().iso or jarvis.now() / 1000 }
    if kind == "radioStarted" then event.from = "user-onyourwave" end
    if track_id then event.trackId = tostring(track_id) end
    if kind == "trackFinished" or kind == "skip" then
      event.totalPlayedSeconds = math.max(0, math.floor(tonumber(seconds) or 0))
    end
    local batch = batch_id or wave_batch_id
    if rotor.sid then
      return rotor.post(
        "session/" .. jarvis.urlencode(rotor.sid) .. "/feedback",
        { event = event, batchId = batch },
        1500
      )
    end
    local query = ""
    if kind ~= "radioStarted" and batch then query = "?batch-id=" .. jarvis.urlencode(tostring(batch)) end
    return rotor.post("station/" .. rotor.seed .. "/feedback" .. query, event, 1500)
  end)
  local stats = rotor.stats
  if ok and response then
    stats.events = stats.events + 1
  else
    stats.failed = stats.failed + 1
    if stats.failed <= 2 and jarvis.log then jarvis.log("[SNR93 Rotor] feedback failed " .. kind) end
  end
  if kind == "trackStarted" and track_id then
    local recent = rotor.recent
    recent[#recent + 1] = tostring(track_id)
    if #recent > 20 then table.remove(recent, 1) end
  end
end

function rotor.request(mode, queue, cursor, timeout, next_sid, next_ids, preview_owner)
  if mode == "station" then
    local items, err, batch = fetch_wave_batch(cursor, { owner = rotor.owner, timeout_ms = timeout, seed = rotor.seed })
    return items, err, batch, nil
  end
  local result, err
  if mode == "new" then
    result, err = rotor.post(
      "session/new",
      {
        seeds = { preview_owner and WAVE_STATION or rotor.seed },
        interactive = true,
        includeTracksInResponse = true,
        includeWaveModel = false,
      },
      timeout,
      preview_owner
    )
  else
    local ids = {}
    for _, id in ipairs(rotor.recent) do
      ids[#ids + 1] = id
    end
    -- Следующие треки ещё не играли, но уже известны плееру.
    for i = 2, #queue do
      ids[#ids + 1] = queue[i].RotorID or queue[i].ID
    end
    for _, id in ipairs(rotor.rejected) do
      ids[#ids + 1] = id
    end
    while #ids > 100 do
      table.remove(ids, 1)
    end
    result, err = rotor.post(
      "session/" .. jarvis.urlencode(next_sid or rotor.sid) .. "/tracks",
      { queue = next_ids or (#ids > 0 and ids or empty_array()) },
      timeout
    )
  end
  if not result then return nil, err end
  local sid = result.radioSessionId
  if mode == "continue" then sid = next_sid or rotor.sid end
  if type(sid) ~= "string" or sid == "" or type(result.sequence) ~= "table" then
    return nil, "Некорректный ответ Rotor."
  end
  local items = {}
  for _, e in ipairs(result.sequence) do
    local item = build_track_item(type(e) == "table" and e.track or nil)
    if item then
      item.WaveBatchId = result.batchId
      items[#items + 1] = item
    end
  end
  local fresh = filter_unseen_wave_items(items, false)
  if mode == "continue" and not preview_owner then
    local known = {}
    for _, item in ipairs(queue) do
      known[item.ID] = true
    end
    local found = false
    for _, item in ipairs(fresh) do
      if not known[item.ID] then
        found = true
        break
      end
    end
    if found then
      rotor.rejected = {}
    else
      for _, item in ipairs(items) do
        rotor.rejected[#rotor.rejected + 1] = item.RotorID or item.ID
        if #rotor.rejected > 48 then table.remove(rotor.rejected, 1) end
      end
    end
  end
  if mode == "new" and #fresh == 0 then
    -- Не объявляем повторы прослушанными. Продолжим от полученной выдачи.
    local received = {}
    for i = math.max(1, #items - 19), #items do
      received[#received + 1] = items[i].RotorID
    end
    return fresh, nil, result.batchId, sid, #received > 0 and received or empty_array()
  end
  return fresh, nil, result.batchId, sid
end

-- Список в библиотеке не должен менять активную очередь и её обратную связь.
function rotor.preview()
  local owner = request_access_token or setting("access_token")
  local choice = rotor.preference()
  if
    wave_mode
    and rotor.seed == WAVE_STATION
    and owner == rotor.owner
    and choice == rotor.mode
    and playback_queue[playback_index]
  then
    local items = {}
    for i = playback_index, #playback_queue do
      items[#items + 1] = playback_queue[i]
    end
    return items
  end
  if choice ~= "station" then
    local items, err = rotor.request("new", {}, nil, 3200, nil, nil, owner)
    if items and #items > 0 then return items end
    if choice == "session" then return nil, err or "В сессии пока нет новых треков." end
  end
  return fetch_wave_batch(nil, { owner = owner, timeout_ms = 3200 })
end

-- В фоне продолжаем только действующую сессию. Менять её можно после
-- исчерпания очереди, чтобы события старых треков не попали в новую.
function rotor.fetch(cursor, queue, starting)
  local background = queue ~= nil
  local stats = rotor.stats
  local modes
  if background then
    modes = { rotor.sid and "continue" or (rotor.mode == "session" and "new" or "station") }
  elseif rotor.mode == "station" then
    modes = cursor and { "station", "station" } or { "station" }
  elseif rotor.mode == "session" then
    modes = rotor.sid and { "continue", "new" } or { "new", "new" }
  elseif starting then
    modes = { "new", "station", "station" }
  elseif rotor.sid then
    modes = { "continue", "new", "station" }
  else
    modes = { "station", "new", "station" }
  end
  local deadline = jarvis.now() + (background and 1800 or 7500)
  local last_error
  for _, mode in ipairs(modes) do
    local left = deadline - jarvis.now()
    if left < 200 then break end
    local items, err, batch, sid, received = rotor.request(mode, queue or {}, cursor, math.min(3200, left))
    if received and deadline - jarvis.now() > 900 then
      local timeout = math.min(1800, deadline - jarvis.now() - 700)
      items, err, batch, sid = rotor.request("continue", {}, nil, timeout, sid, received)
    end
    if items and #items > 0 then
      local announce = mode == "new" or (mode == "station" and stats.api ~= "station")
      if not background or (mode == "new" and rotor.awaiting) then
        rotor.awaiting = false
        rotor.sid, wave_batch_id = sid, batch
        stats.api = sid and "session" or "station"
        rotor.retry_at = 0
        if announce then
          stats.sessions = stats.sessions + 1
          if jarvis.log then
            jarvis.log("[SNR93 Rotor] api=" .. stats.api .. " mode=" .. rotor.mode .. " start=" .. stats.sessions)
          end
          send_wave_feedback("radioStarted")
        end
        while #items > rotor.limit do
          table.remove(items)
        end
      end
      stats.batches = stats.batches + 1
      return items, nil, batch
    end
    last_error = err
      or "В «Моей волне» нет новых треков за пределами последних 24 часов."
    if mode == "station" then cursor = nil end
  end
  return nil, last_error or "Истекло время ожидания рекомендаций."
end

function rotor.fill(queue)
  local threshold = rotor.mode == "station" and 50 or 10
  if #queue > threshold or jarvis.now() < rotor.retry_at then return end
  local tail = queue[#queue]
  if not tail then return end
  rotor.retry_at = jarvis.now() + (#queue <= 2 and 3200 or 10000)
  local batch = rotor.fetch(tail.RotorID or tail.ID, queue)
  if not batch then
    if #queue <= 2 and rotor.empty < 2 and jarvis.log then jarvis.log("[SNR93 wave] empty queued=" .. #queue) end
    rotor.empty = rotor.empty + 1
    return
  end
  local pending, count = {}, #queue
  for _, item in ipairs(queue) do
    pending[item.ID] = true
  end
  for _, item in ipairs(batch) do
    if #queue >= rotor.limit then break end
    if not pending[item.ID] and not wave_seen_ids[item.ID] and not wave_session_seen[item.ID] then
      queue[#queue + 1] = item
      pending[item.ID] = true
    end
  end
  if #queue > count then
    rotor.empty, rotor.retry_at = 0, 0
  end
end
