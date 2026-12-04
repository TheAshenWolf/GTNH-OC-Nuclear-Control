-- Decides which reactors may run, across all workers.
--   "optimizer": run only as many reactors as the LSC needs. The LSC's EU out tells what the
--                drain is; at targetPct the reactors deliver exactly that (what arrives at the
--                LSC, learned from its EU in, not what they report). Away from the target
--                they also cover the EU missing (or in excess) spread over catchUpSeconds; all
--                run at targetPct - bandPct, none at targetPct + bandPct. The count jumps
--                straight to the number needed (2 -> 7, or 7 -> 3), in fleet order: up
--                settleSeconds after the last change, down only after minDwellSeconds and
--                while the LSC is still charging. Running a few too many costs nothing; too few drains the LSC.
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

-- What one EU/t of reported reactor output delivers into the LSC (cables lose some on the
-- way): the LSC's "EU in" over what the reactors report, both averaged over a few minutes so
-- the moments right after a switch (the two catch up at different times) hardly count.
-- Other generators would push it above 1; it is capped there.
local DELIVERY_AVERAGE_SECONDS = 180

function Balancer:trackDelivery(lsc, producing, now)
  if not lsc.averageIn or (not self.averageProducing and producing <= 0) then return end
  local elapsed = self.deliveryAt and math.max(0, now - self.deliveryAt) or 0
  self.deliveryAt = now
  local weight = math.min(1, elapsed / DELIVERY_AVERAGE_SECONDS)
  self.averageIn = self.averageIn and (self.averageIn + (lsc.averageIn - self.averageIn) * weight) or lsc.averageIn
  self.averageProducing = self.averageProducing
    and (self.averageProducing + (producing - self.averageProducing) * weight) or producing
  if self.averageProducing > 0 then
    self.deliveryRatio = util.clamp(self.averageIn / self.averageProducing, 0.05, 1)
  end
end

-- The drain right now: the LSC's own "EU out" plus "passive loss". Neither contains the
-- reactors, so switching reactors doesn't disturb it.
function Balancer:rawDrain(lsc, delivering)
  if lsc.averageOut and lsc.passiveLoss then return lsc.averageOut + lsc.passiveLoss end
  -- No sensor lines: fall back to the net flow (stored EU over time).
  return math.max(0, delivering - (lsc.flow or 0))
end

-- The drain averaged over about drainAverageSeconds. The LSC is the buffer: a load that
-- comes in bursts only needs its average covered, and a lasting change shows within that time
-- (the catch-up term covers the charge lost meanwhile).
function Balancer:trackDrain(rawDrain, now)
  if not self.drain then
    self.drain, self.drainAt = rawDrain, now
    return rawDrain
  end
  local weight = math.min(1, math.max(0, now - self.drainAt) / math.max(self.settings.drainAverageSeconds, 0.001))
  self.drain = self.drain + (rawDrain - self.drain) * weight
  self.drainAt = now
  return self.drain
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
  -- Everything producing feeds the LSC, also a reactor that was just told to stop.
  local producing = 0
  for _, view in ipairs(views) do
    if view.active then producing = producing + expectedOutput(view, typical) end
  end
  self:trackDelivery(lsc, producing, now)
  local deliveryRatio = self.deliveryRatio or 1
  local function delivered(view) return expectedOutput(view, typical) * deliveryRatio end
  -- EU/t the reactors must deliver to keep the charge flat (the drain)...
  local baseLoad = self:trackDrain(self:rawDrain(lsc, producing * deliveryRatio), now)
  local fleetOutput = 0
  for _, view in ipairs(candidates) do fleetOutput = fleetOutput + delivered(view) end
  -- ...plus whatever brings the charge back to targetPct within catchUpSeconds. In EU, not in
  -- percent, so a big LSC gets a firm push and a small one a gentle one. Within deadbandPct
  -- only the drain is covered, so a drain between two reactor counts doesn't make them hop.
  local distance = settings.targetPct - lsc.pct
  local beyond = math.max(0, math.abs(distance) - settings.deadbandPct)
  local missingEU = (distance < 0 and -beyond or beyond) * lsc.capacity
  local neededEU = baseLoad + missingEU / (settings.catchUpSeconds * 20)
  -- Hard limits at the edges of the band.
  if lsc.pct <= settings.targetPct - settings.bandPct then neededEU = fleetOutput end
  if lsc.pct >= settings.targetPct + settings.bandPct then neededEU = 0 end
  neededEU = util.clamp(neededEU, 0, fleetOutput)

  local byPreference = {}
  for _, view in ipairs(running) do byPreference[#byPreference + 1] = view end
  for _, view in ipairs(idle) do byPreference[#byPreference + 1] = view end
  local function countFor(eu)
    local count, coveredEU = 0, 0
    for _, view in ipairs(byPreference) do
      if coveredEU >= eu then break end
      coveredEU = coveredEU + delivered(view)
      count = count + 1
    end
    return count
  end
  local targetCount = countFor(neededEU)
  -- Fewer only when they would still cover the need with half a reactor to spare, so a need
  -- right at the edge of a reactor doesn't switch one on and off.
  if targetCount < #running then
    targetCount = math.min(#running, countFor(neededEU + 0.5 * typical * deliveryRatio))
  end

  -- Straight to targetCount. Up fast; down slowly, and never while the charge is falling.
  local selected = {}
  for _, view in ipairs(running) do selected[#selected + 1] = view end
  local sinceChange = now - self.lastChange
  local charging = (lsc.flow or 0) >= 0
  if targetCount > #selected and idle[1] and sinceChange >= settings.settleSeconds then
    while #selected < targetCount and idle[1] do selected[#selected + 1] = table.remove(idle, 1) end
    self.lastChange = now
  elseif targetCount < #selected and charging and sinceChange >= settings.minDwellSeconds then
    while #selected > targetCount do selected[#selected] = nil end
    self.lastChange = now
  end
  self.info = { neededEU = neededEU, targetCount = targetCount, running = #selected, deliveryRatio = deliveryRatio }
  self.selected = setOf(selected)
  return self.selected
end

return Balancer
