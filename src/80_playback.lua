local function play_track(track, start_sec, opts)
  opts = type(opts) == "table" and opts or {}
  local track_id = tostring(track.id or ""):match("^([^:]+)")
  if not track_id or track_id == "" then return nil, "У трека отсутствует ID." end
  stream_diag = "ID=" .. track_id .. " | запрос потока"
  local url, err, source = resolve_stream_url(track_id, false)
  if not url then stream_diag = stream_diag .. " | ошибка получения потока"; return nil, err end

  history.before()
  local ok_play, result = pcall(jarvis.audio.play, url, {
    start_sec = tonumber(start_sec) or 0,
    duration = tonumber(track.durationMs) and tonumber(track.durationMs) / 1000 or nil
  })
  if (not ok_play) or type(result) ~= "table" or result.ok == false then
    -- Если это была замена FkCensorData — пробуем оригинальный поток Яндекса.
    if source == "fck" then
      dev_log("FkCensor: play упал, откат на Яндекс ID=" .. track_id)
      ai_log("FkCensorData: поток не запустился, откат на Яндекс, ID=" .. track_id)
      stream_diag = stream_diag .. " | FkCensorData не запустился, откат на Яндекс"
      local url2, err2 = resolve_stream_url(track_id, true)
      if url2 then
        local ok_play2, result2 = pcall(jarvis.audio.play, url2, {
          start_sec = tonumber(start_sec) or 0,
          duration = tonumber(track.durationMs) and tonumber(track.durationMs) / 1000 or nil
        })
        if ok_play2 and type(result2) == "table" and result2.ok ~= false then
          ok_play, result = ok_play2, result2
          source = "yandex"
        else
          return nil, "Не удалось запустить ни замену, ни оригинальный поток Яндекса."
        end
      else
        return nil, err2 or "Не удалось получить оригинальный поток Яндекса после сбоя замены."
      end
    else
      return nil, "Не удалось запустить потоковое воспроизведение."
    end
  end

  if not wave_mode and rotor.owner then rotor.reset() end
  active_generation = result.generation
  playback_access_token = request_access_token or setting("access_token")
  for _, account in ipairs(account_sessions) do
    if account.token == playback_access_token then playback_account_uid = account.uid; break end
  end
  pcm_released = true
  local item = build_track_item(track)
  local artists = extract_artists(track)
  local title = tostring(track.title or "трек")
  local new_track = item or {
    ID = track_id,
    Title = title,
    Author = table.concat(artists, ", "),
    Album = "",
    Duration = tonumber(track.durationMs) and tonumber(track.durationMs) / 1000 or 0,
    Art = "",
    Thumb = "",
    Url = "https://music.yandex.ru/track/" .. track_id
  }
  if opts.rotor_id then new_track.RotorID = opts.rotor_id end
  if opts.wave_batch_id then
    new_track.WaveBatchId = opts.wave_batch_id
  elseif wave_mode and current_track and current_track.ID == new_track.ID then
    new_track.WaveBatchId = current_track.WaveBatchId
  end

  if not opts.skip_history and current_track and current_track.ID ~= "" and current_track.ID ~= new_track.ID then
    push_history(current_track)
  end

  new_track.ArtistId = type(track.artists) == "table" and type(track.artists[1]) == "table" and track.artists[1].id or nil
  history.begin(new_track, source, tonumber(start_sec) or 0, opts.resume, opts.reason, opts.repeated)
  current_track = new_track
  paused_position = tonumber(start_sec) or 0
  is_paused = false
  if wave_mode then
    remember_wave_track(track_id)
    if wave_last_track_id ~= track_id then
      wave_last_track_id = track_id
      send_wave_feedback("trackStarted", new_track.RotorID or track_id, nil, new_track.WaveBatchId)
    end
  end
  local src_note = source == "fck" and " (без цензуры)" or ""
  dev_log("play_track OK: ID=" .. track_id .. " source=" .. tostring(source))
  return "Включаю " .. title .. (#artists > 0 and (" — " .. table.concat(artists, ", ")) or "") .. src_note .. ".", nil
end

local function pick_next_index() return order.step(1) end

-- Атомарно запускает трек из очереди и обновляет playback_queue/playback_index только после успеха
local function play_queue_index(queue, index, shuffle_flag, opts)
  if type(queue) ~= "table" or #queue == 0 then
    return nil, "Очередь пуста."
  end
  local idx = tonumber(index) or 1
  if shuffle_flag == true then
    idx = math.random(1, #queue)
  end
  local entry = queue[idx]
  if not entry then return nil, "Выбранный трек не найден в очереди." end
  local source_track, err = playlist_track_by_id(entry.ID)
  if not source_track then return nil, err end
  local msg, play_err = play_track(source_track, 0, opts)
  if play_err then return nil, play_err end

  local changed = queue ~= playback_queue
  playback_queue = queue
  playback_index = idx
  if changed or shuffle_flag ~= nil then
    order.set(shuffle_flag == true)
    playback_history = {}
  end
  played_set[idx] = true
  return msg, nil
end

local function play_album_query(query)
  local albums, search_error = search_albums(query)
  if not albums then return nil, search_error end
  local album = albums[1]
  if not album then return nil, "Не нашёл альбом «" .. trim(query) .. "» в Яндекс Музыке." end
  if album.Single then
    for _, candidate in ipairs(albums) do
      if not candidate.Single and norm_cmd(candidate.Title) == norm_cmd(album.Title) then
        album = candidate
        break
      end
    end
  end
  local items, tracks_error, title = album_track_items(album.ID)
  if not items then return nil, tracks_error end
  if #items == 0 then return nil, "В альбоме «" .. (title ~= "" and title or album.Title) .. "» нет доступных треков." end
  wave_mode = false
  liked_follow = nil
  local message, play_error = play_queue_index(items, 1, false, nil)
  if not message then return nil, play_error end
  return message, nil, album
end

local function play_playlist_query(query)
  local playlists, search_error = search_playlists(query)
  if not playlists then return nil, search_error end
  if #playlists == 0 then return nil, "Не нашёл подходящий плейлист по запросу «" .. trim(query) .. "»." end
  local last_error
  for i = 1, math.min(#playlists, 5) do
    local playlist = playlists[i]
    local items, err = playlist_items(playlist.owner, playlist.kind)
    if items and #items > 0 then
      wave_mode = false
      liked_follow = nil
      local message, play_error = play_queue_index(items, 1, false, nil)
      if not message then return nil, play_error end
      return message, nil, playlist
    end
    last_error = err or last_error
  end
  return nil, last_error or "В найденных плейлистах нет доступных треков."
end

local function play_wave_non_ai(queue, start_index, opts)
  prune_wave_history(jarvis.now())
  local q = queue or playback_queue
  local idx = tonumber(start_index) or 1
  local skipped = 0

  while skipped < MAX_AI_SKIPS do
    if not q[idx] then
      local tail = q[#q]
      local last_id = (tail and (tail.RotorID or tail.ID))
        or (current_track and (current_track.RotorID or current_track.ID))
        or wave_seen_order[#wave_seen_order]
      local new_items, err, batch_id = rotor.fetch(last_id)
      if not new_items then return nil, err end
      wave_batch_id = batch_id
      played_set = {}
      q, idx = new_items, 1
    else
      local entry = q[idx]
      local entry_id = tostring(entry.ID or "")
      if wave_mode and not entry.ManualNext and (wave_seen_ids[entry_id] or wave_session_seen[entry_id]) then
        idx = idx + 1
        skipped = skipped + 1
      else
        local source_track = playlist_track_by_id(entry.ID)
        if not source_track then
          idx = idx + 1
          skipped = skipped + 1
        elseif should_skip_ai(source_track, entry) then
          idx = idx + 1
          skipped = skipped + 1
        else
          local play_opts = {}
          if type(opts) == "table" then
            for key, value in pairs(opts) do play_opts[key] = value end
          end
          play_opts.wave_batch_id = entry.WaveBatchId
          play_opts.rotor_id = entry.RotorID
          local msg, play_err = play_track(source_track, 0, play_opts)
          if play_err then return nil, play_err end
          playback_queue = q
          playback_index = idx
          played_set[idx] = true
          if idx > 1 then
            for _ = 1, idx - 1 do table.remove(q, 1) end
            playback_index = 1
            played_set = { [1] = true }
          end
          return msg, nil
        end
      end
    end
  end

  return nil, "Не удалось подобрать новый трек в «Моей волне» (лимит попыток " .. tostring(MAX_AI_SKIPS) .. ")."
end

-- Перезапускает текущий трек с начала (0 сек)
local function restart_current_track()
  if not current_track or tostring(current_track.ID or "") == "" then
    return nil, "Сейчас ничего не играет."
  end
  local source_track, err = playlist_track_by_id(current_track.ID)
  if not source_track then return nil, err end
  local _, play_err = play_track(source_track, 0, { skip_history = true })
  if play_err then return nil, play_err end
  return "Включаю «" .. tostring(current_track.Title or "трек") .. "» сначала.", nil
end

-- Переключает на предыдущий трек из истории или очереди
local function play_previous_track()
  if not wave_mode and #playback_queue > 1 then
    local prev = order.step(-1)
    if prev then return play_queue_index(playback_queue, prev, nil, { skip_history=true, reason="back_skip" }) end
    return nil, "Нет предыдущего трека."
  end
  local prev_item = nil
  local prev_idx = nil

  while #playback_history > 0 do
    local candidate = table.remove(playback_history)
    if candidate and candidate.ID and candidate.ID ~= "" and (not current_track or candidate.ID ~= current_track.ID) then
      prev_item = candidate
      break
    end
  end

  if prev_item then
    for i = 1, #playback_queue do
      if playback_queue[i] and playback_queue[i].ID == prev_item.ID then
        prev_idx = i
        break
      end
    end
    local source_track, err = playlist_track_by_id(prev_item.ID)
    if not source_track then return nil, err end
    local msg, play_err = play_track(source_track, 0, { skip_history = true })
    if play_err then return nil, play_err end
    if prev_idx then
      playback_index = prev_idx
    end
    return msg, nil
  end

  if #playback_queue > 1 and playback_index > 1 then
    return play_queue_index(playback_queue, playback_index - 1, nil, { skip_history = true })
  end

  return nil, "Нет предыдущего трека в истории."
end

-- Запускает «Мою волну», исключая треки, сыгранные за последние 24 часа.
local function start_my_wave(speaker_id, seed)
  prune_wave_history(jarvis.now())
  speaker_id = speaker_id or active_speaker_id
  local saved={wave_mode,wave_speaker_id,wave_batch_id,wave_last_track_id,wave_session_seen,rotor}
  local function restore()
    wave_mode,wave_speaker_id,wave_batch_id,wave_last_track_id,wave_session_seen,rotor=table.unpack(saved,1,6)
  end
  local draft={}
  for k,v in pairs(rotor) do draft[k]=v end
  rotor=draft
  wave_speaker_id = speaker_id ~= nil and tostring(speaker_id) ~= "" and tostring(speaker_id) or nil
  wave_mode = true
  wave_batch_id = nil
  wave_last_track_id = nil
  wave_session_seen = {}
  rotor.reset(request_access_token or setting("access_token"), seed)
  local items, err, batch_id = rotor.fetch(not seed and wave_seen_order[#wave_seen_order] or nil, nil, true)
  if not items then
    restore()
    return nil, err
  end
  wave_batch_id = batch_id
  local msg, play_err = play_wave_non_ai(items, 1, nil)
  if play_err then
    restore()
    return nil, play_err
  end
  order.set(false)
  order.mode="NONE"
  return msg or "Включаю Мою волну.", nil
end

-- Дозагружает следующую порцию треков для «Моей волны» или двигает обычную очередь
local function advance_wave_or_queue(is_skip)
  history.before()
  if not is_skip then
    history.close("finish")
    if order.mode=="ONE" and current_track then
      local item,err = playlist_track_by_id(current_track.ID)
      if not item then return nil,err end
      if wave_mode then send_wave_feedback("trackFinished",current_track.RotorID or current_track.ID,current_track.Duration,current_track.WaveBatchId) end
      wave_last_track_id=nil
      return play_track(item,0,{skip_history=true,repeated=true})
    end
  end
  if current_track and wave_mode then
    local ok_state, audio = pcall(jarvis.audio.state)
    local pos = (ok_state and type(audio) == "table") and (tonumber(audio.pos) or 0) or 0
    if not is_skip and pos <= 0 and ok_state and type(audio) == "table" and audio.ended and (audio.error or "") == "" then
      pos = tonumber(current_track.Duration) or 0
    end
    send_wave_feedback(is_skip and "skip" or "trackFinished", current_track.RotorID or current_track.ID, pos, current_track.WaveBatchId)
  end

  if wave_mode then
    local seen_count = 0
    for _ in pairs(wave_session_seen) do seen_count = seen_count + 1 end
    if seen_count > 30 then
      wave_session_seen = {}
    end
    return play_wave_non_ai(playback_queue, playback_index + 1, {reason="skip"})
  end

  local next_idx = pick_next_index()
  if next_idx then
    return play_queue_index(playback_queue, next_idx, nil, {reason="skip"})
  end

  return nil, "Очередь закончилась."
end

-- Добавляет текущий трек (и при необходимости артистов) в локальный анти-ИИ список и переключает
local function mark_current_as_ai(include_artists)
  if not current_track or tostring(current_track.ID or "") == "" then
    return "Сейчас ничего не играет."
  end
  local id = tostring(current_track.ID)
  ai_blocked_tracks[id] = true
  local ids = {}
  for k in pairs(ai_blocked_tracks) do ids[#ids + 1] = k end
  pcall(jarvis.store.set, "ai_blocked_tracks_json", jarvis.json.encode(ids))

  if include_artists and tostring(current_track.Author or "") ~= "" then
    for artist in tostring(current_track.Author):gmatch("[^,]+") do
      local key = norm_cmd(artist)
      if key ~= "" then ai_blocked_artists[key] = true end
    end
    local names = {}
    for k in pairs(ai_blocked_artists) do names[#names + 1] = k end
    pcall(jarvis.store.set, "ai_blocked_artists_json", jarvis.json.encode(names))
  end

  local _, err = advance_wave_or_queue(true)
  return err or "Трек добавлен в список ИИ, переключаю дальше."
end

-- Полный сброс состояния плеера при остановке или выходе из аккаунта
local function reset_playback()
  history.close()
  order.mode,order.indices,order.queue,shuffle_enabled="NONE",nil,nil,false
  current_track = nil
  playback_queue, playback_index = {}, 0
  playback_history = {}
  paused_position, is_paused = 0, false
  pcm_released = true
  active_generation = nil
  played_set = {}
  wave_mode = false
  rotor.reset()
  wave_speaker_id = nil
  wave_batch_id = nil
  wave_last_track_id = nil
  wave_session_seen = {}
  playback_access_token = nil
  playback_account_uid = nil
end

-- Фоновый таймер: отслеживает окончание текущего трека по ended + generation и включает следующий
local function audio_generation_matches(audio)
  if type(audio) ~= "table" then return false end
  local expected = tonumber(active_generation)
  local actual = tonumber(audio.generation)
  return expected ~= nil and actual ~= nil and expected == actual
end

local function ensure_watch_timer()
  if watch_timer_id ~= nil or not jarvis.timers or not jarvis.timers.every then return end
  local ok, id = pcall(jarvis.timers.every, 1500, function()
    pcall(history.flush)
    if advancing_queue or is_paused or not current_track or #playback_queue == 0 then return end
    local ok_state, audio = pcall(jarvis.audio.state)
    if not ok_state or type(audio) ~= "table" then return end
    if not audio_generation_matches(audio) then
      reset_playback()
      return
    end
    if wave_mode and not audio.ended then rotor.fill(playback_queue) end
    if audio.ended == true then
      advancing_queue = true
      local previous_token = request_access_token
      request_access_token = playback_access_token
      local ok_next, message, err = pcall(advance_wave_or_queue, audio.error ~= nil and audio.error ~= "")
      request_access_token = previous_token
      if not ok_next or not message then
        is_paused = true
        stream_diag = stream_diag .. " | автопереход остановлен"
      end
      advancing_queue = false
    end
  end)
  if ok then watch_timer_id = id end
end

-- Собирает снимок состояния плеера для ядра и панели YaJarvis
local ynison
local function music_state()
  local ok_audio, audio = pcall(jarvis.audio.state)
  audio = (ok_audio and type(audio) == "table") and audio or {}
  local owns_audio = is_paused or (current_track ~= nil and audio_generation_matches(audio))
  local track = owns_audio and current_track or { ID = "", Title = "", Author = "", Duration = 0 }
  local next_items = {}
  if owns_audio then
    local seq=order.seq()
    local at=playback_index
    if seq then for i,n in ipairs(seq) do if n==playback_index then at=i; break end end end
    for i=at+1,math.min(#playback_queue,at+50) do
      next_items[#next_items+1]=playback_queue[seq and seq[i] or i]
    end
  end
  local has_active_track = owns_audio and current_track ~= nil and tostring(current_track.ID or "") ~= ""
  local is_playing = owns_audio and (audio.playing == true or (has_active_track and audio.playing == nil and audio.ended ~= true)) and not is_paused

  local wave_queue = owns_audio and (wave_mode and -1 or math.max(0, #playback_queue - playback_index)) or 0
  local wave_next = not owns_audio and empty_array() or (#next_items > 0 and next_items or empty_array())
  local filter_ai_for_wave = wave_mode and ai_filter_enabled_for(wave_speaker_id) or false

  return {
    source = "yandex-music-snr93",
    source_name = "Яндекс Музыка SNR93",
    ynison = ynison.stats(),
    play_history = history.stats, repeat_mode = order.mode, wave_seed = wave_mode and rotor.seed or nil,
    active = has_active_track,
    playing = is_playing,
    paused = is_paused,
    pcm_released = pcm_released,
    loading = owns_audio and audio.buffering == true or false,
    track = track,
    cur = track,
    album = tostring(track.Album or ""),
    cover = tostring(track.Art or ""),
    link = tostring(track.Url or ""),
    pos = is_paused and paused_position or (owns_audio and (tonumber(audio.pos) or 0) or 0),
    dur = (owns_audio and tonumber(audio.dur)) or tonumber(track.Duration) or 0,
    next = wave_next,
    queue = wave_queue,
    wave = wave_mode,
    rotor = wave_mode and rotor.stats or nil,
    ["repeat"] = order.mode~="NONE",
    shuffle = shuffle_enabled,
    skip_ai_in_wave = filter_ai_for_wave,
    ai_debug = ai_debug,
    ai_filter_status = filter_ai_for_wave and "Фильтр ИИ (Slopless): ВКЛЮЧЁН" or "Фильтр ИИ (Slopless): ВЫКЛЮЧЕН",
    liked = liked_cache[tostring(track.ID or "")] == true,
    history = #playback_history > 0 and playback_history or empty_array(),
    error = owns_audio and tostring(audio.error or "") or ""
  }
end

-- Краткое описание текущего трека для текстовых ответов ИИ-агента
local function now_playing_text()
  if not current_track or tostring(current_track.ID or "") == "" then
    return "Сейчас ничего не играет."
  end
  local title = tostring(current_track.Title or "Без названия")
  local author = tostring(current_track.Author or "")
  local mode = wave_mode and "Моя волна" or (shuffle_enabled and "в разнобой" or "очередь")
  local status = is_paused and "на паузе" or "играет"
  local artist_part = author ~= "" and (" — " .. author) or ""
  return "Сейчас " .. status .. ": " .. title .. artist_part .. " (ID " .. tostring(current_track.ID) .. ", режим: " .. mode .. ")."
end

-- Извлекает OAuth access_token из полного URL редиректа, заголовка или строки
local function extract_token(value)
  local token = tostring(value or ""):match("[?&#]access_token=([^&#]+)")
  if token then return token end
  token = tostring(value or ""):match("^%s*[Oo][Aa][Uu][Tt][Hh]%s+(.+)$")
  if token then return token end
  return trim(value)
end
