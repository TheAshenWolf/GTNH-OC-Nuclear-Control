-- All workers and their reactors as the coordinator sees them, from status packets.
-- Reactors are numbered R01, R02, ... in a stable order: workers in the order they were
-- first seen (saved in coordinator-fleet.lua, edit it to reorder), then by position.
local util = require("nc.util")
local config = require("nc.config")

local Fleet = {}
Fleet.__index = Fleet

local STATE_NAME = "coordinator-fleet"

-- One reactor as displays and the balancer use it.
local View = {}
View.__index = View

function View:status()
  return self.state, self.kind
end

function Fleet.new(cfg, emit)
  local self = setmetatable({}, Fleet)
  self.cfg = cfg
  self.emit = emit or function() end
  self.state = config.loadState(cfg.dir, STATE_NAME)
  self.state.order = self.state.order or {}
  self.state.disabled = self.state.disabled or {}
  self.workers = {}
  self.lastEventSeen = {}
  return self
end

function Fleet:save()
  config.saveState(self.cfg.dir, STATE_NAME, self.state)
end

function Fleet:onStatus(message, now)
  local address = message.worker
  if type(address) ~= "string" or type(message.reactors) ~= "table" then return end
  local worker = self.workers[address]
  if not worker then
    worker = { address = address }
    self.workers[address] = worker
    local known = false
    for _, ordered in ipairs(self.state.order) do
      if ordered == address then known = true end
    end
    if not known then
      table.insert(self.state.order, address)
      self:save()
      self.emit("info", string.format("new worker %s with %d reactor(s)", tostring(message.name), #message.reactors))
    else
      self.emit("info", string.format("worker %s connected", tostring(message.name)))
    end
  elseif worker.lost then
    self.emit("info", string.format("worker %s back online", tostring(message.name)))
  end
  worker.name = message.name or address:sub(1, 4)
  worker.lastSeen = now
  worker.lost = false
  worker.reactors = message.reactors
  worker.problems = message.problems or {}
  worker.version = message.version
  worker.loopTime = message.loopTime
  worker.coordinatorSilent = message.coordinatorSilent
  -- Relay the worker's own new events into the coordinator log.
  if worker.session ~= message.session then
    worker.session = message.session
    self.lastEventSeen[address] = nil
  end
  if type(message.events) == "table" then
    local lastSeen = self.lastEventSeen[address]
    local fresh = {}
    for _, event in ipairs(message.events) do
      if event.seq and lastSeen and event.seq <= lastSeen then break end
      fresh[#fresh + 1] = event
    end
    for index = #fresh, 1, -1 do
      local text = tostring(fresh[index].text)
      -- Reactor events already start with "<worker>#<n>"; prefix the others.
      if text:sub(1, #worker.name) ~= worker.name then text = worker.name .. ": " .. text end
      self.emit(fresh[index].level or "info", text)
    end
    if message.events[1] and message.events[1].seq then self.lastEventSeen[address] = message.events[1].seq end
  end
end

-- Marks workers that stopped reporting. Returns the list of lost workers.
function Fleet:checkLost(now)
  local lost = {}
  for _, address in ipairs(self.state.order) do
    local worker = self.workers[address]
    if worker and now - worker.lastSeen > self.cfg.coordinator.workerLostSeconds then
      if not worker.lost then
        worker.lost = true
        self.emit("crit", string.format("worker %s stopped reporting", worker.name))
      end
      lost[#lost + 1] = worker
    end
  end
  return lost
end

-- Hull heat, and how far it is toward a trip (0 = fine, 1 = trips now).
local function heatDisplay(summary, heatSettings)
  local maxHeat = summary.maxHeat or 10000
  local heatPct = (summary.heat or 0) / maxHeat
  if summary.designHeat == "hot" and summary.heatRef then
    local rise = math.max(0, (summary.heat or 0) - summary.heatRef)
    return heatPct, math.min(1, rise / heatSettings.hotRiseTolerance)
  end
  return heatPct, math.min(1, heatPct / heatSettings.coldTripPct)
end

-- Flat, ordered list of reactor views.
function Fleet:views()
  local views = {}
  local number = 0
  for _, address in ipairs(self.state.order) do
    local worker = self.workers[address]
    if worker then
      for _, summary in ipairs(worker.reactors or {}) do
        number = number + 1
        local view = setmetatable({}, View)
        view.number = number
        view.uid = address .. ":" .. tostring(summary.key)
        view.worker = worker
        view.position = summary.position
        view.id = string.format("R%02d", number)
        view.name = worker.name .. "#" .. tostring(summary.position)
        view.summary = summary
        view.active = summary.active == true and not worker.lost
        view.eu = summary.eu or 0
        view.nominalEU = summary.nominalEU or summary.designEU
        view.disabled = self.state.disabled[view.uid] == true
        view.canRun = summary.canRun == true and not worker.lost and not view.disabled
        view.heatPct, view.heatBar = heatDisplay(summary, self.cfg.heat)
        view.heatText = util.pct(view.heatPct, summary.designHeat == "hot" and 2 or 1)
        view.stats = {
          fuel = summary.fuelAvg, cool = summary.coolAvg, fuelMin = summary.fuelMin, coolMin = summary.coolMin,
          freshRods = summary.freshRods, freshCells = summary.freshCells,
        }
        view.flags = summary.flags or {}
        view.layout = summary.designName and { name = summary.designName } or nil
        view.profile = { maxHeatPct = 1 }
        if worker.lost then
          view.state, view.kind = "LOST", "crit"
          view.flags = { { level = "crit", text = "worker " .. worker.name .. " not reporting" } }
        elseif view.disabled then
          view.state, view.kind = "DISABLED", "dim"
        else
          view.state, view.kind = summary.state or "?", summary.severity or "dim"
        end
        views[#views + 1] = view
      end
    end
  end
  return views
end

function Fleet:onlineCount()
  local online, total = 0, 0
  for _, address in ipairs(self.state.order) do
    total = total + 1
    local worker = self.workers[address]
    if worker and not worker.lost then online = online + 1 end
  end
  return online, total
end

function Fleet:setDisabled(view, disabled)
  self.state.disabled[view.uid] = disabled or nil
  self:save()
end

return Fleet
