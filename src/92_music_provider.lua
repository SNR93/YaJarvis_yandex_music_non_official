  music = function(req)
    req = type(req) == "table" and req or {}
    local op = tostring(req.op or "state")
    local args = type(req.args) == "table" and req.args or {}
    local remembered, remember_error = remember_speaker(args.speaker)
    if not remembered then return { error = remember_error, state = music_state() } end
    local stale_audio = false
    if current_track and not is_paused then
      local ok_audio, audio = pcall(jarvis.audio.state)
      if ok_audio and type(audio) == "table" and not audio_generation_matches(audio) then
        reset_playback()
        stale_audio = true
      end
    end
    local playback_control = op == "like" or op == "unlike" or op == "dislike" or op == "stop" or op == "pause" or op == "resume" or op == "seek" or op == "restart" or op == "next" or op == "related" or op == "prev"
    if stale_audio and (op == "stop" or op == "pause" or op == "resume" or op == "seek" or op == "restart" or op == "next" or op == "related" or op == "prev") then
      return { error = "Текущий трек уже заменён другим источником.", state = music_state() }
    end
    local needs_account = op == "like" or op == "unlike" or op == "dislike" or op == "resume" or op == "seek" or op == "restart" or op == "next" or op == "related" or op == "prev" or op == "library" or op == "playlist_items" or op == "playlist_tracks" or op == "search" or op == "play" or op == "play_liked" or op == "play_playlist" or op == "play_album" or op == "play_track" or op == "play_id"
    if #account_sessions > 0 and needs_account then
      local selected, account_error
      local account_hint = trim(args.account)
      if account_hint == "" and op == "play" then
        local query = strip_wake_prefix(norm_cmd(args.query))
        account_hint = query:match("^включи мою волну%s+для%s+(.+)$")
          or query:match("^включи волну%s+для%s+(.+)$")
          or query:match("^мою волну%s+для%s+(.+)$") or ""
      end
      if account_hint ~= "" then
        selected = find_account(account_hint)
        if not selected then selected, account_error = find_account_by_name(account_hint) end
        if selected then
          request_access_token = selected.token
          active_speaker_id = selected.speaker_id and tostring(selected.speaker_id) or nil
        end
      else
        selected, account_error = select_account(args.speaker, playback_control)
      end
      if account_error then return { error = account_error, state = music_state() } end
    end
    local state = music_state()

    if op == "play" and args.id ~= nil then
      local id_str = tostring(args.id)
      if id_str == "liked" then
        op = "play_liked"
      elseif id_str == WAVE_STATION or id_str == "my_wave" then
        local msg, err = start_my_wave()
        if err then return { error = err, state = state } end
        return { value = msg, state = music_state() }
      elseif id_str:match("^album:") then
        args.id = id_str:sub(7)
        op = "play_album"
      else
        local owner = playlist_id_parts(args.id)
        op = owner and "play_playlist" or "play_id"
      end
    end

    if op == "state" or op == "snapshot" then
      return { state = state, value = state }
    end

    if op == "shuffle" then
      shuffle_enabled = args.enabled == nil and (not shuffle_enabled) or (args.enabled == true)
      played_set = {}
      return { state = music_state(), value = shuffle_enabled }
    end

    if op == "like" or op == "unlike" or op == "dislike" then
      local id = tostring(args.id or args.track_id or (current_track and current_track.ID) or "")
      local msg, err = set_track_reaction(id, op)
      if err then return { error = err, state = state } end
      return { value = msg, state = music_state() }
    end

    if op == "library" then
      local playlists, err = playlist_library()
      if not playlists then return { error = err, state = state } end
      return {
        value = {
          liked = true,
          playlists = playlists,
          items = playlists,
          albums = empty_array(),
          artists = empty_array()
        },
        state = state
      }
    end

    if op == "playlist_items" or op == "playlist_tracks" then
      local id_str = tostring(args.id or "")
      local library_kind, library_uid, library_playlist_kind = library_item_parts(id_str)
      if library_kind == "profile" then
        local account, account_error = select_account_uid(library_uid)
        if not account then return { error = account_error, state = state } end
        local items, err = account_playlist_library(account)
        if not items then return { error = err, state = state } end
        local title = trim(account.speaker_name or account.label or "Пользователь")
        return { value = { items = items, tracks = items, title = title }, state = state }
      elseif library_kind == "liked" then
        local account, account_error = select_account_uid(library_uid)
        if not account then return { error = account_error, state = state } end
        local items, err = liked_items()
        if not items then return { error = err, state = state } end
        return { value = { items = items, tracks = items, title = "Мне нравится" }, state = state }
      elseif library_kind == "playlist" then
        local account, account_error = select_account_uid(library_uid)
        if not account then return { error = account_error, state = state } end
        local items, err, title = playlist_items(library_uid, library_playlist_kind)
        if not items then return { error = err, state = state } end
        return { value = { items = items, tracks = items, title = title }, state = state }
      elseif library_kind == "wave" then
        local account, account_error = select_account_uid(library_uid)
        if not account then return { error = account_error, state = state } end
        local items, err = fetch_wave_batch(nil, { allow_seen_fallback = false })
        if not items then return { error = err, state = state } end
        return { value = { items = items, tracks = items, title = "Моя волна" }, state = state }
      end
      if id_str == "liked" then
        local items, err = liked_items()
        if not items then return { error = err, state = state } end
        return { value = { items = items, tracks = items, title = "Мне нравится" }, state = state }
      end
      if id_str == WAVE_STATION or id_str == "my_wave" then
        local items, err = fetch_wave_batch(nil, { allow_seen_fallback = false })
        if not items then return { error = err, state = state } end
        return { value = { items = items, tracks = items, title = "Моя волна" }, state = state }
      end
      local owner, kind = playlist_id_parts(args.id)
      if not owner then return { error = "Некорректный ID плейлиста.", state = state } end
      local items, err, title = playlist_items(owner, kind)
      if not items then return { error = err, state = state } end
      return { value = { items = items, tracks = items, title = title }, state = state }
    end

    if op == "search" then
      local query = trim(args.query)
      if query == "" then
        return { value = { items = empty_array(), tracks = empty_array(), albums = empty_array(), playlists = empty_array() }, state = state }
      end
      local requested_kind = trim(args.kind)
      local search_type = (requested_kind == "track" or requested_kind == "album" or requested_kind == "playlist")
        and requested_kind or "all"
      local data, err = get_json("/search?type=" .. jarvis.urlencode(search_type) .. "&text=" .. jarvis.urlencode(query) .. "&page=0", ACCOUNT_BASE)
      if err then return { error = err, state = state } end
      local result = type(data.result) == "table" and data.result or data
      local tracks, albums, playlists = {}, {}, {}

      local track_entries, album_entries = {}, {}
      if search_type == "track" or search_type == "all" then
        local track_block = type(result.tracks) == "table" and result.tracks or {}
        if type(track_block.results) == "table" then
          for _, entry in ipairs(track_block.results) do track_entries[#track_entries + 1] = entry end
        end
      end
      if search_type == "album" or search_type == "all" then
        local album_block = type(result.albums) == "table" and result.albums or {}
        if type(album_block.results) == "table" then
          for _, entry in ipairs(album_block.results) do album_entries[#album_entries + 1] = entry end
        end
      end

      -- YamSync получает типизированный массив results, а старый формат API
      -- группирует те же результаты по ключам tracks, albums и playlists.
      if (search_type == "all" or search_type == "track" or search_type == "album" or search_type == "playlist")
        and type(result.results) == "table" then
        local typed_tracks, typed_playlists = {}, {}
        for i = 1, #result.results do
          local entry = result.results[i]
          if type(entry) == "table" then
            if (search_type == "track" or search_type == "all") and entry.type == "track" and type(entry.track) == "table" then
              typed_tracks[#typed_tracks + 1] = entry.track
            elseif (search_type == "album" or search_type == "all") and entry.type == "album" and type(entry.album) == "table" then
              album_entries[#album_entries + 1] = entry.album
            elseif (search_type == "playlist" or search_type == "all") and entry.type == "playlist" then
              typed_playlists[#typed_playlists + 1] = entry
            end
          end
        end
        if #typed_tracks > 0 then track_entries = typed_tracks end
        if #typed_playlists > 0 then
          local typed_result = { results = typed_playlists }
          playlists = playlist_items_from_search_result(typed_result, search_type == "all" and 6 or 20)
        end
      end
      tracks = track_items_from_data(track_entries)

      local seen_albums = {}
      for i = 1, #album_entries do
        local raw = album_entries[i]
        local album = type(raw) == "table" and (type(raw.album) == "table" and raw.album or raw) or nil
        if album then
          local id = tostring(album.id or album.ID or "")
          local title = trim(album.title or album.Title)
          if id ~= "" and title ~= "" and not seen_albums[id] and album.available ~= false then
            seen_albums[id] = true
            local artists = {}
            if type(album.artists) == "table" then
              for j = 1, math.min(#album.artists, 4) do
                local artist = album.artists[j]
                local name = type(artist) == "table" and artist.name or artist
                name = trim(tostring(name or ""))
                if name ~= "" then artists[#artists + 1] = name end
              end
            end
            local cover = track_cover_uri({}, album)
            local item = {
              kind = "album",
              ID = id,
              Title = title,
              Author = table.concat(artists, ", "),
              Album = title,
              Count = tostring(tonumber(album.trackCount) or 0),
              track_count = tonumber(album.trackCount) or 0,
              Year = tostring(tonumber(album.year) or ""),
              Art = cover,
              Thumb = cover,
              Url = "https://music.yandex.ru/album/" .. jarvis.urlencode(id)
            }
            albums[#albums + 1] = item
          end
        end
      end

      if search_type == "playlist" or search_type == "all" then
        local playlist_block = type(result.playlists) == "table" and result.playlists or {}
        local grouped_playlists = playlist_items_from_search_result({ playlists = playlist_block }, search_type == "all" and 6 or 20)
        local seen_playlists = {}
        for _, item in ipairs(playlists) do seen_playlists[item.ID] = true end
        for _, item in ipairs(grouped_playlists) do
          if not seen_playlists[item.ID] then
            seen_playlists[item.ID] = true
            playlists[#playlists + 1] = item
          end
        end
      end

      local function cap(items, maximum)
        while #items > maximum do table.remove(items) end
      end
      if search_type == "all" then
        cap(tracks, 8)
        cap(albums, 6)
        cap(playlists, 6)
      else
        cap(tracks, 20)
        cap(albums, 20)
        cap(playlists, 20)
      end

      local items = {}
      for i = 1, #tracks do items[#items + 1] = tracks[i] end
      for i = 1, #albums do items[#items + 1] = albums[i] end
      for i = 1, #playlists do items[#items + 1] = playlists[i] end
      return { value = { items = items, tracks = tracks, albums = albums, playlists = playlists }, state = state }
    end

    if op == "play" then
      local raw_query = trim(args.query)
      local q = strip_wake_prefix(norm_cmd(raw_query))
      local has_track_separator = raw_query:find("—", 1, true) ~= nil or raw_query:find(" - ", 1, true) ~= nil
      local album_query = q:match("^включи%s+альбом%s+(.+)$") or q:match("^альбом%s+(.+)$")
      local wave_owner = q:match("^включи%s+мою%s+волну%s+для%s+(.+)$")
        or q:match("^включи%s+волну%s+для%s+(.+)$")
        or q:match("^мою%s+волну%s+для%s+(.+)$")
      if wave_owner then
        local account, account_error = find_account_by_name(wave_owner)
        if not account then return { error = account_error, state = state } end
        request_access_token = account.token
        active_speaker_id = account.speaker_id and tostring(account.speaker_id) or nil
        local msg, err = start_my_wave(active_speaker_id)
        if err then return { error = err, state = state } end
        return { value = msg, state = music_state() }
      elseif q == "liked" or q == "мне нравится" or q == "включи мне нравится" then
        op = "play_liked"
      elseif q == "моя волна" or q == "включи мою волну" or q == "волна" then
        local msg, err = start_my_wave()
        if err then return { error = err, state = state } end
        return { value = msg, state = music_state() }
      elseif album_query or trim(args.kind) == "album" then
        local query = album_query or q:gsub("^включи%s+", "")
        local msg, err = play_album_query(query)
        if err then return { error = err, state = state } end
        return { value = current_track or msg, state = music_state() }
      elseif trim(args.kind) == "playlist" or (is_playlist_intent(q) and not has_track_separator) then
        local query = q:gsub("^включи%s+мне%s+", ""):gsub("^включи%s+", "")
          :gsub("^плейлист%s+", ""):gsub("^подборку%s+", "")
        local msg, err, playlist = play_playlist_query(query, args.shuffle, args.queue == true)
        if err then return { error = err, state = state } end
        if playlist and current_track then current_track.Playlist = playlist.title end
        return { value = current_track or msg, state = music_state() }
      elseif raw_query ~= "" then
        local search_q = q:match("^трек%s+(.+)$") or q:gsub("^включи%s+", "")
        local data, err = get_json("/search?type=track&text=" .. jarvis.urlencode(search_q) .. "&page=0", ACCOUNT_BASE)
        if err then return { error = err, state = state } end
        local result = type(data.result) == "table" and data.result or data
        local block = type(result.tracks) == "table" and result.tracks or {}
        local items = track_items_from_data(block.results)
        if not items[1] then return { error = "Ничего не найдено в Яндекс Музыке.", state = state } end
        wave_mode = false
        local _, play_err = play_queue_index(items, 1, args.shuffle, nil)
        if play_err then return { error = play_err, state = state } end
        return { value = current_track, state = music_state() }
      elseif args.autoplay == true then
        op = "play_liked"
      else
        return { error = "Укажите трек или плейлист для воспроизведения.", state = state }
      end
    end

    if op == "play_album" then
      local album_id = trim(args.id):gsub("^album:", "")
      if album_id == "" then return { error = "Не указан ID альбома.", state = state } end
      local items, err = album_track_items(album_id)
      if not items then return { error = err, state = state } end
      if #items == 0 then return { error = "В альбоме нет доступных треков.", state = state } end
      wave_mode = false
      liked_follow = nil
      local _, play_err = play_queue_index(items, 1, false, nil)
      if play_err then return { error = play_err, state = state } end
      return { value = current_track, state = music_state() }
    end

    if op == "play_liked" or (op == "play_playlist" and tostring(args.id or "") == "liked") then
      local items, err = liked_items()
      if not items then return { error = err, state = state } end
      local index = math.floor(tonumber(args.index) or 0) + 1
      if not items[index] then return { error = "В разделе «Мне нравится» нет выбранного трека.", state = state } end
      wave_mode = false
      local _, play_err = play_queue_index(items, index, args.shuffle, nil)
      if play_err then return { error = play_err, state = state } end
      return { value = current_track, state = music_state() }
    end

    if op == "play_playlist" then
      local id_str = tostring(args.id or "")
      if id_str == "" then
        local query = trim(args.query)
        if query == "" then return { error = "Укажите название плейлиста или ID из результатов поиска.", state = state } end
        local message, err, playlist, track = play_playlist_query(query, args.shuffle, args.queue == true)
        if err then return { error = err, state = state } end
        return {
          value = {
            track = track or current_track,
            playlist = playlist and playlist.title or "",
            queued = args.queue == true and track ~= current_track
          },
          state = music_state()
        }
      end
      local album_id = id_str:match("^album:(.+)$")
      if album_id then
        local items, err = album_track_items(album_id)
        if not items then return { error = err, state = state } end
        if #items == 0 then return { error = "В альбоме нет доступных треков.", state = state } end
        wave_mode = false
        liked_follow = nil
        local _, play_err = play_queue_index(items, 1, false, nil)
        if play_err then return { error = play_err, state = state } end
        return { value = current_track, state = music_state() }
      end
      local library_kind, library_uid, library_playlist_kind = library_item_parts(id_str)
      if library_kind then
        local account, account_error = select_account_uid(library_uid)
        if not account then return { error = account_error, state = state } end
        if library_kind == "profile" or library_kind == "wave" then
          local msg, err = start_my_wave()
          if err then return { error = err, state = state } end
          return { value = msg, state = music_state() }
        end
        local items, err
        if library_kind == "liked" then
          items, err = liked_items()
        elseif library_kind == "playlist" then
          items, err = playlist_items(library_uid, library_playlist_kind)
        end
        if not items then return { error = err or "Не удалось загрузить плейлист.", state = state } end
        local index = math.floor(tonumber(args.index) or 0) + 1
        if not items[index] then return { error = "В плейлисте нет выбранного трека.", state = state } end
        wave_mode = false
        local _, play_err = play_queue_index(items, index, args.shuffle, nil)
        if play_err then return { error = play_err, state = state } end
        return { value = current_track, state = music_state() }
      end
      if id_str == WAVE_STATION or id_str == "my_wave" then
        local msg, err = start_my_wave()
        if err then return { error = err, state = state } end
        return { value = msg, state = music_state() }
      end
      local owner, kind = playlist_id_parts(args.id)
      if not owner then
        owner = tostring(args.owner or "")
        kind = tostring(args.kind or "")
      end
      if owner == "" or kind == "" then
        return { error = "Некорректный ID плейлиста.", state = state }
      end
      local items, err = playlist_items(owner, kind)
      if not items then return { error = err, state = state } end
      local index = math.floor(tonumber(args.index) or 0) + 1
      if not items[index] then return { error = "В плейлисте нет выбранного трека.", state = state } end
      wave_mode = false
      local _, play_err = play_queue_index(items, index, args.shuffle, nil)
      if play_err then return { error = play_err, state = state } end
      return { value = current_track, state = music_state() }
    end

    if op == "stop" then
      jarvis.audio.stop()
      reset_playback()
      return { state = music_state(), value = true }
    end

    if op == "pause" then
      if current_track then
        local audio = jarvis.audio.state()
        paused_position = tonumber(audio.pos) or 0
        is_paused = true
        pcm_released = false
        jarvis.audio.stop()
        pcm_released = true
      end
      return { state = music_state(), value = true }
    end

    if op == "resume" then
      if not current_track then return { state = state, error = "Нет трека для продолжения." } end
      local source_track, err = playlist_track_by_id(current_track.ID)
      if not source_track then return { state = state, error = err } end
      local _, play_error = play_track(source_track, paused_position, { skip_history = true })
      if play_error then return { error = play_error, state = state } end
      return { state = music_state(), value = current_track }
    end

    if op == "seek" then
      if not current_track then
        return { error = "Нет активного трека для перемотки.", state = state }
      end

      -- Ядро шлёт delta + abs:
      --   abs == true  -> delta это абсолютная позиция в секундах
      --   abs == false -> delta это относительная перемотка от текущей позиции
      local target_sec = nil
      local delta = tonumber(args.delta)
      local is_abs = args.abs == true

      if delta ~= nil then
        if is_abs then
          target_sec = delta
        else
          local ok_state, audio = pcall(jarvis.audio.state)
          local cur = (ok_state and type(audio) == "table") and (tonumber(audio.pos) or 0) or 0
          target_sec = cur + delta
        end
      end

      if target_sec == nil then
        target_sec = tonumber(args.position) or tonumber(req.position)
      end

      if target_sec == nil then
        return { error = "Не указана позиция для перемотки.", state = state }
      end

      if target_sec > 100000 then
        target_sec = target_sec / 1000
      end

      local dur = tonumber(state.dur) or tonumber(current_track.Duration) or 0
      target_sec = math.max(0, target_sec)
      if dur > 0 then
        target_sec = math.min(target_sec, math.max(0, dur - 1))
      end

      local source_track, err = playlist_track_by_id(current_track.ID)
      if not source_track then
        return { error = err, state = state }
      end

      local _, play_err = play_track(source_track, target_sec, { skip_history = true })
      if play_err then
        return { error = play_err, state = state }
      end

      paused_position = target_sec
      return { value = target_sec, state = music_state() }
    end

    if op == "restart" then
      local msg, err = restart_current_track()
      if err then return { error = err, state = state } end
      return { value = msg, state = music_state() }
    end

    if op == "next" or op == "related" then
      local _, play_error = advance_wave_or_queue(true)
      if play_error then return { error = play_error, state = state } end
      return { state = music_state(), value = current_track }
    end

    if op == "prev" then
      local _, play_error = play_previous_track()
      if play_error then return { error = play_error, state = state } end
      return { state = music_state(), value = current_track }
    end

    if op == "play_track" or op == "play_id" then
      local track_id = tostring(args.track_id or args.id or "")
      if track_id == "" then return { error = "Укажите ID трека.", state = state } end
      if wave_mode then
        local requested_id = track_id:match("^([^:]+)") or track_id
        for index, queued in ipairs(playback_queue) do
          local queued_id = tostring(queued and queued.ID or ""):match("^([^:]+)") or ""
          local rotor_id = tostring(queued and queued.RotorID or "")
          if queued_id == requested_id or rotor_id == track_id then
            if current_track and tostring(current_track.ID or "") == queued_id then
              local message, play_error = restart_current_track()
              if play_error then return { error = play_error, state = state } end
              return { value = message, state = music_state() }
            end
            local message, play_error = play_wave_non_ai(playback_queue, index, nil)
            if play_error then return { error = play_error, state = state } end
            return { value = message, state = music_state() }
          end
        end
      end
      local library_kind, library_uid, library_playlist_kind = library_item_parts(track_id)
      if library_kind then
        local account, account_error = select_account_uid(library_uid)
        if not account then return { error = account_error, state = state } end
        if library_kind == "profile" or library_kind == "wave" then
          local msg, err = start_my_wave()
          if err then return { error = err, state = state } end
          return { value = msg, state = music_state() }
        end
        local items, err
        if library_kind == "liked" then
          items, err = liked_items()
        elseif library_kind == "playlist" then
          items, err = playlist_items(library_uid, library_playlist_kind)
        end
        if not items then return { error = err or "Не удалось загрузить плейлист.", state = state } end
        if not items[1] then return { error = "Плейлист пуст.", state = state } end
        wave_mode = false
        local message, play_error = play_queue_index(items, 1, nil, nil)
        if play_error then return { error = play_error, state = state } end
        return { value = message, state = music_state() }
      end
      local result, err = playlist_track_by_id(track_id)
      if err then return { error = err, state = state } end
      local item = build_track_item(result) or { ID = track_id }
      wave_mode = false
      local message, play_error = play_track(result, 0, nil)
      if play_error then return { error = play_error, state = state } end
      playback_queue = { item }
      playback_index = 1
      played_set = { [1] = true }
      return { value = message, state = music_state() }
    end

    return { error = "Операция плеера не поддерживается: " .. op, state = state }
  end
}
