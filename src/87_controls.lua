local controls = (function()
  local function parse(q)
    if
      q == "перенеси музыку сюда"
      or q == "продолжи музыку здесь"
      or q == "перенеси музыку на эту колонку"
    then
      return "take", ""
    end
    if
      q == "какие устройства доступны в яндекс музыке"
      or q == "список плееров яндекс музыки"
    then
      return "players"
    end
    if q == "включи повтор трека" or q == "повторяй этот трек" then return "one" end
    if q == "включи повтор очереди" or q == "повторяй плейлист" then return "all" end
    if q == "выключи повтор" or q == "отключи повтор" then return "none" end
    if q == "включи похожую музыку" or q == "включи похожие треки" then
      return "track", ""
    end
    for _, pair in ipairs({
      { "send", "перенеси музыку на " },
      { "send", "перенеси музыку в " },
      { "take", "продолжи музыку с " },
      { "take", "перенеси музыку с " },
      { "next", "поставь следующим " },
      { "next", "добавь следующим " },
      { "track", "включи волну по треку " },
      { "track", "включи волну по песне " },
      { "artist", "включи волну по исполнителю " },
      { "artist", "включи волну по артисту " },
      { "genre", "включи волну в стиле " },
      { "genre", "включи волну по жанру " },
      { "genre", "включи волну жанра " },
      { "track", "волну по треку " },
      { "artist", "волну по исполнителю " },
      { "genre", "волну в стиле " },
    }) do
      if q:sub(1, #pair[2]) == pair[2] then return pair[1], trim(q:sub(#pair[2] + 1)) end
    end
    if q == "включи волну по этому треку" or q == "волну по этому треку" then
      return "track", ""
    end
    if
      q == "включи волну по этому исполнителю"
      or q == "включи волну этого исполнителя"
    then
      return "artist", ""
    end
  end

  local function search(kind, q)
    local data, err = get_json("/search?type=" .. kind .. "&text=" .. jarvis.urlencode(q) .. "&page=0", ACCOUNT_BASE)
    if not data then return nil, err end
    local block = (data.result or data)[kind .. "s"]
    if block and block.results then return block.results[1] end
  end

  local function genre(q)
    local map = {
      ["рок"] = "rock",
      ["рока"] = "rock",
      ["поп"] = "pop",
      ["поп музыка"] = "pop",
      ["джаз"] = "jazz",
      ["джаза"] = "jazz",
      ["метал"] = "metal",
      ["блюз"] = "blues",
      ["электроника"] = "electronic",
      ["рэп"] = "rap",
      ["хип хоп"] = "rap",
      ["классика"] = "classical",
      ["инди"] = "indie",
      ["русский рок"] = "rusrock",
    }
    local tag = map[q] or q
    local data = get_json("/rotor/stations/list")
    if data and type(data.result) == "table" then
      for _, entry in ipairs(data.result) do
        local station = entry.station or entry
        local key = station.id
        if
          type(key) == "table"
          and key.type == "genre"
          and (key.tag == tag or norm_cmd(station.name) == q)
          and tostring(key.tag):match("^[%w_%-]+$")
        then
          return key.tag
        end
      end
    end
    return map[q] or (q:match("^[a-z][a-z0-9_%-]+$") and q)
  end

  local function insert_next(item)
    if not current_track or not playback_queue[playback_index] then
      return nil, "Сначала запусти музыку."
    end
    if #playback_queue >= 4096 then return nil, "Очередь уже заполнена." end
    local seq = order.seq()
    item.ManualNext = true
    if seq then
      playback_queue[#playback_queue + 1] = item
      for i, n in ipairs(seq) do
        if n == playback_index then
          table.insert(seq, i + 1, #playback_queue)
          break
        end
      end
    else
      table.insert(playback_queue, playback_index + 1, item)
    end
    ynison.edited()
    return "Следующим будет " .. (item.Title or "выбранный трек") .. "."
  end
  local function run(action, query, speaker)
    query = trim(query)
    if #query > 320 then return nil, "Слишком длинное название." end
    local account, err = select_account(speaker, true)
    if not account then return nil, err end
    if playback_access_token and playback_access_token ~= account.token then
      return nil, "Активно воспроизведение другого профиля."
    end
    if action == "send" or action == "take" or action == "players" then
      return ynison.transfer(action == "players" and "" or query, action == "take")
    end
    local mode = ({ one = "ONE", all = "ALL", none = "NONE" })[action]
    if mode then
      if wave_mode and mode == "ALL" then return nil, "У волны нет конца очереди." end
      order.mode = mode
      return ({
        ONE = "Повторяю трек.",
        ALL = "Повторяю очередь.",
        NONE = "Повтор выключен.",
      })[mode]
    end
    if action == "next" then
      if query == "" then return nil, "Какой трек добавить?" end
      local track, e = search("track", query)
      local item = track and build_track_item(track)
      if not item then return nil, e or "Трек не найден." end
      return insert_next(item)
    end
    local id
    if action == "genre" then
      if query ~= "" then id = genre(norm_cmd(query)) end
    elseif action == "track" or action == "artist" then
      if query == "" then
        if current_track then id = action == "track" and current_track.ID or current_track.ArtistId end
      else
        local hit, e = search(action, query)
        if e then return nil, e end
        id = hit and tostring(hit.id):match("^(%d+)")
      end
    else
      return nil, "Неизвестная команда."
    end
    if not id then return nil, "Не удалось подобрать источник волны." end
    return start_my_wave(active_speaker_id, action .. ":" .. tostring(id))
  end
  return { parse = parse, run = run }
end)()
