local function playlist_list()
  local uid, uid_error = account_uid()
  if not uid then return nil, uid_error end

  local data, err = get_json("/users/" .. jarvis.urlencode(uid) .. "/playlists/list")
  if err then return nil, err end
  local result = type(data.result) == "table" and data.result or data
  if type(result) ~= "table" then
    return nil, "Не удалось разобрать список плейлистов."
  end
  return result, nil, uid
end

-- Формирует текстовый список плейлистов для голоса и чата
local function playlist_text()
  local playlists, err = playlist_list()
  if err then return err end
  if #playlists == 0 then return "В аккаунте не найдено плейлистов." end

  local lines = {}
  local limit = math.min(#playlists, 20)
  for i = 1, limit do
    local playlist = playlists[i]
    if type(playlist) == "table" then
      local title = tostring(playlist.title or playlist.name or ("Плейлист " .. i))
      local count = tonumber(playlist.trackCount or playlist.track_count)
      local kind = playlist.kind or playlist.id
      local suffix = count and (", треков: " .. tostring(count)) or ""
      if kind ~= nil then
        suffix = suffix .. ", номер " .. tostring(kind)
      end
      lines[#lines + 1] = tostring(i) .. ". " .. title .. suffix
    end
  end
  if #playlists > limit then
    lines[#lines + 1] = "Показаны первые " .. tostring(limit) .. " плейлистов."
  end
  return table.concat(lines, "\n")
end

-- Формирует текстовый список первых треков выбранного плейлиста
local function playlist_tracks(index)
  local playlists, err, uid = playlist_list()
  if err then return err end
  local position = tonumber(index)
  if not position or position < 1 or position > #playlists then
    return "Укажите номер плейлиста из списка."
  end

  local playlist = playlists[position]
  if type(playlist) ~= "table" or playlist.kind == nil then
    return "У этого плейлиста нет доступного номера."
  end
  local owner_uid = tostring(playlist.uid or uid)
  local path = "/users/" .. jarvis.urlencode(owner_uid) .. "/playlists/" ..
    jarvis.urlencode(tostring(playlist.kind)) .. "?richTracks=true"
  local data, track_error = get_json(path)
  if track_error then return track_error end
  local result = type(data.result) == "table" and data.result or data
  local entries = type(result.tracks) == "table" and result.tracks or {}
  if #entries == 0 then return "В этом плейлисте нет доступных треков." end

  local lines = { tostring(playlist.title or playlist.name or "Плейлист") .. ":" }
  local limit = math.min(#entries, 15)
  for i = 1, limit do
    local entry = entries[i]
    if type(entry) == "table" then
      local track = type(entry.track) == "table" and entry.track or entry
      local title = tostring(track.title or "Без названия")
      local artists = extract_artists(track)
      local artist_text = #artists > 0 and (" — " .. table.concat(artists, ", ")) or ""
      lines[#lines + 1] = tostring(i) .. ". " .. title .. artist_text
    end
  end
  if #entries > limit then
    lines[#lines + 1] = "Показаны первые " .. tostring(limit) .. " треков."
  end
  return table.concat(lines, "\n")
end

-- Возвращает сырой объект трека по номеру плейлиста и номеру трека
local function playlist_track(index, track_index)
  local playlists, err, uid = playlist_list()
  if err then return nil, err end
  local playlist_position = tonumber(index)
  if not playlist_position or playlist_position < 1 or playlist_position > #playlists then
    return nil, "Укажите номер плейлиста из списка."
  end

  local playlist = playlists[playlist_position]
  if type(playlist) ~= "table" or playlist.kind == nil then
    return nil, "У этого плейлиста нет доступного номера."
  end
  local owner_uid = tostring(playlist.uid or uid)
  local path = "/users/" .. jarvis.urlencode(owner_uid) .. "/playlists/" ..
    jarvis.urlencode(tostring(playlist.kind)) .. "?richTracks=true"
  local data, track_error = get_json(path)
  if track_error then return nil, track_error end
  local result = type(data.result) == "table" and data.result or data
  local entries = type(result.tracks) == "table" and result.tracks or {}
  local position = tonumber(track_index)
  if not position or position < 1 or position > #entries then
    return nil, "Укажите номер трека из выбранного плейлиста."
  end

  local entry = entries[position]
  local track = type(entry) == "table" and (type(entry.track) == "table" and entry.track or entry) or nil
  if type(track) ~= "table" or track.id == nil then
    return nil, "Яндекс не вернул данные выбранного трека."
  end
  if track.available == false then
    return nil, "Этот трек недоступен для подключённого аккаунта."
  end
  return track, nil
end

-- Разбирает составной ID плейлиста вида "owner:kind"
local function playlist_id_parts(value)
  local owner, kind = tostring(value or ""):match("^(%d+):(%d+)$")
  if owner and kind then return owner, kind end
  return nil, nil
end

-- Загружает треки плейлиста в формате карточек плеера
local function playlist_items(owner, kind)
  local path = "/users/" .. jarvis.urlencode(tostring(owner)) .. "/playlists/" ..
    jarvis.urlencode(tostring(kind)) .. "?richTracks=true"
  local data, err = get_json(path)
  if err then return nil, err end
  local result = type(data.result) == "table" and data.result or data
  local entries = type(result.tracks) == "table" and result.tracks or {}
  return track_items_from_data(entries), nil, tostring(result.title or "")
end

-- Ищет альбомы в каталоге Яндекс Музыки; понимает оба формата ответа поиска.
local function search_albums(query)
  local data, err = get_json("/search?type=album&text=" .. jarvis.urlencode(trim(query)) .. "&page=0", ACCOUNT_BASE)
  if err then return nil, err end
  local result = type(data.result) == "table" and data.result or data
  local entries = {}
  local block = type(result.albums) == "table" and result.albums or {}
  if type(block.results) == "table" then
    for _, entry in ipairs(block.results) do entries[#entries + 1] = entry end
  end
  if type(result.results) == "table" then
    for _, entry in ipairs(result.results) do
      if type(entry) == "table" and entry.type == "album" and type(entry.album) == "table" then
        entries[#entries + 1] = entry.album
      end
    end
  end

  local albums, seen = {}, {}
  for _, entry in ipairs(entries) do
    local album = type(entry) == "table" and (type(entry.album) == "table" and entry.album or entry) or nil
    local id = album and tostring(album.id or album.ID or "") or ""
    local title = album and trim(album.title or album.Title) or ""
    if album and id ~= "" and title ~= "" and album.available ~= false and not seen[id] then
      seen[id] = true
      local artists = {}
      for _, artist in ipairs(type(album.artists) == "table" and album.artists or {}) do
        local name = type(artist) == "table" and artist.name or artist
        name = trim(name)
        if name ~= "" then artists[#artists + 1] = name end
      end
      local cover = track_cover_uri({}, album)
      albums[#albums + 1] = {
        ID = id,
        Title = title,
        Author = table.concat(artists, ", "),
        Art = cover,
        Url = "https://music.yandex.ru/album/" .. jarvis.urlencode(id),
        track_count = tonumber(album.trackCount) or 0,
        Single = (tonumber(album.trackCount) or 0) <= 1,
      }
    end
  end
  return albums
end

-- Загружает все дорожки альбома с сохранением порядка дисков и треков.
local function album_track_items(album_id)
  local data, err = get_json("/albums/" .. jarvis.urlencode(tostring(album_id)) .. "/with-tracks", ACCOUNT_BASE)
  if err then return nil, err end
  local result = type(data.result) == "table" and data.result or data
  local tracks, volumes = {}, type(result.volumes) == "table" and result.volumes or {}
  for _, volume in ipairs(volumes) do
    local items = track_items_from_data(volume)
    for _, item in ipairs(items) do tracks[#tracks + 1] = item end
  end
  return tracks, nil, trim(result.title)
end

-- Преобразует ответ каталога Яндекса в карточки плейлистов с запускаемым ID.
local function playlist_items_from_search_result(result, limit)
  result = type(result) == "table" and result or {}
  local entries, seen_entries = {}, {}
  local function add_entries(values)
    if type(values) ~= "table" then return end
    for _, entry in ipairs(values) do
      if type(entry) == "table" then
        local playlist = type(entry.playlist) == "table" and entry.playlist or entry
        local owner = type(playlist.owner) == "table" and playlist.owner.uid or playlist.uid
        local kind = playlist.kind
        local key = tostring(owner or "") .. ":" .. tostring(kind or "")
        if owner ~= nil and kind ~= nil and not seen_entries[key] then
          seen_entries[key] = true
          entries[#entries + 1] = playlist
        end
      end
    end
  end

  local block = type(result.playlists) == "table" and result.playlists or {}
  add_entries(block.results)
  if type(result.results) == "table" then
    local typed = {}
    for _, entry in ipairs(result.results) do
      if type(entry) == "table" and entry.type == "playlist" then
        typed[#typed + 1] = entry
      end
    end
    add_entries(typed)
  end

  local playlists, seen = {}, {}
  local max_items = math.max(0, math.floor(tonumber(limit) or #entries))
  for _, raw in ipairs(entries) do
    local owner_obj = type(raw.owner) == "table" and raw.owner or {}
    local owner = tostring(owner_obj.uid or raw.uid or "")
    local kind = tostring(raw.kind or "")
    local title = trim(raw.title or raw.Title)
    local key = owner .. ":" .. kind
    if owner:match("^%d+$") and kind:match("^%d+$") and title ~= "" and not seen[key] and #playlists < max_items then
      seen[key] = true
      local cover = type(raw.cover) == "table" and raw.cover or {}
      local cover_items = type(cover.itemsUri) == "table" and cover.itemsUri or {}
      local first_track = type(raw.tracks) == "table" and raw.tracks[1] or nil
      first_track = type(first_track) == "table" and (type(first_track.track) == "table" and first_track.track or first_track) or {}
      local cover_source = ""
      for _, candidate in ipairs({ cover.uri or "", raw.coverUri or "", raw.ogImage or "", cover_items[1] or "",
          cover.customCoverUri or "", type(raw.cover) == "string" and raw.cover or "", track_cover_uri(first_track) }) do
        if trim(cover_candidate(candidate)) ~= "" then
          cover_source = candidate
          break
        end
      end
      local art = track_cover_uri({ coverUri = cover_source })
      local owner_name = trim(owner_obj.name)
      if owner_name == "" then owner_name = trim(owner_obj.login or raw.ownerName or "") end
      local track_count = tonumber(raw.trackCount or raw.track_count) or 0
      playlists[#playlists + 1] = {
        kind = "playlist",
        ID = key,
        owner = owner,
        playlist_kind = kind,
        Title = title,
        Author = owner_name,
        Count = tostring(track_count),
        track_count = track_count,
        Art = art,
        Thumb = art,
        Url = "https://music.yandex.ru/users/" .. owner .. "/playlists/" .. kind
      }
    end
  end
  return playlists
end

-- Ищет подходящие публичные/персональные плейлисты по теме или жанру.
local function search_playlists(query)
  local data, err = get_json("/search?type=playlist&text=" .. jarvis.urlencode(trim(query)) .. "&page=0", ACCOUNT_BASE)
  if err then return nil, err end
  local result = type(data.result) == "table" and data.result or data
  local cards = playlist_items_from_search_result(result)
  local playlists = {}
  for _, card in ipairs(cards) do
    playlists[#playlists + 1] = {
      owner = card.owner,
      kind = card.playlist_kind,
      title = card.Title,
      owner_name = card.Author,
      track_count = card.track_count,
      art = card.Art,
      id = card.ID,
      url = card.Url
    }
  end
  return playlists
end

local function is_playlist_intent(query)
  local normalized = norm_cmd(query)
  for _, marker in ipairs({ "плейлист", "подборк", "микс", "попс", "поп ", "джаз", "шансон", "рэп", "хип-хоп", "электрон", "классик", "метал", "диско", "инди", "нулев", "девяност", "восьмидесят", "семидесят", "2000", "90-х", "80-х", "для сна", "для работы", "для тренировки", "для дороги", "спокойн", "бодр", "танцев", "вечерин" }) do
    if normalized:find(marker, 1, true) then return true end
  end
  if normalized == "рок" or normalized:find(" рок ", 1, true) or normalized:sub(-4) == " рок" or normalized:sub(1, 4) == "рок " then return true end
  return false
end

-- Возвращает профили как верхний уровень библиотеки; их личные разделы загружаются отдельно.
local function playlist_library()
  local items = {}
  for _, account in ipairs(account_sessions) do
    local uid = tostring(account.uid or "")
    if uid:match("^%d+$") then
      local name = trim(account.speaker_name or "")
      if name == "" then name = trim(account.label or "Пользователь") end
      items[#items + 1] = {
        kind = "playlist",
        ID = "ymsnr93-dev-profile:" .. uid,
        Title = name,
        Author = tostring(account.label or "Аккаунт Яндекса"),
        Count = "Профиль",
        Art = "",
        Thumb = "",
        Url = "https://music.yandex.ru/home"
      }
    end
  end
  return items, nil
end

-- Формирует личные разделы аккаунта, которые показывает выбранный профиль.
local function account_playlist_library(account)
  if type(account) ~= "table" then return nil, "Аккаунт Яндекса не найден." end
  request_access_token = account.token
  local playlists, err, uid = playlist_list()
  if err then return nil, err end
  local user_name = trim(account.speaker_name or account.label or "Пользователь")
  local items = {
    {
      kind = "playlist",
      ID = "ymsnr93-dev-liked:" .. tostring(uid),
      Title = "Мне нравится",
      Author = user_name,
      Count = "Избранное",
      Art = "",
      Thumb = "",
      Url = "https://music.yandex.ru/collection/likes"
    },
    {
      kind = "playlist",
      ID = "ymsnr93-dev-wave:" .. tostring(uid),
      Title = "Моя волна",
      Author = user_name,
      Count = "∞",
      Art = "",
      Thumb = "",
      Url = "https://music.yandex.ru/home"
    }
  }
  local seen = {}
  for i = 1, #playlists do
    local playlist = playlists[i]
    if type(playlist) == "table" then
      local owner = tostring(playlist.uid or uid or "")
      local kind = tostring(playlist.kind or "")
      local id = owner .. ":" .. kind
      if owner ~= "" and kind:match("^%d+$") and not seen[id] then
        seen[id] = true
        local cover = track_cover_uri(playlist)
        items[#items + 1] = {
          kind = "playlist",
          ID = "ymsnr93-dev-playlist:" .. owner .. ":" .. kind,
          Title = tostring(playlist.title or playlist.name or ("Плейлист " .. i)),
          Author = user_name,
          Count = tostring(playlist.trackCount or 0),
          Art = cover,
          Thumb = cover,
          Url = "https://music.yandex.ru/users/" .. owner .. "/playlists/" .. kind
        }
      end
    end
  end
  return items, nil
end

-- Загружает только ID лайков: подробные данные треков запрашиваются отдельно и небольшими пачками.
local function load_liked_track_ids()
  local uid, err = account_uid()
  if not uid then return nil, err end
  local now = jarvis.now()
  if liked_cache_uid == uid and liked_cache_loaded and now - liked_cache_loaded_at < 60000 then
    return liked_track_references, nil
  end

  local data, request_error = get_json("/users/" .. jarvis.urlencode(uid) .. "/likes/tracks", ACCOUNT_BASE)
  if request_error then return nil, request_error end
  local result = type(data.result) == "table" and data.result or data
  local library = type(result.library) == "table" and result.library or {}
  local entries = type(library.tracks) == "table" and library.tracks or {}
  local references, seen = {}, {}
  liked_cache = {}
  liked_track_references = {}
  for i = 1, #entries do
    local entry = entries[i]
    local reference = ""
    if type(entry) == "table" then
      reference = tostring(entry.id or entry.trackId or "")
      if not reference:find(":", 1, true) then
        local album_id = entry.albumId or entry.album_id
        if album_id ~= nil and tostring(album_id) ~= "" then
          reference = reference .. ":" .. tostring(album_id)
        end
      end
    else
      reference = tostring(entry)
    end
    local id = reference:match("^([^:]+)") or ""
    if id ~= "" then
      liked_cache[id] = true
      if not seen[reference] then
        seen[reference] = true
        references[#references + 1] = reference
      end
    end
  end
  liked_track_references = references
  liked_cache_uid = uid
  liked_cache_loaded_at = now
  liked_cache_loaded = true
  return references, nil
end

-- Загружает «Мне нравится» без превышения лимита ответа HTTP в 1 МБ.
local function liked_items()
  local references, err = load_liked_track_ids()
  if not references then return nil, err end
  if #references == 0 then return {}, nil end

  local items = {}
  local batch_size = 25
  for first = 1, #references, batch_size do
    local last = math.min(#references, first + batch_size - 1)
    local batch = {}
    for i = first, last do batch[#batch + 1] = references[i] end
    local tracks_data, tracks_err = request_json(
      "/tracks",
      ACCOUNT_BASE,
      "POST",
      "track-ids=" .. jarvis.urlencode(table.concat(batch, ",")),
      "application/x-www-form-urlencoded"
    )
    if tracks_err then return nil, tracks_err end
    local tracks = type(tracks_data.result) == "table" and tracks_data.result or tracks_data
    for _, item in ipairs(track_items_from_data(tracks)) do
      items[#items + 1] = item
    end
  end
  return items, nil
end

local function update_liked_cache_for_account(uid, track_id, enabled)
  if liked_cache_uid ~= tostring(uid) then return end
  local id = tostring(track_id or ""):match("^([^:]+)")
  if not id then return end
  liked_cache[id] = enabled == true and true or nil
  if liked_cache_loaded then
    local updated = {}
    local found = false
    for _, reference in ipairs(liked_track_references) do
      if tostring(reference):match("^([^:]+)") == id then
        if enabled and not found then updated[#updated + 1] = tostring(track_id); found = true end
      else
        updated[#updated + 1] = reference
      end
    end
    if enabled and not found then updated[#updated + 1] = tostring(track_id) end
    liked_track_references = updated
    liked_cache_loaded_at = jarvis.now()
  end
end

-- Проверяем актуальную медиатеку только для кандидата на пропуск.
