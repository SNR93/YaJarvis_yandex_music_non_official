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

-- По умолчанию модель выбирает лучший плейлист из нескольких результатов.
local function playlist_ai_selection_enabled()
  local settings = type(jarvis.settings) == "table" and jarvis.settings or {}
  return settings.playlist_ai_select ~= false
end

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

local binding_status_text
local panel_label
local STATUS_LINE_SEPARATOR = utf8.char(0x2028)

-- Статус карточки постоянно показывает активные связи персон и аккаунтов.
local function update_plugin_status(account_text)
  if account_text then account_status_text = account_text end
  local status = account_status_text
  if binding_status_text then
    local bindings = binding_status_text()
    if bindings ~= "" then
      local prefix = account_status_text .. STATUS_LINE_SEPARATOR .. "Связанные аккаунты:" .. STATUS_LINE_SEPARATOR
      local prefix_length = utf8.len(prefix) or #prefix
      status = prefix .. panel_label(bindings, math.max(0, 200 - prefix_length))
    end
  end
  jarvis.status(panel_label(status, 200))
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

local WAVE_SEEN_LIMIT = 1000

-- Общая очередь плеера; API-запросы выполняются от выбранной для запроса сессии.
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
local liked_track_references = {}
local liked_cache_uid = nil
local liked_cache_loaded_at = 0
local liked_cache_loaded = false
local watch_timer_id = nil
local advancing_queue = false

-- Состояние бесконечного потока «Моя волна» и фильтра ИИ-треков
local wave_mode = false
local wave_batch_id = nil
local wave_last_track_id = nil
local wave_seen_ids = {}
local wave_seen_order = {}
local wave_seen_at = {}
local wave_session_seen = {}
local ai_filter_by_speaker = {}
local active_speaker_id = nil
local wave_speaker_id = nil
local ai_blocked_tracks = {}
local ai_blocked_artists = {}
local setting

-- Токены хранятся отдельно для каждой сессии; назначение голоса привязано к ID профиля ядра.
local request_access_token = nil
local playback_access_token = nil
local playback_account_uid = nil
local account_sessions = {}
local speaker_profiles = {}
