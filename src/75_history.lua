-- Очередь событий живёт только в RAM. Запросы выполняются из таймера, вне play/seek.
local history = (function()
  local pending, live, retry, legacyOwner = {}, nil, 0, nil
  local counts = { sent = 0, failures = 0, dropped = 0 }
  local function enabled() return (jarvis.settings or {}).play_history ~= false and type(jarvis.date) == "function" end
  local function stamp()
    local ms = jarvis.now()
    local date = jarvis.date(ms)
    if not date.offset then return date.iso end
    -- Сдвигаем местное время к UTC, в том числе при смене календарного дня.
    local shifted = ms - date.offset * 60000
    local utc = jarvis.date(shifted)
    if utc.offset ~= date.offset then utc = jarvis.date(ms - utc.offset * 60000) end
    return utc.iso:sub(1, 19) .. string.format(".%03dZ", ms % 1000)
  end
  local function emit(p, reason)
    local event = {
      playId = p.key,
      trackId = p.id,
      albumId = p.album,
      timestamp = stamp(),
      startTimestamp = p.start,
      from = p.source,
      totalPlayedSeconds = math.floor(p.played * 1000) / 1000,
      startPositionSeconds = p.offset,
      endPositionSeconds = reason and p.pos or 0,
      trackLengthSeconds = p.duration,
      changeReason = reason,
      context = p.seed and "radio" or "various",
      contextItem = p.seed,
      radioSessionId = p.sid,
      batchId = p.batch,
      pause = p.pause,
      seek = p.seek,
      fromCache = false,
      isRepeated = p.repeated,
    }
    if #pending >= 64 then
      table.remove(pending, 1)
      counts.dropped = counts.dropped + 1
    end
    pending[#pending + 1] = { owner = p.owner, body = event, at = jarvis.now(), tries = 0 }
  end

  -- Считаем только движение декодера, ограниченное реальным временем.
  local function sample(a)
    if not live or not a or a.generation ~= live.gen then return end
    local now = jarvis.now()
    local pos = math.max(0, tonumber(a.pos) or live.pos)
    if a.ended and (a.error or "") == "" and pos == 0 then pos = live.duration end
    local elapsed = math.max(0, now - live.at) / 1000
    local delta = math.min(math.max(0, pos - live.pos), elapsed + 0.1)
    if delta > 0 and not live.started then
      emit(live)
      live.started = true
    end
    live.played = live.played + delta
    live.at, live.pos = now, pos
  end

  local function close(reason)
    if live and live.started and enabled() then emit(live, reason or "other_track") end
    live = nil
  end

  local function before()
    if live and not is_paused then
      local ok, a = pcall(jarvis.audio.state)
      if ok then sample(a) end
    end
  end

  local function begin(item, source, offset, resume, reason, repeated)
    if not enabled() then
      live = nil
      return
    end
    if live and resume and item.ID == live.id and playback_access_token == live.owner and source ~= "fck" then
      live.seek = live.seek or math.abs(live.pos - offset) > 1
      live.gen, live.at, live.pos = active_generation, jarvis.now(), offset
      return
    end
    close(reason)
    if source == "fck" or not playback_access_token or not tostring(item.ID):match("^%d+$") then return end
    local uuid = ("xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx"):gsub(
      "[xy]",
      function(k) return string.format("%x", k == "x" and jarvis.random(0, 15) or jarvis.random(8, 11)) end
    )
    live = {
      owner = playback_access_token,
      id = item.ID,
      gen = active_generation,
      album = tonumber(item.AlbumId) and tostring(item.AlbumId) or nil,
      key = uuid,
      seed = wave_mode and rotor.seed or nil,
      start = stamp(),
      pos = offset,
      at = jarvis.now(),
      offset = offset,
      played = 0,
      duration = tonumber(item.Duration) or 0,
      repeated = repeated == true,
      source = wave_mode and "user-onyourwave" or "user-track",
      sid = wave_mode and rotor.sid or nil,
      batch = item.WaveBatchId,
    }
  end

  -- Старый формат принимает по одному событию. Не повторяем уже принятый пакет.
  local function single(owner, uid, event)
    local form = {
      ["track-id"] = event.trackId,
      ["album-id"] = event.albumId,
      ["from-cache"] = "False",
      from = event.from,
      ["play-id"] = event.playId,
      uid = uid,
      timestamp = event.timestamp,
      ["track-length-seconds"] = math.floor(event.trackLengthSeconds),
      ["total-played-seconds"] = event.totalPlayedSeconds,
      ["end-position-seconds"] = event.endPositionSeconds,
      ["client-now"] = stamp(),
    }
    local fields = {}
    for k, v in pairs(form) do
      fields[#fields + 1] = k .. "=" .. jarvis.urlencode(tostring(v))
    end
    local result = jarvis.fetch(API_BASE .. "/play-audio", {
      method = "POST",
      timeout_ms = 1800,
      body = table.concat(fields, "&"),
      headers = {
        Authorization = "OAuth " .. owner,
        ["Content-Type"] = "application/x-www-form-urlencoded",
        ["X-Yandex-Music-Client"] = "Web",
      },
    })
    if result.ok and result.status ~= 204 then
      local decoded, value = pcall(jarvis.json.decode, result.body or "")
      local accepted = decoded and (value == "ok" or type(value) == "table" and value.result == "ok")
      if not accepted and trim(result.body) ~= "ok" then return { ok = false, status = result.status } end
    end
    return result
  end

  local function flush()
    if not enabled() then
      pending, live = {}, nil
      return
    end
    before()
    local now = jarvis.now()
    if #pending == 0 or now < retry then return end
    local owner, batch = pending[1].owner, {}
    local registered, uid = false, nil
    for _, account in ipairs(account_sessions) do
      if account.token == owner then
        registered, uid = true, account.uid
      end
    end
    if legacyOwner and legacyOwner ~= owner then legacyOwner = nil end
    if not registered or now - pending[1].at > 300000 then
      table.remove(pending, 1)
      counts.dropped = counts.dropped + 1
      return
    end
    for i, row in ipairs(pending) do
      if row.owner ~= owner or i > 12 then break end
      batch[i] = row.body
    end
    local ok, response
    if legacyOwner == owner then
      batch = { batch[1] }
      ok, response = pcall(single, owner, uid, batch[1])
    else
      ok, response = pcall(jarvis.fetch, API_BASE .. "/plays?clientNow=" .. jarvis.urlencode(stamp()), {
        method = "POST",
        timeout_ms = 1800,
        body = jarvis.json.encode({ plays = batch }),
        headers = {
          Authorization = "OAuth " .. owner,
          ["Content-Type"] = "application/json",
          ["X-Yandex-Music-Client"] = "Web",
        },
      })
      if
        ok
        and type(response) == "table"
        and (response.status == 400 or response.status == 404 or response.status == 415)
      then
        legacyOwner = owner
        counts.http = response.status
        jarvis.log("[SNR93 history] batch HTTP " .. response.status .. " switching to single")
        return
      end
    end
    local code = ok and type(response) == "table" and tonumber(response.status) or 0
    counts.http = code
    if ok and type(response) == "table" and response.ok then
      if counts.sent == 0 then jarvis.log("[SNR93 history] accepted HTTP " .. code) end
      counts.sent = counts.sent + #batch
    else
      counts.failures = counts.failures + 1
      pending[1].tries = pending[1].tries + 1
      if (code == 0 or code >= 500 or code == 429) and pending[1].tries < 4 then
        retry = now + (code == 429 and 60000 or 3000 * 2 ^ pending[1].tries)
        return
      end
      counts.dropped = counts.dropped + #batch
      if counts.failures <= 3 then jarvis.log("[SNR93 history] HTTP " .. code) end
    end
    for i = 1, #batch do
      table.remove(pending, 1)
    end
  end
  return {
    before = before,
    begin = begin,
    close = close,
    flush = flush,
    stats = counts,
    pause = function()
      before()
      if live then live.pause = true end
    end,
    configure = function()
      if not enabled() then
        live, pending, legacyOwner = nil, {}, nil
      end
    end,
  }
end)()

-- Индексы в таблице order соответствуют порядку воспроизведения, в списке треков — исходному.
local order = { mode = "NONE" }
function order.set(enabled, indices)
  shuffle_enabled = enabled == true
  order.queue, order.indices = playback_queue, indices
  if shuffle_enabled and not indices then
    local seq = { playback_index }
    for i = 1, #playback_queue do
      if i ~= playback_index then seq[#seq + 1] = i end
    end
    for i = #seq, 3, -1 do
      local j = math.random(2, i)
      seq[j], seq[i] = seq[i], seq[j]
    end
    order.indices = seq
  end
  played_set = {}
end
function order.seq()
  if not shuffle_enabled or wave_mode or not playback_queue[playback_index] then return end
  if order.queue ~= playback_queue or not order.indices or #order.indices ~= #playback_queue then order.set(true) end
  return order.indices
end
function order.step(direction)
  local seq = order.seq()
  local at = playback_index
  if seq then
    for i, n in ipairs(seq) do
      if n == playback_index then
        at = i
        break
      end
    end
  end
  at = at + direction
  if order.mode == "ALL" and #playback_queue > 0 then at = (at - 1) % #playback_queue + 1 end
  if at >= 1 and at <= #playback_queue then return seq and seq[at] or at end
end
