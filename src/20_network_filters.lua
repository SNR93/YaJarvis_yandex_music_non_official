local function request_json(path, base, method, body, content_type, timeout_ms, owner)
  local token = owner or request_access_token or playback_access_token or setting("access_token")
  if token == "" then
    return nil, "Сначала подключите аккаунт Яндекса в настройках плагина."
  end

  local opts = {
    method = method or "GET",
    timeout_ms = timeout_ms or 9000,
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

  if response.status == 204 and method == "POST" then return {}, nil end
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

local WAVE_SEEN_TTL_MS = 24 * 60 * 60 * 1000

local function persist_wave_history()
  local entries = jarvis.json.decode("[]")
  for _, id in ipairs(wave_seen_order) do
    local played_at = tonumber(wave_seen_at[id])
    if played_at then entries[#entries + 1] = { id = id, played_at = played_at } end
  end
  pcall(jarvis.store.set, "wave_seen_json", jarvis.json.encode(entries))
end

local function prune_wave_history(now_ms)
  local current_time = tonumber(now_ms) or (jarvis.now and jarvis.now()) or 0
  local recent_order = {}
  local recent_ids = {}
  for _, id in ipairs(wave_seen_order) do
    local played_at = tonumber(wave_seen_at[id])
    if recent_ids[id] then
      -- Дубликат не должен стереть время первого сохранённого трека.
    elseif played_at and current_time >= played_at and current_time - played_at < WAVE_SEEN_TTL_MS then
      recent_ids[id] = true
      recent_order[#recent_order + 1] = id
    else
      wave_seen_at[id] = nil
    end
  end
  while #recent_order > WAVE_SEEN_LIMIT do
    local expired = table.remove(recent_order, 1)
    recent_ids[expired] = nil
    wave_seen_at[expired] = nil
  end
  wave_seen_order = recent_order
  wave_seen_ids = recent_ids
end

-- Загружает 24-часовую историю волны и локальный чёрный список ИИ.
local function load_wave_filters()
  ai_debug = false

  local ok_seen, seen = pcall(jarvis.json.decode, setting("wave_seen_json"))
  wave_seen_order = {}
  wave_seen_ids = {}
  wave_seen_at = {}
  local migrated, pruned = false, false
  local now_ms = (jarvis.now and jarvis.now()) or 0
  if ok_seen and type(seen) == "table" then
    local start_i = math.max(1, #seen - WAVE_SEEN_LIMIT + 1)
    for i = start_i, #seen do
      local entry = seen[i]
      local id, played_at
      if type(entry) == "table" then
        id = tostring(entry.id or ""):match("^([^:]+)") or ""
        played_at = tonumber(entry.played_at)
      else
        id = tostring(entry or ""):match("^([^:]+)") or ""
        played_at = now_ms
        migrated = true
      end
      if id ~= "" and played_at and played_at <= now_ms and now_ms - played_at < WAVE_SEEN_TTL_MS and not wave_seen_ids[id] then
        wave_seen_ids[id] = true
        wave_seen_at[id] = played_at
        wave_seen_order[#wave_seen_order + 1] = id
      elseif id ~= "" then
        pruned = true
      end
    end
    if #seen > WAVE_SEEN_LIMIT then pruned = true end
  end
  prune_wave_history(now_ms)
  if migrated or pruned then persist_wave_history() end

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

-- Запоминает проигранный трек волны на 24 часа; другие способы воспроизведения сюда не попадают.
local function remember_wave_track(track_id)
  local id = tostring(track_id or ""):match("^([^:]+)") or ""
  if id == "" then return end
  wave_session_seen[id] = true
  local now_ms = (jarvis.now and jarvis.now()) or 0
  prune_wave_history(now_ms)
  if wave_seen_ids[id] then
    for i = #wave_seen_order, 1, -1 do
      if wave_seen_order[i] == id then table.remove(wave_seen_order, i); break end
    end
  end
  wave_seen_ids[id] = true
  wave_seen_at[id] = now_ms
  wave_seen_order[#wave_seen_order + 1] = id
  prune_wave_history(now_ms)
  persist_wave_history()
end

-- Получает UID текущего подключённого аккаунта Яндекса
local function account_uid(token)
  local previous_token = request_access_token
  if token then request_access_token = token end
  local data, err = get_json("/account/status", ACCOUNT_BASE)
  request_access_token = previous_token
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
local function account_label(uid, token)
  local previous_token = request_access_token
  if token then request_access_token = token end
  local data = get_json("/account/status", ACCOUNT_BASE)
  request_access_token = previous_token
  if not data then return "Яндекс ID " .. tostring(uid) end
  local result = type(data.result) == "table" and data.result or data
  local account = type(result.account) == "table" and result.account or {}
  local name = tostring(account.displayName or account.fullName or "")
  if name == "" then name = "Яндекс ID " .. tostring(uid) end
  return name
end

-- Извлекает список имён исполнителей (до 4) из объекта трека
