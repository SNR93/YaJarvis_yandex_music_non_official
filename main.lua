-- Базовые адреса API Яндекс Музыки (логику MP3-потоков и авторизации не меняем)
local API_BASE = "https://api.music.yandex.ru"
local ACCOUNT_BASE = "https://api.music.yandex.net"
local OAUTH_AUTH_URL = "https://oauth.yandex.ru/authorize?response_type=token&client_id=23cabbbdc6cd418abb4b39c32c41195d"
local DOWNLOAD_SALT = "XGRlBW9FXlekgbPrRHuSiA"
local WAVE_STATION = "user:onyourwave"

-- FkCensorData: база замен зацензуренных треков
local FCK_CENSOR_URL = "https://raw.githubusercontent.com/Hazzz895/FckCensorData/refs/heads/main/list_v2.json"
local FCK_CENSOR_TTL = 86400000 -- 24 часа в мс
local FCK_CENSOR_TRACK_PATH = "tracks/"

-- Константа для сериализации пустого JSON-массива через SDK
local EMPTY_ARRAY_JSON = "[]"

-- Лимиты для «Моей волны» и анти-ИИ фильтра
local MAX_AI_SKIPS = 15
local SLOPLESS_API = "https://slopless.art/api/track/"
local SLOPLESS_THRESHOLD = 0.5
local SLOPLESS_CACHE_LIMIT = 100
local slopless_cache = {}
local slopless_count = 0
local slopless_retry_at = 0

-- FkCensorData: кэш замен
local fck_censor_cache = {}
local fck_censor_loaded_at = 0

-- Освобождаем таблицу кеша для сборщика мусора; на диск ничего не пишем.
local function clear_slopless_cache()
  slopless_cache = {}
  slopless_count = 0
  slopless_retry_at = 0
end

-- Отладка выключена по умолчанию. Журнал ограничен 10 короткими строками в RAM.
local ai_debug = false
local ai_debug_log = {}
local function ai_log(message)
  if not ai_debug then return end
  if #ai_debug_log >= 10 then table.remove(ai_debug_log, 1) end
  ai_debug_log[#ai_debug_log + 1] = tostring(jarvis.now()) .. " | " .. message
end

-- Флаг разработчика: при false кнопки диагностики скрыты и недоступны.
local dev = false

-- Отладочный лог в журнал ядра (только при dev = true).
local function dev_log(message)
  if not dev then return end
  print("[ymsnr93] " .. tostring(message))
end


-- Последняя диагностика потока: только короткие метаданные, без URL и токенов.
local stream_diag = "Поток ещё не запрашивался."
local account_status_text = "Нужен вход в Яндекс"

-- Статус карточки обновляется при входе и переключении фильтра.
local function update_plugin_status(account_text, enabled)
  if account_text then account_status_text = account_text end
  jarvis.status(account_status_text .. " | Фильтр ИИ (Slopless): " ..
    (enabled and "ВКЛЮЧЁН" or "ВЫКЛЮЧЕН") .. " | Отладка: " ..
    (ai_debug and "ВКЛЮЧЕНА" or "ВЫКЛЮЧЕНА"))
end

-- Удалённая проверка: передаём только ID, без токена Яндекса.
-- Неизвестные треки и ошибки сети не блокируют воспроизведение.
local function slopless_is_ai(id)
  if not id or not id:match("^%d+$") then return false end
  local key = tonumber(id)
  if not key then return false end
  local now = jarvis.now()
  local cached = slopless_cache[key]
  if cached and math.abs(cached) > now then return cached < 0 end
  if now < slopless_retry_at then return false end
  local ok, response = pcall(jarvis.fetch, SLOPLESS_API .. id, {
    method = "GET", timeout_ms = 2500,
    headers = { ["Accept"] = "application/json" }
  })
  if not ok or type(response) ~= "table" then
    ai_log("Slopless: ошибка запроса, ID=" .. id)
    slopless_retry_at = now + 60000
    return false
  end
  local score
  if response.ok then
    local decoded, data = pcall(jarvis.json.decode, response.body or "")
    if decoded and type(data) == "table" then score = tonumber(data.score) end
    if not score or score ~= score or score > 1 or score < -1 then
      ai_log("Slopless: некорректный ответ, ID=" .. id)
      slopless_retry_at = now + 60000
      return false
    end
  elseif response.status ~= 404 then
    ai_log("Slopless: HTTP " .. tostring(response.status) .. ", ID=" .. id)
    slopless_retry_at = now + 60000
    return false
  end
  ai_log("Slopless: ID=" .. id .. ", score=" .. tostring(score or "нет в базе"))
  local known = score ~= nil and score >= 0
  local blocked = known and score > SLOPLESS_THRESHOLD or false
  if not slopless_cache[key] and slopless_count >= SLOPLESS_CACHE_LIMIT then
    clear_slopless_cache()
  end
  if not slopless_cache[key] then slopless_count = slopless_count + 1 end
  local expires = now + (known and 604800000 or 3600000)
  slopless_cache[key] = blocked and -expires or expires
  return blocked
end

local WAVE_SEEN_LIMIT = 50

-- Состояние воспроизведения и очереди (один подключённый аккаунт)
local current_track = nil
local playback_queue = {}
local playback_index = 0
local playback_history = {}
local paused_position = 0
local is_paused = false
local pcm_released = true
local active_generation = nil
local shuffle_enabled = false
local played_set = {}
local liked_cache = {}
local watch_timer_id = nil
local advancing_queue = false

-- Состояние бесконечного потока «Моя волна» и фильтра ИИ-треков
local wave_mode = false
local wave_batch_id = nil
local wave_last_track_id = nil
local wave_seen_ids = {}
local wave_seen_order = {}
local wave_session_seen = {}
local skip_ai_in_wave = false
local ai_blocked_tracks = {}
local ai_blocked_artists = {}

-- Возвращает пустой массив, совместимый с JSON-кодированием YaJarvis
local function empty_array()
  return jarvis.json.decode(EMPTY_ARRAY_JSON)
end

-- Убирает пробелы и переводы строк по краям строки
local function trim(s)
  return tostring(s or ""):gsub("^%s*(.-)%s*$", "%1")
end

-- Нормализует текст команды (предпочитает jarvis.norm для кириллицы, с fallback на lower)
local function norm_cmd(text)
  local raw = trim(text)
  if jarvis.norm then
    local ok, res = pcall(jarvis.norm, raw)
    if ok and type(res) == "string" then
      return trim(res):lower()
    end
  end
  return raw:lower()
end

-- Срезает опциональное обращение к ассистенту в начале фразы
local function strip_wake_prefix(q)
  return q:gsub("^алиса[,%s]+", ""):gsub("^джарвис[,%s]+", ""):gsub("^яндекс[,%s]+", "")
end

-- Читает строковую настройку из хранилища плагина
local function setting(key)
  local value = jarvis.store.get(key)
  if type(value) == "string" then
    return value
  end
  return ""
end

-- Читает булев флаг из хранилища плагина
local function bool_setting(key, default_value)
  local value = jarvis.store.get(key)
  if type(value) == "boolean" then
    return value
  end
  if type(value) == "string" then
    local low = trim(value):lower()
    if low == "true" or low == "1" or low == "yes" then return true end
    if low == "false" or low == "0" or low == "no" then return false end
  end
  return default_value == true
end

-- Маскирует токены и заголовки авторизации в сообщениях об ошибках сети
local function safe_network_error(value)
  local message = tostring(value or "неизвестная ошибка")
  message = message:gsub("OAuth%s+[%w%p]+", "OAuth [REDACTED]")
  message = message:gsub("Bearer%s+[%w%p]+", "Bearer [REDACTED]")
  message = message:gsub("access_token=[^&%s]+", "access_token=[REDACTED]")
  message = message:gsub("Cookie:%s*[^\r\n]+", "Cookie: [REDACTED]")
  if #message > 180 then message = message:sub(1, 180) .. "…" end
  return message
end

-- Универсальный HTTP-запрос к API Яндекс Музыки с обработкой ошибок и JSON-декодированием
-- ВАЖНО: имитируем веб-клиент (Chrome + music.yandex.ru), чтобы не получать рекламу
-- вместо аудиопотока на бесплатных аккаунтах. Мобильный X-Yandex-Music-Client убран.
local function request_json(path, base, method, body, content_type)
  local token = setting("access_token")
  if token == "" then
    return nil, "Сначала подключите аккаунт Яндекса в настройках плагина."
  end

  local opts = {
    method = method or "GET",
    timeout_ms = 9000,
    headers = {
      ["Authorization"] = "OAuth " .. token,
      ["X-Yandex-Music-Client"] = "Web",
      ["User-Agent"] = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Safari/537.36",
      ["Origin"] = "https://music.yandex.ru",
      ["Referer"] = "https://music.yandex.ru/",
      ["Accept"] = "application/json",
      ["Accept-Language"] = "ru-RU,ru;q=0.9"
    }
  }
  if body ~= nil then
    opts.headers["Content-Type"] = content_type or "application/x-www-form-urlencoded"
    opts.body = body
  end

  local ok_request, response = pcall(jarvis.fetch, (base or API_BASE) .. path, opts)
  if not ok_request then
    return nil, "Ошибка запроса к Яндекс Музыке: " .. safe_network_error(response)
  end
  if not response.ok then
    if response.status == 401 or response.status == 403 then
      return nil, "Яндекс отклонил авторизацию. Переподключите аккаунт или проверьте права приложения."
    end
    return nil, "Яндекс Музыка вернула HTTP " .. tostring(response.status) .. "."
  end

  local ok_json, data = pcall(jarvis.json.decode, response.body or "")
  if not ok_json or type(data) ~= "table" then
    return nil, "Яндекс Музыка вернула некорректный ответ."
  end
  return data, nil
end

-- Сокращённый GET-запрос к JSON API
local function get_json(path, base)
  return request_json(path, base, "GET", nil, nil)
end

-- Загружает историю стартов волны (с обрезкой до WAVE_SEEN_LIMIT) и локальный чёрный список ИИ
local function load_wave_filters()
  skip_ai_in_wave = bool_setting("skip_ai_in_wave", false)
  ai_debug = bool_setting("ai_debug", false)
  if not skip_ai_in_wave then clear_slopless_cache() end

  local ok_seen, seen = pcall(jarvis.json.decode, setting("wave_seen_json"))
  wave_seen_order = {}
  wave_seen_ids = {}
  if ok_seen and type(seen) == "table" then
    local start_i = math.max(1, #seen - WAVE_SEEN_LIMIT + 1)
    for i = start_i, #seen do
      local id = tostring(seen[i] or ""):match("^([^:]+)") or ""
      if id ~= "" and not wave_seen_ids[id] then
        wave_seen_ids[id] = true
        wave_seen_order[#wave_seen_order + 1] = id
      end
    end
    if #seen > WAVE_SEEN_LIMIT then
      pcall(jarvis.store.set, "wave_seen_json", jarvis.json.encode(wave_seen_order))
    end
  end

  local ok_t, t_list = pcall(jarvis.json.decode, setting("ai_blocked_tracks_json"))
  ai_blocked_tracks = {}
  if ok_t and type(t_list) == "table" then
    for i = 1, #t_list do
      local id = tostring(t_list[i])
      if id ~= "" then ai_blocked_tracks[id] = true end
    end
  end

  local ok_a, a_list = pcall(jarvis.json.decode, setting("ai_blocked_artists_json"))
  ai_blocked_artists = {}
  if ok_a and type(a_list) == "table" then
    for i = 1, #a_list do
      local key = norm_cmd(a_list[i])
      if key ~= "" then ai_blocked_artists[key] = true end
    end
  end
end

-- Загружает базу FkCensorData (раз в 24 часа или принудительно)
local function load_fck_censor_data(force)
  local now = jarvis.now()
  if not force and fck_censor_loaded_at > 0 and (now - fck_censor_loaded_at) < FCK_CENSOR_TTL then
    return true
  end

  -- Пытаемся прочитать из хранилища, если в памяти пусто.
  if not force and next(fck_censor_cache) == nil then
    local saved = setting("fck_censor_json")
    local saved_at = tonumber(setting("fck_censor_at")) or 0
    if saved ~= "" and saved_at > 0 and (now - saved_at) < FCK_CENSOR_TTL then
      local ok, data = pcall(jarvis.json.decode, saved)
      if ok and type(data) == "table" then
        fck_censor_cache = data
        fck_censor_loaded_at = saved_at
        dev_log("FkCensorData: загружено из хранилища, замен=" .. tostring(#data))
        return true
      end
    end
  end

  local ok_req, response = pcall(jarvis.fetch, FCK_CENSOR_URL, {
    method = "GET",
    timeout_ms = 8000,
    headers = { ["Accept"] = "application/json" }
  })
  if not ok_req or type(response) ~= "table" or not response.ok then
    dev_log("FkCensorData: не удалось загрузить базу")
    ai_log("FkCensorData: не удалось загрузить базу")
    return false
  end

  local ok_json, data = pcall(jarvis.json.decode, response.body or "")
  if not ok_json or type(data) ~= "table" or type(data.sources) ~= "table" then
    dev_log("FkCensorData: некорректный JSON")
    ai_log("FkCensorData: некорректный JSON")
    return false
  end

  local map = {}
  for _, source in ipairs(data.sources) do
    if type(source) == "table" and type(source.tracksStorages) == "table" then
      for _, storage in ipairs(source.tracksStorages) do
        if type(storage) == "table" and type(storage.trackIds) == "table" and type(storage.urlTemplate) == "string" then
          local template = storage.urlTemplate
          for _, entry in ipairs(storage.trackIds) do
            local id = nil
            if type(entry) == "table" then
              id = entry.id
            elseif type(entry) == "number" or type(entry) == "string" then
              id = entry
            end
            if id ~= nil then
              local id_str = tostring(id)
              if id_str ~= "" then
                local url = template:gsub("%%%%", id_str)
                if not url:match("^https?://") then
                  url = "https://" .. url:gsub("^/+", "")
                end
                map[id_str] = url
              end
            end
          end
        end
      end
    end
  end

  if next(map) == nil then
    dev_log("FkCensorData: карта замен пуста")
    ai_log("FkCensorData: карта замен пуста")
    return false
  end

  fck_censor_cache = map
  fck_censor_loaded_at = now
  pcall(jarvis.store.set, "fck_censor_json", jarvis.json.encode(map))
  pcall(jarvis.store.set, "fck_censor_at", tostring(now))
  dev_log("FkCensorData: база загружена, замен=" .. tostring(#map))
  ai_log("FkCensorData: загружено замен: " .. tostring(#map))
  return true
end

-- Возвращает URL замены из FkCensorData или nil
local function fck_censor_url_for(track_id)
  if not track_id then return nil end
  local id = tostring(track_id):match("^([^:]+)") or tostring(track_id)
  if id == "" then return nil end
  -- Ленивая загрузка, если ещё не загружали.
  if next(fck_censor_cache) == nil then
    pcall(load_fck_censor_data, false)
  end
  return fck_censor_cache[id]
end

-- Запоминает проигранный трек волны в кольцевом буфере (50 треков) и в текущем сеансе
local function remember_wave_track(track_id)
  local id = tostring(track_id or ""):match("^([^:]+)") or ""
  if id == "" then return end
  wave_session_seen[id] = true
  if wave_seen_ids[id] then return end
  wave_seen_ids[id] = true
  wave_seen_order[#wave_seen_order + 1] = id
  while #wave_seen_order > WAVE_SEEN_LIMIT do
    local old = table.remove(wave_seen_order, 1)
    wave_seen_ids[old] = nil
  end
  pcall(jarvis.store.set, "wave_seen_json", jarvis.json.encode(wave_seen_order))
end

-- Пробует переключить аккаунтный флаг «Меньше ИИ» на сервере Яндекса (best-effort)
local function sync_account_less_ai(enabled)
  local flag_str = enabled and "true" or "false"
  local _, err1 = request_json(
    "/account/settings",
    ACCOUNT_BASE,
    "POST",
    "aiFilter=" .. flag_str .. "&lessAi=" .. flag_str,
    "application/x-www-form-urlencoded"
  )
  if not err1 then return true end

  local _, err2 = request_json(
    "/rotor/station/" .. WAVE_STATION .. "/settings2",
    API_BASE,
    "POST",
    jarvis.json.encode({ lessAi = enabled == true }),
    "application/json"
  )
  return err2 == nil
end

-- Сохраняет флаг «Меньше ИИ» и пытается синхронизировать его с аккаунтом Яндекса
local function set_skip_ai_in_wave(enabled)
  skip_ai_in_wave = enabled == true
  if not skip_ai_in_wave then clear_slopless_cache() end
  pcall(jarvis.store.set, "skip_ai_in_wave", skip_ai_in_wave)
  update_plugin_status(nil, skip_ai_in_wave)
  local synced = sync_account_less_ai(skip_ai_in_wave)
  if skip_ai_in_wave then
    return synced
      and "Режим «Меньше ИИ» включён (синхронизировано с аккаунтом + Slopless + локальный фильтр)."
      or "Режим «Меньше ИИ» включён (Slopless + локальный фильтр в «Моей волне»)."
  end
  return synced
    and "Режим «Меньше ИИ» выключен (синхронизировано с аккаунтом)."
    or "Режим «Меньше ИИ» выключен."
end

-- Получает UID текущего подключённого аккаунта Яндекса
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

-- Возвращает отображаемое имя аккаунта или запасной вариант с UID
local function account_label(uid)
  local data = get_json("/account/status", ACCOUNT_BASE)
  if not data then return "Яндекс ID " .. tostring(uid) end
  local result = type(data.result) == "table" and data.result or data
  local account = type(result.account) == "table" and result.account or {}
  local name = tostring(account.displayName or account.fullName or "")
  if name == "" then name = "Яндекс ID " .. tostring(uid) end
  return name
end

-- Извлекает список имён исполнителей (до 4) из объекта трека
local function extract_artists(track)
  local artists = {}
  if type(track.artists) == "table" then
    for j = 1, math.min(#track.artists, 4) do
      local artist = track.artists[j]
      if type(artist) == "table" and artist.name then
        artists[#artists + 1] = tostring(artist.name)
      end
    end
  end
  return artists
end

-- Достаёт строковый URI обложки из строки или таблицы с полем uri
local function cover_candidate(value)
  if type(value) == "string" then return value end
  if type(value) == "table" and type(value.uri) == "string" then return value.uri end
  return ""
end

-- Подбирает и нормализует URL обложки 400x400 для трека или плейлиста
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
    local cover = trim(candidates[i])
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

-- Проверяет, содержит ли строка явный маркер ИИ-генерации
local function has_ai_marker(text)
  local s = " " .. norm_cmd(text) .. " "
  if s:find("нейросет", 1, true)
    or s:find("искусственн", 1, true)
    or s:find("ai generated", 1, true)
    or s:find("ai-generated", 1, true)
    or s:find("ai cover", 1, true)
    or s:find("ai remix", 1, true)
    or s:find("made with ai", 1, true)
    or s:find("generated by", 1, true)
    or s:find("suno", 1, true)
    or s:find("udio", 1, true) then
    return true
  end
  if s:match("[%s%(%[%-]ai[%s%)%]%-]") or s:match("[%s%(%[%-]ии[%s%)%]%-]") then
    return true
  end
  return false
end

-- Проверка трека на признаки ИИ (локальный чёрный список + дисклеймеры + метаданные)
local function is_ai_track(track)
  if type(track) ~= "table" then return false end
  local id = tostring(track.id or ""):match("^([^:]+)") or ""
  if id ~= "" and ai_blocked_tracks[id] then return true end

  if track.isAi == true or track.aiGenerated == true or track.generatedByAi == true then
    return true
  end

  if type(track.disclaimers) == "table" then
    for i = 1, #track.disclaimers do
      local d = tostring(track.disclaimers[i] or ""):lower()
      if d:find("ai", 1, true) or d:find("neural", 1, true) or d:find("generat", 1, true) then
        return true
      end
    end
  end

  if has_ai_marker(track.title) or has_ai_marker(track.version) then
    return true
  end

  if type(track.artists) == "table" then
    for i = 1, #track.artists do
      local artist = track.artists[i]
      if type(artist) == "table" and artist.name then
        if ai_blocked_artists[norm_cmd(artist.name)] or has_ai_marker(artist.name) then
          return true
        end
      end
    end
  end

  if type(track.albums) == "table" and type(track.albums[1]) == "table" then
    local album = track.albums[1]
    if has_ai_marker(album.title) or has_ai_marker(album.version) then
      return true
    end
    if type(album.labels) == "table" then
      for i = 1, #album.labels do
        local label = album.labels[i]
        local lname = type(label) == "table" and label.name or label
        if has_ai_marker(lname) then
          return true
        end
      end
    end
  end

  return slopless_is_ai(id)
end

-- Единый конструктор карточки трека
local function build_track_item(track)
  if type(track) ~= "table" or track.available == false or track.id == nil or not track.title then
    return nil
  end
  local track_id = tostring(track.id):match("^([^:]+)")
  if not track_id or track_id == "" then return nil end
  local artists = extract_artists(track)
  local album = type(track.albums) == "table" and track.albums[1] or nil
  local album_id = type(album) == "table" and tostring(album.id or "") or ""
  local cover = track_cover_uri(track, album)
  return {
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

-- Преобразует массив записей из API Яндекс Музыки в список карточек треков
local function track_items_from_data(entries)
  local items = {}
  if type(entries) ~= "table" then return items end
  for i = 1, #entries do
    local entry = entries[i]
    local track = type(entry) == "table" and (type(entry.track) == "table" and entry.track or entry) or nil
    local item = build_track_item(track)
    if item then items[#items + 1] = item end
  end
  return items
end

-- Отправляет фидбэк в ротор «Моя волна» (не роняет воспроизведение при ошибке)
local function send_wave_feedback(feedback_type, track_id, total_played_sec)
  if not wave_mode then return end
  local path = "/rotor/station/" .. WAVE_STATION .. "/feedback"
  local query = "?type=" .. jarvis.urlencode(tostring(feedback_type))
  if wave_batch_id and wave_batch_id ~= "" then
    query = query .. "&batchId=" .. jarvis.urlencode(tostring(wave_batch_id))
  end
  if track_id and tostring(track_id) ~= "" then
    path = path .. "/" .. jarvis.urlencode(tostring(track_id))
  end
  local body = nil
  if total_played_sec ~= nil then
    body = "totalPlayedSeconds=" .. tostring(math.max(0, math.floor(tonumber(total_played_sec) or 0)))
  end
  pcall(request_json, path .. query, API_BASE, "POST", body, "application/x-www-form-urlencoded")
end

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
  local path = "/rotor/station/" .. WAVE_STATION .. "/tracks?settings2=true"
  if last_track_id and tostring(last_track_id) ~= "" then
    path = path .. "&queue=" .. jarvis.urlencode(tostring(last_track_id))
  end
  local data, err = get_json(path, API_BASE)
  if err then return nil, err end
  local result = type(data.result) == "table" and data.result or data
  local batch_id = result.batchId
  local seq = type(result.sequence) == "table" and result.sequence or {}
  local items = {}
  for i = 1, #seq do
    local entry = seq[i]
    local track = type(entry) == "table" and entry.track or nil
    local item = build_track_item(track)
    if item then items[#items + 1] = item end
  end
  if #items == 0 then
    return nil, "Яндекс не вернул треки для «Моей волны»."
  end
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

-- Запрашивает список плейлистов текущего пользователя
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

-- Формирует библиотеку плейлистов (включая «Мою волну» как бесконечный поток)
local function playlist_library()
  local playlists, err, uid = playlist_list()
  if err then return nil, err end
  local items = {
    {
      kind = "playlist",
      ID = WAVE_STATION,
      Title = "Моя волна",
      Author = "Яндекс Музыка",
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
      if owner ~= "" and kind ~= "" and not seen[id] then
        seen[id] = true
        local owner_data = type(playlist.owner) == "table" and playlist.owner or {}
        local cover = track_cover_uri(playlist)
        items[#items + 1] = {
          kind = "playlist",
          ID = id,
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

-- Загружает треки из «Мне нравится» и обновляет кэш лайков
local function liked_items()
  local uid, err = account_uid()
  if not uid then return nil, err end
  local data, request_error = get_json("/users/" .. jarvis.urlencode(uid) .. "/likes/tracks", ACCOUNT_BASE)
  if request_error then return nil, request_error end
  local result = type(data.result) == "table" and data.result or data
  local library = type(result.library) == "table" and result.library or {}
  local entries = type(library.tracks) == "table" and library.tracks or {}
  local ids, seen = {}, {}
  liked_cache = {}
  for i = 1, #entries do
    local entry = entries[i]
    local id = type(entry) == "table" and tostring(entry.id or entry.trackId or "") or tostring(entry)
    id = id:match("^([^:]+)") or ""
    if id ~= "" then
      liked_cache[id] = true
      if not seen[id] then
        seen[id] = true
        ids[#ids + 1] = id
        if #ids >= 50 then break end
      end
    end
  end
  if #ids == 0 then return {}, nil end
  local tracks_data, tracks_err = request_json(
    "/tracks",
    ACCOUNT_BASE,
    "POST",
    "track-ids=" .. jarvis.urlencode(table.concat(ids, ",")),
    "application/x-www-form-urlencoded"
  )
  if tracks_err then return nil, tracks_err end
  local tracks = type(tracks_data.result) == "table" and tracks_data.result or tracks_data
  return track_items_from_data(tracks), nil
end

-- Проверяем актуальную медиатеку только для кандидата на пропуск.
local function ai_track_has_like(track_id)
  local uid = account_uid()
  if not uid then return nil end
  local data, err = get_json("/users/" .. jarvis.urlencode(uid) .. "/likes/tracks", ACCOUNT_BASE)
  if err or type(data) ~= "table" then return nil end
  local result = type(data.result) == "table" and data.result or data
  local library = result.library
  if type(library) ~= "table" or type(library.tracks) ~= "table" then return nil end
  local wanted = tostring(track_id):match("^([^:]+)")
  for _, entry in ipairs(library.tracks) do
    local id = type(entry) == "table" and tostring(entry.id or entry.trackId or "") or tostring(entry)
    if id:match("^([^:]+)") == wanted then return true end
  end
  return false
end

-- Лайк имеет приоритет над любым способом обнаружения ИИ.
local function should_skip_ai(track, entry)
  if not wave_mode or not skip_ai_in_wave or not is_ai_track(track) then return false end
  local liked = ai_track_has_like(entry.ID)
  if ai_debug then
    local label = tostring(entry.Title or track.title or "Трек"):gsub("[%c]", " "):sub(1, 120)
    local reason = liked == true and "ИИ-трек сохранён: есть лайк" or
      (liked == nil and "ИИ-трек сохранён: не удалось проверить лайк" or "Пропущен ИИ-трек: лайка нет")
    ai_log(reason .. " | " .. label .. " | ID=" .. tostring(entry.ID))
  end
  return liked == false
end

-- Ставит лайк, снимает лайк или ставит дизлайк треку
local function set_track_reaction(track_id, action)
  local id = tostring(track_id or ""):match("^([^:]+)")
  id = id and id:match("^%d+$") or ""
  if id == "" then return nil, "Не указан корректный ID трека." end

  local uid, uid_err = account_uid()
  if not uid then return nil, uid_err end

  local enc_uid = jarvis.urlencode(uid)
  local enc_id = jarvis.urlencode(id)

  if action == "like" then
    local _, err = request_json(
      "/users/" .. enc_uid .. "/likes/tracks/add-multiple",
      ACCOUNT_BASE,
      "POST",
      "track-ids=" .. enc_id,
      "application/x-www-form-urlencoded"
    )
    if err then
      _, err = request_json("/users/" .. enc_uid .. "/likes/tracks/add?track-ids=" .. enc_id, ACCOUNT_BASE, "POST")
      if err then return nil, err end
    end
    liked_cache[id] = true
    send_wave_feedback("like", id)
    return "Лайк поставлен.", nil
  elseif action == "unlike" then
    local _, err = request_json("/users/" .. enc_uid .. "/likes/tracks/" .. enc_id, ACCOUNT_BASE, "DELETE")
    if err then
      _, err = request_json("/users/" .. enc_uid .. "/likes/tracks/" .. enc_id .. "/remove", ACCOUNT_BASE, "POST")
      if err then return nil, err end
    end
    liked_cache[id] = nil
    return "Лайк убран.", nil
  elseif action == "dislike" then
    local _, err = request_json(
      "/users/" .. enc_uid .. "/dislikes/tracks/add-multiple",
      ACCOUNT_BASE,
      "POST",
      "track-ids=" .. enc_id,
      "application/x-www-form-urlencoded"
    )
    if err then
      _, err = request_json("/users/" .. enc_uid .. "/dislikes/tracks/add?track-ids=" .. enc_id, ACCOUNT_BASE, "POST")
      if err then return nil, err end
    end
    liked_cache[id] = nil
    send_wave_feedback("dislike", id)
    return "Дизлайк поставлен.", nil
  end

  return nil, "Неизвестное действие."
end

-- Извлекает значение XML-тега (запасной парсер для download-info)
local function xml_value(body, tag)
  return body:match("<" .. tag .. ">%s*(.-)%s*</" .. tag .. ">")
end

-- Загружает полные метаданные трека по его ID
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

-- Формирует подписанный URL MP3-потока.
-- ВАЖНО: запрос к download-info идёт как веб-клиент (from=web-main + external-domain +
-- overloading=false), чтобы Яндекс не подменял трек рекламным фрагментом.
-- Если force_yandex == true — игнорируем FkCensorData и идём в Яндекс (используется для отката).
-- Возвращает: url, err, source ("fck" | "yandex").
local capture_stream_diagnostic
local last_download_info = "Нет данных."
local last_mp3_info = "Нет данных."
local function resolve_stream_url(track_id, force_yandex)
  -- 1. Проверяем, есть ли замена без цензуры в базе FkCensorData (если не форсим Яндекс).
  if not force_yandex then
    local alt_url = fck_censor_url_for(track_id)
    if alt_url then
      dev_log("FkCensor: кандидат на замену ID=" .. tostring(track_id) .. " url=" .. tostring(alt_url))
      local ok_head, resp = pcall(jarvis.fetch, alt_url, { method = "HEAD", timeout_ms = 5000 })
      if ok_head and type(resp) == "table" and resp.ok then
        dev_log("FkCensor: HEAD OK, играем замену ID=" .. tostring(track_id))
        stream_diag = "ID=" .. tostring(track_id) .. " | FkCensorData: замена найдена, HEAD OK"
        return alt_url, nil, "fck"
      end
      dev_log("FkCensor: HEAD не прошёл (ok=" .. tostring(ok_head) ..
        ", status=" .. tostring(type(resp) == "table" and resp.status or "nil") ..
        "), fallback на Яндекс ID=" .. tostring(track_id))
      ai_log("FkCensorData: замена недоступна, fallback на Яндекс, ID=" .. tostring(track_id))
    else
      dev_log("FkCensor: замены нет, идём в Яндекс ID=" .. tostring(track_id))
    end
  else
    dev_log("FkCensor: force_yandex=true, идём в Яндекс ID=" .. tostring(track_id))
  end

  -- 2. Оригинальный путь Яндекса (fallback и основной, если замены нет).
  local query = "?from=web-main&external-domain=music.yandex.ru&overloading=false"
  local data, err = get_json(
    "/tracks/" .. jarvis.urlencode(tostring(track_id)) .. "/download-info" .. query,
    ACCOUNT_BASE
  )
  last_download_info = "Нет данных."
  last_mp3_info = "Нет данных."
  if err then return nil, err, "yandex" end
  if capture_stream_diagnostic then pcall(capture_stream_diagnostic, data) end
  local result = type(data.result) == "table" and data.result or data
  if type(result) ~= "table" then return nil, "Яндекс не вернул варианты аудиопотока.", "yandex" end

  local best, best_bitrate = nil, -1
  stream_diag = "ID=" .. tostring(track_id) .. " | вариантов: " .. tostring(#result)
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
    return nil, "Яндекс не предоставил MP3-поток для этого трека в подключённом аккаунте.", "yandex"
  end

  local separator = best.downloadInfoUrl:find("?", 1, true) and "&" or "?"
  local ok_request, response = pcall(jarvis.fetch, best.downloadInfoUrl .. separator .. "format=json", { timeout_ms = 7000 })
  if not ok_request then
    last_mp3_info = "Ошибка запроса параметров MP3."
    return nil, "Не удалось получить параметры аудиопотока Яндекса.", "yandex"
  end
  last_mp3_info = "HTTP " .. tostring(response.status)
  if not response.ok then
    return nil, "Яндекс вернул HTTP " .. tostring(response.status) .. " при запросе аудиопотока.", "yandex"
  end

  local host, path, timestamp, secret
  local body = tostring(response.body or "")
  local format = body:match("^%s*{") and "JSON" or (body:match("^%s*<") and "XML" or "неизвестный")
  last_mp3_info = last_mp3_info .. " | формат: " .. format .. " | размер ответа: " .. #body .. " байт"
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
    return nil, "Яндекс вернул некорректные параметры аудиопотока.", "yandex"
  end
  host = trim(host)
  path = trim(path):gsub("^/+", "")
  timestamp = trim(timestamp)
  secret = trim(secret)
  if host == "" or path == "" or timestamp == "" or secret == "" or host:find("[/@]", 1) then
    return nil, "Яндекс вернул некорректные параметры аудиопотока.", "yandex"
  end

  path = path:gsub("service%-10%-track", "web-main")

  local safe_host = host:match("^[%w%.%-]+$") and host:sub(1, 120) or "[скрыт]"
  last_mp3_info = last_mp3_info .. " | host: " .. safe_host ..
    " | path: " .. #path .. " байт" ..
    " | ts: " .. (timestamp:match("^%d+$") and "число" or "строка") ..
    " | s: присутствует (" .. #secret .. " байт)" ..
    " | маршрут: /get-mp3/[скрыто]"
  local headers = response.headers
  if type(headers) == "table" then
    for k, v in pairs(headers) do
      local name = tostring(k):lower()
      if name == "content-type" and type(v) == "string" then
        local mime = v:match("^[%w%.%+%-]+/[%w%.%+%-]+")
        if mime then last_mp3_info = last_mp3_info .. " | Content-Type: " .. mime end
      elseif name == "content-length" and tostring(v):match("^%d+$") then
        last_mp3_info = last_mp3_info .. " | Content-Length: " .. tostring(v)
      end
    end
  else
    last_mp3_info = last_mp3_info .. " | заголовки SDK недоступны"
  end
  stream_diag = stream_diag .. " | MP3 " .. tostring(best_bitrate) .. " кбит/с | сервер: " .. host
  local signature = jarvis.md5(DOWNLOAD_SALT .. path .. secret)
  return "https://" .. host .. "/get-mp3/" .. signature .. "/" .. timestamp .. "/" .. path, nil, "yandex"
end

-- Диагностика по запросу: сохраняем структуру JSON, но не секреты.
local function diag_host(url)
  local host = type(url) == "string" and url:match("^https?://([%w%.%-]+)")
  return host or "недоступно"
end
local function diag_redact(value, key, depth)
  if depth > 12 then return "[ограничение глубины]" end
  local k = tostring(key or ""):lower()
  if k:find("token", 1, true) or k:find("secret", 1, true) or k:find("cookie", 1, true)
    or k:find("auth", 1, true) or k:find("signature", 1, true) or k == "s" or k == "path"
    or k:find("uid", 1, true) or k:find("session", 1, true) or k:find("key", 1, true)
    or k:find("id", 1, true) and k ~= "bitrateinkbps" then return "[скрыто]" end
  if type(value) == "table" then
    local out = {}
    for child, v in pairs(value) do out[child] = diag_redact(v, child, depth + 1) end
    return out
  end
  if type(value) == "string" then
    if value:match("^https?://") then return diag_host(value) .. " [путь скрыт]" end
    if k == "codec" or k == "quality" or k == "transport" then
      if #value <= 32 and value:match("^[%w_%-]+$") then return value end
    end
    return "[строка скрыта]"
  end
  return value
end

-- Сохраняем только короткий обезличенный снимок последнего ответа.
capture_stream_diagnostic = function(data)
  local encoded = jarvis.json.encode(diag_redact(data, nil, 0))
  if type(encoded) == "string" and #encoded <= 900 then
    last_download_info = encoded
  else
    last_download_info = "Ответ превышает лимит 900 байт."
  end
end

-- Добавляет трек в стек истории (избегая подряд идущих дублей)
local function push_history(item)
  if type(item) ~= "table" or not item.ID or item.ID == "" then return end
  local last = playback_history[#playback_history]
  if last and last.ID == item.ID then return end
  playback_history[#playback_history + 1] = item
  if #playback_history > 50 then
    table.remove(playback_history, 1)
  end
end

-- Запускает воспроизведение конкретного трека через jarvis.audio.play и сохраняет generation.
-- Если поток пришёл из FkCensorData и jarvis.audio.play упал — автоматический откат на Яндекс.
local function play_track(track, start_sec, opts)
  opts = type(opts) == "table" and opts or {}
  local track_id = tostring(track.id or ""):match("^([^:]+)")
  if not track_id or track_id == "" then return nil, "У трека отсутствует ID." end
  stream_diag = "ID=" .. track_id .. " | запрос потока"
  local url, err, source = resolve_stream_url(track_id, false)
  if not url then stream_diag = stream_diag .. " | ошибка получения потока"; return nil, err end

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

  active_generation = result.generation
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

  if not opts.skip_history and current_track and current_track.ID ~= "" and current_track.ID ~= new_track.ID then
    push_history(current_track)
  end

  current_track = new_track
  paused_position = tonumber(start_sec) or 0
  is_paused = false
  if wave_mode then
    remember_wave_track(track_id)
    if wave_last_track_id ~= track_id then
      wave_last_track_id = track_id
      send_wave_feedback("trackStarted", track_id)
    end
  end
  local src_note = source == "fck" and " (без цензуры)" or ""
  dev_log("play_track OK: ID=" .. track_id .. " source=" .. tostring(source))
  return "Включаю " .. title .. (#artists > 0 and (" — " .. table.concat(artists, ", ")) or "") .. src_note .. ".", nil
end

-- Выбирает индекс следующего трека (по порядку или случайно из несыгранных при shuffle)
local function pick_next_index()
  if #playback_queue == 0 then return nil end
  if not shuffle_enabled then
    local next_idx = playback_index + 1
    return playback_queue[next_idx] and next_idx or nil
  end
  local candidates = {}
  for i = 1, #playback_queue do
    if i ~= playback_index and not played_set[i] then
      candidates[#candidates + 1] = i
    end
  end
  if #candidates == 0 then
    played_set = {}
    for i = 1, #playback_queue do
      if i ~= playback_index then candidates[#candidates + 1] = i end
    end
  end
  if #candidates == 0 then return nil end
  return candidates[math.random(1, #candidates)]
end

-- Атомарно запускает трек из очереди и обновляет playback_queue/playback_index только после успеха
local function play_queue_index(queue, index, shuffle_flag, opts)
  if type(queue) ~= "table" or #queue == 0 then
    return nil, "Очередь пуста."
  end
  if shuffle_flag ~= nil then
    shuffle_enabled = shuffle_flag == true
    played_set = {}
  end
  local idx = tonumber(index) or 1
  if shuffle_enabled and shuffle_flag == true then
    idx = math.random(1, #queue)
  end
  local entry = queue[idx]
  if not entry then return nil, "Выбранный трек не найден в очереди." end
  local source_track, err = playlist_track_by_id(entry.ID)
  if not source_track then return nil, err end
  local msg, play_err = play_track(source_track, 0, opts)
  if play_err then return nil, play_err end

  playback_queue = queue
  playback_index = idx
  played_set[idx] = true
  return msg, nil
end

-- Для «Моей волны» пропускает ИИ-треки (если включено) и уже проигранные треки
local function play_wave_non_ai(queue, start_index, opts)
  local q = queue or playback_queue
  local idx = tonumber(start_index) or 1
  local skipped = 0
  local batch_retries = 0
  local allow_seen = false

  while skipped < MAX_AI_SKIPS do
    if not q[idx] then
      local last_id = (current_track and current_track.ID) or (q[#q] and q[#q].ID) or wave_seen_order[#wave_seen_order]
      local use_fallback = batch_retries >= 2
      local new_items, err, batch_id = fetch_wave_batch(last_id, { allow_seen_fallback = use_fallback })
      if not new_items then return nil, err end
      wave_batch_id = batch_id
      played_set = {}
      if #new_items == 0 then
        batch_retries = batch_retries + 1
        q = {}
        idx = 1
        skipped = skipped + 1
      else
        q = new_items
        idx = 1
        allow_seen = use_fallback
      end
    else
      local entry = q[idx]
      local entry_id = tostring(entry.ID or "")
      -- При fallback не скипаем по seen: иначе цикл уйдёт в лимит попыток.
      if wave_mode and not allow_seen and (wave_seen_ids[entry_id] or wave_session_seen[entry_id]) then
        send_wave_feedback("skip", entry_id, 0)
        idx = idx + 1
        skipped = skipped + 1
      else
        local source_track = playlist_track_by_id(entry.ID)
        if not source_track then
          idx = idx + 1
          skipped = skipped + 1
        elseif should_skip_ai(source_track, entry) then
          send_wave_feedback("skip", entry.ID, 0)
          idx = idx + 1
          skipped = skipped + 1
        else
          local msg, play_err = play_track(source_track, 0, opts)
          if play_err then return nil, play_err end
          playback_queue = q
          playback_index = idx
          played_set[idx] = true
          -- Подтягиваем следующий батч заранее, чтобы UI «Дальше» не пустел.
          if idx >= #q then
            local last_track_id = source_track.id and tostring(source_track.id):match("^([^:]+)") or nil
            local pre, _, pre_batch = fetch_wave_batch(last_track_id, { allow_seen_fallback = false })
            if pre and #pre > 0 then
              for _, it in ipairs(pre) do q[#q + 1] = it end
              wave_batch_id = pre_batch or wave_batch_id
            end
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

-- Запускает «Мою волну» с нового трека, не повторяя последние 50 треков
local function start_my_wave()
  wave_mode = true
  wave_batch_id = nil
  wave_last_track_id = nil
  wave_session_seen = {}
  send_wave_feedback("radioStarted", nil, 0)

  local items, batch_id, last_err = nil, nil, nil
  local seed_candidates = {
    wave_seen_order[#wave_seen_order],
    wave_seen_order[math.max(1, #wave_seen_order - 5)],
    nil
  }

  for s = 1, #seed_candidates do
    for attempt = 1, 2 do
      local batch, err, bid = fetch_wave_batch(seed_candidates[s], { allow_seen_fallback = false })
      if err then
        last_err = err
      elseif batch and #batch > 0 then
        items = batch
        batch_id = bid
        break
      end
    end
    if items and #items > 0 then break end
  end

  if not items or #items == 0 then
    local fallback_batch, err, bid = fetch_wave_batch(wave_seen_order[#wave_seen_order], { allow_seen_fallback = true })
    if not fallback_batch or #fallback_batch == 0 then
      wave_mode = false
      return nil, err or last_err or "Яндекс не вернул треки для «Моей волны»."
    end
    items = fallback_batch
    batch_id = bid
  end

  wave_batch_id = batch_id
  local msg, play_err = play_wave_non_ai(items, 1, nil)
  if play_err then
    wave_mode = false
    return nil, play_err
  end
  return msg or "Включаю Мою волну.", nil
end

-- Дозагружает следующую порцию треков для «Моей волны» или двигает обычную очередь
local function advance_wave_or_queue(is_skip)
  if current_track and wave_mode then
    local ok_state, audio = pcall(jarvis.audio.state)
    local pos = (ok_state and type(audio) == "table") and (tonumber(audio.pos) or 0) or 0
    send_wave_feedback(is_skip and "skip" or "trackFinished", current_track.ID, pos)
  end

  if wave_mode then
    local seen_count = 0
    for _ in pairs(wave_session_seen) do seen_count = seen_count + 1 end
    if seen_count > 30 then
      wave_session_seen = {}
    end
    return play_wave_non_ai(playback_queue, playback_index + 1, nil)
  end

  local next_idx = pick_next_index()
  if next_idx then
    return play_queue_index(playback_queue, next_idx, nil, nil)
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

  if wave_mode then
    send_wave_feedback("skip", id, 0)
  end
  local _, err = advance_wave_or_queue(true)
  return err or "Трек добавлен в список ИИ, переключаю дальше."
end

-- Полный сброс состояния плеера при остановке или выходе из аккаунта
local function reset_playback()
  current_track = nil
  playback_queue, playback_index = {}, 0
  playback_history = {}
  paused_position, is_paused = 0, false
  pcm_released = true
  active_generation = nil
  played_set = {}
  wave_mode = false
  wave_batch_id = nil
  wave_last_track_id = nil
  wave_session_seen = {}
end

-- Фоновый таймер: отслеживает окончание текущего трека по ended + generation и включает следующий
local function ensure_watch_timer()
  if watch_timer_id ~= nil or not jarvis.timers or not jarvis.timers.every then return end
  local ok, id = pcall(jarvis.timers.every, 1500, function()
    if advancing_queue or is_paused or not current_track or #playback_queue == 0 then return end
    local ok_state, audio = pcall(jarvis.audio.state)
    if not ok_state or type(audio) ~= "table" then return end
    local gen_match = (active_generation == nil) or (audio.generation == active_generation)
    if gen_match and audio.ended == true then
      advancing_queue = true
      local ok_next, message, err = pcall(advance_wave_or_queue, false)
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
local function music_state()
  local ok_audio, audio = pcall(jarvis.audio.state)
  audio = (ok_audio and type(audio) == "table") and audio or {}
  local track = current_track or { ID = "", Title = "", Author = "", Duration = 0 }
  local next_items = {}
  for i = playback_index + 1, math.min(#playback_queue, playback_index + 20) do
    next_items[#next_items + 1] = playback_queue[i]
  end
  local has_active_track = current_track ~= nil and tostring(current_track.ID or "") ~= ""
  local is_playing = (audio.playing == true or (has_active_track and audio.playing == nil and audio.ended ~= true)) and not is_paused

  local wave_queue = wave_mode and -1 or math.max(0, #playback_queue - playback_index)
  local wave_next = wave_mode and empty_array() or (#next_items > 0 and next_items or empty_array())

  return {
    source = "yandex-music-snr93",
    source_name = "Яндекс Музыка SNR93",
    active = has_active_track,
    playing = is_playing,
    paused = is_paused,
    pcm_released = pcm_released,
    loading = audio.buffering == true,
    track = track,
    cur = track,
    album = tostring(track.Album or ""),
    cover = tostring(track.Art or ""),
    link = tostring(track.Url or ""),
    pos = is_paused and paused_position or (tonumber(audio.pos) or 0),
    dur = tonumber(audio.dur) or tonumber(track.Duration) or 0,
    next = wave_next,
    queue = wave_queue,
    wave = wave_mode,
    ["repeat"] = false,
    shuffle = shuffle_enabled,
    skip_ai_in_wave = skip_ai_in_wave,
    ai_debug = ai_debug,
    ai_filter_status = skip_ai_in_wave and "Фильтр ИИ (Slopless): ВКЛЮЧЁН" or "Фильтр ИИ (Slopless): ВЫКЛЮЧЕН",
    liked = liked_cache[tostring(track.ID or "")] == true,
    history = #playback_history > 0 and playback_history or empty_array(),
    error = tostring(audio.error or "")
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

return {
  -- Инициализация плагина
  init = function()
    load_wave_filters()
    pcall(load_fck_censor_data, false)
    math.randomseed((jarvis.now and jarvis.now()) or 1)
    ensure_watch_timer()
    if setting("access_token") ~= "" then
      local uid, err = account_uid()
      if uid then
        update_plugin_status("Аккаунт: " .. account_label(uid) .. " (ID " .. tostring(uid) .. ")", skip_ai_in_wave)
      else
        update_plugin_status(err or "Требуется повторный вход", skip_ai_in_wave)
      end
    else
      update_plugin_status("Нужен вход в Яндекс", skip_ai_in_wave)
    end
  end,

  -- Быстрые голосовые и текстовые команды
  command = function(text)
    local q = strip_wake_prefix(norm_cmd(text))
    if q == "мои плейлисты" or q == "список моих плейлистов" or q == "плейлисты яндекс музыки" then
      return playlist_text()
    end

    if q == "обнови базу цензуры" or q == "обнови fckcensor" then
      local ok = load_fck_censor_data(true)
      return ok and "База замен обновлена." or "Не удалось обновить базу замен."
    end

    local track_query = q:match("^включи трек%s+(.+)$")
    if track_query and track_query ~= "" then
      local data, err = get_json("/search?type=track&text=" .. jarvis.urlencode(track_query) .. "&page=0", ACCOUNT_BASE)
      if err then return err end
      local result = type(data.result) == "table" and data.result or data
      local block = type(result.tracks) == "table" and result.tracks or {}
      local items = track_items_from_data(block.results)
      if not items[1] then return "Ничего не найдено в Яндекс Музыке." end
      wave_mode = false
      local msg, play_err = play_queue_index(items, 1, false, nil)
      return msg or play_err
    end

    if q == "включи мою волну" or q == "моя волна" or q == "включи волну" then
      local msg, err = start_my_wave()
      return msg or err
    end

    if q == "меньше ии" or q == "пропускай ии в волне" or q == "не включай ии в волне" or q == "включи анти ии" then
      return set_skip_ai_in_wave(true)
    end
    if q == "не пропускай ии" or q == "разреши ии в волне" or q == "выключи анти ии" then
      return set_skip_ai_in_wave(false)
    end
    if q == "это ии" or q == "ии трек" or q == "пометь как ии" then
      return mark_current_as_ai(false)
    end
    if q == "это ии артист" or q == "заблокируй ии артиста" then
      return mark_current_as_ai(true)
    end

    local track_index, playlist_index = q:match("^включи трек (%d+) из плейлиста (%d+)$")
    if not track_index then
      track_index, playlist_index = q:match("^включи (%d+) трек из (%d+) плейлиста$")
    end
    if track_index and playlist_index then
      local track, err = playlist_track(playlist_index, track_index)
      if not track then return err end
      wave_mode = false
      local message, play_error = play_track(track, 0, nil)
      return message or play_error
    end

    if q == "включи в разнобой" or q == "перемешай музыку" or q == "включи шафл" then
      shuffle_enabled = true
      played_set = {}
      return "Перемешивание включено."
    end
    if q == "выключи разнобой" or q == "выключи перемешивание" or q == "выключи шафл" then
      shuffle_enabled = false
      return "Перемешивание выключено."
    end
    if q == "лайк" or q == "нравится" or q == "поставь лайк" then
      if not current_track then return "Сейчас ничего не играет." end
      local msg, err = set_track_reaction(current_track.ID, "like")
      return msg or err
    end
    if q == "убери лайк" or q == "сними лайк" then
      if not current_track then return "Сейчас ничего не играет." end
      local msg, err = set_track_reaction(current_track.ID, "unlike")
      return msg or err
    end
    if q == "дизлайк" or q == "не нравится" or q == "поставь дизлайк" then
      if not current_track then return "Сейчас ничего не играет." end
      local msg, err = set_track_reaction(current_track.ID, "dislike")
      return msg or err
    end
    if q == "сначала" or q == "включи сначала" or q == "начни сначала" then
      local msg, err = restart_current_track()
      return msg or err
    end
    if q == "предыдущий трек" or q == "предыдущая песня" or q == "назад" then
      local msg, err = play_previous_track()
      return msg or err
    end
    if q == "следующий трек" or q == "дальше" then
      local msg, err = advance_wave_or_queue(true)
      return msg or err
    end
    if q == "останови музыку" or q == "останови яндекс музыку" then
      jarvis.audio.stop()
      reset_playback()
      return "Воспроизведение остановлено."
    end
    return nil
  end,

  -- Действия из карточки плагина в веб-панели YaJarvis
  panel_action = function(req)
    if type(req) ~= "table" then return { message = "Некорректный запрос." } end
    if req.action == "toggle-skip-ai" then
      return { message = set_skip_ai_in_wave(not skip_ai_in_wave) }
    end
    if req.action == "toggle-ai-debug" then
      ai_debug = not ai_debug
      pcall(jarvis.store.set, "ai_debug", ai_debug)
      if not ai_debug then ai_debug_log = {} end
      update_plugin_status(nil, skip_ai_in_wave)
      return { message = ai_debug and "Отладка ИИ включена." or "Отладка ИИ выключена; журнал очищен." }
    end
    if req.action == "show-ai-debug" then
      return { message = #ai_debug_log > 0 and table.concat(ai_debug_log, "\n") or "Журнал ИИ пуст." }
    end
    if req.action == "show-mp3-debug" or req.action == "show-stream-debug" or req.action == "show-playlists" then
      if not dev then
        return { message = "Действие недоступно." }
      end
      if req.action == "show-playlists" then
        return { message = playlist_text() }
      end
      if req.action == "show-mp3-debug" then
        return { message = last_mp3_info }
      end
      local ok, a = pcall(jarvis.audio.state)
      a = ok and type(a) == "table" and a or {}
      return { message = stream_diag .. "\nDownload-info: " .. last_download_info .. "\nПозиция: " .. tostring(a.pos) ..
        " | длительность: " .. tostring(a.dur) .. " | playing: " .. tostring(a.playing) ..
        " | ended: " .. tostring(a.ended) .. " | generation: " .. tostring(a.generation) ..
        " | ошибка: " .. (a.error and a.error ~= "" and "есть" or "нет") }
    end
    if req.action == "disconnect" then
      jarvis.store.set("access_token", nil)
      reset_playback()
      update_plugin_status("Нужен вход в Яндекс", skip_ai_in_wave)
      return { message = "Аккаунт отключён." }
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
      update_plugin_status("Аккаунт: " .. account_label(uid) .. " (ID " .. tostring(uid) .. ")", skip_ai_in_wave)
      return { message = "Аккаунт подключён. ID пользователя: " .. uid .. "." }
    end
    return { message = "Шаг авторизации устарел. Нажмите «Подключить Яндекс» ещё раз." }
  end,

  -- Инструменты (tools), доступные ИИ-ассистенту
  tools = {
    {
      name = "ymsnr93_now_playing",
      description = "Возвращает информацию о текущем играющем треке, статусе воспроизведения и режиме очереди.",
      parameters = { type = "object", properties = {} },
      handler = function()
        return now_playing_text()
      end
    },
    {
      name = "ymsnr93_list_playlists",
      description = "Показывает плейлисты подключённого аккаунта Яндекс Музыки.",
      parameters = { type = "object", properties = {} },
      handler = function()
        return playlist_text()
      end
    },
    {
      name = "ymsnr93_play_my_wave",
      description = "Запускает бесконечный поток «Моя волна» в Яндекс Музыке (не поиск трека по названию).",
      parameters = { type = "object", properties = {} },
      handler = function()
        local msg, err = start_my_wave()
        return msg or err
      end
    },
    {
      name = "ymsnr93_set_skip_ai_in_wave",
      description = "Включает или выключает режим «Меньше ИИ» (синхронизация с аккаунтом + фильтр в «Моей волне»).",
      parameters = {
        type = "object",
        properties = {
          enabled = { type = "boolean", description = "true — включить «Меньше ИИ», false — выключить" }
        },
        required = { "enabled" }
      },
      handler = function(args)
        local enabled = (type(args) == "table" and args.enabled == true)
        return set_skip_ai_in_wave(enabled)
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
      description = "Включает выбранный трек из плейлиста подключённого аккаунта Яндекс Музыки потоково.",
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
        wave_mode = false
        local message, play_error = play_track(track, 0, nil)
        return message or play_error
      end
    },
    {
      name = "ymsnr93_set_shuffle",
      description = "Включает или выключает воспроизведение треков в разнобой (shuffle).",
      parameters = {
        type = "object",
        properties = {
          enabled = { type = "boolean", description = "true — в разнобой, false — по порядку" }
        },
        required = { "enabled" }
      },
      handler = function(args)
        shuffle_enabled = (type(args) == "table" and args.enabled == true)
        played_set = {}
        return shuffle_enabled and "Перемешивание включено." or "Перемешивание выключено."
      end
    },
    {
      name = "ymsnr93_like_track",
      description = "Ставит лайк текущему треку или треку по ID.",
      parameters = {
        type = "object",
        properties = {
          track_id = { type = "string", description = "ID трека (опционально, по умолчанию текущий)" }
        }
      },
      handler = function(args)
        local id = (type(args) == "table" and args.track_id) or (current_track and current_track.ID)
        local msg, err = set_track_reaction(id, "like")
        return msg or err
      end
    },
    {
      name = "ymsnr93_unlike_track",
      description = "Убирает лайк с текущего трека или трека по ID.",
      parameters = {
        type = "object",
        properties = {
          track_id = { type = "string", description = "ID трека (опционально, по умолчанию текущий)" }
        }
      },
      handler = function(args)
        local id = (type(args) == "table" and args.track_id) or (current_track and current_track.ID)
        local msg, err = set_track_reaction(id, "unlike")
        return msg or err
      end
    },
    {
      name = "ymsnr93_dislike_track",
      description = "Ставит дизлайк текущему треку или треку по ID.",
      parameters = {
        type = "object",
        properties = {
          track_id = { type = "string", description = "ID трека (опционально, по умолчанию текущий)" }
        }
      },
      handler = function(args)
        local id = (type(args) == "table" and args.track_id) or (current_track and current_track.ID)
        local msg, err = set_track_reaction(id, "dislike")
        return msg or err
      end
    }
  },

  -- Обработчик операций музыкального провайдера YaJarvis
  music = function(req)
    req = type(req) == "table" and req or {}
    local op = tostring(req.op or "state")
    local args = type(req.args) == "table" and req.args or {}
    local state = music_state()

    if op == "play" and args.id ~= nil then
      local id_str = tostring(args.id)
      if id_str == "liked" then
        op = "play_liked"
      elseif id_str == WAVE_STATION or id_str == "my_wave" then
        local msg, err = start_my_wave()
        if err then return { error = err, state = state } end
        return { value = msg, state = music_state() }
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
      if id_str == "liked" then
        local items, err = liked_items()
        if not items then return { error = err, state = state } end
        return { value = { items = items, tracks = items, title = "Мне нравится" }, state = state }
      end
      if id_str == WAVE_STATION or id_str == "my_wave" then
        local items, err = fetch_wave_batch(nil, { allow_seen_fallback = true })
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
      local data, err = get_json("/search?type=track&text=" .. jarvis.urlencode(query) .. "&page=0", ACCOUNT_BASE)
      if err then return { error = err, state = state } end
      local result = type(data.result) == "table" and data.result or data
      local block = type(result.tracks) == "table" and result.tracks or {}
      local items = track_items_from_data(block.results)
      return { value = { items = items, tracks = items }, state = state }
    end

    if op == "play" then
      local raw_query = trim(args.query)
      local q = strip_wake_prefix(norm_cmd(raw_query))
      if q == "liked" or q == "мне нравится" then
        op = "play_liked"
      elseif q == "моя волна" or q == "включи мою волну" or q == "волна" then
        local msg, err = start_my_wave()
        if err then return { error = err, state = state } end
        return { value = msg, state = music_state() }
      elseif raw_query ~= "" then
        local search_q = q:match("^трек%s+(.+)$") or raw_query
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