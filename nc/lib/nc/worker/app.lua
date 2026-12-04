-- The worker: runs the reactors on one server (normally four), on its own.
-- Every loop:
--   1. heat of every reactor, tripped ones stop at once
--   2. inventory reads that are due, then coolant swaps for every reactor
--   3. fuel rod swaps, limited per loop so they never delay the coolant
--   4. on/off as the coordinator allows (all off after coordinatorTimeoutSeconds of silence)
--   5. status packet to the coordinator
local computer = require("computer")
local util = require("nc.util")
local config = require("nc.config")
local protocol = require("nc.protocol")
local pairing = require("nc.worker.pairing")
local Reactor = require("nc.worker.reactor")
local Updater = require("nc.worker.updater")

local App = {}
App.__index = App

local HEAT_STATE = "worker-heat"
-- The coordinator this worker takes orders from; only it may send program updates.
local COORDINATOR_STATE = "worker-coordinator"
local RESET_MEMORY = 50

function App.new(cfg)
  local self = setmetatable({}, App)
  self.cfg = cfg
  self.address = computer.address()
  self.name = cfg.worker.name or self.address:sub(1, 4)
  self.problems = {}
  self.events = {}
  -- Changes on every start, so the coordinator knows event numbering began again.
  self.session = util.now()
  self.emitFn = function(level, text) self:emit(level, text) end
  self.modem = protocol.openModem(cfg)
  if not self.modem then self:emit("crit", "no network card - cannot reach the coordinator, reactors stay off") end
  self.heatMemory = config.loadState(cfg.dir, HEAT_STATE)
  self.resetsSeen, self.resetOrder = {}, {}
  self.allowed = {}
  self.lastCommandAt = nil
  self.coordinatorAddress = (config.loadState(cfg.dir, COORDINATOR_STATE) or {}).address
  self.updater = Updater.new(cfg.dir)
  self.reboot = function() computer.shutdown(true) end
  self.nextStatusAt = 0
  self:setupReactors()
  return self
end

function App:emit(level, text)
  util.log(level:upper(), text)
  -- Numbered, so the coordinator relays each event once although every status repeats them.
  self.eventSeq = (self.eventSeq or 0) + 1
  table.insert(self.events, 1, { seq = self.eventSeq, level = level, text = text })
  while #self.events > 8 do table.remove(self.events) end
end

function App:setupReactors()
  local entries = pairing.load(self.cfg)
  if not pairing.valid(entries) then
    self:emit("info", "pairing reactors (first start or hardware changed)")
    local problems
    entries, problems = pairing.discover(self.cfg, self.emitFn)
    self.problems = problems
    for _, problem in ipairs(problems) do self:emit("warn", problem) end
    if #entries > 0 then pairing.save(self.cfg, entries) end
  end
  self.reactors = {}
  for position, entry in ipairs(entries or {}) do
    self.reactors[position] = Reactor.new(entry, self.cfg, position, self.emitFn, self.heatMemory)
    self.reactors[position].id = self.name .. "#" .. position
  end
  self:emit("info", string.format("worker %s running %d reactor%s", self.name, #self.reactors,
    #self.reactors == 1 and "" or "s"))
end

function App:coordinatorSilent(now)
  if not self.lastCommandAt then return true end
  return now - self.lastCommandAt > self.cfg.worker.coordinatorTimeoutSeconds
end

function App:tick(now)
  local cfg = self.cfg
  -- 1. Heat first, so a hot reactor stops before anything slower happens.
  for _, reactor in ipairs(self.reactors) do
    reactor:pollHeat(now)
    if reactor:checkHeat() and reactor.active then reactor:switch(false, "heat") end
    if reactor.heatTrip and reactor.active then reactor:switch(false, "heat") end
  end
  -- 2. Coolant, for every reactor, before any rod is touched.
  for _, reactor in ipairs(self.reactors) do
    if reactor.online then
      reactor:readInputs(false, now)
      if now >= reactor.nextReadAt then reactor:readReactor(now) end
    end
  end
  for _, reactor in ipairs(self.reactors) do
    local ok, err = pcall(reactor.serviceCoolant, reactor, now)
    if not ok then self:emit("crit", reactor.id .. " coolant error: " .. tostring(err)) end
  end
  -- 3. Fuel rods, a few per loop.
  local budget = cfg.worker.maxRodSwapsPerLoop
  for _, reactor in ipairs(self.reactors) do
    local ok, used = pcall(reactor.serviceRods, reactor, now, budget)
    if ok then
      budget = budget - used
    else
      self:emit("crit", reactor.id .. " fuel error: " .. tostring(used))
    end
  end
  -- 4. On/off.
  local silent = self:coordinatorSilent(now)
  for position, reactor in ipairs(self.reactors) do
    if reactor.online then
      local allowed = not silent and self.allowed[position] == true
      local wantOn = allowed and reactor:canRun()
      local reason
      if not wantOn then
        if silent then reason = "no coordinator"
        elseif not allowed then reason = "standby"
        else reason = (reactor:state()):lower() end
      end
      reactor:applyCommand(wantOn, now, reason)
    end
    reactor:updateFlags(now)
    if silent and self.lastCommandAt then reactor:flag("warn", "coordinator silent - all reactors off") end
  end
  -- Learned heat survives restarts.
  local heatChanged = false
  for _, reactor in ipairs(self.reactors) do
    if reactor.heatMemoryChanged then
      heatChanged = true
      reactor.heatMemoryChanged = false
    end
  end
  if heatChanged then config.saveState(cfg.dir, HEAT_STATE, self.heatMemory) end
  -- 5. Status.
  if now >= self.nextStatusAt then
    self.nextStatusAt = now + cfg.worker.statusSeconds
    self:sendStatus(now)
  end
end

function App:statusMessage(now)
  local reactors = {}
  for position, reactor in ipairs(self.reactors) do reactors[position] = reactor:summary() end
  return {
    kind = "status", worker = self.address, name = self.name, version = config.VERSION, session = self.session,
    uptime = now, loopTime = self.loopTime, problems = self.problems, events = self.events,
    coordinatorSilent = self:coordinatorSilent(now), reactors = reactors,
  }
end

function App:sendStatus(now)
  if not self.modem then return end
  local ok, err = protocol.broadcast(self.modem, self.cfg, self:statusMessage(now))
  if not ok then self:emit("warn", "status not sent: " .. tostring(err)) end
end

-- `sender` is the modem address the message came from.
function App:onMessage(message, now, sender)
  if message.kind == "command" then
    self.lastCommandAt = now
    if sender and sender ~= self.coordinatorAddress then
      self.coordinatorAddress = sender
      config.saveState(self.cfg.dir, COORDINATOR_STATE, { address = sender })
    end
    local mine = type(message.workers) == "table" and message.workers[self.address]
    self.allowed = (mine and type(mine.allowed) == "table") and mine.allowed or {}
  elseif message.kind == "update" then
    self:onUpdate(message, sender)
  elseif message.kind == "reset" and message.worker == self.address and message.id
      and not self.resetsSeen[message.id] then
    -- Resets are broadcast a few times; apply each id once.
    self.resetsSeen[message.id] = true
    table.insert(self.resetOrder, message.id)
    if #self.resetOrder > RESET_MEMORY then self.resetsSeen[table.remove(self.resetOrder, 1)] = nil end
    local reactor = self.reactors[message.reactor]
    if reactor then reactor:resetHeat() end
  end
end

-- A program update from nc-push: stage, install, report, restart.
function App:onUpdate(message, sender)
  local ok, result = pcall(self.updater.handle, self.updater, message, sender, self.coordinatorAddress)
  if not ok then result = { ok = false, text = "update error: " .. tostring(result) } end
  if not result then return end
  self:emit(result.ok and "info" or "warn", "program update: " .. result.text)
  if self.modem then
    protocol.broadcast(self.modem, self.cfg, {
      kind = "updateResult", id = message.id, worker = self.address, name = self.name, ok = result.ok, text = result.text,
    })
  end
  if result.restart then
    util.log("INFO", "program updated - restarting")
    self:shutdownAll("updating")
    self.reboot()
  end
end

function App:shutdownAll(reason)
  for _, reactor in ipairs(self.reactors or {}) do
    if reactor.adapter then pcall(reactor.switch, reactor, false, reason) end
  end
end

return App
