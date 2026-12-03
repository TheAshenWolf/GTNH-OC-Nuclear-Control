-- Screen rendering: splash, header with battery bar, reactor cards (16 per page),
-- warnings / events panel and a touch footer.
local component = require("component")
local util = require("nc.util")
local wolf = require("nc.wolf")

local UI = {}
UI.__index = UI

local COLORS = {
  background = 0x0B0E14, panel = 0x151A23, panelHeader = 0x1E2533, track = 0x262E3D,
  text = 0xE6E9EF, dim = 0x7D8799, faint = 0x464F60,
  ok = 0x3DD68C, warn = 0xF5C044, crit = 0xF0525A, hold = 0x58A6FF, info = 0x9AA5B8,
  accent = 0x00D1C1, amber = 0xFFB000, fuel = 0x9BE05A, coolant = 0x35C2F2, dark = 0x05070A,
}
UI.colors = COLORS

local STATUS_COLORS = {
  ok = COLORS.ok, warn = COLORS.warn, crit = COLORS.crit, hold = COLORS.hold, dim = COLORS.dim, info = COLORS.info,
}
-- Left-aligned partial blocks, 1/8 to 7/8 of a cell.
local PARTIAL_BLOCKS = { "▏", "▎", "▍", "▌", "▋", "▊", "▉" }
local HEAT_BANDS = {
  { upTo = 0.40, color = 0x3DD68C }, { upTo = 0.60, color = 0x9BE05A }, { upTo = 0.75, color = 0xF5C044 },
  { upTo = 0.90, color = 0xF7883A }, { upTo = 1.01, color = 0xF0525A },
}
local PREV_BUTTON, NEXT_BUTTON = " ◀ PREV ", " NEXT ▶ "

-- Colour for a fraction of the shutdown limit (0 = cold, 1 = about to trip).
local function heatColor(fractionOfLimit)
  for _, band in ipairs(HEAT_BANDS) do
    if fractionOfLimit < band.upTo then return band.color end
  end
  return HEAT_BANDS[#HEAT_BANDS].color
end

function UI.new(cfg)
  local self = setmetatable({}, UI)
  self.cfg = cfg
  self.gpu = component.gpu
  local gpu = self.gpu
  local maxWidth, maxHeight = gpu.maxResolution()
  gpu.setResolution(maxWidth, maxHeight)
  pcall(gpu.setDepth, gpu.maxDepth())
  self.width, self.height = maxWidth, maxHeight
  self.page = 1
  self.cache = {}
  self.touchAreas = {}
  self.lastFlip = util.now()
  self.blink = false
  if cfg.ui.useBuffer and gpu.allocateBuffer then
    local ok, bufferIndex = pcall(gpu.allocateBuffer, maxWidth, maxHeight)
    if ok and bufferIndex then self.bufferIndex = bufferIndex end
  end
  return self
end

------------------------------------------------------------------------------
-- Drawing primitives (colour state is cached to save GPU calls)
------------------------------------------------------------------------------

function UI:setForeground(color)
  if self.currentForeground ~= color then
    self.gpu.setForeground(color)
    self.currentForeground = color
  end
end

function UI:setBackground(color)
  if self.currentBackground ~= color then
    self.gpu.setBackground(color)
    self.currentBackground = color
  end
end

function UI:text(column, row, text, foreground, background)
  if foreground then self:setForeground(foreground) end
  if background then self:setBackground(background) end
  self.gpu.set(column, row, text)
end

function UI:rect(column, row, width, height, background, fillChar, foreground)
  if width <= 0 or height <= 0 then return end
  self:setBackground(background)
  if foreground then self:setForeground(foreground) end
  self.gpu.fill(column, row, width, height, fillChar or " ")
end

function UI:useBuffer(on)
  if not self.bufferIndex then return end
  self.gpu.setActiveBuffer(on and self.bufferIndex or 0)
  self.currentForeground, self.currentBackground = nil, nil
end

-- Horizontal bar with 1/8 cell precision. `color` is a number or a function(position 0..1).
function UI:bar(column, row, width, fraction, color)
  if width <= 0 then return end
  if fraction == nil then
    self:rect(column, row, width, 1, COLORS.track, "·", COLORS.faint)
    return
  end
  fraction = util.clamp(fraction, 0, 1)
  local exactCells = fraction * width
  local fullCells = math.floor(exactCells)
  local eighths = math.floor((exactCells - fullCells) * 8)
  local colorAt = type(color) == "function" and color or function() return color end
  -- Full cells, drawn as runs of the same colour.
  local runStart = 0
  while runStart < fullCells do
    local runColor = colorAt((runStart + 0.5) / width)
    local runEnd = runStart + 1
    while runEnd < fullCells and colorAt((runEnd + 0.5) / width) == runColor do runEnd = runEnd + 1 end
    self:rect(column + runStart, row, runEnd - runStart, 1, runColor)
    runStart = runEnd
  end
  if fullCells < width then
    self:rect(column + fullCells, row, width - fullCells, 1, COLORS.track)
    if eighths > 0 then
      self:text(column + fullCells, row, PARTIAL_BLOCKS[eighths], colorAt((fullCells + 0.5) / width), COLORS.track)
    end
  end
end

function UI:clear()
  self:rect(1, 1, self.width, self.height, COLORS.background)
end

local function centeredColumn(totalWidth, textWidth)
  return math.max(1, math.floor((totalWidth - textWidth) / 2) + 1)
end

------------------------------------------------------------------------------
-- Splash
------------------------------------------------------------------------------

function UI:splash(version)
  self:useBuffer(false)
  self:clear()
  local art = (self.height >= 40 and self.width >= 60) and wolf.big or wolf.small
  local artRows = #art.lines
  local top = math.max(1, math.floor((self.height - (artRows + 7)) / 2) + 1)
  local left = centeredColumn(self.width, wolf.width(art))
  -- Head row by row, eyes dark until the whole wolf is there.
  local eyeCells = {}
  for lineNumber, line in ipairs(art.lines) do
    local row = top + lineNumber - 1
    self:text(left, row, line, COLORS.text, COLORS.background)
    local eyeMask = art.eyes[lineNumber] or ""
    for maskColumn = 1, #eyeMask do
      if eyeMask:sub(maskColumn, maskColumn) == "e" then
        local glyph = util.sub(line, maskColumn, maskColumn)
        eyeCells[#eyeCells + 1] = { column = left + maskColumn - 1, row = row, glyph = glyph }
        self:text(left + maskColumn - 1, row, glyph, COLORS.faint, COLORS.background)
      end
    end
    os.sleep(0.03)
  end
  os.sleep(0.2)
  for _, eye in ipairs(eyeCells) do self:text(eye.column, eye.row, eye.glyph, COLORS.amber, COLORS.background) end

  local titleRow = top + artRows + 1
  local title = "N U C L E A R    C O N T R O L"
  self:text(centeredColumn(self.width, #title), titleRow, title, COLORS.accent, COLORS.background)
  local subtitle = "GregTech: New Horizons reactor management  -  v" .. version
  self:text(centeredColumn(self.width, #subtitle), titleRow + 1, subtitle, COLORS.dim, COLORS.background)

  local barWidth = math.min(50, self.width - 4)
  local barColumn = centeredColumn(self.width, barWidth)
  local barRow = titleRow + 3
  local startedAt = util.now()
  local ui = self
  local splash = {}
  function splash.step(statusText, fraction)
    ui:bar(barColumn, barRow, barWidth, fraction, function(position)
      return position < 0.5 and COLORS.accent or COLORS.ok
    end)
    ui:rect(1, barRow + 2, ui.width, 1, COLORS.background)
    local shown = util.sub(statusText or "", 1, ui.width - 2)
    ui:text(centeredColumn(ui.width, util.len(shown)), barRow + 2, shown, COLORS.dim, COLORS.background)
  end
  function splash.finish()
    splash.step("Ready", 1)
    local remaining = ui.cfg.ui.splashSeconds - (util.now() - startedAt)
    if remaining > 0 then os.sleep(remaining) end
    ui.cache = {}
  end
  splash.step("Starting", 0)
  return splash
end

------------------------------------------------------------------------------
-- Screen layout
------------------------------------------------------------------------------

function UI:screenLayout(reactorCount)
  local width, height = self.width, self.height
  local screen = { perPage = self.cfg.ui.perPage, top = 4 }
  if width >= 120 and height >= 40 then
    screen.mode = "cards"
    screen.columns = math.max(1, math.floor(width / 40))
    screen.rows = math.ceil(screen.perPage / screen.columns)
    screen.panelHeight = math.min(12, math.max(5, height - screen.top - 1 - screen.rows * 9))
    screen.cardWidth = math.floor(width / screen.columns)
    screen.cardHeight = math.floor((height - screen.top - screen.panelHeight - 1) / screen.rows)
    if screen.cardHeight < 7 then screen.mode = "compact" end
  else
    screen.mode = "compact"
  end
  if screen.mode == "compact" then
    -- Rows 1-3 header, one line per reactor, at least 5 rows of warnings, footer.
    local rowsForReactors = height - screen.top - 5
    screen.perPage = math.max(1, math.min(screen.perPage, rowsForReactors))
    screen.panelHeight = height - screen.top - screen.perPage
  end
  screen.pages = math.max(1, math.ceil(reactorCount / screen.perPage))
  return screen
end

------------------------------------------------------------------------------
-- Rendering
------------------------------------------------------------------------------

-- Everything a reactor card shows; the card is only redrawn when this changes.
local function reactorSignature(reactor)
  local stats = reactor.stats or {}
  local function fixed(value, digits) return value and string.format("%." .. digits .. "f", value) or "-" end
  local parts = {
    reactor:status(), reactor.id, reactor.name, fixed(reactor.heatPct or 0, 4), fixed(reactor.heatBar or 0, 3),
    tostring(reactor.active), tostring(reactor.holdReason),
    fixed(stats.fuel, 3), fixed(stats.cool, 3), fixed(stats.fuelMin, 2), fixed(stats.coolMin, 2),
    tostring(stats.freshRods), tostring(stats.freshCells), fixed(reactor.eu or 0, 0),
  }
  for flagNumber = 1, math.min(2, #reactor.flags) do parts[#parts + 1] = reactor.flags[flagNumber].text end
  return table.concat(parts, "|")
end

function UI:header(controller)
  local width = self.width
  local totals = controller:totals()
  self:rect(1, 1, width, 1, COLORS.panel)
  local tag = " NUCLEAR CONTROL "
  self:text(1, 1, tag, COLORS.dark, COLORS.accent)
  local column = #tag + 2
  local items = {
    { text = string.format("%d/%d running", totals.running, totals.total),
      color = totals.running > 0 and COLORS.ok or COLORS.dim },
    { text = util.si(totals.eu) .. " EU/t", color = COLORS.text },
    { text = controller:headerNote(), color = COLORS.dim },
  }
  if totals.faults > 0 then
    table.insert(items, 2, { text = totals.faults .. " fault" .. (totals.faults == 1 and "" or "s"), color = COLORS.crit })
  end
  for _, item in ipairs(items) do
    self:text(column, 1, item.text, item.color, COLORS.panel)
    column = column + util.len(item.text)
    self:text(column, 1, "  ·  ", COLORS.faint, COLORS.panel)
    column = column + 5
  end
  local rightText = string.format("cycle %.1fs  %s ", controller.cycleTime, util.clock())
  self:text(width - util.len(rightText) + 1, 1, rightText, COLORS.dim, COLORS.panel)
  self:batteryLine(controller)
end

function UI:batteryLine(controller)
  local width = self.width
  local power = controller.machines.lsc
  power.hold = controller.machines.hold
  local stopAt, resumeAt = self.cfg.coordinator.stopAt, self.cfg.coordinator.resumeAt
  self:rect(1, 2, width, 1, COLORS.background)
  if power.pct then
    local label = " BATTERY "
    self:text(1, 2, label, COLORS.text, COLORS.background)
    local info = " " .. util.pct(power.pct)
    if power.flow then
      info = info .. string.format("  %s%s EU/t", power.flow >= 0 and "+" or "", util.si(power.flow))
    end
    if power.hold then info = info .. "  HOLD" end
    local balancerInfo = controller.balancer.info
    if balancerInfo then
      if balancerInfo.neededEU then
        info = info .. string.format("  need %s EU/t -> %d reactors",
          util.si(balancerInfo.neededEU), balancerInfo.targetCount or 0)
      elseif balancerInfo.note then
        info = info .. "  " .. balancerInfo.note
      end
    end
    local barWidth = math.max(10, width - #label - util.len(info) - 2)
    self:bar(#label + 1, 2, barWidth, power.pct, function(position)
      if position >= stopAt then return COLORS.hold elseif position >= resumeAt then return COLORS.accent end
      return COLORS.ok
    end)
    -- Marker at the stop threshold.
    local markerColumn = #label + 1 + math.floor(stopAt * barWidth)
    if markerColumn <= #label + barWidth then
      self:text(markerColumn, 2, "│", COLORS.text, (power.pct >= stopAt) and COLORS.hold or COLORS.track)
    end
    self:text(#label + barWidth + 2, 2, info, power.hold and COLORS.hold or COLORS.text, COLORS.background)
  else
    self:text(1, 2, " LSC not readable - check the adapter next to the LSC controller", COLORS.warn, COLORS.background)
  end
end

-- Colour for a remaining-life value: normal, warning below warnAt, critical below critAt.
local function lifeColor(value, warnAt, critAt, normalColor)
  if value == nil then return COLORS.dim end
  if value <= critAt then return COLORS.crit elseif value <= warnAt then return COLORS.warn end
  return normalColor
end

function UI:card(left, top, width, height, reactor)
  local status, kind = reactor:status()
  local statusColor = STATUS_COLORS[kind] or COLORS.dim
  local blinkOn = kind == "crit" and self.blink
  local cardWidth = width - 1
  -- Panel and accent strip.
  self:rect(left, top, cardWidth, height - 1, COLORS.panel)
  self:rect(left, top, 1, height - 1, statusColor)
  -- Title strip.
  local titleBackground = blinkOn and COLORS.crit or COLORS.panelHeader
  self:rect(left + 1, top, cardWidth - 1, 1, titleBackground)
  local title = reactor.id .. (reactor.name ~= "" and (" " .. reactor.name) or "")
  local statusText = " " .. status .. " "
  self:text(left + 2, top, "●", blinkOn and COLORS.dark or statusColor, titleBackground)
  self:text(left + 4, top, util.padRight(title, cardWidth - 6 - util.len(statusText)),
    blinkOn and COLORS.dark or COLORS.text, titleBackground)
  self:text(left + cardWidth - util.len(statusText), top, statusText, blinkOn and COLORS.dark or statusColor,
    titleBackground)

  local contentLeft = left + 2
  local contentWidth = cardWidth - 3
  local labelWidth, percentWidth = 5, 7
  local barWidth = contentWidth - labelWidth - percentWidth
  local stats = reactor.stats or {}
  local function barRow(row, label, fraction, barColor, percentText, percentColor)
    self:text(contentLeft, row, util.padRight(label, labelWidth), COLORS.dim, COLORS.panel)
    self:bar(contentLeft + labelWidth, row, barWidth, fraction, barColor)
    self:text(contentLeft + labelWidth + barWidth, row, util.padLeft(percentText, percentWidth),
      percentColor or COLORS.text, COLORS.panel)
  end
  -- The heat bar shows how close the hull is to a trip: empty = fine, full = trips now.
  local heatTowardTrip = reactor.heatBar or 0
  barRow(top + 1, "HEAT", heatTowardTrip, heatColor, reactor.heatText or util.pct(reactor.heatPct or 0),
    heatColor(heatTowardTrip))
  barRow(top + 2, "FUEL", stats.fuel, lifeColor(stats.fuel, 0.25, 0.10, COLORS.fuel),
    stats.fuel and util.pct(stats.fuel) or "n/a", lifeColor(stats.fuel, 0.25, 0.10, COLORS.text))
  local coolant = self.cfg.coolant
  local coolantWarnAt, coolantCritAt = coolant.replaceBelowDurability + 0.05, coolant.emergencyBelowDurability
  barRow(top + 3, "COOL", stats.cool, lifeColor(stats.coolMin, coolantWarnAt, coolantCritAt, COLORS.coolant),
    stats.cool and util.pct(stats.cool) or "n/a", lifeColor(stats.coolMin, coolantWarnAt, coolantCritAt, COLORS.text))

  if height - 1 >= 6 then
    local designName = reactor.layout and reactor.layout.name or "?"
    local details = string.format("%s  min rod %s  cell %s", designName,
      stats.fuelMin and util.pct(stats.fuelMin, 0) or "--", stats.coolMin and util.pct(stats.coolMin, 0) or "--")
    self:text(contentLeft, top + 4, util.padRight(details, contentWidth), COLORS.faint, COLORS.panel)
    local output = (reactor.active and reactor.eu and reactor.eu > 0) and (util.si(reactor.eu) .. " EU/t") or "0 EU/t"
    self:text(contentLeft, top + 5, util.padRight(output, 12), reactor.active and COLORS.amber or COLORS.dim, COLORS.panel)
    local stock = string.format("rods %s  cells %s", tostring(stats.freshRods or "-"), tostring(stats.freshCells or "-"))
    self:text(contentLeft + contentWidth - util.len(stock), top + 5, stock, COLORS.dim, COLORS.panel)
  end
  for messageNumber = 1, math.max(0, height - 7) do
    local flag = reactor.flags[messageNumber]
    local row = top + 5 + messageNumber
    if flag then
      self:text(contentLeft, row, util.padRight(flag.text, contentWidth), STATUS_COLORS[flag.level] or COLORS.dim,
        COLORS.panel)
    elseif messageNumber == 1 then
      local note = reactor.name or ""
      if reactor.holdReason then note = reactor.holdReason:lower() .. " - " .. note end
      self:text(contentLeft, row, util.padRight(note, contentWidth), COLORS.faint, COLORS.panel)
    end
  end
end

function UI:compactRow(left, row, width, reactor)
  local status, kind = reactor:status()
  local statusColor = STATUS_COLORS[kind] or COLORS.dim
  local rowBackground = (row % 2 == 0) and COLORS.panel or COLORS.background
  self:rect(left, row, width, 1, rowBackground)
  local stats = reactor.stats or {}
  local nameWidth, statusWidth, outputWidth = 12, 11, 11
  self:text(left, row, "●", statusColor, rowBackground)
  self:text(left + 2, row, util.padRight(reactor.id .. " " .. reactor.name, nameWidth), COLORS.text, rowBackground)
  self:text(left + 2 + nameWidth, row, util.padRight(status, statusWidth), statusColor, rowBackground)
  local fixedWidth = 2 + nameWidth + statusWidth + 3 * 8 + outputWidth
  local barWidth = util.clamp(math.floor((width - fixedWidth) / 3), 4, 20)
  local column = left + 2 + nameWidth + statusWidth
  local heatTowardTrip = reactor.heatBar or 0
  local gauges = {
    { label = "H", fraction = heatTowardTrip, color = heatColor(heatTowardTrip), text = util.pct(reactor.heatPct or 0, 0) },
    { label = "F", fraction = stats.fuel, color = COLORS.fuel, text = stats.fuel and util.pct(stats.fuel, 0) or "n/a" },
    { label = "C", fraction = stats.cool, color = COLORS.coolant, text = stats.cool and util.pct(stats.cool, 0) or "n/a" },
  }
  for _, gauge in ipairs(gauges) do
    self:text(column, row, gauge.label, COLORS.dim, rowBackground)
    self:bar(column + 2, row, barWidth, gauge.fraction, gauge.color)
    self:text(column + 2 + barWidth, row, util.padLeft(gauge.text, 5) .. " ", COLORS.text, rowBackground)
    column = column + barWidth + 8
  end
  local output = reactor.active and (util.si(reactor.eu or 0) .. " EU/t") or ""
  self:text(column, row, util.padRight(output, outputWidth), COLORS.amber, rowBackground)
  column = column + outputWidth
  local flag = reactor.flags[1]
  if flag and column < left + width - 4 then
    self:text(column, row, util.padRight(flag.text, left + width - column), STATUS_COLORS[flag.level] or COLORS.dim,
      rowBackground)
  end
end

function UI:panel(controller, top, height)
  local width = self.width
  local half = math.floor(width / 2)
  local warningsWidth = (width >= 100) and half or width
  self:rect(1, top, width, height, COLORS.background)
  -- Warnings.
  local warningCount = #controller.warnings
  self:text(2, top, "WARNINGS", warningCount > 0 and COLORS.warn or COLORS.dim, COLORS.background)
  self:text(11, top, warningCount > 0 and ("(" .. warningCount .. ")") or "- all clear", COLORS.dim, COLORS.background)
  for lineNumber = 1, height - 1 do
    local warning = controller.warnings[lineNumber]
    if not warning then break end
    if lineNumber == height - 1 and warningCount > height - 1 then
      self:text(2, top + lineNumber, string.format("... and %d more", warningCount - lineNumber + 1),
        COLORS.dim, COLORS.background)
      break
    end
    local marker = warning.level == "crit" and "!! " or (warning.level == "hold" and "== " or " ! ")
    self:text(2, top + lineNumber, marker, STATUS_COLORS[warning.level] or COLORS.dim, COLORS.background)
    self:text(5, top + lineNumber, util.padRight(warning.line, warningsWidth - 6),
      warning.level == "crit" and COLORS.crit or COLORS.text, COLORS.background)
  end
  if warningsWidth == width then return end
  -- Events.
  local eventsLeft = half + 2
  self:text(eventsLeft, top, "EVENTS", COLORS.dim, COLORS.background)
  for lineNumber = 1, height - 1 do
    local event = controller.events[lineNumber]
    if not event then break end
    self:text(eventsLeft, top + lineNumber, event.clock .. " ", COLORS.faint, COLORS.background)
    self:text(eventsLeft + 6, top + lineNumber, util.padRight(event.text, width - eventsLeft - 6),
      STATUS_COLORS[event.level] or COLORS.dim, COLORS.background)
  end
end

-- Footer text and the column where the NEXT button starts.
function UI:footerParts(pages)
  local pageText = string.format("  page %d/%d  ", self.page, pages)
  local nextColumn = 1 + util.len(PREV_BUTTON) + util.len(pageText)
  return pageText, nextColumn
end

function UI:footer(screen)
  local row = self.height
  local width = self.width
  local pageText, nextColumn = self:footerParts(screen.pages)
  local buttonColor = screen.pages > 1 and COLORS.text or COLORS.faint
  self:rect(1, row, width, 1, COLORS.panel)
  self:text(1, row, PREV_BUTTON, buttonColor, COLORS.panelHeader)
  self:text(1 + util.len(PREV_BUTTON), row, pageText, COLORS.dim, COLORS.panel)
  self:text(nextColumn, row, NEXT_BUTTON, buttonColor, COLORS.panelHeader)
  local help = "click: enable/disable (heat trip: click twice to reset)  ·  arrows: page  ·  Q: quit "
  if util.len(help) < width - nextColumn - 12 then
    self:text(width - util.len(help) + 1, row, help, COLORS.faint, COLORS.panel)
  end
end

function UI:addTouchArea(left, top, right, bottom, action)
  self.touchAreas[#self.touchAreas + 1] = { left = left, top = top, right = right, bottom = bottom, action = action }
end

function UI:render(controller, force)
  local reactors = controller:reactorViews()
  local reactorCount = #reactors
  local screen = self:screenLayout(reactorCount)
  if self.page > screen.pages then self.page = screen.pages end
  local now = util.now()
  local autoPage = self.cfg.ui.autoPageSeconds
  if autoPage > 0 and screen.pages > 1 and now - self.lastFlip >= autoPage then
    self.page = self.page % screen.pages + 1
    self.lastFlip = now
  end
  self.blink = not self.blink
  if force or self.lastMode ~= screen.mode or self.lastPage ~= self.page then
    self.cache = {}
  end
  self.lastMode, self.lastPage = screen.mode, self.page

  self:useBuffer(true)
  local changed = false
  -- Draws a region only when its signature differs from what is on screen.
  local function region(key, signature, draw)
    if self.cache[key] ~= signature then
      draw()
      self.cache[key] = signature
      changed = true
    end
  end

  if not self.cache.background then
    self:clear()
    self.cache.background = true
    changed = true
  end
  self.touchAreas = {}

  local totals = controller:totals()
  local power = controller.machines.lsc
  local function fixed(value, digits) return value and string.format("%." .. digits .. "f", value) or "-" end
  local balancerInfo = controller.balancer.info or {}
  local headerSignature = table.concat({
    totals.running, totals.total, fixed(totals.eu, 0), totals.faults, fixed(controller.cycleTime, 1), util.clock(),
    fixed(power.pct, 4), fixed(power.flow, 0), tostring(controller.machines.hold), tostring(power.online),
    tostring(balancerInfo.targetCount), tostring(balancerInfo.note), controller:headerNote(),
  }, "|")
  region("header", headerSignature, function() self:header(controller) end)

  local firstIndex = (self.page - 1) * screen.perPage + 1
  local lastIndex = math.min(reactorCount, firstIndex + screen.perPage - 1)
  if reactorCount == 0 then
    region("empty", "empty", function()
      self:rect(1, 4, self.width, self.height - 4, COLORS.background)
      local message = "No reactors configured - run nc-setup to scan and pair your reactors."
      self:text(centeredColumn(self.width, #message), math.floor(self.height / 2), message, COLORS.warn,
        COLORS.background)
    end)
  elseif screen.mode == "cards" then
    for cardNumber = 1, screen.perPage do
      local reactorIndex = firstIndex + cardNumber - 1
      local gridColumn = (cardNumber - 1) % screen.columns
      local gridRow = math.floor((cardNumber - 1) / screen.columns)
      local left = 1 + gridColumn * screen.cardWidth
      local top = screen.top + gridRow * screen.cardHeight
      local reactor = reactors[reactorIndex]
      if reactor and reactorIndex <= lastIndex then
        local _, kind = reactor:status()
        local signature = reactorSignature(reactor) .. ((kind == "crit" and self.blink) and "|blink" or "")
        region("card" .. cardNumber, signature, function()
          self:card(left, top, screen.cardWidth, screen.cardHeight, reactor)
        end)
        self:addTouchArea(left, top, left + screen.cardWidth - 2, top + screen.cardHeight - 2,
          { kind = "reactor", reactor = reactor })
      else
        region("card" .. cardNumber, "blank", function()
          self:rect(left, top, screen.cardWidth, screen.cardHeight, COLORS.background)
        end)
      end
    end
  else
    for rowNumber = 1, screen.perPage do
      local reactorIndex = firstIndex + rowNumber - 1
      local row = screen.top + rowNumber - 1
      local reactor = reactors[reactorIndex]
      if reactor and reactorIndex <= lastIndex then
        region("row" .. rowNumber, reactorSignature(reactor), function()
          self:compactRow(1, row, self.width, reactor)
        end)
        self:addTouchArea(1, row, self.width, row, { kind = "reactor", reactor = reactor })
      else
        region("row" .. rowNumber, "blank", function() self:rect(1, row, self.width, 1, COLORS.background) end)
      end
    end
  end

  local panelTop = self.height - screen.panelHeight
  local shownWarnings = {}
  for lineNumber = 1, math.min(#controller.warnings, screen.panelHeight) do
    local warning = controller.warnings[lineNumber]
    shownWarnings[#shownWarnings + 1] = warning.level .. warning.line
  end
  local newestEvent = controller.events[1]
  local panelSignature = table.concat(shownWarnings, "\n") .. "#" .. #controller.warnings
    .. "#" .. tostring(newestEvent and newestEvent.time)
  region("panel", panelSignature, function() self:panel(controller, panelTop, screen.panelHeight) end)
  region("footer", self.page .. "/" .. screen.pages, function() self:footer(screen) end)
  -- Page buttons are registered every frame, the footer itself is only redrawn on change.
  local _, nextColumn = self:footerParts(screen.pages)
  self:addTouchArea(1, self.height, util.len(PREV_BUTTON), self.height, { kind = "page", delta = -1 })
  self:addTouchArea(nextColumn, self.height, nextColumn + util.len(NEXT_BUTTON) - 1, self.height,
    { kind = "page", delta = 1 })
  self.pages = screen.pages

  self:useBuffer(false)
  if self.bufferIndex and changed then
    self.gpu.bitblt(0, 1, 1, self.width, self.height, self.bufferIndex, 1, 1)
  end
end

-- Returns the action under a touch, or nil.
function UI:hit(column, row)
  for _, area in ipairs(self.touchAreas) do
    if column >= area.left and column <= area.right and row >= area.top and row <= area.bottom then
      return area.action
    end
  end
  return nil
end

function UI:flip(delta)
  local pages = self.pages or 1
  self.page = ((self.page - 1 + delta) % pages) + 1
  self.lastFlip = util.now()
end

-- Full-screen message, used for fatal errors and on exit.
function UI:message(lines, color)
  self:useBuffer(false)
  self:clear()
  local top = math.floor((self.height - #lines) / 2)
  for lineNumber, line in ipairs(lines) do
    line = util.sub(line, 1, self.width - 2)
    local lineColor = lineNumber == 1 and (color or COLORS.text) or COLORS.dim
    self:text(centeredColumn(self.width, util.len(line)), top + lineNumber, line, lineColor, COLORS.background)
  end
end

function UI:restore()
  self:useBuffer(false)
  if self.bufferIndex then pcall(self.gpu.freeBuffer, self.bufferIndex) end
  self.gpu.setForeground(0xFFFFFF)
  self.gpu.setBackground(0x000000)
end

return UI
