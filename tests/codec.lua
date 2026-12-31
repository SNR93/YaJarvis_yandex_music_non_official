-- Lua 5.4 без JSON-библиотеки. Имитируем передачу независимых снимков.
-- Реальный размер сообщения проверяется с кодеком хоста (mlua).
local data = {}
local function copy(t)
  if type(t) ~= "table" then return t end
  local result = {}
  for k, v in pairs(t) do
    result[k] = copy(v)
  end
  return result
end
return {
  encode = function(t)
    if type(t) == "table" and not next(t) then return "[]" end
    data[#data + 1] = copy(t)
    return "{" .. #data .. "}"
  end,
  decode = function(s)
    if s == "[]" then return {} end
    local i = assert(tonumber(s:match("^{(%d+)}$")))
    return copy(assert(data[i]))
  end,
}
