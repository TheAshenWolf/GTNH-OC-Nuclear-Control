-- One reactor managed by a worker: an adapter (heat, on/off) and a transposer touching the
-- reactor and either one ME interface or three inventories:
--   rods         fresh fuel rods in, depleted rods out
--   coolantIn    fresh coolant cells
--   coolantOut   hot coolant cells (to the vacuum freezer)
-- With an interface ("shared": all three roles on one side) worker.interfaceSlots says which
-- slots hold fresh cells and rods, and which are the dump for hot cells and depleted rods.
-- Safety rules, in order of importance:
--   * a coolant slot must never be empty while the reactor runs
--   * a cell is swapped (atomically) before its durability drops below coolant.replaceBelowDurability
--   * a cell that cannot be swapped in time stops the reactor
--   * hull heat may not rise above its learned value (hot designs) or above coldTripPct (cold designs)
local component = require("component")
local util = require("nc.util")
local inventory = require("nc.inventory")
local design = require("nc.design")

local Reactor = {}
Reactor.__index = Reactor

local RECONNECT_SECONDS = 10
local MISMATCH_SECONDS = 5
local EU_READ_SECONDS = 5
-- An ME interface restocks a slot within a second or two; recount it this long after taking from it.
local RESTOCK_SECONDS = 2
-- A coolant shortage must last this long before it is shown (a swap empties a slot for a moment).
local STOCK_GRACE_SECONDS = 10
-- The four cells next to four rods heat up ~1.6x faster than the average from the wiki.
local HOTTEST_CELL_FACTOR = 0.6

local function proxyOf(address)
  if type(address) ~= "string" or address == "" then return nil end
  local found, fullAddress = pcall(component.get, address)
  if not found or not fullAddress then return nil end
  local ok, proxy = pcall(component.proxy, fullAddress)
  if ok then return proxy end
  return nil
end

local function call(proxy, method, ...)
  if not proxy or not proxy[method] then return false, "no method " .. method end
  return pcall(proxy[method], ...)
end

-- entry: { transposer = address, adapter = address, sides = { reactor, rods, coolantIn, coolantOut } }
-- heatMemory: table shared with the worker, key -> learned hull heat, saved to disk by the worker.
function Reactor.new(entry, cfg, position, emit, heatMemory)
  local self = setmetatable({}, Reactor)
  self.entry, self.cfg, self.position = entry, cfg, position
  self.emit = emit or function() end
  self.heatMemory = heatMemory
  self.sides = entry.sides
  self.shared = entry.sides.rods == entry.sides.coolantIn and entry.sides.coolantIn == entry.sides.coolantOut
  local slotRoles = self.shared and cfg.worker.interfaceSlots or {}
  -- nil = every slot of the inventory
  self.rodSourceSlots, self.cellSourceSlots, self.dumpSlots = slotRoles.rods, slotRoles.freshCells, slotRoles.dump
  self.key = tostring(entry.transposer) .. ":" .. tostring(entry.sides.reactor)
  self.id = "#" .. position
  self.heat, self.maxHeat, self.heatPct = 0, 10000, 0
  self.active, self.eu = false, 0
  self.lastSwitch = 0
  self.layoutProblems = {}
  self.flags = {}
  self.cellState = {}
  self.quarantine = {}
  self.stats = {}
  self.nextReadAt = 0
  self.inputsReadAt = -math.huge
  self.lastConnect = -math.huge
  self.activeSinceRead = false
  self:connect()
  return self
end

------------------------------------------------------------------------------
-- Components and switching
------------------------------------------------------------------------------

function Reactor:connect()
  self.lastConnect = util.now()
  self.transposer = proxyOf(self.entry.transposer)
  self.adapter = proxyOf(self.entry.adapter)
  self.canSwap = self.transposer ~= nil and inventory.hasSwap(self.transposer)
  self.online = self.transposer ~= nil and self.adapter ~= nil and self.canSwap
  return self.online
end

function Reactor:switch(on, reason)
  if not self.adapter then return false end
  local ok, err = pcall(self.adapter.setActive, on)
  if not ok then
    self.emit("crit", string.format("%s cannot switch %s: %s", self.id, on and "on" or "off", tostring(err)))
    return false
  end
  if self.commanded ~= on and reason ~= "sync" then
    self.emit("info", string.format("%s %s%s", self.id, on and "started" or "stopped",
      reason and (" (" .. reason .. ")") or ""))
  end
  self.commanded = on
  self.active = on
  self.lastSwitch = util.now()
  if on then
    -- Cells only wear while running: check them right after a start, not at the idle interval.
    self.nextReadAt = 0
  else
    self.activeSinceRead = false
  end
  return true
end

------------------------------------------------------------------------------
-- Heat
------------------------------------------------------------------------------

-- Reads hull heat and run state (2-3 game ticks). Returns false when unreachable.
function Reactor:pollHeat(now)
  if not self.online and now - self.lastConnect >= RECONNECT_SECONDS then
    if self:connect() then self.emit("info", self.id .. " components reconnected") end
  end
  if not self.adapter then return false end
  local heatOk, heat = call(self.adapter, "getHeat")
  if not heatOk or type(heat) ~= "number" then
    self.adapter, self.online = nil, false
    return false
  end
  if not self.maxHeatKnown then
    local maxOk, maxHeat = call(self.adapter, "getMaxHeat")
    if maxOk and type(maxHeat) == "number" and maxHeat > 0 then
      self.maxHeat = maxHeat
      self.maxHeatKnown = true
    end
  end
  local activeOk, active = call(self.adapter, "producesEnergy")
  if activeOk then self.active = active == true end
  if not self.active then self.activeSinceRead = false end
  -- EU output is only for balancing and display: read it every few seconds, not every loop.
  if not self.active then
    self.eu = 0
  elseif now - (self.euReadAt or -math.huge) >= EU_READ_SECONDS then
    self.euReadAt = now
    local euOk, eu = call(self.adapter, "getReactorEUOutput")
    self.eu = (euOk and tonumber(eu)) or 0
    if self.eu > 0 then
      self.nominalEU = self.nominalEU and (self.nominalEU * 0.8 + self.eu * 0.2) or self.eu
    end
  end
  -- In a vacuum reactor the hull only heats up when a cell is missing, full or wrong:
  -- look at the inventory right away instead of at the next scheduled check.
  if self.heat and heat > self.heat then self.nextReadAt = 0 end
  self.heat = heat
  self.heatPct = heat / self.maxHeat
  return true
end

-- Applies the heat rule of the reactor's design. Returns true when a new trip happened.
function Reactor:checkHeat()
  local settings = self.cfg.heat
  local currentDesign = self.design
  if not currentDesign or not self.online then return false end
  if currentDesign.heat == "hot" then
    local ceiling = self.maxHeat * settings.hotCeilingPct
    local learned = self.heatMemory[self.key]
    if learned == nil and not self.heatTrip then
      learned = self.heat
      self.heatMemory[self.key] = learned
      self.heatMemoryChanged = true
      self.emit("info", string.format("%s steady hull heat learned: %d (%s)", self.id, learned, util.pct(self.heatPct)))
    end
    if self.heatTrip then return false end
    if self.heat >= ceiling then
      self.heatTrip = string.format("HEAT %s >= ceiling %s", util.pct(self.heatPct, 2), util.pct(settings.hotCeilingPct, 1))
    elseif self.heat > learned + settings.hotRiseTolerance then
      self.heatTrip = string.format("HEAT ROSE +%d (now %s)", self.heat - learned, util.pct(self.heatPct, 2))
    end
  else
    local limit = self.maxHeat * settings.coldTripPct
    if self.heat > limit then
      if self.heatTrip then return false end
      self.heatTrip = string.format("HEAT %s above %s", util.pct(self.heatPct), util.pct(settings.coldTripPct, 0))
    elseif self.heatTrip then
      -- Cold designs clear on their own once the hull is cold again (wrench reset).
      self.emit("info", self.id .. " hull cold again, heat trip cleared")
      self.heatTrip = nil
      return false
    else
      return false
    end
  end
  if self.heatTrip then
    self.emit("crit", self.id .. " " .. self.heatTrip .. " - shut down")
    return true
  end
  return false
end

-- Operator reset from the coordinator (hot designs only stay latched).
function Reactor:resetHeat()
  if not self.design or self.design.heat ~= "hot" then
    self.heatTrip = nil
    return true
  end
  if self.heat >= self.maxHeat * self.cfg.heat.hotCeilingPct then
    self.emit("warn", self.id .. " reset refused: hull heat still above the ceiling")
    return false
  end
  self.heatTrip = nil
  self.heatMemory[self.key] = self.heat
  self.heatMemoryChanged = true
  self.emit("info", string.format("%s heat trip reset by operator, steady heat now %d", self.id, self.heat))
  return true
end

------------------------------------------------------------------------------
-- Reading inventories
------------------------------------------------------------------------------

function Reactor:read(side)
  self.inventorySizes = self.inventorySizes or {}
  local stacks, size = inventory.read(self.transposer, side, self.inventorySizes[side])
  if stacks then self.inventorySizes[side] = size else self.inventorySizes[side] = nil end
  return stacks, size
end

function Reactor:readInputs(force, now)
  if not force and now - self.inputsReadAt < self.cfg.worker.inputRefreshSeconds then return end
  self.inputsReadAt = now
  local sides = self.sides
  local function readSide(side)
    if side == nil then return nil, 0 end
    local stacks, size = self:read(side)
    if not stacks then return nil, 0 end
    return stacks, size
  end
  self.rods, self.rodsSize = readSide(sides.rods)
  if sides.coolantIn == sides.rods then
    self.freshCoolant, self.freshCoolantSize = self.rods, self.rodsSize
  else
    self.freshCoolant, self.freshCoolantSize = readSide(sides.coolantIn)
  end
  if sides.coolantOut == sides.coolantIn then
    self.hotCoolant, self.hotCoolantSize = self.freshCoolant, self.freshCoolantSize
  elseif sides.coolantOut == sides.rods then
    self.hotCoolant, self.hotCoolantSize = self.rods, self.rodsSize
  else
    self.hotCoolant, self.hotCoolantSize = readSide(sides.coolantOut)
  end
  if self.shared then self:clearStrays() end
  self:updateStock()
end

-- The given slot list, or every slot up to size.
local function slotsOf(list, size)
  local slots = {}
  if list then
    for _, slot in ipairs(list) do
      if slot <= size then slots[#slots + 1] = slot end
    end
  else
    for slot = 1, size do slots[slot] = slot end
  end
  return slots
end

-- A free dump slot of the interface, marked in `taken` so one pass doesn't use it twice.
-- Three inventories have no dump slots: nil means "any slot of the hot-cell inventory".
function Reactor:takeDumpSlot(taken)
  if not self.shared or not self.hotCoolant then return nil end
  for _, slot in ipairs(slotsOf(self.dumpSlots, self.hotCoolantSize)) do
    if self.hotCoolant[slot] == nil and not taken[slot] then
      taken[slot] = true
      return slot
    end
  end
  return nil
end

-- Worn cells or depleted rods left in an interface's fresh slots (a dump move that failed)
-- go to the dump. The interface usually sends them back into ME on its own.
function Reactor:clearStrays()
  local stacks = self.rods
  if not stacks then return end
  local taken = {}
  local sourceSlots = slotsOf(self.cellSourceSlots, self.rodsSize)
  for _, slot in ipairs(slotsOf(self.rodSourceSlots, self.rodsSize)) do sourceSlots[#sourceSlots + 1] = slot end
  for _, slot in ipairs(sourceSlots) do
    local stack = stacks[slot]
    local durability = stack and design.cellType(stack) and design.durability(stack)
    local stray = stack and (design.isDepleted(stack)
      or (durability and durability < self.cfg.coolant.freshAboveDurability))
    if stray then
      local dropSlot = self:takeDumpSlot(taken)
      if not dropSlot then return end
      if inventory.move(self.transposer, self.sides.rods, self.sides.rods, stack.size or 1, slot, dropSlot) > 0 then
        stacks[dropSlot], stacks[slot] = stack, nil
      end
    end
  end
end

-- Source slots of fresh items, one entry per item.
function Reactor:freshRodSlots()
  local slots = {}
  local currentDesign = self.design
  if not self.rods or not currentDesign then return slots end
  for _, slot in ipairs(slotsOf(self.rodSourceSlots, self.rodsSize)) do
    local stack = self.rods[slot]
    local rodType = design.rodType(stack)
    if rodType and rodType.id == currentDesign.rod then
      for _ = 1, (stack.size or 1) do slots[#slots + 1] = slot end
    end
  end
  return slots
end

function Reactor:freshCellSlots()
  local slots = {}
  local currentDesign = self.design
  if not self.freshCoolant or not currentDesign then return slots end
  for _, slot in ipairs(slotsOf(self.cellSourceSlots, self.freshCoolantSize)) do
    local stack = self.freshCoolant[slot]
    local cellType = design.cellType(stack)
    if cellType and cellType.id == currentDesign.cell and not self.quarantine[slot] then
      local durability = design.durability(stack)
      if durability and durability >= self.cfg.coolant.freshAboveDurability then
        for _ = 1, (stack.size or 1) do slots[#slots + 1] = slot end
      end
    end
  end
  return slots
end

function Reactor:updateStock()
  self.stats.freshRods = #self:freshRodSlots()
  self.stats.freshCells = #self:freshCellSlots()
  self.stats.rodsFree = self.rods and inventory.countFree(self.rods, self.rodsSize) or 0
  local hotFree = 0
  if self.hotCoolant then
    for _, slot in ipairs(slotsOf(self.dumpSlots, self.hotCoolantSize)) do
      if self.hotCoolant[slot] == nil then hotFree = hotFree + 1 end
    end
  end
  self.stats.hotFree = hotFree
end

-- Fresh cells that must be in reach before an idle reactor may start. An interface only
-- shows as many cells as it has fresh-cell slots; ME refills them.
function Reactor:reserveNeeded()
  local reserve = self.cfg.coolant.reserve
  if self.shared and self.cellSourceSlots then return math.min(reserve, #self.cellSourceSlots) end
  return reserve
end

-- Expected durability loss per second of a cell while running, before it was measured.
function Reactor:estimatedCellRate()
  local currentDesign = self.design
  if not currentDesign then return nil end
  return 1 / (currentDesign.cellLife * HOTTEST_CELL_FACTOR)
end

-- Reads the reactor (1 game tick), checks the layout and measures how fast each cell wears.
function Reactor:readReactor(now)
  local stacks, size = self:read(self.sides.reactor)
  if not stacks then
    self.layoutProblems = { "reactor inventory unreadable" }
    self.stacks = nil
    self.nextReadAt = now + self.cfg.worker.minCheckSeconds
    return false
  end
  local report = design.check(stacks, size, { self.rods or {}, self.freshCoolant or {} }, self.design)
  self.layoutProblems = report.problems
  if report.design and report.design ~= self.design then
    if self.design then
      self.emit("warn", string.format("%s design changed from %s to %s", self.id, self.design.name, report.design.name))
    end
    self.design = report.design
  end
  self.stacks = stacks
  self.report = report

  -- Cell wear. A rate is only measured over an interval the reactor ran the whole time.
  local elapsed = self.stacksReadAt and (now - self.stacksReadAt) or 0
  local measuring = self.activeSinceRead and elapsed > 0
  local minimumDurability, durabilitySum, cellCount = 1, 0, 0
  for _, slot in ipairs(design.cellSlots) do
    local stack = stacks[slot]
    local durability = stack and design.cellType(stack) and design.durability(stack)
    if stack and design.cellType(stack) and durability == nil then
      self.layoutProblems[#self.layoutProblems + 1] = string.format("slot %d: coolant durability unreadable", slot)
    end
    if durability then
      local previous = self.cellState[slot]
      local rate = previous and previous.rate
      if previous and measuring and durability <= previous.durability then
        local measured = (previous.durability - durability) / elapsed
        rate = rate and (rate * 0.5 + measured * 0.5) or measured
      end
      -- A replaced cell keeps the slot's rate: same neighbours, same heat.
      self.cellState[slot] = { durability = durability, rate = rate }
      if durability < minimumDurability then minimumDurability = durability end
      durabilitySum = durabilitySum + durability
      cellCount = cellCount + 1
    else
      self.cellState[slot] = nil
      minimumDurability = 0
    end
  end
  self.stats.coolMin = minimumDurability
  self.stats.coolAvg = cellCount > 0 and durabilitySum / #design.cellSlots or 0

  -- Fuel: depleted or empty slots count as 0.
  local fuelMin, fuelSum = 1, 0
  for _, slot in ipairs(design.rodSlots) do
    local stack = stacks[slot]
    local remaining = 0
    if stack and design.rodType(stack) then remaining = design.durability(stack) or 1 end
    if remaining < fuelMin then fuelMin = remaining end
    fuelSum = fuelSum + remaining
  end
  self.stats.fuelMin = fuelMin
  self.stats.fuelAvg = fuelSum / #design.rodSlots

  self.stacksReadAt = now
  self.activeSinceRead = self.active
  self:scheduleNextRead(now)
  -- Stock counts depend on the design, which may only be known now.
  self:updateStock()
  return true
end

-- Next inventory check: often enough that no cell can pass the replace line unseen.
function Reactor:scheduleNextRead(now)
  local settings = self.cfg.worker
  if not self.active and not self.commanded then
    self.nextReadAt = now + settings.idleCheckSeconds
    return
  end
  local replaceBelow = self.cfg.coolant.replaceBelowDurability
  local fallbackRate = self:estimatedCellRate()
  local soonest = settings.maxCheckSeconds
  for _, slot in ipairs(design.cellSlots) do
    local state = self.cellState[slot]
    if not state then
      soonest = settings.minCheckSeconds
    else
      local rate = state.rate or fallbackRate
      if rate and rate > 0 then
        soonest = math.min(soonest, (state.durability - replaceBelow) / rate * 0.5)
      end
    end
  end
  self.nextReadAt = now + util.clamp(soonest, settings.minCheckSeconds, settings.maxCheckSeconds)
end

------------------------------------------------------------------------------
-- Coolant
------------------------------------------------------------------------------

-- Cell slots that need a cell now: empty ones first, then the most worn.
function Reactor:coolantTasks()
  local tasks = {}
  if not self.stacks then return tasks end
  local settings = self.cfg.coolant
  local fallbackRate = self:estimatedCellRate()
  for _, slot in ipairs(design.cellSlots) do
    local stack = self.stacks[slot]
    if not stack then
      tasks[#tasks + 1] = { slot = slot, empty = true, durability = 0 }
    else
      local state = self.cellState[slot]
      if state then
        local rate = state.rate or fallbackRate or 0
        local secondsLeft = rate > 0 and state.durability / rate or math.huge
        if state.durability < settings.replaceBelowDurability or secondsLeft < settings.safetySeconds * 2 then
          tasks[#tasks + 1] = { slot = slot, durability = state.durability, secondsLeft = secondsLeft }
        end
      end
    end
  end
  table.sort(tasks, function(first, second) return first.durability < second.durability end)
  return tasks
end

-- A cell that is about to burn out (or a missing one) makes running unsafe.
function Reactor:isCritical(task)
  local settings = self.cfg.coolant
  return task.empty or task.durability <= settings.emergencyBelowDurability
    or (task.secondsLeft or math.huge) < settings.safetySeconds
end

-- Swaps every due cell. Never mixed with rod swaps (wiki rule).
function Reactor:serviceCoolant(now)
  if not self.online or not self.stacks or #self.layoutProblems > 0 or not self.design then return end
  local tasks = self:coolantTasks()
  if #tasks == 0 then
    if self.coolantFault then
      self.emit("info", self.id .. " coolant back in order")
      self.coolantFault = nil
    end
    return
  end
  -- An empty cell slot pushes rod heat straight into the hull: stop before anything else.
  for _, task in ipairs(tasks) do
    if task.empty and self.active then
      self:switch(false, "empty coolant slot")
      break
    end
  end

  self:readInputs(true, now)
  local freshSlots = self:freshCellSlots()
  -- The hot cell lands where the fresh one was; it then moves on to the hot-cell inventory or dump.
  local moveOut = self.shared or self.sides.coolantOut ~= self.sides.coolantIn
  local hotFree = self.stats.hotFree
  local dumpTaken = {}
  local nextFresh = 1
  local remaining = {}
  local swapped = 0
  for _, task in ipairs(tasks) do
    local source = freshSlots[nextFresh]
    local sourceStack = source and self.freshCoolant[source]
    local done = false
    if source and task.empty then
      done = inventory.move(self.transposer, self.sides.coolantIn, self.sides.reactor, 1, source, task.slot) == 1
    elseif source and (hotFree > 0 or not moveOut or self.shared) and (sourceStack.size or 1) == 1 then
      -- With an interface a full dump doesn't block the swap: the hot cell can wait in the
      -- fresh slot it came from, which is safer than letting the reactor cell burn out.
      done = inventory.swap(self.transposer, self.sides.reactor, self.sides.coolantIn, task.slot, source)
      if done and moveOut then
        hotFree = hotFree - 1
        local dropSlot = self:takeDumpSlot(dumpTaken)
        local moved = 0
        if dropSlot or not self.shared then
          moved = inventory.move(self.transposer, self.sides.coolantIn, self.sides.coolantOut, 1, source, dropSlot)
        end
        if moved ~= 1 then
          if self.shared then
            -- Not counted as fresh (worn); clearStrays or the interface itself moves it on.
            self.emit("warn", string.format("%s hot cell left in interface slot %d", self.id, source))
          else
            self.quarantine[source] = true
            self.emit("warn", self.id .. " hot cell stuck in the fresh coolant inventory")
          end
        end
      end
    end
    if done then
      nextFresh = nextFresh + 1
      swapped = swapped + 1
    else
      remaining[#remaining + 1] = task
    end
  end
  if swapped > 0 then
    self.emit("info", string.format("%s swapped %d coolant cell%s", self.id, swapped, swapped == 1 and "" or "s"))
    self.nextReadAt = now     -- confirm on the next loop
    self:readInputs(true, now)
    -- The interface has not restocked yet: count again once it has.
    if self.shared then self.inputsReadAt = now - self.cfg.worker.inputRefreshSeconds + RESTOCK_SECONDS end
  end

  local critical
  for _, task in ipairs(remaining) do
    if self:isCritical(task) then
      critical = task
      break
    end
  end
  if critical then
    local reason = critical.empty and string.format("slot %d has no cell", critical.slot)
      or string.format("cell in slot %d at %s", critical.slot, util.pct(critical.durability, 0))
    if not self.coolantFault then
      self.emit("crit", string.format("%s COOLANT: %s and no fresh cell or drop-off space", self.id, reason))
    end
    self.coolantFault = "COOLANT: " .. reason
    if self.active then self:switch(false, "coolant") end
  elseif self.coolantFault and #remaining == 0 then
    self.emit("info", self.id .. " coolant back in order")
    self.coolantFault = nil
  end
  self.coolantBacklog = #remaining
end

------------------------------------------------------------------------------
-- Fuel
------------------------------------------------------------------------------

-- Replaces depleted rods and fills empty rod slots, at most `budget` of them. Returns moves used.
function Reactor:serviceRods(now, budget)
  if budget <= 0 or not self.online or not self.stacks or #self.layoutProblems > 0 or not self.design then
    return 0
  end
  local report = self.report
  if #report.depletedRodSlots == 0 and #report.emptyRodSlots == 0 then return 0 end
  -- An interface's dump slots change by themselves: read it fresh.
  self:readInputs(self.shared, now)
  local freshSlots = self:freshRodSlots()
  local nextFresh = 1
  local used = 0
  local dumpTaken = {}
  local function take(slot, depleted)
    local source = freshSlots[nextFresh]
    if not source then return false end
    local sourceStack = self.rods[source]
    local done
    if not depleted then
      done = inventory.move(self.transposer, self.sides.rods, self.sides.reactor, 1, source, slot) == 1
    elseif self.shared then
      -- Depleted rod into a dump slot, then a fresh one in. An empty rod slot is harmless.
      local dropSlot = self:takeDumpSlot(dumpTaken)
      done = dropSlot ~= nil
        and inventory.move(self.transposer, self.sides.reactor, self.sides.rods, 1, slot, dropSlot) == 1
        and inventory.move(self.transposer, self.sides.rods, self.sides.reactor, 1, source, slot) == 1
    elseif (sourceStack.size or 1) == 1 then
      -- The depleted rod lands where the fresh one was.
      done = inventory.swap(self.transposer, self.sides.reactor, self.sides.rods, slot, source)
    else
      -- Stacked fresh rods cannot be swapped; a rod is harmless to move out and back in.
      done = inventory.move(self.transposer, self.sides.reactor, self.sides.rods, 1, slot) == 1
        and inventory.move(self.transposer, self.sides.rods, self.sides.reactor, 1, source, slot) == 1
    end
    if done then
      nextFresh = nextFresh + 1
      sourceStack.size = (sourceStack.size or 1) - 1
    end
    return done
  end
  for _, slot in ipairs(report.emptyRodSlots) do
    if used >= budget then break end
    if not take(slot, false) then break end
    used = used + 1
  end
  for _, slot in ipairs(report.depletedRodSlots) do
    if used >= budget then break end
    if not take(slot, true) then break end
    used = used + 1
  end
  if used > 0 then
    self.emit("info", string.format("%s replaced %d fuel rod%s", self.id, used, used == 1 and "" or "s"))
    self.nextReadAt = now
    self.inputsReadAt = -math.huge
  end
  return used
end

------------------------------------------------------------------------------
-- State
------------------------------------------------------------------------------

function Reactor:hasEmptyCellSlot()
  return self.report ~= nil and #self.report.emptyCellSlots > 0
end

-- May this reactor run if the coordinator allows it?
function Reactor:canRun()
  if not self.online or not self.design or not self.stacks then return false end
  if #self.layoutProblems > 0 or self.heatTrip or self.coolantFault or self:hasEmptyCellSlot() then return false end
  -- Do not start a reactor that could not get through its next coolant swap.
  if not self.active and (self.stats.freshCells or 0) < self:reserveNeeded() then return false end
  return true
end

-- Sends the on/off command and notices reactors that do not follow it.
function Reactor:applyCommand(wantOn, now, reason)
  if self.commanded ~= wantOn then
    self:switch(wantOn, self.commanded == nil and "sync" or reason)
    self.mismatchSince = nil
  elseif wantOn ~= self.active then
    self.mismatchSince = self.mismatchSince or now
    if now - self.lastSwitch >= MISMATCH_SECONDS then self:switch(wantOn, "sync") end
  else
    self.mismatchSince = nil
  end
end

function Reactor:flag(level, text)
  self.flags[#self.flags + 1] = { level = level, text = text }
end

function Reactor:updateFlags(now)
  self.flags = {}
  if not self.online then
    self:flag("crit", self.canSwap == false and self.transposer and "transposer has no swap (needs GTNH 2.9+)"
      or "adapter/transposer not reachable")
  end
  for index = 1, math.min(3, #self.layoutProblems) do self:flag("crit", "LAYOUT: " .. self.layoutProblems[index]) end
  if self.heatTrip then self:flag("crit", self.heatTrip) end
  if self.coolantFault then self:flag("crit", self.coolantFault) end
  if self.mismatchSince and now - self.mismatchSince >= MISMATCH_SECONDS then
    self:flag(self.active and "crit" or "warn",
      "does not follow the " .. (self.commanded and "on" or "OFF") .. " command (external redstone?)")
  end
  local stats = self.stats
  if self.rods and (stats.freshRods or 0) < self.cfg.fuel.warnBelow then
    self:flag("warn", string.format("fuel stock low: %d fresh rods", stats.freshRods or 0))
  end
  if self.freshCoolant and (stats.freshCells or 0) < self:reserveNeeded() then
    self.cellsShortSince = self.cellsShortSince or now
    if now - self.cellsShortSince >= STOCK_GRACE_SECONDS then
      self:flag("warn", string.format("coolant stock %d/%d", stats.freshCells or 0, self:reserveNeeded()))
    end
  else
    self.cellsShortSince = nil
  end
  if self.hotCoolant and (stats.hotFree or 0) == 0 then
    if self.shared then
      self:flag("warn", "interface dump slots full (is ME taking items?)")
    elseif self.sides.coolantOut ~= self.sides.coolantIn then
      self:flag("warn", "hot coolant inventory full")
    end
  end
  if (self.coolantBacklog or 0) > 0 and not self.coolantFault then
    self:flag("warn", self.coolantBacklog .. " cell(s) due, waiting for fresh cells")
  end
end

-- Short state word and severity for displays.
function Reactor:state()
  if not self.online then return "OFFLINE", "crit" end
  if #self.layoutProblems > 0 then return "LAYOUT", "crit" end
  if self.heatTrip then return "HEAT TRIP", "crit" end
  if self.coolantFault then return "COOLANT", "crit" end
  if not self.design then return "UNKNOWN", "crit" end
  if self.active then return "RUNNING", "ok" end
  if (self.stats.freshCells or 0) < self:reserveNeeded() then return "NO RESERVE", "warn" end
  return "STANDBY", "dim"
end

-- Compact table for the status packet.
function Reactor:summary()
  local stateWord, severity = self:state()
  local heatState = "normal"
  if self.heatTrip then
    heatState = "tripped"
  elseif self.design and self.design.heat == "hot" then
    local learned = self.heatMemory[self.key]
    if learned and self.heat > learned + self.cfg.heat.hotRiseTolerance / 2 then heatState = "rising" end
  end
  local flags = {}
  for index = 1, math.min(4, #self.flags) do flags[index] = self.flags[index] end
  local stats = self.stats
  return {
    key = self.key, position = self.position, state = stateWord, severity = severity,
    active = self.active, canRun = self:canRun(),
    heat = self.heat, maxHeat = self.maxHeat, heatState = heatState, heatRef = self.heatMemory[self.key],
    design = self.design and self.design.id, designName = self.design and self.design.name,
    designHeat = self.design and self.design.heat, designEU = self.design and self.design.eu,
    rodLife = self.design and self.design.rodLife,
    eu = self.eu, nominalEU = self.nominalEU,
    fuelMin = stats.fuelMin, fuelAvg = stats.fuelAvg, coolMin = stats.coolMin, coolAvg = stats.coolAvg,
    freshRods = stats.freshRods, freshCells = stats.freshCells, hotFree = stats.hotFree,
    flags = flags,
  }
end

return Reactor
