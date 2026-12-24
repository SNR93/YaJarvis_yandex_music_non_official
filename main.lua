local API_BASE = "https://api.music.yandex.ru"
local ACCOUNT_BASE = "https://api.music.yandex.net"
local OAUTH_AUTH_URL = "https://oauth.yandex.ru/authorize?response_type=token&client_id=23cabbbdc6cd418abb4b39c32c41195d"
local DOWNLOAD_SALT = "XGRlBW9FXlekgbPrRHuSiA"
local current_track = nil
local playback_queue = {}
local playback_index = 0
local paused_position = 0
local is_paused = false

local function setting(key)
  local value = jarvis.store.get(key)
  if type(value) == "string" then
    return value
  end
  return ""
end

local function safe_network_error(value)
  local message = tostring(value or "неизвестная ошибка")
  message = message:gsub("OAuth%s+[%w%p]+", "OAuth [REDACTED]")
  message = message:gsub("Bearer%s+[%w%p]+", "Bearer [REDACTED]")
  message = message:gsub("access_token=[^&%s]+", "access_token=[REDACTED]")
  message = message:gsub("Cookie:%s*[^\r\n]+", "Cookie: [REDACTED]")
  if #message > 180 then message = message:sub(1, 180) .. "…" end
  return message
end

local function get_json(path, base)
  local token = setting("access_token")
  if token == "" then
    return nil, "Сначала подключите аккаунт Яндекса в настройках плагина."
  end

  local ok_request, response = pcall(jarvis.fetch, (base or API_BASE) .. path, {
    timeout_ms = 9000,
    headers = {
      ["Authorization"] = "OAuth " .. token,
      ["Accept"] = "application/json",
      ["Accept-Language"] = "ru-RU,ru;q=0.9"
    }
  })
  if not ok_request then
    return nil, "Ошибка запроса к Яндекс Музыке: " .. safe_network_error(response)
  end
  if not response.ok then
    if response.status == 401 or response.status == 403 then
      return nil, "Яндекс отклонил авторизацию. Переподключите аккаунт или проверьте права приложения."
    end
    return nil, "Яндекс Музыка вернула HTTP " .. tostring(response.status) .. "."
  end

  local ok_json, data = pcall(jarvis.json.decode, response.body)
  if not ok_json or type(data) ~= "table" then
    return nil, "Яндекс Музыка вернула некорректный ответ."
  end
  return data, nil
end

local function account_uid()
  local data, err = get_json("/account/status", ACCOUNT_BASE)
  if err then return nil, err end

  local result = type(data.result) == "table" and data.result or data
  local account = type(result.account) == "table" and result.account or {}
  local uid = account.uid or result.uid
  if uid == nil then
    return nil, "В ответе Яндекса не найден ID аккаунта."
  end
  return tostring(uid), nil
end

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
      local artists = {}
      if type(track.artists) == "table" then
        for j = 1, math.min(#track.artists, 4) do
          local artist = track.artists[j]
          if type(artist) == "table" and artist.name then
            artists[#artists + 1] = tostring(artist.name)
          end
        end
      end
      local artist_text = #artists > 0 and (" — " .. table.concat(artists, ", ")) or ""
      lines[#lines + 1] = tostring(i) .. ". " .. title .. artist_text
    end
  end
  if #entries > limit then
    lines[#lines + 1] = "Показаны первые " .. tostring(limit) .. " треков."
  end
  return table.concat(lines, "\n")
end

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

local function playlist_id_parts(value)
  local owner, kind = tostring(value or ""):match("^(%d+):(%d+)$")
  if owner and kind then return owner, kind end
  return nil, nil
end

local function cover_candidate(value)
  if type(value) == "string" then return value end
  if type(value) == "table" and type(value.uri) == "string" then return value.uri end
  return ""
end

local function track_cover_uri(track, album)
  track = type(track) == "table" and track or {}
  album = type(album) == "table" and album or {}
  local all_covers = type(track.allCovers) == "table" and track.allCovers or {}
  local candidates = {
    cover_candidate(track.coverUri),
    cover_candidate(track.ogImage),
    cover_candidate(all_covers[1]),
    cover_candidate(track.cover),
    cover_candidate(album.coverUri),
    cover_candidate(album.ogImage),
    cover_candidate(album.cover)
  }
  for i = 1, #candidates do
    local cover = candidates[i]:gsub("^%s*(.-)%s*$", "%1")
    if cover ~= "" then
      cover = cover:gsub("%%%%", "400x400")
      if cover:find("avatars.yandex.net", 1, true) and not cover:match("%d+x%d+") then
        cover = cover:gsub("/+$", "") .. "/400x400"
      end
      if not cover:match("^https?://") then
        cover = "https://" .. cover:gsub("^/+", "")
      end
      return cover
    end
  end
  return ""
end

local function playlist_items(owner, kind)
  local path = "/users/" .. jarvis.urlencode(tostring(owner)) .. "/playlists/" ..
    jarvis.urlencode(tostring(kind)) .. "?richTracks=true"
  local data, err = get_json(path)
  if err then return nil, err end
  local result = type(data.result) == "table" and data.result or data
  local entries = type(result.tracks) == "table" and result.tracks or {}
  local items = {}
  for i = 1, #entries do
    local entry = entries[i]
    local track = type(entry) == "table" and (type(entry.track) == "table" and entry.track or entry) or nil
    if type(track) == "table" and track.available ~= false and track.id ~= nil and track.title then
      local track_id = tostring(track.id):match("^([^:]+)")
      local artists = {}
      if type(track.artists) == "table" then
        for j = 1, math.min(#track.artists, 4) do
          local artist = track.artists[j]
          if type(artist) == "table" and artist.name then artists[#artists + 1] = tostring(artist.name) end
        end
      end
      local album = type(track.albums) == "table" and track.albums[1] or nil
      local album_id = type(album) == "table" and tostring(album.id or "") or ""
      local cover = track_cover_uri(track, album)
      items[#items + 1] = {
        kind = "track",
        ID = track_id,
        Title = tostring(track.title),
        Author = table.concat(artists, ", "),
        Album = type(album) == "table" and tostring(album.title or "") or "",
        AlbumId = album_id,
        Duration = math.floor((tonumber(track.durationMs) or 0) / 1000),
        Art = cover,
        Thumb = cover,
        Url = album_id ~= "" and ("https://music.yandex.ru/album/" .. album_id .. "/track/" .. track_id)
          or ("https://music.yandex.ru/track/" .. track_id)
      }
    end
  end
  return items, nil, tostring(result.title or "")
end

local function playlist_library()
  local playlists, err, uid = playlist_list()
  if err then return nil, err end
  local items = {}
  local seen = {}
  for i = 1, #playlists do
    local playlist = playlists[i]
    if type(playlist) == "table" then
      local owner = tostring(playlist.uid or uid or "")
      local kind = tostring(playlist.kind or "")
      local id = owner .. ":" .. kind
      if owner ~= "" and kind ~= "" and not seen[id] then
        seen[id] = true
        local owner_data = type(playlist.owner) == "table" and playlist.owner or {}
        local cover = track_cover_uri(playlist)
        items[#items + 1] = {
          kind = "playlist",
          ID = owner .. ":" .. kind,
          Title = tostring(playlist.title or playlist.name or ("Плейлист " .. i)),
          Author = tostring(owner_data.name or owner_data.login or ""),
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

local function track_items_from_data(entries)
  local items = {}
  if type(entries) ~= "table" then return items end
  for i = 1, #entries do
    local entry = entries[i]
    local track = type(entry) == "table" and (type(entry.track) == "table" and entry.track or entry) or nil
    if type(track) == "table" and track.available ~= false and track.id ~= nil and track.title then
      local track_id = tostring(track.id):match("^([^:]+)")
      local artists = {}
      if type(track.artists) == "table" then
        for j = 1, math.min(#track.artists, 4) do
          local artist = track.artists[j]
          if type(artist) == "table" and artist.name then artists[#artists + 1] = tostring(artist.name) end
        end
      end
      local album = type(track.albums) == "table" and track.albums[1] or nil
      local album_id = type(album) == "table" and tostring(album.id or "") or ""
      local cover = track_cover_uri(track, album)
      items[#items + 1] = {
        kind = "track", ID = track_id, Title = tostring(track.title),
        Author = table.concat(artists, ", "),
        Album = type(album) == "table" and tostring(album.title or "") or "",
        AlbumId = album_id,
        Duration = math.floor((tonumber(track.durationMs) or 0) / 1000),
        Art = cover, Thumb = cover,
        Url = album_id ~= "" and ("https://music.yandex.ru/album/" .. album_id .. "/track/" .. track_id)
          or ("https://music.yandex.ru/track/" .. track_id)
      }
    end
  end
  return items
end

local function liked_items()
  local uid, err = account_uid()
  if not uid then return nil, err end
  local data, request_error = get_json("/users/" .. jarvis.urlencode(uid) .. "/likes/tracks", ACCOUNT_BASE)
  if request_error then return nil, request_error end
  local result = type(data.result) == "table" and data.result or data
  local library = type(result.library) == "table" and result.library or {}
  local entries = type(library.tracks) == "table" and library.tracks or {}
  local ids, seen = {}, {}
  for i = 1, #entries do
    local entry = entries[i]
    local id = type(entry) == "table" and tostring(entry.id or entry.trackId or "") or tostring(entry)
    id = id:match("^([^:]+)") or ""
    if id ~= "" and not seen[id] then
      seen[id] = true
      ids[#ids + 1] = id
      if #ids >= 50 then break end
    end
  end
  if #ids == 0 then return {}, nil end
  local response_ok, response = pcall(jarvis.fetch, ACCOUNT_BASE .. "/tracks", {
    method = "POST",
    timeout_ms = 9000,
    headers = {
      ["Authorization"] = "OAuth " .. setting("access_token"),
      ["X-Yandex-Music-Client"] = "YandexMusicAndroid/24023621",
      ["Accept"] = "application/json",
      ["Content-Type"] = "application/x-www-form-urlencoded",
      ["Accept-Language"] = "ru-RU,ru;q=0.9"
    },
    body = "track-ids=" .. jarvis.urlencode(table.concat(ids, ","))
  })
  if not response_ok then return nil, "Не удалось получить понравившиеся треки." end
  if not response.ok then return nil, "Яндекс вернул HTTP " .. tostring(response.status) .. " для понравившихся треков." end
  local decode_ok, tracks_data = pcall(jarvis.json.decode, response.body or "")
  if not decode_ok or type(tracks_data) ~= "table" then return nil, "Яндекс вернул некорректный список понравившихся треков." end
  local tracks = type(tracks_data.result) == "table" and tracks_data.result or tracks_data
  return track_items_from_data(tracks), nil
end

local function xml_value(body, tag)
  return body:match("<" .. tag .. ">%s*(.-)%s*</" .. tag .. ">")
end

local function playlist_track_by_id(track_id)
  local data, err = get_json("/tracks/" .. jarvis.urlencode(tostring(track_id)), ACCOUNT_BASE)
  if err then return nil, err end
  local result = type(data.result) == "table" and data.result or data
  if type(result) == "table" and type(result[1]) == "table" then result = result[1] end
  if type(result) == "table" and type(result.track) == "table" then result = result.track end
  if type(result) ~= "table" or result.id == nil then
    return nil, "Яндекс не вернул данные трека."
  end
  return result, nil
end

local function resolve_stream_url(track_id)
  local data, err = get_json("/tracks/" .. jarvis.urlencode(tostring(track_id)) .. "/download-info", ACCOUNT_BASE)
  if err then return nil, err end
  local result = type(data.result) == "table" and data.result or data
  if type(result) ~= "table" then return nil, "Яндекс не вернул варианты аудиопотока." end

  local best
  local best_bitrate = -1
  for i = 1, #result do
    local item = result[i]
    if type(item) == "table" and item.codec == "mp3" and type(item.downloadInfoUrl) == "string" and
      item.downloadInfoUrl:match("^https://") then
      local bitrate = tonumber(item.bitrateInKbps) or 0
      if bitrate > best_bitrate then
        best, best_bitrate = item, bitrate
      end
    end
  end
  if not best then
    return nil, "Яндекс не предоставил MP3-поток для этого трека в подключённом аккаунте."
  end

  local separator = best.downloadInfoUrl:find("?", 1, true) and "&" or "?"
  local ok_request, response = pcall(jarvis.fetch, best.downloadInfoUrl .. separator .. "format=json", {
    timeout_ms = 7000
  })
  if not ok_request then return nil, "Не удалось получить параметры аудиопотока Яндекса." end
  if not response.ok then return nil, "Яндекс вернул HTTP " .. tostring(response.status) .. " при запросе аудиопотока." end

  local host, path, timestamp, secret
  local body = tostring(response.body or "")
  if body:sub(1, 1) == "{" then
    local ok_json, info = pcall(jarvis.json.decode, body)
    if ok_json and type(info) == "table" then
      host, path, timestamp, secret = info.host, info.path, info.ts, info.s
    end
  end
  if type(host) ~= "string" then
    host = xml_value(body, "host")
    path = xml_value(body, "path")
    timestamp = xml_value(body, "ts")
    secret = xml_value(body, "s")
  end
  if type(host) ~= "string" or type(path) ~= "string" or type(timestamp) ~= "string" or type(secret) ~= "string" then
    return nil, "Яндекс вернул некорректные параметры аудиопотока."
  end
  host = host:gsub("^%s*(.-)%s*$", "%1")
  path = path:gsub("^%s*(.-)%s*$", "%1"):gsub("^/+", "")
  timestamp = timestamp:gsub("^%s*(.-)%s*$", "%1")
  secret = secret:gsub("^%s*(.-)%s*$", "%1")
  if host == "" or path == "" or timestamp == "" or secret == "" or host:find("[/@]", 1) then
    return nil, "Яндекс вернул некорректные параметры аудиопотока."
  end

  local signature = jarvis.md5(DOWNLOAD_SALT .. path .. secret)
  return "https://" .. host .. "/get-mp3/" .. signature .. "/" .. timestamp .. "/" .. path, nil
end

local function play_track(track, start_sec)
  local track_id = tostring(track.id or ""):match("^([^:]+)")
  if not track_id or track_id == "" then return nil, "У трека отсутствует ID." end
  local url, err = resolve_stream_url(track_id)
  if not url then return nil, err end
  local ok_play, result = pcall(jarvis.audio.play, url, {
    start_sec = tonumber(start_sec) or 0,
    duration = tonumber(track.durationMs) and tonumber(track.durationMs) / 1000 or nil
  })
  if not ok_play or type(result) ~= "table" or result.ok == false then
    return nil, "Не удалось запустить потоковое воспроизведение."
  end
  local title = tostring(track.title or "трек")
  local artists = {}
  if type(track.artists) == "table" then
    for i = 1, math.min(#track.artists, 4) do
      local artist = track.artists[i]
      if type(artist) == "table" and artist.name then artists[#artists + 1] = tostring(artist.name) end
    end
  end
  local album = type(track.albums) == "table" and track.albums[1] or nil
  local album_id = type(album) == "table" and tostring(album.id or "") or ""
  local cover = track_cover_uri(track, album)
  current_track = {
    ID = tostring(track.id or ""):match("^([^:]+)"),
    Title = title,
    Author = table.concat(artists, ", "),
    Album = type(album) == "table" and tostring(album.title or "") or "",
    Duration = tonumber(track.durationMs) and tonumber(track.durationMs) / 1000 or 0,
    Art = cover,
    Thumb = cover,
    Url = album_id ~= "" and ("https://music.yandex.ru/album/" .. album_id .. "/track/" .. tostring(track.id))
      or ("https://music.yandex.ru/track/" .. tostring(track.id))
  }
  paused_position = 0
  is_paused = false
  return "Включаю " .. title .. (#artists > 0 and (" — " .. table.concat(artists, ", ")) or "") .. ".", nil
end

local function music_state()
  local audio = jarvis.audio.state()
  local track = current_track or { ID = "", Title = "", Author = "", Duration = 0 }
  local next_items = {}
  for i = playback_index + 1, math.min(#playback_queue, playback_index + 20) do
    next_items[#next_items + 1] = playback_queue[i]
  end
  return {
    source = "yandex-music-snr93",
    source_name = "Яндекс Музыка SNR93",
    playing = audio.playing == true and not is_paused,
    paused = is_paused,
    loading = audio.buffering == true,
    track = track,
    album = tostring(track.Album or ""),
    cover = tostring(track.Art or ""),
    link = tostring(track.Url or ""),
    pos = is_paused and paused_position or (tonumber(audio.pos) or 0),
    dur = tonumber(audio.dur) or tonumber(track.Duration) or 0,
    next = #next_items > 0 and next_items or jarvis.json.decode("[]"),
    queue = math.max(0, #playback_queue - playback_index),
    ["repeat"] = false,
    liked = false,
    history = jarvis.json.decode("[]"),
    error = tostring(audio.error or "")
  }
end

local function extract_token(value)
  local token = tostring(value or ""):match("[?&#]access_token=([^&#]+)")
  if token then return token end
  token = tostring(value or ""):match("^%s*[Oo][Aa][Uu][Tt][Hh]%s+(.+)$")
  if token then return token end
  return tostring(value or ""):match("^%s*(.-)%s*$") or ""
end

local function load_accounts()
  local raw = jarvis.store.get("accounts")
  if type(raw) == "string" and raw ~= "" then
    local ok, value = pcall(jarvis.json.decode, raw)
    if ok and type(value) == "table" then
      local accounts = {}
      for i = 1, math.min(#value, 100) do
        local item = value[i]
        if type(item) == "table" and tostring(item.uid or "") ~= "" and tostring(item.token or "") ~= "" then
          accounts[#accounts + 1] = {
            uid = tostring(item.uid),
            token = tostring(item.token),
            label = tostring(item.label or ("Яндекс ID " .. tostring(item.uid)))
          }
        end
      end
      return accounts
    end
  end
  return {}
end

local function save_accounts(accounts)
  jarvis.store.set("accounts", jarvis.json.encode(accounts))
end

local function account_label(uid)
  local data = get_json("/account/status", ACCOUNT_BASE)
  if not data then return "Яндекс ID " .. tostring(uid) end
  local result = type(data.result) == "table" and data.result or data
  local account = type(result.account) == "table" and result.account or {}
  local name = tostring(account.displayName or account.fullName or "")
  if name == "" then name = "Яндекс ID " .. tostring(uid) end
  return name
end

local function connected_accounts()
  local accounts = load_accounts()
  local token = setting("access_token")
  if token ~= "" then
    local uid = account_uid()
    if uid then
      local found = false
      for i = 1, #accounts do
        if accounts[i].uid == uid then
          accounts[i].token = token
          found = true
          break
        end
      end
      if not found then
        accounts[#accounts + 1] = { uid = uid, token = token, label = account_label(uid) }
        save_accounts(accounts)
      end
    end
  end
  return accounts
end

local function disconnect_account(uid)
  local accounts = connected_accounts()
  local remaining = {}
  local removed = nil
  for i = 1, #accounts do
    if accounts[i].uid == tostring(uid) then removed = accounts[i]
    else remaining[#remaining + 1] = accounts[i] end
  end
  if not removed then return "Выбранный аккаунт не найден." end
  save_accounts(remaining)
  if setting("access_token") == removed.token then
    jarvis.store.set("access_token", remaining[1] and remaining[1].token or nil)
  end
  return "Выполнен выход из аккаунта " .. tostring(removed.label) .. " (ID " .. tostring(removed.uid) .. ")."
end

local function account_rows_message(accounts, header)
  local lines = {}
  if header and header ~= "" then
    lines[#lines + 1] = tostring(header)
  end
  if type(accounts) == "table" and #accounts > 0 then
    lines[#lines + 1] = "Подключённые аккаунты:"
    local active_token = setting("access_token")
    for i = 1, #accounts do
      local item = accounts[i]
      if type(item) == "table" then
        local mark = (active_token ~= "" and item.token == active_token) and " (активный)" or ""
        lines[#lines + 1] = tostring(i) .. ". " .. tostring(item.label or ("Яндекс ID " .. tostring(item.uid))) ..
          " (ID " .. tostring(item.uid) .. ")" .. mark
      end
    end
  end
  return table.concat(lines, "\n")
end

return {
  init = function()
    if setting("access_token") ~= "" then
      local uid, err = account_uid()
      if uid then
        local label = "Яндекс ID " .. tostring(uid)
        local accounts = connected_accounts()
        for i = 1, #accounts do
          if accounts[i].uid == tostring(uid) then
            label = tostring(accounts[i].label or label)
            break
          end
        end
        jarvis.status("Аккаунт: " .. label .. " (ID " .. tostring(uid) .. ")")
      else
        jarvis.status(err or "Требуется повторный вход")
      end
    else
      jarvis.status("Нужен вход в Яндекс")
    end
  end,

  command = function(text)
    if text == "мои плейлисты" or text == "список моих плейлистов" or
      text == "плейлисты яндекс музыки" then
      return playlist_text()
    end
    local track_index, playlist_index = text:match("^включи трек (%d+) из плейлиста (%d+)$")
    if not track_index then
      track_index, playlist_index = text:match("^включи (%d+) трек из (%d+) плейлиста$")
    end
    if track_index and playlist_index then
      local track, err = playlist_track(playlist_index, track_index)
      if not track then return err end
      local message, play_error = play_track(track)
      return message or play_error
    end
    if text == "останови музыку" or text == "останови яндекс музыку" then
      jarvis.audio.stop()
      return "Воспроизведение остановлено."
    end
    return nil
  end,

  panel_action = function(req)
    if type(req) ~= "table" then return { message = "Некорректный запрос." } end

    if req.action == "show-playlists" then
      return { message = playlist_text() }
    end
    if req.action == "disconnect" then
      local uid, err = account_uid()
      if not uid then return { message = err or "Нет активного аккаунта Яндекса." } end
      local message = disconnect_account(uid)
      local next_uid = setting("access_token") ~= "" and account_uid() or nil
      if next_uid then
        jarvis.status("Аккаунт: " .. account_label(next_uid) .. " (ID " .. tostring(next_uid) .. ")")
      else
        jarvis.status("Нужен вход в Яндекс")
      end
      return { message = message }
    end
    if req.action ~= "connect" then return { message = "Неизвестное действие." } end

    if req.step == "" then
      return {
        message = "1. Откройте ссылку для входа в Яндекс:\n" .. OAUTH_AUTH_URL .. "\n2. Подтвердите доступ.\n3. Скопируйте URL перенаправления или access_token и вставьте ниже.",
        prompt = { step = "access-token", type = "password", label = "Токен или URL перенаправления" }
      }
    end
    if req.step == "access-token" then
      local token = extract_token(req.value)
      if token == "" then return { message = "Токен пустой." } end
      local previous_token = setting("access_token")
      jarvis.store.set("access_token", token)
      local uid, err = account_uid()
      if not uid then
        jarvis.store.set("access_token", previous_token ~= "" and previous_token or nil)
        return { message = err or "Не удалось проверить токен." }
      end
      local accounts = load_accounts()
      local found = false
      for i = 1, #accounts do
        if accounts[i].uid == uid then
          accounts[i].token = token
          accounts[i].label = account_label(uid)
          found = true
          break
        end
      end
      if not found then accounts[#accounts + 1] = { uid = uid, token = token, label = account_label(uid) } end
      save_accounts(accounts)
      jarvis.status("Яндекс подключён")
      return { message = account_rows_message(connected_accounts(), "Аккаунт подключён. ID пользователя: " .. uid .. ".") }
    end
    return { message = "Шаг авторизации устарел. Нажмите «Подключить Яндекс» ещё раз." }
  end,

  tools = {
    {
      name = "ymsnr93_list_playlists",
      description = "Показывает плейлисты подключённого аккаунта Яндекс Музыки.",
      parameters = { type = "object", properties = {}, required = {} },
      handler = function()
        return playlist_text()
      end
    },
    {
      name = "ymsnr93_playlist_tracks",
      description = "Показывает первые треки плейлиста по его номеру из списка.",
      parameters = {
        type = "object",
        properties = {
          index = { type = "integer", description = "Номер плейлиста начиная с 1" }
        },
        required = { "index" }
      },
      handler = function(args)
        return playlist_tracks(type(args) == "table" and args.index or nil)
      end
    },
    {
      name = "ymsnr93_play_playlist_track",
      description = "Включает выбранный трек из плейлиста подключённого аккаунта Яндекс Музыки потоково, без сохранения файла. Яндекс должен предоставить MP3-поток этому аккаунту.",
      parameters = {
        type = "object",
        properties = {
          playlist_index = { type = "integer", description = "Номер плейлиста из списка, начиная с 1" },
          track_index = { type = "integer", description = "Номер трека в плейлисте, начиная с 1" }
        },
        required = { "playlist_index", "track_index" }
      },
      handler = function(args)
        local track, err = playlist_track(type(args) == "table" and args.playlist_index or nil,
          type(args) == "table" and args.track_index or nil)
        if not track then return err end
        local message, play_error = play_track(track)
        return message or play_error
      end
    }
  },

  music = function(req)
    req = type(req) == "table" and req or {}
    local op = tostring(req.op or "state")
    local args = type(req.args) == "table" and req.args or {}
    local state = music_state()
    if op == "play" and args.id ~= nil then
      if tostring(args.id) == "liked" then
        op = "play_liked"
      else
        local owner = playlist_id_parts(args.id)
        op = owner and "play_playlist" or "play_id"
      end
    end
    if op == "state" then
      return { state = state, value = state }
    end
    if op == "snapshot" then
      return { state = state, value = state }
    end
    if op == "library" then
      local playlists, err = playlist_library()
      if not playlists then return { error = err, state = state } end
      return {
        value = {
          liked = true,
          playlists = playlists,
          items = playlists,
          albums = jarvis.json.decode("[]"),
          artists = jarvis.json.decode("[]")
        },
        state = state
      }
    end
    if op == "playlist_items" or op == "playlist_tracks" then
      if tostring(args.id or "") == "liked" then
        local items, err = liked_items()
        if not items then return { error = err, state = state } end
        return { value = { items = items, tracks = items, title = "Мне нравится" }, state = state }
      end
      local owner, kind = playlist_id_parts(args.id)
      if not owner then return { error = "Некорректный ID плейлиста.", state = state } end
      local items, err, title = playlist_items(owner, kind)
      if not items then return { error = err, state = state } end
      return { value = { items = items, tracks = items, title = title }, state = state }
    end
    if op == "search" then
      local query = tostring(args.query or ""):gsub("^%s*(.-)%s*$", "%1")
      local data, err = get_json("/search?type=track&text=" .. jarvis.urlencode(query) .. "&page=0", ACCOUNT_BASE)
      if err then return { error = err, state = state } end
      local result = type(data.result) == "table" and data.result or data
      local block = type(result.tracks) == "table" and result.tracks or {}
      local items = track_items_from_data(block.results)
      return { value = { items = items, tracks = items }, state = state }
    end
    if op == "play" then
      local query = tostring(args.query or ""):gsub("^%s*(.-)%s*$", "%1")
      if query == "liked" or query == "Мне нравится" then
        op = "play_liked"
      elseif query ~= "" then
        local data, err = get_json("/search?type=track&text=" .. jarvis.urlencode(query) .. "&page=0", ACCOUNT_BASE)
        if err then return { error = err, state = state } end
        local result = type(data.result) == "table" and data.result or data
        local block = type(result.tracks) == "table" and result.tracks or {}
        local items = track_items_from_data(block.results)
        if not items[1] then return { error = "Ничего не найдено в Яндекс Музыке.", state = state } end
        local source_track, source_error = playlist_track_by_id(items[1].ID)
        if not source_track then return { error = source_error, state = state } end
        playback_queue, playback_index = items, 1
        local _, play_error = play_track(source_track)
        if play_error then return { error = play_error, state = state } end
        return { value = current_track, state = music_state() }
      elseif args.autoplay == true then
        op = "play_liked"
      else
        return { error = "Укажите трек или плейлист для воспроизведения.", state = state }
      end
    end
    if op == "play_liked" then
      local items, err = liked_items()
      if not items then return { error = err, state = state } end
      local index = math.floor(tonumber(args.index) or 0) + 1
      if not items[index] then return { error = "В разделе «Мне нравится» нет выбранного трека.", state = state } end
      local source_track, source_error = playlist_track_by_id(items[index].ID)
      if not source_track then return { error = source_error, state = state } end
      playback_queue, playback_index = items, index
      local _, play_error = play_track(source_track)
      if play_error then return { error = play_error, state = state } end
      return { value = current_track, state = music_state() }
    end
    if op == "play_playlist" then
      if tostring(args.id or "") == "liked" then
        op = "play_liked"
        local items, err = liked_items()
        if not items then return { error = err, state = state } end
        local index = math.floor(tonumber(args.index) or 0) + 1
        if not items[index] then return { error = "В разделе «Мне нравится» нет выбранного трека.", state = state } end
        local source_track, source_error = playlist_track_by_id(items[index].ID)
        if not source_track then return { error = source_error, state = state } end
        playback_queue, playback_index = items, index
        local _, play_error = play_track(source_track)
        if play_error then return { error = play_error, state = state } end
        return { value = current_track, state = music_state() }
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
      local selected = items[index]
      if not selected then return { error = "В плейлисте нет выбранного трека.", state = state } end
      local source_data, source_error = playlist_track_by_id(selected.ID)
      if not source_data then return { error = source_error, state = state } end
      local message, play_error = play_track(source_data)
      if play_error then return { error = play_error, state = state } end
      playback_queue, playback_index = items, index
      return { value = selected, state = music_state() }
    end
    if op == "stop" then
      jarvis.audio.stop()
      current_track = nil
      playback_queue, playback_index = {}, 0
      paused_position, is_paused = 0, false
      return { state = music_state(), value = true }
    end
    if op == "pause" then
      if current_track then
        local audio = jarvis.audio.state()
        paused_position = tonumber(audio.pos) or 0
        is_paused = true
        jarvis.audio.stop()
      end
      return { state = music_state(), value = true }
    end
    if op == "resume" then
      if not current_track then return { state = state, error = "Нет трека для продолжения." } end
      local source_track, err = playlist_track_by_id(current_track.ID)
      if not source_track then return { state = state, error = err } end
      local _, play_error = play_track(source_track, paused_position)
      if play_error then return { state = state, error = play_error } end
      return { state = music_state(), value = current_track }
    end
    if op == "next" or op == "related" then
      local next_index = playback_index + 1
      if not playback_queue[next_index] then return { state = state, value = "Очередь закончилась." } end
      local source_track, err = playlist_track_by_id(playback_queue[next_index].ID)
      if not source_track then return { state = state, error = err } end
      playback_index = next_index
      local _, play_error = play_track(source_track)
      if play_error then return { state = state, error = play_error } end
      return { state = music_state(), value = current_track }
    end
    if op == "prev" then
      local audio = jarvis.audio.state()
      local prev_index = (tonumber(audio.pos) or 0) > 5 and playback_index or (playback_index - 1)
      if prev_index < 1 or not playback_queue[prev_index] then
        if not current_track then return { state = state, value = "Нет предыдущего трека." } end
        prev_index = playback_index
      end
      local source_track, err = playlist_track_by_id(playback_queue[prev_index].ID)
      if not source_track then return { state = state, error = err } end
      playback_index = prev_index
      local _, play_error = play_track(source_track)
      if play_error then return { state = state, error = play_error } end
      return { state = music_state(), value = current_track }
    end
    if op == "play_track" or op == "play_id" then
      local track_id = tostring(args.track_id or args.id or "")
      if track_id == "" then return { error = "Укажите ID трека.", state = state } end
      local result, err = playlist_track_by_id(track_id)
      if err then return { error = err, state = state } end
      playback_queue, playback_index = {}, 0
      local message, play_error = play_track(result)
      if play_error then return { error = play_error, state = state } end
      playback_queue, playback_index = { current_track }, 1
      return { value = message, state = music_state() }
    end
    return { error = "Операция плеера не поддерживается: " .. op, state = state }
  end
}
