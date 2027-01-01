  panel_action = function(req)
    if type(req) ~= "table" then return { message = "Некорректный запрос." } end
    load_speaker_profiles()
    if req.action ~= "connect" and req.action ~= "manage-accounts" and req.action ~= "manage-voices" and req.action ~= "manage-ai-filter" and req.action ~= "bind-account" and req.action ~= "remove-binding" and #account_sessions > 0 then select_account(nil, false) end
    if req.action == "manage-ai-filter" then
      if #speaker_profiles == 0 then
        return { message = "Сначала дождитесь, пока колонка распознает хотя бы один голосовой профиль." }
      end
      if req.step == "ai-filter-profile" then
        local selected_id = trim(req.value)
        local selected_profile
        for _, profile in ipairs(speaker_profiles) do
          if tostring(profile.id or "") == selected_id then selected_profile = profile; break end
        end
        if not selected_profile then return { message = "Голосовой профиль больше не найден. Откройте настройки снова." } end
        local enabled = not ai_filter_enabled_for(selected_id)
        if not set_ai_filter_for_speaker(selected_id, enabled) then
          return { message = "Не удалось сохранить настройку фильтра ИИ." }
        end
        local name = tostring(selected_profile.name or "Пользователь")
        local message = enabled and ("Для профиля «" .. name .. "» ИИ-треки будут пропускаться в «Моей волне».")
          or ("Для профиля «" .. name .. "» ИИ-треки разрешены в «Моей волне».")
        local options = {}
        for _, profile in ipairs(speaker_profiles) do
          local profile_name = tostring(profile.name or "Пользователь")
          local state = ai_filter_enabled_for(profile.id) and "ИИ пропускаются" or "ИИ разрешены"
          options[#options + 1] = { value = tostring(profile.id), label = panel_label(profile_name .. " — " .. state, 120) }
        end
        return { message = message, prompt = { step = "ai-filter-profile", type = "select", label = "Переключить фильтр для профиля", options = options } }
      end
      local options = {}
      for _, profile in ipairs(speaker_profiles) do
        local profile_name = tostring(profile.name or "Пользователь")
        local state = ai_filter_enabled_for(profile.id) and "ИИ пропускаются" or "ИИ разрешены"
        options[#options + 1] = { value = tostring(profile.id), label = panel_label(profile_name .. " — " .. state, 120) }
      end
      return { message = "Выберите профиль. Выбор переключит только его настройку «Моей волны».", prompt = { step = "ai-filter-profile", type = "select", label = "Профиль голоса", options = options } }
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
    if req.action == "manage-accounts" then
      if #account_sessions == 0 then return { message = "Аккаунты Яндекса\n\nПока нет подключённых аккаунтов." } end
      local rows = { "Аккаунты Яндекса", "" }
      for i, account in ipairs(account_sessions) do
        rows[#rows + 1] = "Аккаунт " .. tostring(i) .. ": " .. tostring(account.label or "Без имени")
        rows[#rows + 1] = "ID аккаунта: " .. tostring(account.uid or "неизвестен")
        rows[#rows + 1] = "Привязанный голос: " .. (account.speaker_name and (account.speaker_name .. " (ID " .. tostring(account.speaker_id) .. ")") or "не привязан")
        rows[#rows + 1] = ""
      end
      return { message = table.concat(rows, "\n") }
    end
    if req.action == "manage-voices" then
      if #speaker_profiles == 0 then return { message = "Распознанные голоса\n\nСписок пока пуст. Голос появится после команды, в которой ядро передало его плагину. Данные разных установок плагина хранятся отдельно." } end
      local rows = { "Распознанные голоса", "" }
      for i, profile in ipairs(speaker_profiles) do
        local account = account_for_speaker(profile.id)
        rows[#rows + 1] = "Голос " .. tostring(i) .. ": " .. tostring(profile.name or "Пользователь")
        rows[#rows + 1] = "ID голоса: " .. tostring(profile.id)
        rows[#rows + 1] = "Аккаунт Яндекса: " .. (account and (tostring(account.label or "Без имени") .. " (ID " .. tostring(account.uid) .. ")") or "не привязан")
        rows[#rows + 1] = ""
      end
      return { message = table.concat(rows, "\n") }
    end

  if req.action == "bind-account" then
      local bind_uid = tostring(req.step or ""):match("^bind%-([0-9]+)$")
      if bind_uid then
        local account = find_account(bind_uid)
        if not account then return { message = "Выбранный аккаунт больше не подключён." } end
        local speaker_id = trim(req.value)
        local profile_name
        for _, profile in ipairs(speaker_profiles) do
        if tostring(profile.id or "") == speaker_id then profile_name = panel_label(profile.name or "Пользователь", 100); break end
        end
        if not profile_name then return { message = "Выбранный голосовой профиль больше не найден. Откройте действие ещё раз." } end
        local previous_bindings = {}
        for _, item in ipairs(account_sessions) do
          previous_bindings[item] = { item.speaker_id, item.speaker_name }
          if tostring(item.speaker_id or "") == speaker_id then item.speaker_id, item.speaker_name = nil, nil end
        end
        account.speaker_id, account.speaker_name = speaker_id, profile_name
        if not save_account_sessions() then
          for item, values in pairs(previous_bindings) do item.speaker_id, item.speaker_name = values[1], values[2] end
          return { message = "Не удалось сохранить привязку: хранилище плагина заполнено или недоступно." }
        end
        update_plugin_status(nil)
        return { message = "Привязка сохранена." }
      end
      if req.step == "bind-account-person" then
        local uid = trim(req.value)
        local account = find_account(uid)
        if not account then return { message = "Выбранный аккаунт больше не подключён. Откройте действие ещё раз." } end
        if #speaker_profiles == 0 then return { message = "Нет распознанных голосов для привязки. Сначала дождитесь, пока колонка уверенно распознает пользователя." } end
        if #speaker_profiles > 100 then
          return {
            message = "Профилей больше 100, поэтому для этого списка доступен ввод ID. ID можно посмотреть в действии «Распознанные голоса».",
            prompt = { step = "bind-" .. uid, type = "text", label = "ID персоны колонки" }
          }
        end
        local options = {}
        for _, profile in ipairs(speaker_profiles) do
          local current = account_for_speaker(profile.id)
          local suffix = current and (" — сейчас: " .. tostring(current.label or current.uid)) or ""
          options[#options + 1] = { value = tostring(profile.id), label = panel_label(tostring(profile.name or "Пользователь") .. suffix, 120) }
        end
        return {
          message = "Аккаунт Яндекса: «" .. tostring(account.label or account.uid) .. "». Выберите персону для привязки.",
          prompt = { step = "bind-" .. uid, type = "select", label = "Персона колонки", options = options }
        }
      end
      if #account_sessions == 0 then return { message = "Сначала подключите аккаунт Яндекса." } end
      if #speaker_profiles == 0 then return { message = "Сначала дождитесь, пока колонка уверенно распознает хотя бы одного пользователя." } end
      if #account_sessions > 100 then
        return {
          message = "Подключено больше 100 аккаунтов, поэтому для выбора используйте ID из действия «Аккаунты Яндекса».",
          prompt = { step = "bind-account-person", type = "text", label = "ID аккаунта Яндекса" }
        }
      end
      local options = {}
      for _, account in ipairs(account_sessions) do
        local current = account.speaker_name and (" — персона: " .. tostring(account.speaker_name)) or " — без персоны"
        options[#options + 1] = { value = tostring(account.uid), label = panel_label(tostring(account.label or "Без имени") .. current, 120) }
      end
      return {
        message = "Выберите аккаунт Яндекса, затем персону колонки.",
        prompt = { step = "bind-account-person", type = "select", label = "Аккаунт Яндекса", options = options }
      }
    end
    if req.action == "remove-binding" then
      local remove_uid = tostring(req.step or ""):match("^remove%-([0-9]+)$")
      if remove_uid then
        local account = find_account(remove_uid)
        if not account or not account.speaker_id then return { message = "Эта связь уже отсутствует. Обновите список привязок." } end
        if trim(req.value) ~= "yes" then return { message = "Связь оставлена без изменений." } end
        local old_id = account.speaker_id
        account.speaker_id, account.speaker_name = nil, nil
        if not save_account_sessions() then
          account.speaker_id, account.speaker_name = old_id, old_name
          return { message = "Не удалось сохранить изменение: хранилище плагина заполнено или недоступно." }
        end
        update_plugin_status(nil)
        return { message = "Связь удалена." }
      end
      if req.step == "remove-binding-select" then
        local account = find_account(trim(req.value))
        if not account or not account.speaker_id then return { message = "Выбранная связь больше не найдена. Обновите список привязок." } end
        return {
          message = "Подтвердите удаление связи: персона «" .. tostring(account.speaker_name or "Пользователь") .. "» → Яндекс аккаунт «" .. tostring(account.label or account.uid) .. "».",
          prompt = { step = "remove-" .. tostring(account.uid), type = "select", label = "Удалить эту связь?", options = {
            { value = "yes", label = "Да, удалить связь" },
            { value = "no", label = "Нет, оставить" }
          } }
        }
      end
      local options = {}
      for _, account in ipairs(account_sessions) do
        if account.speaker_id then
          options[#options + 1] = {
            value = tostring(account.uid),
            label = panel_label("Персона: " .. tostring(account.speaker_name or "Пользователь") .. " → Яндекс аккаунт: " .. tostring(account.label or account.uid), 120)
          }
        end
      end
      if #options == 0 then return { message = "Сейчас нет привязанных персон." } end
      if #options > 100 then
        return {
          message = "Связей больше 100, поэтому для выбора введите ID аккаунта из списка «Аккаунты Яндекса».",
          prompt = { step = "remove-binding-select", type = "text", label = "ID аккаунта Яндекса" }
        }
      end
      return {
        message = "Выберите связь для удаления.",
        prompt = { step = "remove-binding-select", type = "select", label = "Выберите связь для удаления", options = options }
      }
    end
    if req.action == "disconnect" then
      if #account_sessions == 0 then return { message = "Нет подключённых аккаунтов." } end
      if req.step == "disconnect-account" then
        local uid = trim(req.value)
        local removed = false
        local removed_account, removed_index
        for i = #account_sessions, 1, -1 do
          if tostring(account_sessions[i].uid or "") == uid then removed_index = i; removed_account = table.remove(account_sessions, i); removed = true; break end
        end
        if not removed then return { message = "Не удалось найти выбранный аккаунт." } end
        if not save_account_sessions() then table.insert(account_sessions, removed_index, removed_account); return { message = "Не удалось сохранить список аккаунтов." } end
        if playback_account_uid == uid then jarvis.audio.stop(); reset_playback() end
        jarvis.store.set("access_token", account_sessions[1] and account_sessions[1].token or nil)
        request_access_token = account_sessions[1] and account_sessions[1].token or nil
        update_plugin_status(#account_sessions > 0 and ("Подключено аккаунтов: " .. tostring(#account_sessions)) or "Нужен вход в Яндекс")
        return { message = "Аккаунт отключён. Осталось: " .. tostring(#account_sessions) .. "." }
      end
      local rows = { "Отключить аккаунт Яндекса", "", "Введите ID аккаунта из списка «Аккаунты Яндекса»:" }
      for _, account in ipairs(account_sessions) do rows[#rows + 1] = tostring(account.label or "Без имени") .. " — ID " .. tostring(account.uid) end
      return { message = table.concat(rows, "\n"), prompt = { step = "disconnect-account", type = "text", label = "ID аккаунта Яндекса" } }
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
      local uid, err = account_uid(token)
      if not uid then
        return { message = err or "Не удалось проверить токен." }
      end
      local account = find_account(uid)
      local old_token, old_label = account and account.token or nil, account and account.label or nil
      if account then account.token = token else
        account = { uid = uid, token = token }
        account_sessions[#account_sessions + 1] = account
      end
      account.label = account_label(uid, token)
      if not save_account_sessions() then
        if old_token then account.token, account.label = old_token, old_label else table.remove(account_sessions) end
        return { message = "Не удалось сохранить аккаунт: хранилище плагина заполнено или недоступно." }
      end
      if setting("access_token") == "" then jarvis.store.set("access_token", token) end
      update_plugin_status("Подключено аккаунтов: " .. tostring(#account_sessions))
      return { message = "Аккаунт «" .. account.label .. "» подключён. ID: " .. uid .. ". Всего аккаунтов: " .. tostring(#account_sessions) .. "." }
    end
    return { message = "Шаг авторизации устарел. Нажмите «Подключить Яндекс» ещё раз." }
  end,

  -- Инструменты (tools), доступные ИИ-ассистенту
  tools = {
    {
      name = "ymsnr93_search_playlists",
      description = "Внутренний поиск публичных плейлистов Яндекс Музыки. Вызывай при просьбе найти или включить тематический/названный плейлист. Если инструмент вернул несколько кандидатов, сравни их с исходной просьбой по названию, жанру, эпохе и автору, сам выбери самый подходящий, не показывай варианты и не спрашивай пользователя. Затем сразу вызови play_music с source yandex-music-snr93 и query «включи плейлист <точное название выбранного результата>». Если вернулся один кандидат, используй его. Если нет релевантных результатов, сообщи об этом без выдумывания вариантов.",
      parameters = {
        type = "object",
        properties = {
          query = { type = "string", description = "Короткая тема или название плейлиста из запроса пользователя" }
        },
        required = { "query" }
      },
      handler = function(args, ctx)
        args = type(args) == "table" and args or {}
        local _, account_error = select_account(type(ctx) == "table" and ctx.speaker or args.speaker, false)
        if account_error then return account_error end
        local query = trim(args.query)
        if query == "" then return "Укажи тему или название плейлиста для поиска." end
        local playlists, err = search_playlists(query)
        if not playlists then return err or "Не удалось выполнить поиск плейлистов." end
        if #playlists == 0 then return "В Яндекс Музыке не найдено подходящих плейлистов." end
        local ai_select = playlist_ai_selection_enabled()
        local rows = { ai_select
          and "Кандидаты из поиска Яндекс Музыки, по убыванию релевантности. Сам выбери лучший вариант и не задавай вопрос пользователю:"
          or "Настройка просит взять первый результат Яндекса. Используй только этот плейлист и не предлагай другие варианты:" }
        local limit = math.min(#playlists, ai_select and 8 or 1)
        for i = 1, limit do
          local playlist = playlists[i]
          local owner = trim(playlist.owner_name)
          local count = tonumber(playlist.track_count) or 0
          local details = owner ~= "" and (" — " .. owner) or ""
          if count > 0 then details = details .. "; треков: " .. tostring(count) end
          rows[#rows + 1] = tostring(i) .. ". «" .. playlist.title .. "»" .. details
            .. " [ID " .. tostring(playlist.id) .. "]"
        end
        return table.concat(rows, "\n")
      end
    },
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
      handler = function(args, ctx)
        local _, account_error = select_account(type(ctx) == "table" and ctx.speaker or (type(args) == "table" and args.speaker), false)
        if account_error then return account_error end
        return playlist_text()
      end
    },
    {
      name = "ymsnr93_play_my_wave",
      description = "Запускает бесконечный поток «Моя волна» в Яндекс Музыке (не поиск трека по названию).",
      parameters = { type = "object", properties = {} },
      handler = function(args, ctx)
        local _, account_error = select_account(type(ctx) == "table" and ctx.speaker or (type(args) == "table" and args.speaker), false)
        if account_error then return account_error end
        local msg, err = start_my_wave()
        return msg or err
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
      handler = function(args, ctx)
        local _, account_error = select_account(type(ctx) == "table" and ctx.speaker or (type(args) == "table" and args.speaker), false)
        if account_error then return account_error end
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
      handler = function(args, ctx)
        local _, account_error = select_account(type(ctx) == "table" and ctx.speaker or (type(args) == "table" and args.speaker), false)
        if account_error then return account_error end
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
      handler = function(args, ctx)
        local _, account_error = select_account(type(ctx) == "table" and ctx.speaker or (type(args) == "table" and args.speaker), true)
        if account_error then return account_error end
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
      handler = function(args, ctx)
        local _, account_error = select_account(type(ctx) == "table" and ctx.speaker or (type(args) == "table" and args.speaker), true)
        if account_error then return account_error end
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
      handler = function(args, ctx)
        local _, account_error = select_account(type(ctx) == "table" and ctx.speaker or (type(args) == "table" and args.speaker), true)
        if account_error then return account_error end
        local id = (type(args) == "table" and args.track_id) or (current_track and current_track.ID)
        local msg, err = set_track_reaction(id, "dislike")
        return msg or err
      end
    }
  },

  -- Обработчик операций музыкального провайдера YaJarvis
