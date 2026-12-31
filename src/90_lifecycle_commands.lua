return {
  -- Обновляемые сведения о связках профилей и аккаунтов на странице настроек.
  page_render = function(req)
    load_speaker_profiles()
    local bindings = {}
    for _, account in ipairs(account_sessions) do
      local speaker_id = tostring(account.speaker_id or "")
      if speaker_id ~= "" then
        local speaker_name = trim(account.speaker_name)
        if speaker_name == "" then
          for _, profile in ipairs(speaker_profiles) do
            if tostring(profile.id or "") == speaker_id then
              speaker_name = trim(profile.name)
              break
            end
          end
        end
        if speaker_name == "" then speaker_name = "Пользователь " .. speaker_id end
        local account_name = trim(account.label)
        if account_name == "" then account_name = tostring(account.uid or "Аккаунт Яндекса") end
        bindings[#bindings + 1] = {
          speaker = speaker_name,
          account = account_name,
          uid = tostring(account.uid or "")
        }
      end
    end
    table.sort(bindings, function(a, b)
      local left, right = norm_cmd(a.speaker), norm_cmd(b.speaker)
      if left == right then return a.uid < b.uid end
      return left < right
    end)

    local binding_lines = {}
    for _, binding in ipairs(bindings) do
      binding_lines[#binding_lines + 1] = "Персона: " .. binding.speaker .. " → Яндекс аккаунт: " .. binding.account
    end
    local binding_summary = #binding_lines == 0
      and "Пока нет привязанных голосовых профилей. Сначала распознайте голос, затем свяжите его с аккаунтом Яндекса."
      or ("Привязано профилей: " .. tostring(#binding_lines) .. "\n" .. table.concat(binding_lines, "\n"))
    local ai_filter_lines = {}
    for _, profile in ipairs(speaker_profiles) do
      local name = trim(profile.name or "Пользователь")
      local state = ai_filter_enabled_for(profile.id) and "ИИ-треки пропускаются" or "ИИ-треки разрешены"
      ai_filter_lines[#ai_filter_lines + 1] = name .. " — " .. state
    end
    local ai_filter_summary = #ai_filter_lines == 0
      and "Появится после распознавания голоса."
      or table.concat(ai_filter_lines, "\n")

    return {
      fields = {
        wave_mode = { hint = rotor.hint(req and req.values and req.values.wave_mode) },
        ynison_status = { value = ynison.label() },
        account_bindings = {
          value = binding_summary,
          hint = "Профили и аккаунты обновляются автоматически."
        },
        ai_filter_summary = {
          value = ai_filter_summary,
          hint = "Изменить можно кнопкой «ИИ для каждого профиля»."
        },
        support_info = {
          value = "🤘 Нравится плагин? Подкинь рыжебородому разрабу на чай и новые идеи! Даже небольшая поддержка помогает развитию проекта!\n\n🧡 Поддержать разработчика на Boosty: https://boosty.to/snr93/donate"
        }
      }
    }
  end,

  -- Инициализация плагина
  init = function()
    load_account_sessions()
    load_ai_filter_preferences()
    load_wave_filters()
    math.randomseed((jarvis.now and jarvis.now()) or 1)
    ensure_watch_timer()
    ynison.configure()
    if jarvis.timers and jarvis.timers.after then
      pcall(jarvis.timers.after, 1000, function()
        pcall(load_fck_censor_data, false)
      end)
    end
    if #account_sessions > 0 then
      local account = account_sessions[1]
      if type(account.token) == "string" and account.token ~= "" then
        jarvis.store.set("access_token", account.token)
      end
      local label = trim(account.label or "")
      if label == "" then label = "Аккаунт Яндекса" end
      update_plugin_status("Аккаунтов: " .. tostring(#account_sessions) .. "; по умолчанию: " .. label)
    else
      update_plugin_status("Нужен вход в Яндекс")
    end
  end,

  configure = ynison.configure,

  -- Быстрые голосовые и текстовые команды
  command = function(text, ctx)
    local speaker = type(ctx) == "table" and ctx.speaker or nil
    local remembered, remember_error = remember_speaker(speaker)
    if not remembered then return remember_error end
    local q = strip_wake_prefix(norm_cmd(text))
    local action,query=controls.parse(q)
    if action then
      local msg,err=controls.run(action,query,speaker)
      return msg or err
    end
    local raw_text = type(text) == "string" and text or ""
    local has_track_separator = raw_text:find("—", 1, true) ~= nil or raw_text:find(" - ", 1, true) ~= nil
    local switch_target = q:match("^переключи аккаунт яндекс музыки на%s+(.+)$")
      or q:match("^переключи аккаунт яндекс музыка на%s+(.+)$")
      or q:match("^переключи аккаунт яндекс музыку на%s+(.+)$")
      or q:match("^смени аккаунт яндекс музыки на%s+(.+)$")
      or q:match("^выбери аккаунт яндекс музыки%s+(.+)$")
    if switch_target then
      local account, account_error = find_account_by_name(switch_target)
      if not account then return account_error end
      local changed, change_error = make_account_default(account)
      if not changed then return change_error end
      return "Основным стал аккаунт «" .. tostring(account.label or account.speaker_name or account.uid) .. "»."
    end

    local wave_owner = q:match("^включи мою волну%s+для%s+(.+)$")
      or q:match("^включи волну%s+для%s+(.+)$")
      or q:match("^моя волна%s+для%s+(.+)$")
    local album_request = q:match("^включи альбом%s+(.+)$") or q:match("^альбом%s+(.+)$")
    local explicit_playlist = q:match("^включи плейлист%s+(.+)$") or q:match("^включи подборку%s+(.+)$")
    local liked_request = q == "включи мне нравится" or q == "мне нравится" or q == "включи любимое"
    local exact_commands = {
      "мои плейлисты", "список моих плейлистов", "плейлисты яндекс музыки",
      "обнови базу цензуры", "обнови fckcensor", "включи мою волну", "моя волна", "включи волну",
      "это ии", "ии трек", "пометь как ии",
      "это ии артист", "заблокируй ии артиста", "включи в разнобой", "перемешай музыку", "включи шафл",
      "выключи разнобой", "выключи перемешивание", "выключи шафл", "лайк", "нравится", "поставь лайк",
      "убери лайк", "сними лайк", "дизлайк", "не нравится", "поставь дизлайк", "сначала", "включи сначала",
      "начни сначала", "предыдущий трек", "предыдущая песня", "назад", "следующий трек", "дальше",
      "останови музыку", "останови яндекс музыку"
    }
    local handles_command = false
    for _, phrase in ipairs(exact_commands) do if q == phrase then handles_command = true; break end end
    if not handles_command then
      handles_command = q:match("^включи трек%s+.+$") ~= nil
        or q:match("^включи%s+%d+%s+трек%s+из%s+%d+%s+плейлиста$") ~= nil
        or wave_owner ~= nil or album_request ~= nil or explicit_playlist ~= nil or liked_request
        or (is_playlist_intent(q) and q:match("^включи%s+.+$") ~= nil and not has_track_separator)
        or (q:match("^включи%s+.+$") ~= nil and has_track_separator)
    end
    if not handles_command then return nil end
    local playback_control = q == "следующий трек" or q == "дальше" or q == "предыдущий трек" or q == "предыдущая песня" or q == "назад" or q == "останови музыку" or q == "останови яндекс музыку" or q == "лайк" or q == "нравится" or q == "поставь лайк" or q == "убери лайк" or q == "сними лайк" or q == "дизлайк" or q == "не нравится" or q == "поставь дизлайк" or q == "сначала" or q == "включи сначала" or q == "начни сначала"
    local account, account_error
    if wave_owner then
      account, account_error = find_account_by_name(wave_owner)
      if account then
        request_access_token = account.token
        active_speaker_id = account.speaker_id and tostring(account.speaker_id) or nil
      end
    else
      account, account_error = select_account(speaker, playback_control)
    end
    local local_only = q == "обнови базу цензуры" or q == "обнови fckcensor" or q == "включи в разнобой" or q == "перемешай музыку" or q == "включи шафл" or q == "выключи разнобой" or q == "выключи перемешивание" or q == "выключи шафл" or q == "останови музыку" or q == "останови яндекс музыку"
    if not account and not local_only then return account_error end
    if q == "мои плейлисты" or q == "список моих плейлистов" or q == "плейлисты яндекс музыки" then
      return playlist_text()
    end

    if q == "обнови базу цензуры" or q == "обнови fckcensor" then
      local ok = load_fck_censor_data(true)
      return ok and "База замен обновлена." or "Не удалось обновить базу замен."
    end

    if album_request then
      local message, err = play_album_query(album_request)
      return message or err
    end

    if explicit_playlist or (is_playlist_intent(q) and q:match("^включи%s+.+$") and not has_track_separator) then
      local playlist_query = explicit_playlist or q:gsub("^включи%s+мне%s+", ""):gsub("^включи%s+", "")
      local message, err, playlist = play_playlist_query(playlist_query)
      if err then return err end
      return "Включил плейлист «" .. tostring(playlist and playlist.title or playlist_query) .. "»" .. (message and (": " .. message) or ".")
    end

    if liked_request then
      local items, err = liked_items()
      if not items then return err end
      if #items == 0 then return "В разделе «Мне нравится» нет сохранённых треков." end
      wave_mode = false
      liked_follow = nil
      local message, play_error = play_queue_index(items, 1, false, nil)
      return message or play_error
    end

    local track_query = q:match("^включи трек%s+(.+)$")
    if not track_query and q:match("^включи%s+.+$") and has_track_separator then
      track_query = q:gsub("^включи%s+", "")
    end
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

    if wave_owner or q == "включи мою волну" or q == "моя волна" or q == "включи волну" then
      local msg, err = start_my_wave(active_speaker_id)
      return msg or err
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
      local message, play_error = play_queue_index({build_track_item(track)}, 1, false, nil)
      return message or play_error
    end

    if q == "включи в разнобой" or q == "перемешай музыку" or q == "включи шафл" then
      order.set(true)
      return "Перемешивание включено."
    end
    if q == "выключи разнобой" or q == "выключи перемешивание" or q == "выключи шафл" then
      order.set(false)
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
      history.before()
      jarvis.audio.stop()
      reset_playback()
      return "Воспроизведение остановлено."
    end
    return nil
  end,

  -- Действия из карточки плагина в веб-панели YaJarvis
