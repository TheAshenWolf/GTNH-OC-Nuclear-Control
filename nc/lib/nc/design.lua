-- The one reactor layout this program runs, plus the fuel/coolant designs it accepts.
-- Layout and design numbers come from the GTNH wiki "Vacuum Reactor" page (designs 1-5, 7, 8).
-- Every reactor must match GRID exactly; anything else is a layout fault, never "fixed" automatically.
local inventory = require("nc.inventory")

local design = {}

-- R = fuel rod, C = coolant cell. Row 1 is the top row of the reactor GUI.
-- Transposer slot = (row - 1) * 9 + column.
design.GRID = {
  "CRRRCRRCR",
  "RRCRRRRCR",
  "CRRRRCRRR",
  "RRRCRRRRC",
  "RCRRRRCRR",
  "RCRRCRRRC",
}
design.COLUMNS = 9
design.SLOT_COUNT = 54

design.slotRole = {}
design.rodSlots = {}
design.cellSlots = {}
for rowNumber, row in ipairs(design.GRID) do
  for column = 1, design.COLUMNS do
    local slot = (rowNumber - 1) * design.COLUMNS + column
    if row:sub(column, column) == "R" then
      design.slotRole[slot] = "rod"
      design.rodSlots[#design.rodSlots + 1] = slot
    else
      design.slotRole[slot] = "cell"
      design.cellSlots[#design.cellSlots + 1] = slot
    end
  end
end

-- Rod and cell types, recognised by lowercase substrings of "label|registry name".
-- Order matters: the first match wins, so the more specific names come first.
-- If an item is not recognised in-game, run nc-inspect and adjust the patterns here.
design.ROD_TYPES = {
  { id = "core",        name = "The Core",          match = { "the core" } },
  { id = "exuranium",   name = "Ex Uranium (Quad)", match = { "ex uranium", "excited uranium", "exuranium" }, quad = true },
  { id = "hdplutonium", name = "HD Plutonium (Quad)", match = { "plutonium" }, quad = true },
  { id = "mox",         name = "MOX (Quad)",        match = { "mox" }, quad = true },
  { id = "thorium",     name = "Thorium (Quad)",    match = { "thorium" }, quad = true },
  { id = "uranium",     name = "Uranium (Quad)",    match = { "uranium" }, quad = true },
}

design.CELL_TYPES = {
  { id = "neutronium", name = "Neutronium Heat Capacitor (1G)", match = { "neutronium" } },
  { id = "sp1080k",    name = "Sp Coolant Cell (1080k)",        match = { "1080k" } },
  { id = "sp540k",     name = "Sp Coolant Cell (540k)",         match = { "540k" } },
  { id = "he360k",     name = "He Coolant Cell (360k)",         match = { "360k" } },
}

-- heat = "hot":  the hull is preheated (~99 %) and must never rise.
-- heat = "cold": the hull must stay near 0 %.
-- cellLife / rodLife in seconds at full power, eu in EU/t, all from the wiki.
design.DESIGNS = {
  { id = "thorium",   name = "Thorium",          rod = "thorium",     cell = "he360k",     heat = "cold", cellLife = 1770,  rodLife = 50000,  eu = 8720 },
  { id = "uranium",   name = "Uranium",          rod = "uranium",     cell = "he360k",     heat = "cold", cellLife = 442,   rodLife = 20000,  eu = 43600 },
  { id = "mox",       name = "MOX",              rod = "mox",         cell = "he360k",     heat = "hot",  cellLife = 442,   rodLife = 10000,  eu = 107910 },
  { id = "hdpu",      name = "HD Plutonium",     rod = "hdplutonium", cell = "sp540k",     heat = "hot",  cellLife = 664,   rodLife = 70000,  eu = 302148 },
  -- Same heat as MOX, so 360k cells last as long as in MOX: 664 s * 360k / 540k.
  { id = "hdpu360",   name = "HD Plutonium (360k)", rod = "hdplutonium", cell = "he360k",  heat = "hot",  cellLife = 443,   rodLife = 70000,  eu = 302148 },
  { id = "exu",       name = "Excited Uranium",  rod = "exuranium",   cell = "sp1080k",    heat = "cold", cellLife = 83,    rodLife = 6000,   eu = 1046400 },
  { id = "core",      name = "The Core",         rod = "core",        cell = "sp1080k",    heat = "cold", cellLife = 15,    rodLife = 100000, eu = 4979200 },
  { id = "coreNeut",  name = "The Core (Neut.)", rod = "core",        cell = "neutronium", heat = "cold", cellLife = 13734, rodLife = 100000, eu = 4979200 },
}

local DEPLETED_PATTERNS = { "depleted" }

local function firstMatch(types, stack)
  local text = inventory.text(stack)
  for _, itemType in ipairs(types) do
    for _, pattern in ipairs(itemType.match) do
      if text:find(pattern, 1, true) and (not itemType.quad or text:find("quad", 1, true)) then
        return itemType
      end
    end
  end
  return nil
end

function design.isDepleted(stack)
  return stack ~= nil and inventory.matchesAny(stack, DEPLETED_PATTERNS)
end

-- Fresh (not depleted) fuel rod type, or nil.
function design.rodType(stack)
  if not stack or design.isDepleted(stack) then return nil end
  return firstMatch(design.ROD_TYPES, stack)
end

-- Fuel type of a depleted rod ("Depleted MOX Fuel Rod (Quad)" -> mox), or nil.
function design.depletedRodType(stack)
  if not stack or not design.isDepleted(stack) then return nil end
  return firstMatch(design.ROD_TYPES, stack)
end

function design.cellType(stack)
  if not stack then return nil end
  return firstMatch(design.CELL_TYPES, stack)
end

function design.find(rodTypeId, cellTypeId)
  for _, entry in ipairs(design.DESIGNS) do
    if entry.rod == rodTypeId and entry.cell == cellTypeId then return entry end
  end
  return nil
end

-- Remaining durability of an item, 1 = new, 0 = gone. nil when it has none.
function design.durability(stack)
  local wear = inventory.wear(stack)
  return wear and (1 - wear) or nil
end

local function describe(stack)
  return string.format("%s (%s)", tostring(stack.label), tostring(stack.name))
end

-- Checks reactor contents against GRID and works out the design.
-- When the reactor holds no fresh rod or no cell to identify (e.g. every rod depleted at
-- once), the type comes from depleted rods, then `fallbackStacks` (rods inventory,
-- fresh-coolant inventory), then `knownDesign` (what this reactor ran before).
-- Returns a report:
--   problems       list of strings; non-empty means a layout fault
--   design         design entry or nil
--   emptyRodSlots, depletedRodSlots, emptyCellSlots
function design.check(stacks, size, fallbackStacks, knownDesign)
  local report = { problems = {}, emptyRodSlots = {}, depletedRodSlots = {}, emptyCellSlots = {} }
  if size ~= design.SLOT_COUNT then
    report.problems[#report.problems + 1] = string.format("reactor has %s slots, needs 54 (6 chambers)", tostring(size))
    return report
  end
  local rodTypesSeen, cellTypesSeen = {}, {}
  local rodTypeId, cellTypeId
  for slot = 1, design.SLOT_COUNT do
    local stack = stacks[slot]
    local role = design.slotRole[slot]
    if role == "rod" then
      if not stack then
        report.emptyRodSlots[#report.emptyRodSlots + 1] = slot
      elseif design.isDepleted(stack) then
        report.depletedRodSlots[#report.depletedRodSlots + 1] = slot
      else
        local rodType = design.rodType(stack)
        if rodType then
          if not rodTypesSeen[rodType.id] then
            rodTypesSeen[rodType.id] = true
            rodTypeId = rodTypeId or rodType.id
          end
        else
          report.problems[#report.problems + 1] = string.format("slot %d (rod): unknown item %s", slot, describe(stack))
        end
      end
    else
      if not stack then
        report.emptyCellSlots[#report.emptyCellSlots + 1] = slot
      else
        local cellType = design.cellType(stack)
        if cellType then
          if not cellTypesSeen[cellType.id] then
            cellTypesSeen[cellType.id] = true
            cellTypeId = cellTypeId or cellType.id
          end
        else
          report.problems[#report.problems + 1] = string.format("slot %d (cell): unknown item %s", slot, describe(stack))
        end
      end
    end
  end
  local function countKeys(map)
    local count = 0
    for _ in pairs(map) do count = count + 1 end
    return count
  end
  if countKeys(rodTypesSeen) > 1 then report.problems[#report.problems + 1] = "mixed fuel rods" end
  if countKeys(cellTypesSeen) > 1 then report.problems[#report.problems + 1] = "mixed coolant cells" end
  if #report.problems > 0 then return report end

  -- Nothing fresh inside the reactor: depleted rods still tell the fuel type.
  if not rodTypeId then
    for _, slot in ipairs(report.depletedRodSlots) do
      local rodType = design.depletedRodType(stacks[slot])
      if rodType then
        rodTypeId = rodType.id
        break
      end
    end
  end
  -- Then the input inventories.
  for _, extra in ipairs(fallbackStacks or {}) do
    for _, stack in pairs(extra) do
      if not rodTypeId then
        local rodType = design.rodType(stack)
        rodTypeId = rodType and rodType.id
      end
      if not cellTypeId then
        local cellType = design.cellType(stack)
        cellTypeId = cellType and cellType.id
      end
    end
  end
  if knownDesign then
    rodTypeId = rodTypeId or knownDesign.rod
    cellTypeId = cellTypeId or knownDesign.cell
  end
  if not rodTypeId or not cellTypeId then
    report.problems[#report.problems + 1] = "cannot tell the design: no fuel rod or coolant cell found"
    return report
  end
  report.design = design.find(rodTypeId, cellTypeId)
  if not report.design then
    report.problems[#report.problems + 1] = string.format("no known design uses %s rods with %s cells", rodTypeId, cellTypeId)
  end
  return report
end

return design
