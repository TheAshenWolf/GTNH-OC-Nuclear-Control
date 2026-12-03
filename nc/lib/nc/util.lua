-- Small helpers shared by every module.
local computer = require("computer")
local unicode = require("unicode")

local util = {}

function util.now()
  return computer.uptime()
end

function util.clamp(value, low, high)
  if value < low then return low end
  if value > high then return high end
  return value
end

function util.deepcopy(original)
  if type(original) ~= "table" then return original end
  local copy = {}
  for key, value in pairs(original) do copy[key] = util.deepcopy(value) end
  return copy
end

-- Recursively merges `overrides` into a copy of `base`. Arrays in `overrides` replace arrays in `base`.
function util.merge(base, overrides)
  local merged = util.deepcopy(base)
  if type(overrides) ~= "table" then return merged end
  for key, value in pairs(overrides) do
    if type(value) == "table" and type(merged[key]) == "table" and not util.isArray(value) then
      merged[key] = util.merge(merged[key], value)
    else
      merged[key] = util.deepcopy(value)
    end
  end
  return merged
end

function util.isArray(candidate)
  if type(candidate) ~= "table" then return false end
  local keyCount = 0
  for _ in pairs(candidate) do keyCount = keyCount + 1 end
  return keyCount > 0 and #candidate == keyCount
end

function util.trim(text)
  return (tostring(text):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Strips Minecraft formatting codes (section sign + one char).
function util.stripFormatting(text)
  return (tostring(text):gsub("\194\167.", ""):gsub("§.", ""))
end

function util.len(text)
  return unicode.len(text)
end

function util.sub(text, first, last)
  return unicode.sub(text, first, last)
end

function util.padRight(text, width)
  text = tostring(text)
  local length = unicode.len(text)
  if length >= width then return unicode.sub(text, 1, width) end
  return text .. string.rep(" ", width - length)
end

function util.padLeft(text, width)
  text = tostring(text)
  local length = unicode.len(text)
  if length >= width then return unicode.sub(text, 1, width) end
  return string.rep(" ", width - length) .. text
end

local SI_PREFIXES = { { 1e18, "E" }, { 1e15, "P" }, { 1e12, "T" }, { 1e9, "G" }, { 1e6, "M" }, { 1e3, "k" } }

-- 1234567 -> "1.23M"
function util.si(number, digits)
  number = tonumber(number) or 0
  digits = digits or 2
  local magnitude = math.abs(number)
  for _, prefix in ipairs(SI_PREFIXES) do
    local factor, symbol = prefix[1], prefix[2]
    if magnitude >= factor then
      return string.format("%." .. digits .. "f%s", number / factor, symbol)
    end
  end
  if magnitude == math.floor(magnitude) then return string.format("%d", number) end
  return string.format("%." .. digits .. "f", number)
end

function util.pct(fraction, digits)
  if fraction == nil then return "--" end
  return string.format("%." .. (digits or 1) .. "f%%", fraction * 100)
end

function util.clock()
  -- os.date in OC follows the in-game world time.
  local ok, time = pcall(os.date, "%H:%M")
  return ok and time or "--:--"
end

-- Parses a number out of strings such as "1,234,567 EU".
function util.parseNumber(text)
  if type(text) == "number" then return text end
  if type(text) ~= "string" then return nil end
  text = util.stripFormatting(text):gsub("[,_ ]", "")
  return tonumber(text:match("-?%d+%.?%d*[eE]?[-+]?%d*"))
end

function util.shortAddr(address)
  return address and address:sub(1, 8) or "--------"
end

function util.sortedKeys(map)
  local keys = {}
  for key in pairs(map) do keys[#keys + 1] = key end
  table.sort(keys, function(left, right) return tostring(left) < tostring(right) end)
  return keys
end

------------------------------------------------------------------------------
-- Serialization: writes readable Lua files that can be edited by hand.
------------------------------------------------------------------------------

local function isIdentifier(key)
  return type(key) == "string" and key:match("^[%a_][%w_]*$") ~= nil
end

local function isArrayIndex(key, arrayLength)
  return type(key) == "number" and key >= 1 and key <= arrayLength and key == math.floor(key)
end

-- `indent` is nil for the compact single-line form used in network packets.
local function serializeInto(value, indent, out)
  local valueType = type(value)
  if valueType == "table" then
    local compact = indent == nil
    local closingPad = compact and "" or string.rep("  ", indent)
    local entryPad = compact and "" or string.rep("  ", indent + 1)
    local entryEnd = compact and "," or ",\n"
    local childIndent = not compact and indent + 1 or nil
    out[#out + 1] = compact and "{" or "{\n"
    local arrayLength = #value
    for index = 1, arrayLength do
      out[#out + 1] = entryPad
      serializeInto(value[index], childIndent, out)
      out[#out + 1] = entryEnd
    end
    local keys = {}
    for key in pairs(value) do
      if not isArrayIndex(key, arrayLength) then keys[#keys + 1] = key end
    end
    table.sort(keys, function(left, right)
      if type(left) == type(right) then return left < right end
      return type(left) == "number"
    end)
    for _, key in ipairs(keys) do
      out[#out + 1] = entryPad
      if isIdentifier(key) then
        out[#out + 1] = key
      else
        out[#out + 1] = "["
        serializeInto(key, 0, out)
        out[#out + 1] = "]"
      end
      out[#out + 1] = compact and "=" or " = "
      serializeInto(value[key], childIndent, out)
      out[#out + 1] = entryEnd
    end
    out[#out + 1] = closingPad .. "}"
  elseif valueType == "string" then
    -- %q writes a real newline as "\" + newline; keep packets on one line.
    out[#out + 1] = (string.format("%q", value):gsub("\\\n", "\\n"))
  elseif valueType == "number" then
    if value ~= value or value == math.huge or value == -math.huge then
      out[#out + 1] = "0"
    elseif math.type and math.type(value) == "integer" then
      out[#out + 1] = tostring(value)
    else
      out[#out + 1] = string.format("%.10g", value)
    end
  elseif valueType == "boolean" or valueType == "nil" then
    out[#out + 1] = tostring(value)
  else
    out[#out + 1] = "nil --[[" .. valueType .. "]]"
  end
end

function util.serialize(value, compact)
  local out = {}
  serializeInto(value, (not compact) and 0 or nil, out)
  return table.concat(out)
end

-- Reads a value written by util.serialize. Returns nil on anything malformed.
function util.unserialize(text)
  if type(text) ~= "string" then return nil end
  local chunk = load("return " .. text, "=packet", "t", {})
  if not chunk then return nil end
  local ok, value = pcall(chunk)
  if ok then return value end
  return nil
end

function util.writeTable(path, value, header)
  local file, err = io.open(path, "w")
  if not file then return nil, err end
  if header then file:write(header, "\n") end
  file:write("return ", util.serialize(value), "\n")
  file:close()
  return true
end

-- Loads a file that returns a table. Missing file -> nil, "missing".
-- `environment` holds the globals the file may use (e.g. a colour table).
function util.readTable(path, environment)
  local file = io.open(path, "r")
  if not file then return nil, "missing" end
  local source = file:read("*a")
  file:close()
  local chunk, err = load(source, "=" .. path, "t", environment or {})
  if not chunk then return nil, err end
  local ok, result = pcall(chunk)
  if not ok then return nil, result end
  if type(result) ~= "table" then return nil, path .. " did not return a table" end
  return result
end

------------------------------------------------------------------------------
-- Log file with simple size based rotation.
------------------------------------------------------------------------------

local logPath, logMaxBytes

function util.openLog(path, maxBytes)
  logPath, logMaxBytes = path, maxBytes or 32768
end

function util.log(level, message)
  if not logPath then return end
  local filesystem = require("filesystem")
  if filesystem.exists(logPath) and filesystem.size(logPath) > logMaxBytes then
    filesystem.remove(logPath .. ".old")
    filesystem.rename(logPath, logPath .. ".old")
  end
  local file = io.open(logPath, "a")
  if file then
    file:write(string.format("[%8.1f] %-5s %s\n", util.now(), level, message))
    file:close()
  end
end

return util
