local json = json or dofile("tests/codec.lua")
-- Isolated Ynison server and speaker. No network or audio.
local level, steps, alarm, night = 35, 20, false, false
local writes, outgoing = {}, {}
local time = 1798750000000
local calls, timers, serial = {}, {}, 0
local auth =
  { accounts_json = json.encode({ { uid = "42", token = "stub", label = "account" } }), access_token = "stub" }
jarvis = {
  settings = { ynison_enabled = true, ynison_name = "Test", ynison_volume = true },
  store = {
    get = function(k) return auth[k] end,
    set = function(k, v) auth[k] = v end,
  },
  json = json,
  random = math.random,
  now = function() return time end,
  status = function() end,
  log = function(_) end,
  urlencode = function(x) return x end,
  normalize = function(v) return v end,
  timers = {
    every = function(delay, cb)
      timers[delay] = cb
      return delay
    end,
    cancel = function(i) timers[i] = nil end,
  },
  ws = {
    open = function(_, _, cb)
      serial = serial + 1
      calls[serial] = cb
      return serial
    end,
    close = function() end,
    send = function(id, s, k)
      assert(id == serial)
      if k ~= "ping" then outgoing[#outgoing + 1] = json.decode(s) end
      return true
    end,
  },
  audio = {
    speaker_volume = function()
      if alarm then return nil, 0 end
      return level, steps
    end,
    sync_volume = function(value, expected)
      if alarm then return nil end
      if expected ~= level or (night and level < value) then return level end
      assert(value >= 0 and value <= 100 and value % (100 // steps) == 0)
      level = value
      writes[#writes + 1] = value
      return value
    end,
  },
}
local plugin = dofile("main.lua")
plugin.init()
local function tick(delta)
  time = time + (delta or 650)
  timers[650]()
end
local function evt(kind, msg, seq)
  local id = seq or serial
  calls[id]({ id = id, type = kind, data = msg and json.encode(msg) })
end
local id
local function connect()
  tick()
  evt("text", { host = "test.music.yandex.ru", redirectTicket = "r", sessionId = "s" })
  evt("open")
  local d = outgoing[#outgoing].updateFullState.device
  id = d.info.deviceId
  assert(d.volumeInfo.volume == d.volume)
  return d
end
local function frame(value, revision, origin, delay)
  return {
    activeDeviceIdOptional = id,
    timestampMs = tostring(time),
    devices = {
      {
        info = { deviceId = id },
        volumeInfo = {
          volume = value,
          version = {
            version = tostring(revision),
            deviceId = origin or "ios",
            timestampMs = tostring(time - (delay or 0)),
          },
        },
      },
      { info = { deviceId = "ios", type = "IOS" }, capabilities = { canBeRemoteController = true } },
    },
  }
end
local d = connect()
assert(d.capabilities.volumeGranularity == 20 and d.volumeInfo.version.deviceId == id and d.volume == 0.35)
-- Registration, duplicates, targeted controls, no player-state messages.
local old = frame(1, 111)
evt("text", old)
evt("text", old)
assert(#writes == 0 and #outgoing == 1)
local f = frame(0.42, 112)
evt("text", f)
evt("text", f)
assert(level == 40 and #writes == 1)
local ack = outgoing[#outgoing].updateVolumeInfo
assert(ack.deviceId == id and ack.volumeInfo.volume == 0.4 and ack.volumeInfo.version.deviceId == id)
evt("text", frame(0.4, 113, id))
evt("text", frame(0, 114))
assert(level == 0 and #writes == 2)
evt("text", frame(0.3, 115))
assert(level == 30)
evt("text", frame(1.02, 116))
evt("text", frame(0.90, 117, "ios", 30000))
evt("text", frame(0.8, 118, id))
local wrong = frame(0.85, 119)
wrong.devices[1].info.deviceId = "different"
evt("text", wrong)
wrong = frame(0.85, 120)
wrong.activeDeviceIdOptional = "ios"
evt("text", wrong)
assert(level == 30 and #writes == 3)
evt("text", frame(0.3, 121, id))
level = 25
tick(2100)
local msg = outgoing[#outgoing]
assert(msg.updateVolumeInfo.volumeInfo.volume == 0.25 and not msg.updatePlayerState)
local before = #outgoing
tick(1500)
assert(#outgoing == before)
-- Concurrent local changes win; night and alarm protections.
level = 20
evt("text", frame(0.8, 122))
assert(level == 20 and outgoing[#outgoing].updateVolumeInfo.volumeInfo.volume == 0.2)
night = true
evt("text", frame(0.75, 123))
assert(level == 20)
night = false
alarm = true
evt("text", frame(0.1, 124))
assert(level == 20)
alarm = false
local snake = frame(0.45, 125)
local dev = snake.devices[1]
dev.volume_info, dev.volumeInfo = dev.volumeInfo, nil
evt("text", snake)
assert(level == 45)
-- Replayed frames from the previous connection or inactive device cannot claim volume.
local stale = frame(0.95, 145)
stale.activeDeviceIdOptional = "ios"
evt("text", stale)
stale.activeDeviceIdOptional = id
evt("text", stale)
assert(level == 45)
local saved = serial
jarvis.settings.ynison_volume = false
plugin.configure()
evt("text", frame(1, 126), saved)
assert(level == 45)
assert(connect().capabilities.volumeGranularity == 0)
evt("text", frame(0.85, 127))
evt("text", frame(1, 128))
assert(level == 45)
steps = 10
level = 30
jarvis.settings.ynison_volume = true
plugin.configure()
assert(connect().capabilities.volumeGranularity == 10)
evt("text", frame(1, 129))
assert(level == 30)
evt("text", frame(0.56, 130))
assert(level == 60)
for _, message in ipairs(outgoing) do
  assert(not message.updatePlayerState and not message.updateActiveDevice)
end
print("Volume OK: phone, local, mute, echoes, reconnect, limits, race, disabled, 10/20 steps")
