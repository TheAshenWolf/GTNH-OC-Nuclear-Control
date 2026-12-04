-- The machines the coordinator watches: the LSC (charge, flow, maintenance) and the
-- vacuum freezer(s) (maintenance, working or idle).
-- Sensor lines come back as raw translation keys followed by "\\"-separated arguments, e.g.
-- "kekztech.infodata.lapotronic_super_capacitor.avg_eu_in.sec\\1,234,567\\5", so lines are
-- found by key suffix (the approach from the HUD's hud.lua).
local component = require("component")
local util = require("nc.util")

local Machines = {}
Machines.__index = Machines

local ARGUMENT_SEPARATOR = "\\\\"

local function findLine(lines, keySuffix)
  for _, line in ipairs(lines) do
    local separatorStart = string.find(line, ARGUMENT_SEPARATOR, 1, true)
    local key = separatorStart and string.sub(line, 1, separatorStart - 1) or line
    if string.sub(key, -#keySuffix) == keySuffix then return line, separatorStart end
  end
  return nil
end

-- First argument of a line as a number. Locale separators are stripped (values are never negative).
local function readNumber(lines, keySuffix)
  local line, separatorStart = findLine(lines, keySuffix)
  if not line or not separatorStart then return nil end
  local arguments = string.sub(line, separatorStart + #ARGUMENT_SEPARATOR)
  local nextSeparator = string.find(arguments, ARGUMENT_SEPARATOR, 1, true)
  local first = nextSeparator and string.sub(arguments, 1, nextSeparator - 1) or arguments
  return tonumber((string.gsub(first, "%D", "")))
end

-- Same lookup for servers that send translated text ("Problems: 2 ...").
local function readTranslatedNumber(lines, word)
  for _, line in ipairs(lines) do
    local text = util.stripFormatting(line):lower()
    if text:find(word, 1, true) then
      local number = text:match("(%d+)")
      if number then return tonumber(number) end
    end
  end
  return nil
end

local function sensorLines(proxy)
  if not proxy or not proxy.getSensorInformation then return nil end
  local ok, lines = pcall(proxy.getSensorInformation)
  if ok and type(lines) == "table" then return lines end
  return nil
end

local function machineName(proxy)
  local ok, name = pcall(proxy.getName)
  return ok and tostring(name):lower() or ""
end

local function proxyOf(address)
  local ok, fullAddress = pcall(component.get, address)
  return ok and fullAddress and component.proxy(fullAddress) or nil
end

function Machines.new(cfg, emit)
  local self = setmetatable({}, Machines)
  self.settings = cfg.coordinator
  self.smoothing = cfg.coordinator.optimizer.smoothing
  self.emit = emit or function() end
  self.lsc = { online = false }
  self.freezers = {}
  self.hold = false
  self:connect()
  return self
end

function Machines:connect()
  local settings = self.settings
  self.lscProxy = nil
  if settings.lscAddress then
    self.lscProxy = proxyOf(settings.lscAddress)
  else
    for address in component.list("gt_machine", true) do
      local name = machineName(component.proxy(address))
      if name:find("supercapacitor", 1, true) or name:find("lapotronic", 1, true) then
        self.lscProxy = component.proxy(address)
        break
      end
    end
  end
  self.freezerProxies = {}
  if settings.freezerAddresses then
    for _, address in ipairs(settings.freezerAddresses) do
      local proxy = proxyOf(address)
      if proxy then self.freezerProxies[#self.freezerProxies + 1] = proxy end
    end
  else
    for address in component.list("gt_machine", true) do
      local proxy = component.proxy(address)
      if machineName(proxy):find("freezer", 1, true) then self.freezerProxies[#self.freezerProxies + 1] = proxy end
    end
  end
  self.lastConnect = util.now()
end

function Machines:pollLSC(now)
  local lsc = self.lsc
  local proxy = self.lscProxy
  local stored, capacity
  if proxy then
    local storedOk, storedValue = pcall(proxy.getEUStored)
    local capacityOk, capacityValue = pcall(proxy.getEUMaxStored)
    stored = storedOk and util.parseNumber(storedValue) or nil
    capacity = capacityOk and util.parseNumber(capacityValue) or nil
  end
  if not stored or not capacity or capacity <= 0 then
    lsc.online = false
    lsc.pct = nil
    return
  end
  lsc.online = true
  if lsc.stored and lsc.readAt and now > lsc.readAt then
    local euPerTick = (stored - lsc.stored) / ((now - lsc.readAt) * 20)
    lsc.measuredFlow = lsc.measuredFlow and (lsc.measuredFlow + (euPerTick - lsc.measuredFlow) * self.smoothing) or euPerTick
  end
  lsc.stored, lsc.capacity, lsc.readAt = stored, capacity, now
  lsc.pct = math.min(stored / capacity, 1)
  local lines = sensorLines(proxy) or {}
  local averageIn = readNumber(lines, ".avg_eu_in.sec")
  local averageOut = readNumber(lines, ".avg_eu_out.sec")
  local passiveLoss = readNumber(lines, ".passive_loss")
  if averageIn and averageOut and passiveLoss then
    -- Net EU/t the way the LSC computes its own time to full/empty.
    lsc.netFlow = averageIn - averageOut - passiveLoss
    lsc.averageIn, lsc.averageOut, lsc.passiveLoss = averageIn, averageOut, passiveLoss
  else
    lsc.netFlow, lsc.averageIn, lsc.averageOut, lsc.passiveLoss = nil, nil, nil, nil
  end
  lsc.flow = lsc.netFlow or lsc.measuredFlow
  lsc.maintenance = findLine(lines, ".maintenance_status.bad") ~= nil
end

function Machines:pollFreezers()
  self.freezers = {}
  for index, proxy in ipairs(self.freezerProxies) do
    local freezer = { index = index, online = false }
    local lines = sensorLines(proxy)
    if lines then
      freezer.online = true
      local problems = readNumber(lines, ".problems") or readTranslatedNumber(lines, "problem")
      freezer.problems = problems or 0
      freezer.maintenance = (problems or 0) > 0
      local activeOk, active = pcall(proxy.isMachineActive)
      freezer.working = activeOk and active == true
    end
    self.freezers[index] = freezer
  end
end

-- Battery hold with hysteresis: everything off at stopAt until the charge is back at resumeAt.
function Machines:updateHold()
  local pct = self.lsc.pct
  if not pct then return end
  if not self.hold and pct >= self.settings.stopAt then
    self.hold = true
    self.emit("warn", string.format("Battery %s >= %s - reactors on hold", util.pct(pct), util.pct(self.settings.stopAt, 0)))
  elseif self.hold and pct <= self.settings.resumeAt then
    self.hold = false
    self.emit("info", string.format("Battery %s - reactors resume", util.pct(pct)))
  end
end

function Machines:poll(now)
  if (not self.lscProxy or #self.freezerProxies == 0) and now - (self.lastConnect or 0) > 30 then self:connect() end
  local ok, err = pcall(self.pollLSC, self, now)
  if not ok then
    self.lsc.online = false
    self.emit("warn", "LSC read failed: " .. tostring(err))
  end
  pcall(self.pollFreezers, self)
  self:updateHold()
end

return Machines
