local graphics  = require('graphics')
local config    = require('config')
local events    = require('events')
local component = require('component')
local term      = require('term')
local lsc       = component.gt_machine
local last      = 0
local glasses   = {}

-- Initialization
term.clear()
graphics.fox()

for address in component.list('glasses') do
	table.insert(glasses, component.proxy(component.get(address)))
end

-- Configure Graphics
local l = config.length
local h  = config.height
local b1 = config.borderBottom
local b2 = config.borderTop
local y  = config.resolution[2] / config.GUIscale - (config.offsetY or 0)

if not config.fullscreen then
  y = y - graphics.calcOffset(config.GUIscale)
end

-- ===== Horizontal placement / mirroring =====
-- All shapes below are described in "layout" x coordinates, where 0 is the
-- bar's outer edge (left edge normally). hudX() turns a layout x into a real
-- screen x: shifted by offsetX, and reflected across the screen when mirrored.
local isMirrored        = config.mirror == true                       -- boolean
local horizontalOffset  = config.offsetX or 0                         -- number, GUI-scaled px
local screenWidthScaled = config.resolution[1] / config.GUIscale      -- number, GUI-scaled px

local function hudX(layoutX)
  if isMirrored then
    return screenWidthScaled - horizontalOffset - layoutX
  end
  return horizontalOffset + layoutX
end

-- Reflecting a quad reverses its vertex winding. Feeding the vertices in the
-- order 2,1,4,3 restores the original winding, so the quad renders the same
-- way even if the renderer culls back faces.
local function drawQuad(glass, vertex1, vertex2, vertex3, vertex4, color)
  local orderedVertices
  if isMirrored then
    orderedVertices = {vertex2, vertex1, vertex4, vertex3}
  else
    orderedVertices = {vertex1, vertex2, vertex3, vertex4}
  end
  local screenVertices = {}
  for slot = 1, 4 do
    screenVertices[slot] = {hudX(orderedVertices[slot][1]), orderedVertices[slot][2]}
  end
  return graphics.quad(glass, screenVertices[1], screenVertices[2], screenVertices[3], screenVertices[4], color)
end

-- Energy bar: layout vertices 2 and 3 are the moving (fill) edge.
-- With the 2,1,4,3 order above they end up in quad slots 1 and 4 when mirrored.
local energyBarTopSlot    = isMirrored and 1 or 2
local energyBarBottomSlot = isMirrored and 4 or 3

-- Text labels are always positioned by their left edge.
--
-- Labels that are LEFT-aligned in the normal layout (current EU, maintenance)
-- become right-aligned when mirrored, so their width has to be estimated:
-- about 2 * fontSize px per character. Minecraft's font is variable-width
-- ('.' and ' ' are narrow), so the estimate is a bit generous; the label ends
-- up slightly further from the edge it is aligned to, never overlapping it.
local function positionLeftAlignedText(label, layoutLeftX, topY, labelFontSize)
  if isMirrored then
    local estimatedTextWidth = 2 * labelFontSize * #label.getText()
    label.setPosition(hudX(layoutLeftX + estimatedTextWidth), topY)
  else
    label.setPosition(hudX(layoutLeftX), topY)
  end
end

-- Labels that are RIGHT-aligned in the normal layout (percent, max EU) become
-- left-aligned when mirrored: their left edge goes exactly on the mirrored
-- anchor, so no width estimate is involved. The normal layout keeps the
-- original script's own left-edge formula (normalLayoutLeftX).
local function positionRightAlignedText(label, normalLayoutLeftX, layoutRightAnchorX, topY)
  if isMirrored then
    label.setPosition(hudX(layoutRightAnchorX), topY)
  else
    label.setPosition(hudX(normalLayoutLeftX), topY)
  end
end

local smallFontSize = config.fontSize / 1.3
local percentTextY  = y-b1-h/1.8-config.fontSize
local valueTextY    = y-b1-h/2-config.fontSize
local issueTextY    = y-b1-b2-h-3*config.fontSize

-- Middle of the slanted bar at mid-height (top edge runs from b2+2.25h to
-- b2+2.25h+l, bottom edge from b2+3.25h to b2+3.25h+l).
local barCenterLayoutX = b2 + 2.75*h + l/2
local showNetRate      = config.showNetRate ~= false   -- on unless explicitly disabled

-- ===== LSC sensor lines =====
-- Computronics' getSensorInformation() returns GregTech's raw, untranslated
-- lines: a translation key followed by arguments, separated by two backslashes,
-- e.g. "kekztech.infodata.lapotronic_super_capacitor.avg_eu_in.sec\\1,234,567\\5".
-- Lines are looked up by key, so the line order can change without breaking this.
local sensorArgumentSeparator = '\\\\'   -- two backslash characters

local function findSensorLine(sensorLines, keySuffix)
  for _, line in ipairs(sensorLines) do
    local separatorStart = string.find(line, sensorArgumentSeparator, 1, true)
    local key = separatorStart and string.sub(line, 1, separatorStart - 1) or line
    if string.sub(key, -#keySuffix) == keySuffix then
      return line, separatorStart
    end
  end
  return nil, nil
end

-- Returns the first argument of the line as a number, or nil if not found.
-- Numbers are formatted with the server's locale ("1,234,567" / "1.234.567"),
-- so every non-digit is stripped. These values are never negative.
local function readSensorNumber(sensorLines, keySuffix)
  local line, separatorStart = findSensorLine(sensorLines, keySuffix)
  if not line or not separatorStart then
    return nil
  end
  local argumentsText = string.sub(line, separatorStart + #sensorArgumentSeparator)
  local nextSeparatorStart = string.find(argumentsText, sensorArgumentSeparator, 1, true)
  local firstArgument = nextSeparatorStart and string.sub(argumentsText, 1, nextSeparatorStart - 1) or argumentsText
  return tonumber((string.gsub(firstArgument, '%D', '')))
end

-- Net EU/t the same way the LSC computes its own "time to full/empty":
-- 5-second average input - 5-second average output - passive loss.
local function readNetEUPerTick(sensorLines)
  local averageInput  = readSensorNumber(sensorLines, '.avg_eu_in.sec')
  local averageOutput = readSensorNumber(sensorLines, '.avg_eu_out.sec')
  local passiveLoss   = readSensorNumber(sensorLines, '.passive_loss')
  if not averageInput or not averageOutput or not passiveLoss then
    return nil
  end
  return averageInput - averageOutput - passiveLoss
end

local function formatNetEUPerTick(netEUPerTick)
  if netEUPerTick == nil then
    return '? EU/t'
  end
  local sign = netEUPerTick > 0 and '+' or (netEUPerTick < 0 and '-' or '')
  local magnitude = math.abs(netEUPerTick)
  local magnitudeText
  if magnitude < 1000 then
    magnitudeText = string.format('%d', magnitude)
  else
    magnitudeText = graphics.metricParser(magnitude)
  end
  return sign .. magnitudeText .. ' EU/t'
end

-- Pixel width of a label in the default Minecraft font (advance width per
-- character at scale 1, including the 1px gap; most glyphs are 6).
-- graphics.text() scales labels by fontSize/3.
local narrowGlyphAdvance = {['.']=2, [',']=2, [' ']=4, ['<']=5, ['>']=5, ['t']=4, ['i']=2, ['l']=3, ['I']=4}
local function estimateLabelWidth(text, labelFontSize)
  if #text == 0 then
    return 0
  end
  local advanceTotal = 0
  for characterIndex = 1, #text do
    advanceTotal = advanceTotal + (narrowGlyphAdvance[string.sub(text, characterIndex, characterIndex)] or 6)
  end
  return (advanceTotal - 1) * labelFontSize / 3
end

-- Centered text stays centered when mirrored, so only the center point moves.
local function positionCenteredText(label, layoutCenterX, topY, labelFontSize)
  local labelWidth = estimateLabelWidth(label.getText(), labelFontSize)
  label.setPosition(hudX(layoutCenterX) - labelWidth/2, topY)
end

for i=1, #glasses do
  glasses[i].removeAll()

  -- Draw Static Shapes
  drawQuad(glasses[i], {0, y-b1}, {3.5*h+l+b2+1, y-b1}, {2.5*h+l+1, y-b1-h-b2}, {0, y-b1-h-b2}, config.borderColor)
  drawQuad(glasses[i], {0, y}, {3.5*h+l+b2+1, y}, {3.5*h+l+b2+1, y-b1}, {0, y-b1}, config.borderColor)
  drawQuad(glasses[i], {3.5*h, y-b1}, {3.5*h+l, y-b1}, {2.5*h+l, y-b1-h}, {2.5*h, y-b1-h}, config.secondaryColor)

  -- Draw Energy Bar
  glasses[i].energyBar = drawQuad(glasses[i], {b2+3.25*h, y-b1}, {b2+3.25*h, y-b1}, {b2+2.25*h, y-b1-h}, {b2+2.25*h, y-b1-h}, config.primaryColor)
  glasses[i].textPercent = graphics.text(glasses[i], 'X.X%', {hudX(0.5*h), percentTextY}, config.fontSize, config.primaryColor)

  -- Draw Optional Values
  glasses[i].textCurr = graphics.text(glasses[i], '', {hudX(b2+3.25*h+1), valueTextY}, smallFontSize, config.textColor)
  glasses[i].textMax = graphics.text(glasses[i], '', {hudX(-2.25*h+l), valueTextY}, smallFontSize, config.textColor)
  glasses[i].textMaintenance = graphics.text(glasses[i], '', {hudX(b2), issueTextY}, config.fontSize, config.issueColor)
  glasses[i].textNet = graphics.text(glasses[i], '', {hudX(barCenterLayoutX), valueTextY}, smallFontSize, config.netTextColor or config.textColor)
end

-- Stand Ready for Exit Command
events.hookEvents()

-- ===== MAIN LOOP =====
while true do

  -- Retrieve LSC data
  scan = lsc.getSensorInformation()

  if config.wirelessMode then
    power = scan[23]:gsub('%D', '')
    power = tonumber(power)
    capacity = config.wirelessMax
  else
    power = lsc.getEUStored()
    capacity = lsc.getEUMaxStored()
  end

  local percentage = math.min(power / capacity, 1)

  -- Adjust Values
  if config.showCurrentEU then
    if config.metric then
      curr = graphics.metricParser(power)
    else
      curr = graphics.scientificParser(power)
    end
  else
    curr = ''
  end

  if config.showRate then
    rate = graphics.calcRate(percentage, last, config.rateThreshold)
    last = percentage
  else
    rate = ''
  end

  local netText = showNetRate and formatNetEUPerTick(readNetEUPerTick(scan)) or ''

  for i=1, #glasses do

    -- Adjust Energy Bar
    glasses[i].energyBar.setVertex(energyBarTopSlot, hudX(b2+3.25*h+l*percentage), y-b1)
    glasses[i].energyBar.setVertex(energyBarBottomSlot, hudX(b2+2.25*h+l*percentage), y-b1-h)

    -- Percent text is right-aligned against the start of the bar
    if percentage > 0.999 then
      glasses[i].textPercent.setText('100%')
      local percentRightAnchorX = b2+2.1*h
      local percentTextWidth = 2*config.fontSize*(#glasses[i].textPercent.getText())
      positionRightAlignedText(glasses[i].textPercent, percentRightAnchorX-percentTextWidth, percentRightAnchorX, percentTextY)
    else
      glasses[i].textPercent.setText(string.format('%.1f%%', percentage*100))
      local percentRightAnchorX = b2+2*h+2
      local percentTextWidth = 2*config.fontSize*(#glasses[i].textPercent.getText()-1)
      positionRightAlignedText(glasses[i].textPercent, percentRightAnchorX-percentTextWidth, percentRightAnchorX, percentTextY)
    end

    glasses[i].textCurr.setText(curr .. ' ' .. rate)
    positionLeftAlignedText(glasses[i].textCurr, b2+3.25*h+1, valueTextY, smallFontSize)

    -- Max text is right-aligned against the end of the bar
    if config.showMaxEU then
      if config.metric then
        glasses[i].textMax.setText(graphics.metricParser(capacity))
      else
        glasses[i].textMax.setText(graphics.scientificParser(capacity))
      end
      local maxRightAnchorX = 2.25*h+l
      local maxTextWidth = 1.5*config.fontSize*(#glasses[i].textMax.getText()-1)
      positionRightAlignedText(glasses[i].textMax, maxRightAnchorX-maxTextWidth, maxRightAnchorX, valueTextY)
    end

    -- Net transfer, centered in the bar
    if showNetRate then
      glasses[i].textNet.setText(netText)
      positionCenteredText(glasses[i].textNet, barCenterLayoutX, valueTextY, smallFontSize)
    end

    -- Detect Maintenance Issues
    -- (the original "#scan[17] < 43" length check can't trigger with this GT
    -- version: that line is now a raw key, 45/46 characters for ok/bad)
    if findSensorLine(scan, '.maintenance_status.bad') then
      glasses[i].textMaintenance.setText('Has Problems!')
    else
      glasses[i].textMaintenance.setText('')
    end
    positionLeftAlignedText(glasses[i].textMaintenance, b2, issueTextY, config.fontSize)
  end

  -- Terminal Condition
  if events.needExit() then
    break
  end

  -- Pause
  os.sleep(config.sleep)
end

events.unhookEvents()
for i=1, #glasses do
  glasses[i].removeAll()
end
