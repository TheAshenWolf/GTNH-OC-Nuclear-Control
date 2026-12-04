-- Decides which reactors may run, across all workers.
--   "optimizer": run only as many reactors as the LSC needs. The measured net flow into the
--                LSC tells what the drain is; at targetPct the reactors cover exactly that.
--                Below the target more run, all of them at targetPct - bandPct; above it fewer,
--                none at targetPct + bandPct. At most every minDwellSeconds
--                the running count jumps straight to the number needed (2 -> 7, or 7 -> 3),
--                always in the fixed fleet order. The wait lets the LSC reading catch up.
--   "threshold": everything on, all off at stopAt until resumeAt (like an LSC redstone setup).
-- In both modes nothing runs while the battery is on hold (stopAt .. resumeAt).
local util = require("nc.util")

local Balancer = {}
Balancer.__index = Balancer

function Balancer.new(cfg)
  local self = setmetatable({}, Balancer)
  self.mode = cfg.coordinator.balancer
  self.settings = cfg.coordinator.optimizer
  self.lastChange = -math.huge
  self.info = {}
  return self
end

local function expectedOutput(view, fallbackEU)
  if view.eu and view.eu > 0 then return view.eu end
  return view.nominalEU or fallbackEU
end

-- A reactor whose rods are all spent produces nothing.
local function hasFuel(view)
  return (view.summary.fuelMin or 0) > 0 or (view.summary.fuelAvg or 0) > 0
end

local function setOf(views)
  local allowed = {}
  for _, view in ipairs(views) do allowed[view.uid] = true end
  return allowed
end

-- views: every reactor in fleet order; lsc: { pct, capacity, flow }; hold: battery hold.
-- Returns a set { [uid] = true } and stores a short explanation in self.info.
function Balancer:decide(views, lsc, hold, now)
  local candidates = {}
  for _, view in ipairs(views) do
    if view.canRun and hasFuel(view) then candidates[#candidates + 1] = view end
  end
  local function choose(chosen, note)
    self.info = { note = note }
    self.selected = setOf(chosen)
    return self.selected
  end
  if hold then return choose({}, "battery full - hold") end
  if self.mode ~= "optimizer" then return choose(candidates, "threshold mode") end
  local settings = self.settings
  if not lsc.pct or not lsc.capacity then return choose(candidates, "no LSC data - all on") end
  if lsc.pct <= settings.emergencyLowPct then return choose(candidates, "charge low - all on") end

  -- "Running" means what this balancer chose last time, not what workers reported:
  -- reports arrive every few seconds and would make a fresh start look like a stop.
  local previous = self.selected or {}
  local running, idle = {}, {}
  for _, view in ipairs(candidates) do
    if previous[view.uid] then running[#running + 1] = view else idle[#idle + 1] = view end
  end
  -- A chosen reactor that dropped out (out of fuel, fault, disabled) is replaced at once;
  -- that does not count as a balancing step.
  local droppedOut = 0
  for uid in pairs(previous) do
    local stillThere = false
    for _, view in ipairs(running) do
      if view.uid == uid then stillThere = true end
    end
    if not stillThere then droppedOut = droppedOut + 1 end
  end
  while droppedOut > 0 and idle[1] do
    running[#running + 1] = table.remove(idle, 1)
    droppedOut = droppedOut - 1
  end
  local typical = 1
  for _, view in ipairs(candidates) do
    if view.nominalEU then
      typical = view.nominalEU
      break
    end
  end
  local reactorOutput = 0
  for _, view in ipairs(running) do
    if view.active then reactorOutput = reactorOutput + expectedOutput(view, typical) end
  end

  -- EU/t the reactors must supply to keep the charge flat (the drain)...
  local baseLoad = math.max(0, reactorOutput - (lsc.flow or 0))
  -- ...then a push toward targetPct, measured against what the whole fleet can give.
  local fleetOutput = 0
  for _, view in ipairs(candidates) do fleetOutput = fleetOutput + expectedOutput(view, typical) end
  -- Within deadbandPct of the target only the drain is covered, so a drain that falls between
  -- two reactor counts doesn't make the count hop back and forth.
  local distance = settings.targetPct - lsc.pct
  local beyond = math.max(0, math.abs(distance) - settings.deadbandPct)
  local offset = util.clamp((distance < 0 and -beyond or beyond) / (settings.bandPct - settings.deadbandPct), -1, 1)
  local neededEU
  if offset >= 0 then
    neededEU = baseLoad + offset * math.max(0, fleetOutput - baseLoad)
  else
    neededEU = baseLoad * (1 + offset)
  end

  local targetCount, coveredEU = 0, 0
  local byPreference = {}
  for _, view in ipairs(running) do byPreference[#byPreference + 1] = view end
  for _, view in ipairs(idle) do byPreference[#byPreference + 1] = view end
  for _, view in ipairs(byPreference) do
    if coveredEU >= neededEU then break end
    coveredEU = coveredEU + expectedOutput(view, typical)
    targetCount = targetCount + 1
  end

  -- Straight to targetCount, both ways, then wait for the LSC reading to show the result.
  local selected = {}
  for _, view in ipairs(running) do selected[#selected + 1] = view end
  local canGrow = targetCount > #selected and idle[1] ~= nil
  if (canGrow or targetCount < #selected) and now - self.lastChange >= settings.minDwellSeconds then
    while #selected < targetCount and idle[1] do selected[#selected + 1] = table.remove(idle, 1) end
    while #selected > targetCount do selected[#selected] = nil end
    self.lastChange = now
  end
  self.info = { neededEU = neededEU, targetCount = targetCount, running = #selected }
  self.selected = setOf(selected)
  return self.selected
end

return Balancer
