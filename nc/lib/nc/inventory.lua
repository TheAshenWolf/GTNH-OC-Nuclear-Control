-- Transposer / inventory helpers. Every component call is wrapped in pcall so a
-- missing block never crashes the controller.
local inventory = {}

local function isStack(stack)
  return type(stack) == "table" and stack.name ~= nil and (stack.size == nil or stack.size > 0)
end
inventory.isStack = isStack

-- Reads every slot of the inventory on `side`. `knownSize` skips the size query.
-- Returns stacks (slot -> stack, empty slots are nil) and the inventory size,
-- or nil + error message.
function inventory.read(transposer, side, knownSize)
  local sizeOk, size = true, knownSize
  if not size then sizeOk, size = pcall(transposer.getInventorySize, side) end
  if not sizeOk or type(size) ~= "number" or size <= 0 then
    return nil, sizeOk and "no inventory" or tostring(size)
  end
  local stacks = {}
  local callOk, stackArray, err = pcall(transposer.getAllStacks, side)
  if not callOk or not stackArray then
    return nil, tostring(callOk and err or stackArray)
  end

  -- `stackArray` is OC userdata; getAll() is reached through its metatable.
  -- getAll() is 0-based in OC; only trust the base when it can be proven,
  -- an off-by-one here would move the wrong reactor slot.
  local allOk, all = pcall(function() return stackArray.getAll() end)
  local base
  if allOk and type(all) == "table" then
    if all[0] ~= nil then base = 0 elseif all[size] ~= nil then base = 1 end
  end
  if base then
    for slot = 1, size do
      local stack = all[slot - 1 + base]
      if isStack(stack) then stacks[slot] = stack end
    end
    return stacks, size
  end

  -- Iterator form: empty slots come back as empty tables, nil means the end.
  local slotsRead = 0
  local iterateOk = pcall(function()
    stackArray.reset()
    while slotsRead < size do
      local stack = stackArray()
      if stack == nil then break end
      slotsRead = slotsRead + 1
      if isStack(stack) then stacks[slotsRead] = stack end
    end
  end)
  if iterateOk and slotsRead == size then return stacks, size end

  -- Slowest path: one call per slot. Any error means "unknown", never "empty".
  stacks = {}
  for slot = 1, size do
    local slotOk, stack = pcall(transposer.getStackInSlot, side, slot)
    if not slotOk then return nil, tostring(stack) end
    if isStack(stack) then stacks[slot] = stack end
  end
  return stacks, size
end

function inventory.name(transposer, side)
  local ok, name = pcall(transposer.getInventoryName, side)
  if ok then return name end
  return nil
end

function inventory.size(transposer, side)
  local ok, size = pcall(transposer.getInventorySize, side)
  if ok and type(size) == "number" then return size end
  return nil
end

-- Fraction of the item's durability used up (0 = new, 1 = gone). nil when the item has none.
function inventory.wear(stack)
  if not stack or not stack.maxDamage or stack.maxDamage <= 0 then return nil end
  return math.max(0, math.min(1, (stack.damage or 0) / stack.maxDamage))
end

function inventory.health(stack)
  local wear = inventory.wear(stack)
  return wear and (1 - wear) or nil
end

function inventory.freeSlots(stacks, size)
  local free = {}
  for slot = 1, size do
    if stacks[slot] == nil then free[#free + 1] = slot end
  end
  return free
end

function inventory.countFree(stacks, size)
  local freeCount = 0
  for slot = 1, size do
    if stacks[slot] == nil then freeCount = freeCount + 1 end
  end
  return freeCount
end

-- Lowercased "label|name" used for substring classification.
function inventory.text(stack)
  if not stack then return "" end
  return ((stack.label or "") .. "|" .. (stack.name or "")):lower()
end

function inventory.matchesAny(stack, patterns)
  local text = inventory.text(stack)
  for _, pattern in ipairs(patterns or {}) do
    if text:find(pattern, 1, true) then return true end
  end
  return false
end

-- Same item type as a layout slot definition.
function inventory.sameItem(stack, expected)
  if not stack or not expected then return false end
  if stack.name ~= expected.name then return false end
  -- Metadata based items (no durability) must also match the damage value.
  if expected.meta ~= nil and (stack.damage or 0) ~= expected.meta then return false end
  return true
end

function inventory.hasSwap(transposer)
  return type(transposer) == "table" and transposer.swap ~= nil
end

-- Moves up to `count` items. Returns the number actually moved.
function inventory.move(transposer, fromSide, toSide, count, fromSlot, toSlot)
  local ok, moved
  if toSlot then
    ok, moved = pcall(transposer.transferItem, fromSide, toSide, count or 1, fromSlot, toSlot)
  else
    ok, moved = pcall(transposer.transferItem, fromSide, toSide, count or 1, fromSlot)
  end
  if not ok or type(moved) ~= "number" then return 0, (not ok) and tostring(moved) or nil end
  return moved
end

function inventory.swap(transposer, sideA, sideB, slotA, slotB)
  local ok, result = pcall(transposer.swap, sideA, sideB, slotA, slotB, true)
  return ok and result == true, (not ok) and tostring(result) or nil
end

return inventory
