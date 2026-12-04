-- Automatic pairing on a worker: finds every transposer side that touches a reactor, the
-- adapter of that same reactor, and which neighbouring inventory holds rods, fresh cells
-- and hot cells. The result is saved, so this only runs again when the hardware changes.
local component = require("component")
local util = require("nc.util")
local config = require("nc.config")
local inventory = require("nc.inventory")
local design = require("nc.design")

local pairing = {}

local STATE_NAME = "worker-pairing"
-- An adapter on the reactor core, a chamber or a redstone port: same functions on all three.
local REACTOR_TYPES = { "reactor_chamber", "reactor", "reactor_redstone_port" }
pairing.REACTOR_TYPES = REACTOR_TYPES

local function adapters()
  local found = {}
  for _, componentType in ipairs(REACTOR_TYPES) do
    for address in component.list(componentType, true) do found[#found + 1] = address end
  end
  table.sort(found)
  return found
end

local function transposers()
  local found = {}
  for address in component.list("transposer", true) do found[#found + 1] = address end
  table.sort(found)
  return found
end

local function exists(address)
  local ok, fullAddress = pcall(component.get, address or "")
  return ok and fullAddress ~= nil
end

function pairing.load(cfg)
  local state = config.loadState(cfg.dir, STATE_NAME)
  if type(state.reactors) ~= "table" then return nil end
  return state.reactors
end

function pairing.save(cfg, entries)
  return config.saveState(cfg.dir, STATE_NAME, { reactors = entries })
end

-- Saved pairing is still usable when every component is there and nothing new appeared.
function pairing.valid(entries)
  if not entries or #entries == 0 then return false end
  local usedTransposers, usedAdapters = {}, {}
  for _, entry in ipairs(entries) do
    if not exists(entry.transposer) or not exists(entry.adapter) then return false end
    usedTransposers[entry.transposer] = true
    usedAdapters[entry.adapter] = true
  end
  for _, address in ipairs(transposers()) do
    if not usedTransposers[address] then return false end
  end
  for _, address in ipairs(adapters()) do
    if not usedAdapters[address] then return false end
  end
  return true
end

------------------------------------------------------------------------------
-- Sides
------------------------------------------------------------------------------

local function isReactorSide(transposer, side, size)
  if size ~= design.SLOT_COUNT then return false end
  local name = (inventory.name(transposer, side) or ""):lower()
  return name:find("reactor", 1, true) ~= nil
end

-- What an inventory holds: fuel rods (fresh or depleted), fresh cells, worn cells, other items.
local function describeContents(stacks)
  local contents = { rods = 0, freshCells = 0, wornCells = 0, used = 0 }
  for _, stack in pairs(stacks) do
    contents.used = contents.used + 1
    if design.isDepleted(stack) or design.rodType(stack) then
      contents.rods = contents.rods + (stack.size or 1)
    elseif design.cellType(stack) then
      local durability = design.durability(stack) or 1
      if durability >= 0.98 then
        contents.freshCells = contents.freshCells + (stack.size or 1)
      else
        contents.wornCells = contents.wornCells + (stack.size or 1)
      end
    end
  end
  return contents
end

-- Returns { rods, coolantIn, coolantOut } or nil + reason.
-- A single inventory (an ME interface) takes all three roles; its slots are split by
-- worker.interfaceSlots.
local function guessRoles(transposer, storageSides, cfg)
  if #storageSides == 1 then
    local side = storageSides[1]
    return { rods = side, coolantIn = side, coolantOut = side }
  end
  local candidates = {}
  for _, side in ipairs(storageSides) do
    local stacks = inventory.read(transposer, side) or {}
    local contents = describeContents(stacks)
    contents.side = side
    candidates[#candidates + 1] = contents
  end
  local roles, taken = {}, {}
  local function pick(role, score)
    local best, bestScore = nil, 0
    for _, candidate in ipairs(candidates) do
      local value = score(candidate)
      if not taken[candidate.side] and value > bestScore then best, bestScore = candidate, value end
    end
    if best then
      roles[role] = best.side
      taken[best.side] = true
    end
  end
  pick("rods", function(candidate) return candidate.rods end)
  pick("coolantIn", function(candidate) return candidate.freshCells end)
  pick("coolantOut", function(candidate)
    -- Hot cells, or failing that an empty inventory.
    if candidate.wornCells > 0 then return 1000 + candidate.wornCells end
    if candidate.used == 0 then return 1 end
    return 0
  end)

  local defaults = cfg.worker.defaultSides
  if defaults then
    for _, role in ipairs({ "rods", "coolantIn", "coolantOut" }) do
      local side = config.side(defaults[role])
      if not roles[role] and side and not taken[side] then
        roles[role] = side
        taken[side] = true
      end
    end
  end
  local missing = {}
  for _, role in ipairs({ "rods", "coolantIn", "coolantOut" }) do
    if not roles[role] then missing[#missing + 1] = role end
  end
  if #missing > 0 then
    return nil, "cannot tell which inventory is " .. table.concat(missing, "/")
      .. " (fill rods and fresh cells, or set worker.defaultSides)"
  end
  return roles
end

------------------------------------------------------------------------------
-- Adapter pairing
------------------------------------------------------------------------------

-- getSlotInfo(x, y) uses 0-based column and row; slot = row * 9 + column + 1.
local function adapterItemAt(adapterAddress, slot)
  local column = (slot - 1) % design.COLUMNS
  local row = math.floor((slot - 1) / design.COLUMNS)
  local ok, info = pcall(component.invoke, adapterAddress, "getSlotInfo", column, row)
  if not ok or type(info) ~= "table" then return nil end
  local item = info.item or info
  if type(item) ~= "table" or not item.name then return nil end
  return item
end

-- Compares item names and damage on a few occupied slots.
local function matchByContents(stacks, candidates)
  local sampleSlots = {}
  for slot = 1, design.SLOT_COUNT do
    if stacks[slot] then sampleSlots[#sampleSlots + 1] = slot end
    if #sampleSlots >= 6 then break end
  end
  if #sampleSlots == 0 then return nil, candidates end
  local best, bestScore = {}, -1
  for _, candidate in ipairs(candidates) do
    local score = 0
    for _, slot in ipairs(sampleSlots) do
      local adapterItem = adapterItemAt(candidate, slot)
      local stack = stacks[slot]
      if adapterItem and adapterItem.name == stack.name then
        score = score + 2
        if adapterItem.damage == stack.damage then score = score + 1 end
      else
        score = score - 3
      end
    end
    if score > bestScore then
      best, bestScore = { candidate }, score
    elseif score == bestScore then
      best[#best + 1] = candidate
    end
  end
  if bestScore <= 0 then return nil, {} end
  if #best == 1 then return best[1], best end
  return nil, best
end

-- Identical reactors: switch the candidates off, move one fuel rod out and back,
-- and see which adapter noticed. Only rods are moved; an empty cell slot would heat the hull.
-- With an interface the rod goes into a dump slot; the interface may pass it on into ME before
-- it can be moved back. The reactor then misses one rod until the worker refuels it.
local function identifyByProbe(transposer, reactorSide, rodsSide, stacks, candidates, probeSlots)
  local rodsStacks, rodsSize = inventory.read(transposer, rodsSide)
  if not rodsStacks then return nil end
  local freeSlot
  for _, slot in ipairs(probeSlots or inventory.freeSlots(rodsStacks, rodsSize)) do
    if rodsStacks[slot] == nil then
      freeSlot = slot
      break
    end
  end
  local probeSlot
  for _, slot in ipairs(design.rodSlots) do
    if stacks[slot] then
      probeSlot = slot
      break
    end
  end
  if not probeSlot or not freeSlot then return nil end
  for _, candidate in ipairs(candidates) do pcall(component.invoke, candidate, "setActive", false) end
  local identified
  if inventory.move(transposer, reactorSide, rodsSide, 1, probeSlot, freeSlot) == 1 then
    for _, candidate in ipairs(candidates) do
      if not adapterItemAt(candidate, probeSlot) then
        identified = candidate
        break
      end
    end
    inventory.move(transposer, rodsSide, reactorSide, 1, freeSlot, probeSlot)
  end
  return identified
end

------------------------------------------------------------------------------
-- Discovery
------------------------------------------------------------------------------

-- Returns entries (sorted, stable order) and a list of problems.
function pairing.discover(cfg, log)
  log = log or function() end
  local entries, problems = {}, {}
  local freeAdapters = adapters()
  local transposerList = transposers()
  log("info", string.format("pairing sees %d transposer%s and %d reactor adapter%s", #transposerList,
    #transposerList == 1 and "" or "s", #freeAdapters, #freeAdapters == 1 and "" or "s"))
  if #transposerList == 0 and #freeAdapters == 0 then
    -- Nothing at all: usually the server is not connected to the reactors' cable.
    local seen = {}
    for _, componentType in component.list() do seen[componentType] = true end
    local names = {}
    for componentType in pairs(seen) do names[#names + 1] = componentType end
    table.sort(names)
    problems[#problems + 1] = "no transposer and no reactor adapter visible (rack side not connected to the "
      .. "reactor cable?). Components seen: " .. table.concat(names, ", ")
  end
  for _, transposerAddress in ipairs(transposerList) do
    local transposer = component.proxy(transposerAddress)
    local reactorSides, storageSides = {}, {}
    local sideNotes = {}
    for side = 0, 5 do
      local size = inventory.size(transposer, side)
      if size and size > 0 then
        sideNotes[#sideNotes + 1] = string.format("%s %s (%d slots)", config.SIDE_LABEL[side],
          tostring(inventory.name(transposer, side)), size)
        if isReactorSide(transposer, side, size) then
          reactorSides[#reactorSides + 1] = side
        else
          storageSides[#storageSides + 1] = side
        end
      end
    end
    if #reactorSides == 0 then
      problems[#problems + 1] = string.format("transposer %s has no %d-slot reactor next to it; it sees: %s",
        util.shortAddr(transposerAddress), design.SLOT_COUNT,
        #sideNotes > 0 and table.concat(sideNotes, ", ") or "no inventory")
    elseif #storageSides == 0 then
      problems[#problems + 1] = string.format("transposer %s touches a reactor but no interface or chest",
        util.shortAddr(transposerAddress))
    end
    for _, reactorSide in ipairs(reactorSides) do
      local label = util.shortAddr(transposerAddress) .. " side " .. config.SIDE_LABEL[reactorSide]
      local roles, roleProblem = guessRoles(transposer, storageSides, cfg)
      local stacks = inventory.read(transposer, reactorSide)
      local adapterAddress
      if stacks and roles then
        local matched, bestMatches = matchByContents(stacks, freeAdapters)
        adapterAddress = matched
        if not adapterAddress then
          local pool = #bestMatches > 0 and bestMatches or freeAdapters
          if #pool == 1 and next(stacks) == nil then
            adapterAddress = pool[1]
          elseif #pool > 0 then
            log("info", label .. ": identical reactors, identifying by moving one rod")
            local shared = roles.rods == roles.coolantOut
            adapterAddress = identifyByProbe(transposer, reactorSide, roles.rods, stacks, pool,
              shared and cfg.worker.interfaceSlots.dump or nil)
          end
        end
      end
      if not roles then
        problems[#problems + 1] = label .. ": " .. roleProblem
      elseif not adapterAddress then
        problems[#problems + 1] = label .. ": no adapter found for this reactor"
      else
        for position, candidate in ipairs(freeAdapters) do
          if candidate == adapterAddress then
            table.remove(freeAdapters, position)
            break
          end
        end
        entries[#entries + 1] = {
          transposer = transposerAddress, adapter = adapterAddress,
          sides = { reactor = reactorSide, rods = roles.rods, coolantIn = roles.coolantIn, coolantOut = roles.coolantOut },
        }
        if roles.rods == roles.coolantOut then
          log("info", string.format("%s paired with adapter %s (interface %s)", label,
            util.shortAddr(adapterAddress), config.SIDE_LABEL[roles.rods]))
        else
          log("info", string.format("%s paired with adapter %s (rods %s, fresh %s, hot %s)", label,
            util.shortAddr(adapterAddress), config.SIDE_LABEL[roles.rods], config.SIDE_LABEL[roles.coolantIn],
            config.SIDE_LABEL[roles.coolantOut]))
        end
      end
    end
  end
  for _, address in ipairs(freeAdapters) do
    problems[#problems + 1] = "adapter " .. util.shortAddr(address) .. " touches a reactor with no transposer"
  end
  table.sort(entries, function(first, second)
    if first.transposer ~= second.transposer then return first.transposer < second.transposer end
    return first.sides.reactor < second.sides.reactor
  end)
  return entries, problems
end

return pairing
