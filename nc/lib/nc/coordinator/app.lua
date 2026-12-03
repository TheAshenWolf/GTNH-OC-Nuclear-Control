-- The coordinator: reads the LSC and freezers, collects worker reports, decides which
-- reactors run, tells the workers, and feeds the screen and the AR glasses HUD.
-- Safety does not depend on it: every worker protects its own reactors.
local computer = require("computer")
local util = require("nc.util")
local config = require("nc.config")
local protocol = require("nc.protocol")
local Machines = require("nc.coordinator.machines")
local Fleet = require("nc.coordinator.fleet")
local Balancer = require("nc.coordinator.balancer")

local App = {}
App.__index = App

local RESET_REPEATS = 3
local CONFIRM_SECONDS = 5
local LEVEL_RANK = { crit = 1, maint = 2, warn = 3, hold = 4, info = 5 }

function App.new(cfg)
  local self = setmetatable({}, App)
  self.cfg = cfg
  self.events = {}
  self.warnings = {}
  self.alerts = {}
  self.cycleTime = 0
  self.seq = 0
  self.pendingResets = {}
  self.emitFn = function(level, text) self:emit(level, text) end
  self.modem = protocol.openModem(cfg)
  if not self.modem then self:emit("crit", "no network card - workers cannot be reached") end
  self.machines = Machines.new(cfg, self.emitFn)
  self.fleet = Fleet.new(cfg, self.emitFn)
  self.balancer = Balancer.new(cfg)
  self.optimizer = self.balancer      -- the screen reads .info from here
  self.views = {}
  self.allowed = {}
  return self
end

function App:emit(level, text)
  table.insert(self.events, 1, { time = util.now(), clock = util.clock(), level = level, text = text })
  while #self.events > self.cfg.ui.maxEvents do table.remove(self.events) end
  util.log(level:upper(), text)
  if level == "crit" and self.cfg.ui.beepOnCritical then pcall(computer.beep, 1200, 0.15) end
end

function App:onMessage(message, now)
  if message.kind == "status" then self.fleet:onStatus(message, now) end
end

function App:tick(now)
  local startedAt = util.now()
  self.machines:poll(now)
  self.lostWorkers = self.fleet:checkLost(now)
  self.views = self.fleet:views()
  local lsc = self.machines.lsc
  self.allowed = self.balancer:decide(self.views, lsc, self.machines.hold, now)
  for _, view in ipairs(self.views) do
    view.allowed = self.allowed[view.uid] == true
    if view.canRun and not view.allowed and not view.active then
      view.holdReason = self.machines.hold and "POWER HOLD" or "STANDBY"
    end
  end
  self:sendCommand()
  self:sendResets()
  self:collectAlerts()
  self.cycleTime = util.now() - startedAt
end

function App:sendCommand()
  if not self.modem then return end
  self.seq = self.seq + 1
  local workers = {}
  for _, view in ipairs(self.views) do
    local address = view.worker.address
    workers[address] = workers[address] or { allowed = {} }
    workers[address].allowed[view.position] = view.allowed
  end
  local ok, err = protocol.broadcast(self.modem, self.cfg, { kind = "command", seq = self.seq, workers = workers })
  if not ok then self:emit("crit", "command not sent: " .. tostring(err)) end
end

function App:sendResets()
  if not self.modem then return end
  for index = #self.pendingResets, 1, -1 do
    local reset = self.pendingResets[index]
    protocol.broadcast(self.modem, self.cfg, { kind = "reset", id = reset.id, worker = reset.worker, reactor = reset.reactor })
    reset.repeats = reset.repeats - 1
    if reset.repeats <= 0 then table.remove(self.pendingResets, index) end
  end
end

-- Everything that needs attention, most important first. The HUD banner shows the top one.
function App:collectAlerts()
  local alerts, byText = {}, {}
  local function add(level, text, reactorId, banner)
    local alert = byText[text]
    if not alert then
      alert = { level = level, text = text, ids = {}, banner = banner }
      byText[text] = alert
      alerts[#alerts + 1] = alert
    end
    if reactorId then alert.ids[#alert.ids + 1] = reactorId end
  end
  for _, worker in ipairs(self.lostWorkers or {}) do
    add("crit", "WORKER " .. worker.name .. " OFFLINE", nil, "WORKER " .. worker.name .. " OFFLINE")
  end
  local machines = self.machines
  if not machines.lsc.online then add("warn", "LSC not readable") end
  if machines.lsc.maintenance then add("maint", "LSC needs maintenance", nil, "MAINTENANCE: LSC") end
  if #machines.freezerProxies == 0 then add("warn", "no vacuum freezer found") end
  for _, freezer in ipairs(machines.freezers) do
    local label = #machines.freezers > 1 and ("VACUUM FREEZER " .. freezer.index) or "VACUUM FREEZER"
    if not freezer.online then
      add("warn", label:lower() .. " not readable")
    elseif freezer.maintenance then
      add("maint", label:lower() .. " needs maintenance", nil, "MAINTENANCE: " .. label)
    end
  end
  if machines.hold then add("hold", "battery full - reactors on hold") end
  for _, view in ipairs(self.views) do
    local summary = view.summary
    if view.state == "HEAT TRIP" then add("crit", view.id .. " HEAT TRIP", nil, view.id .. " HEAT TRIP") end
    if view.state == "COOLANT" then add("crit", view.id .. " COOLANT FAULT", nil, view.id .. " COOLANT FAULT") end
    if view.state == "LAYOUT" or view.state == "UNKNOWN" then
      add("crit", view.id .. " LAYOUT FAULT", nil, view.id .. " LAYOUT FAULT")
    end
    if view.state == "OFFLINE" then add("crit", view.id .. " OFFLINE", nil, view.id .. " OFFLINE") end
    -- The details behind each state (which slot, how hot) go to the screen list.
    if not view.worker.lost then
      for _, flag in ipairs(view.flags) do add(flag.level, flag.text, view.id) end
    end
    if summary and summary.heatState == "rising" then add("warn", "hull heat rising", view.id) end
  end
  table.sort(alerts, function(first, second)
    local firstRank, secondRank = LEVEL_RANK[first.level] or 9, LEVEL_RANK[second.level] or 9
    if firstRank ~= secondRank then return firstRank < secondRank end
    return first.text < second.text
  end)
  -- Screen warnings: same list, with the reactor ids merged into one line.
  local warnings = {}
  for _, alert in ipairs(alerts) do
    local ids = alert.ids
    local line = alert.text
    if #ids > 4 then
      line = string.format("%s..%s (%d): %s", ids[1], ids[#ids], #ids, alert.text)
    elseif #ids > 0 then
      line = table.concat(ids, ",") .. ": " .. alert.text
    end
    warnings[#warnings + 1] = { level = alert.level == "maint" and "crit" or alert.level, line = line }
  end
  self.alerts = alerts
  self.warnings = warnings
end

-- Screen click on a reactor: a tripped reactor needs two clicks within CONFIRM_SECONDS to
-- reset; any other click enables or disables it.
function App:toggle(view)
  local now = util.now()
  if view.state == "HEAT TRIP" and not view.worker.lost then
    if self.confirmReset and self.confirmReset.uid == view.uid and now - self.confirmReset.at <= CONFIRM_SECONDS then
      self.confirmReset = nil
      self.pendingResets[#self.pendingResets + 1] = {
        id = math.floor(now * 1000) % 1000000000, worker = view.worker.address, reactor = view.position,
        repeats = RESET_REPEATS,
      }
      self:emit("warn", view.id .. " heat trip reset requested by operator")
    else
      self.confirmReset = { uid = view.uid, at = now }
      self:emit("warn", view.id .. " click again within " .. CONFIRM_SECONDS .. "s to reset the heat trip")
    end
    return
  end
  local disabled = not view.disabled
  self.fleet:setDisabled(view, disabled)
  self:emit("info", view.id .. (disabled and " disabled by operator" or " enabled by operator"))
end

------------------------------------------------------------------------------
-- What the screen UI asks for
------------------------------------------------------------------------------

function App:reactorViews()
  return self.views
end

function App:totals()
  local totals = { running = 0, total = #self.views, eu = 0, faults = 0 }
  for _, view in ipairs(self.views) do
    if view.active then
      totals.running = totals.running + 1
      totals.eu = totals.eu + (view.eu or 0)
    end
    if view.kind == "crit" then totals.faults = totals.faults + 1 end
  end
  return totals
end

function App:headerNote()
  local online, total = self.fleet:onlineCount()
  return string.format("%d/%d workers", online, total)
end

-- Adds up one worker's stock. Reactors that all report the same count most likely share one
-- inventory (an ME interface), so it is counted once; different counts are separate chests.
local function workerStock(counts)
  local first, allSame, total = counts[1], true, 0
  for _, count in ipairs(counts) do
    if count ~= first then allSame = false end
    total = total + count
  end
  if #counts > 1 and allSame then return first or 0 end
  return total
end

-- Supply figures for the HUD and screen: fresh stock and how long the rods last.
function App:supply()
  local supply = { freshRods = 0, freshCells = 0 }
  local rodCounts, cellCounts = {}, {}
  local rodsPerSecond = 0
  for _, view in ipairs(self.views) do
    local summary = view.summary
    local workerKey = view.worker.address
    rodCounts[workerKey] = rodCounts[workerKey] or {}
    cellCounts[workerKey] = cellCounts[workerKey] or {}
    table.insert(rodCounts[workerKey], summary.freshRods or 0)
    table.insert(cellCounts[workerKey], summary.freshCells or 0)
    -- A running reactor burns its 40 rods once per rod life.
    if view.active and summary.rodLife and summary.rodLife > 0 then
      rodsPerSecond = rodsPerSecond + 40 / summary.rodLife
    end
  end
  for _, counts in pairs(rodCounts) do supply.freshRods = supply.freshRods + workerStock(counts) end
  for _, counts in pairs(cellCounts) do supply.freshCells = supply.freshCells + workerStock(counts) end
  if rodsPerSecond > 0 then supply.rodStockSeconds = supply.freshRods / rodsPerSecond end
  return supply
end

return App
