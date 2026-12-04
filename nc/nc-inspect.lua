-- Shows what a worker sees, without changing anything:
-- every transposer side, each reactor as a 9x6 grid compared with the expected layout,
-- the item names and durabilities, and the detected design.
-- Run it on a worker (through a terminal server) after the first boot, or whenever an item
-- is not recognised. The same text is written to inspect.txt next to the program.
local dir = (debug.getinfo(1, "S").source:match("^@(.*/)") or "/home/nc/")
package.path = dir .. "lib/?.lua;" .. package.path

local component = require("component")
local config = require("nc.config")
local inventory = require("nc.inventory")
local design = require("nc.design")
local cfg = config.load(dir)

local lines = {}
local function say(format, ...)
  local line = string.format(format, ...)
  print(line)
  lines[#lines + 1] = line
end

local function durabilityText(stack)
  local durability = design.durability(stack)
  return durability and string.format("%.1f%%", durability * 100) or "no durability"
end

-- One letter per slot: R fresh rod, D depleted rod, C cell, - empty, ? unknown item.
local function slotCode(stack)
  if not stack then return "-" end
  if design.isDepleted(stack) then return "D" end
  if design.rodType(stack) then return "R" end
  if design.cellType(stack) then return "C" end
  return "?"
end

local function inspectReactor(stacks, size, extra)
  say("    layout (expected | found):")
  for rowNumber, expectedRow in ipairs(design.GRID) do
    local found = {}
    for column = 1, design.COLUMNS do
      found[#found + 1] = slotCode(stacks[(rowNumber - 1) * design.COLUMNS + column])
    end
    say("      %s | %s", expectedRow, table.concat(found))
  end
  local items = {}
  for slot = 1, size do
    local stack = stacks[slot]
    if stack then
      local key = tostring(stack.label) .. " | " .. tostring(stack.name)
      items[key] = items[key] or { count = 0, example = stack, slot = slot }
      items[key].count = items[key].count + 1
    end
  end
  say("    items:")
  for key, item in pairs(items) do
    say("      %2dx %s  (e.g. slot %d: %s)", item.count, key, item.slot, durabilityText(item.example))
  end
  local report = design.check(stacks, size, extra)
  if report.design then
    say("    design: %s (%s heat, cell life %ds)", report.design.name, report.design.heat, report.design.cellLife)
  end
  for _, problem in ipairs(report.problems) do say("    PROBLEM: %s", problem) end
  if #report.emptyCellSlots > 0 then
    say("    empty cell slots: %s (a running reactor would stop and refill them)", table.concat(report.emptyCellSlots, ","))
  end
  if #report.emptyRodSlots + #report.depletedRodSlots > 0 then
    say("    rod slots to fill: %d empty, %d depleted", #report.emptyRodSlots, #report.depletedRodSlots)
  end
  if #report.problems == 0 then say("    layout OK") end
end

say("Nuclear Control inspect %s", config.VERSION)
local transposerCount = 0
for address in component.list("transposer", true) do
  transposerCount = transposerCount + 1
  local transposer = component.proxy(address)
  say("")
  say("Transposer %s  swap: %s", address, inventory.hasSwap(transposer) and "yes" or "NO (needs GTNH 2.9+)")
  local reactorSides, storage, storageSides = {}, {}, {}
  for side = 0, 5 do
    local size = inventory.size(transposer, side)
    if size and size > 0 then
      local stacks = inventory.read(transposer, side, size) or {}
      local name = inventory.name(transposer, side) or "?"
      say("  side %-5s %-30s %3d slots", config.SIDE_LABEL[side], name, size)
      if size == design.SLOT_COUNT and name:lower():find("reactor", 1, true) then
        reactorSides[#reactorSides + 1] = { side = side, stacks = stacks, size = size }
      else
        storage[#storage + 1] = stacks
        local rods, cells, other = 0, 0, 0
        for _, stack in pairs(stacks) do
          if design.isDepleted(stack) or design.rodType(stack) then rods = rods + (stack.size or 1)
          elseif design.cellType(stack) then cells = cells + (stack.size or 1)
          else other = other + (stack.size or 1) end
        end
        say("    rods %d, cells %d, other %d", rods, cells, other)
        storageSides[#storageSides + 1] = { side = side, size = size }
      end
    end
  end
  -- One inventory = an ME interface: show every slot next to the role it has.
  if #reactorSides > 0 and #storage == 1 then
    local roleOf = {}
    for role, slots in pairs(cfg.worker.interfaceSlots) do
      for _, slot in ipairs(slots) do roleOf[slot] = role end
    end
    local interface = storageSides[1]
    say("  side %s is used as an ME interface:", config.SIDE_LABEL[interface.side])
    for slot = 1, interface.size do
      local stack = storage[1][slot]
      local content = stack and string.format("%dx %s (%s)", stack.size or 1, tostring(stack.label), durabilityText(stack))
        or "empty"
      say("    slot %d  %-10s %s", slot, roleOf[slot] or "unused", content)
    end
  end
  for _, reactorSide in ipairs(reactorSides) do
    say("  reactor on side %s:", config.SIDE_LABEL[reactorSide.side])
    inspectReactor(reactorSide.stacks, reactorSide.size, storage)
  end
end
if transposerCount == 0 then say("No transposer connected.") end

say("")
say("Reactor adapters:")
for _, componentType in ipairs({ "reactor_chamber", "reactor", "reactor_redstone_port" }) do
  for address in component.list(componentType, true) do
    local proxy = component.proxy(address)
    local heatOk, heat = pcall(proxy.getHeat)
    local maxOk, maxHeat = pcall(proxy.getMaxHeat)
    local activeOk, active = pcall(proxy.producesEnergy)
    say("  %s %-16s heat %s / %s  running %s", address:sub(1, 8), componentType,
      heatOk and tostring(heat) or "?", maxOk and tostring(maxHeat) or "?", activeOk and tostring(active) or "?")
    -- Slot mapping check: top-left slot through the adapter, getSlotInfo(0, 0).
    local infoOk, info = pcall(proxy.getSlotInfo, 0, 0)
    local item = infoOk and type(info) == "table" and (info.item or info) or nil
    say("    getSlotInfo(0,0): %s", item and item.name and (tostring(item.label) .. " | " .. item.name) or "empty")
  end
end

local file = io.open(dir .. "inspect.txt", "w")
if file then
  file:write(table.concat(lines, "\n"), "\n")
  file:close()
  print("Written to " .. dir .. "inspect.txt")
end
