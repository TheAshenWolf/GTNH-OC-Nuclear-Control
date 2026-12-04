-- AR glasses HUD on the coordinator:
--   * the LSC power bar (bottom corner), ported from the project's hud.lua, which is based on
--     GTNH-PowerDisplay by DylanTaylor1 (MIT licence)
--   * the reactor strip (top middle): one dot per reactor, fuel % under it
--   * two info lines and a blinking banner for the most important alert
-- Widget updates are cached: a value is only sent to the glasses when it changed.
local component = require("component")
local util = require("nc.util")

local Hud = {}
Hud.__index = Hud

local RESCAN_SECONDS = 30
local CHAT_REPEAT_SECONDS = 300
local BLINKING_STATES = { ["HEAT TRIP"] = true, COOLANT = true, OFFLINE = true, LOST = true }

local function rgb(hex)
  local red = math.floor(hex / 65536) % 256
  local green = math.floor(hex / 256) % 256
  local blue = hex % 256
  return red / 255, green / 255, blue / 255
end

-- Sets a widget property only when it changed. Each call to the glasses may cost a game tick.
local function update(widget, property, ...)
  local values = table.pack(...)
  local key = table.concat({ tostring(values[1]), tostring(values[2]), tostring(values[3]) }, "|")
  -- setVertex is cached per corner, everything else per property.
  local cacheKey = property == "setVertex" and (property .. tostring(values[1])) or property
  widget.cache = widget.cache or {}
  if widget.cache[cacheKey] == key then return end
  widget.cache[cacheKey] = key
  local method = widget.object[property]
  if method then pcall(method, table.unpack(values, 1, values.n)) end
end

local function setColor(widget, hex)
  update(widget, "setColor", rgb(hex))
end

local function metric(value) -- Creds: Vlamonster (via GTNH-PowerDisplay)
  local units = { " ", "K", "M", "G", "T", "P", "E", "Z", "Y" }
  for index = 1, #units do
    if value < 1000 or index == #units then return string.format("%.1f%s", value, units[index]) end
    value = value / 1000
  end
end

local function scientific(value)
  local text = string.format("%.2e", value)
  return string.sub(text, 0, -4) .. string.sub(text, -2, -1)
end

-- Fullscreen offset of the GUI per GUI scale (from GTNH-PowerDisplay).
local function windowedOffset(scale)
  local offsets = { 71, 35, 23, 17 }
  return offsets[scale] or 0
end

local function rateChevrons(percentage, last, threshold)
  if percentage > last + 2 * threshold then return ">>>"
  elseif percentage > last + threshold then return ">>"
  elseif percentage >= last then return ">"
  elseif percentage > last - threshold then return "<"
  elseif percentage > last - 2 * threshold then return "<<"
  end
  return "<<<"
end

-- Pixel width of a label in the default Minecraft font; labels are scaled by fontSize / 3.
local NARROW_GLYPHS = { ["."] = 2, [","] = 2, [" "] = 4, ["<"] = 5, [">"] = 5, ["t"] = 4, ["i"] = 2, ["l"] = 3, ["I"] = 4 }
local function labelWidth(text, fontSize)
  if #text == 0 then return 0 end
  local advance = 0
  for position = 1, #text do advance = advance + (NARROW_GLYPHS[text:sub(position, position)] or 6) end
  return (advance - 1) * fontSize / 3
end

function Hud.new(cfg)
  local self = setmetatable({}, Hud)
  self.cfg = cfg
  self.settings = cfg.hud
  self.glasses = {}
  self.reactorCount = -1
  self.blinkOn = true
  self.lastPercentage = 0
  self.chatSent = {}
  self:findGlasses()
  return self
end

function Hud:findGlasses()
  local found = {}
  for address in component.list("glasses", true) do found[#found + 1] = address end
  table.sort(found)
  local changed = #found ~= #self.glasses
  for index, address in ipairs(found) do
    if not self.glasses[index] or self.glasses[index].address ~= address then changed = true end
  end
  if changed then
    self.glasses = {}
    for index, address in ipairs(found) do
      self.glasses[index] = { address = address, proxy = component.proxy(address) }
    end
    self.reactorCount = -1  -- rebuild
  end
  self.lastScan = util.now()
end

------------------------------------------------------------------------------
-- Building widgets
------------------------------------------------------------------------------

local function addQuad(glass, settings, vertices, color)
  local object = glass.proxy.addQuad()
  for corner = 1, 4 do object.setVertex(corner, vertices[corner][1], vertices[corner][2]) end
  object.setColor(rgb(color))
  object.setAlpha(settings.shapeAlpha)
  return { object = object }
end

local function addText(glass, settings, text, x, y, fontSize, color)
  local object = glass.proxy.addTextLabel()
  object.setText(text)
  object.setPosition(x, y)
  object.setScale(fontSize / 3)
  object.setColor(rgb(color))
  object.setAlpha(settings.textAlpha)
  local widget = { object = object, cache = {} }
  widget.cache.setText = tostring(text) .. "|nil|nil"
  return widget
end

-- Geometry of the power bar, in "layout" x (0 = the bar's outer edge) and screen y.
function Hud:powerGeometry()
  local settings = self.settings
  local geometry = {}
  geometry.length, geometry.height = settings.length, settings.height
  geometry.borderBottom, geometry.borderTop = settings.borderBottom, settings.borderTop
  local y = settings.resolution[2] / settings.GUIscale - (settings.offsetY or 0)
  if not settings.fullscreen then y = y - windowedOffset(settings.GUIscale) end
  geometry.y = y
  geometry.mirrored = settings.mirror == true
  geometry.offsetX = settings.offsetX or 0
  geometry.screenWidth = settings.resolution[1] / settings.GUIscale
  return geometry
end

function Hud:hudX(geometry, layoutX)
  if geometry.mirrored then return geometry.screenWidth - geometry.offsetX - layoutX end
  return geometry.offsetX + layoutX
end

-- Mirroring reverses vertex winding; feeding 2,1,4,3 keeps quads visible if back faces are culled.
function Hud:quad(glass, geometry, v1, v2, v3, v4, color)
  local ordered = geometry.mirrored and { v2, v1, v4, v3 } or { v1, v2, v3, v4 }
  local screenVertices = {}
  for corner = 1, 4 do screenVertices[corner] = { self:hudX(geometry, ordered[corner][1]), ordered[corner][2] } end
  return addQuad(glass, self.settings, screenVertices, color)
end

function Hud:buildPowerBar(glass)
  local settings = self.settings
  local geometry = self:powerGeometry()
  local barLength, barHeight, bottomBorder, topBorder, baseY = geometry.length, geometry.height, geometry.borderBottom, geometry.borderTop, geometry.y
  self:quad(glass, geometry, { 0, baseY - bottomBorder }, { 3.5 * barHeight + barLength + topBorder + 1, baseY - bottomBorder }, { 2.5 * barHeight + barLength + 1, baseY - bottomBorder - barHeight - topBorder }, { 0, baseY - bottomBorder - barHeight - topBorder }, settings.borderColor)
  self:quad(glass, geometry, { 0, baseY }, { 3.5 * barHeight + barLength + topBorder + 1, baseY }, { 3.5 * barHeight + barLength + topBorder + 1, baseY - bottomBorder }, { 0, baseY - bottomBorder }, settings.borderColor)
  self:quad(glass, geometry, { 3.5 * barHeight, baseY - bottomBorder }, { 3.5 * barHeight + barLength, baseY - bottomBorder }, { 2.5 * barHeight + barLength, baseY - bottomBorder - barHeight }, { 2.5 * barHeight, baseY - bottomBorder - barHeight }, settings.secondaryColor)
  local widgets = {}
  widgets.energyBar = self:quad(glass, geometry, { topBorder + 3.25 * barHeight, baseY - bottomBorder }, { topBorder + 3.25 * barHeight, baseY - bottomBorder }, { topBorder + 2.25 * barHeight, baseY - bottomBorder - barHeight }, { topBorder + 2.25 * barHeight, baseY - bottomBorder - barHeight }, settings.primaryColor)
  local smallFont = settings.fontSize / 1.3
  geometry.smallFont = smallFont
  geometry.percentY = baseY - bottomBorder - barHeight / 1.8 - settings.fontSize
  geometry.valueY = baseY - bottomBorder - barHeight / 2 - settings.fontSize
  geometry.issueY = baseY - bottomBorder - topBorder - barHeight - 3 * settings.fontSize
  geometry.barCenter = topBorder + 2.75 * barHeight + barLength / 2
  widgets.percent = addText(glass, settings, "X.X%", self:hudX(geometry, 0.5 * barHeight), geometry.percentY, settings.fontSize, settings.primaryColor)
  widgets.current = addText(glass, settings, "", self:hudX(geometry, topBorder + 3.25 * barHeight + 1), geometry.valueY, smallFont, settings.textColor)
  widgets.max = addText(glass, settings, "", self:hudX(geometry, -2.25 * barHeight + barLength), geometry.valueY, smallFont, settings.textColor)
  widgets.maintenance = addText(glass, settings, "", self:hudX(geometry, topBorder), geometry.issueY, settings.fontSize, settings.issueColor)
  widgets.net = addText(glass, settings, "", self:hudX(geometry, geometry.barCenter), geometry.valueY, smallFont, settings.netTextColor or settings.textColor)
  glass.power = widgets
  self.geometry = geometry
end

function Hud:stripGeometry(count)
  local settings = self.settings
  local strip = {}
  strip.centerX = settings.resolution[1] / settings.GUIscale / 2
  strip.perRow = math.max(1, settings.reactorsPerRow)
  strip.spacing = settings.dotSpacing
  strip.textHeight = 9 * settings.stripFontSize / 3
  strip.rowHeight = settings.dotScale + 3 + strip.textHeight + 3
  strip.rows = math.max(1, math.ceil(count / strip.perRow))
  strip.infoY = settings.stripTop + strip.rows * strip.rowHeight + 2
  strip.bannerY = strip.infoY + 2 * (strip.textHeight + 2) + 4
  return strip
end

function Hud:buildStrip(glass, count)
  local settings = self.settings
  local strip = self:stripGeometry(count)
  glass.dots, glass.labels = {}, {}
  for index = 1, count do
    local row = math.floor((index - 1) / strip.perRow)
    local inRow = math.min(strip.perRow, count - row * strip.perRow)
    local column = (index - 1) % strip.perRow
    local x = strip.centerX - (inRow - 1) * strip.spacing / 2 + column * strip.spacing
    local y = settings.stripTop + row * strip.rowHeight
    local dot = glass.proxy.addDot()
    dot.setPosition(x, y + settings.dotScale / 2)
    dot.setScale(settings.dotScale)
    dot.setColor(rgb(settings.offColor))
    glass.dots[index] = { object = dot, cache = {}, x = x }
    glass.labels[index] = addText(glass, settings, "", x, y + settings.dotScale + 3, settings.stripFontSize, settings.infoColor)
    glass.labels[index].centerX = x
  end
  glass.info1 = addText(glass, settings, "", strip.centerX, strip.infoY, settings.stripFontSize, settings.infoColor)
  glass.info2 = addText(glass, settings, "", strip.centerX, strip.infoY + strip.textHeight + 2, settings.stripFontSize, settings.infoColor)
  glass.banner = addText(glass, settings, "", strip.centerX, strip.bannerY, settings.bannerFontSize, settings.bannerColor)
  self.strip = strip
end

function Hud:rebuild(count)
  for _, glass in ipairs(self.glasses) do
    pcall(glass.proxy.removeAll)
    if self.settings.showPowerBar then pcall(self.buildPowerBar, self, glass) end
    if self.settings.reactorStrip then pcall(self.buildStrip, self, glass, count) end
  end
  self.reactorCount = count
end

------------------------------------------------------------------------------
-- Updating
------------------------------------------------------------------------------

local function centerText(widget, text, centerX, y, fontSize)
  update(widget, "setText", text)
  update(widget, "setPosition", centerX - labelWidth(text, fontSize) / 2, y)
end

function Hud:updatePowerBar(glass, lsc)
  local widgets = glass.power
  if not widgets or not lsc.pct then return end
  local settings = self.settings
  local geometry = self.geometry
  local barLength, barHeight, bottomBorder, topBorder, baseY = geometry.length, geometry.height, geometry.borderBottom, geometry.borderTop, geometry.y
  local percentage = lsc.pct
  local topSlot, bottomSlot = geometry.mirrored and 1 or 2, geometry.mirrored and 4 or 3
  update(widgets.energyBar, "setVertex", topSlot, self:hudX(geometry, topBorder + 3.25 * barHeight + barLength * percentage), baseY - bottomBorder)
  update(widgets.energyBar, "setVertex", bottomSlot, self:hudX(geometry, topBorder + 2.25 * barHeight + barLength * percentage), baseY - bottomBorder - barHeight)

  local percentText = percentage > 0.999 and "100%" or string.format("%.1f%%", percentage * 100)
  local anchor = percentage > 0.999 and (topBorder + 2.1 * barHeight) or (topBorder + 2 * barHeight + 2)
  local textWidth = 2 * settings.fontSize * (#percentText - (percentage > 0.999 and 0 or 1))
  update(widgets.percent, "setText", percentText)
  if geometry.mirrored then
    update(widgets.percent, "setPosition", self:hudX(geometry, anchor), geometry.percentY)
  else
    update(widgets.percent, "setPosition", self:hudX(geometry, anchor - textWidth), geometry.percentY)
  end

  local current = ""
  if settings.showCurrentEU then current = settings.metric and metric(lsc.stored) or scientific(lsc.stored) end
  if settings.showRate then current = current .. " " .. self.rateText end
  update(widgets.current, "setText", current)
  local currentX = topBorder + 3.25 * barHeight + 1
  if geometry.mirrored then
    currentX = currentX + 2 * geometry.smallFont * #current
  end
  update(widgets.current, "setPosition", self:hudX(geometry, currentX), geometry.valueY)

  if settings.showMaxEU then
    local maxText = settings.metric and metric(lsc.capacity) or scientific(lsc.capacity)
    update(widgets.max, "setText", maxText)
    local maxAnchor = 2.25 * barHeight + barLength
    if geometry.mirrored then
      update(widgets.max, "setPosition", self:hudX(geometry, maxAnchor), geometry.valueY)
    else
      update(widgets.max, "setPosition", self:hudX(geometry, maxAnchor - 1.5 * settings.fontSize * (#maxText - 1)), geometry.valueY)
    end
  end

  if settings.showNetRate then
    local net = lsc.netFlow
    local netText = "? EU/t"
    if net then
      local sign = net > 0 and "+" or (net < 0 and "-" or "")
      local magnitude = math.abs(net)
      netText = sign .. (magnitude < 1000 and string.format("%d", math.floor(magnitude)) or metric(magnitude)) .. " EU/t"
    end
    centerText(widgets.net, netText, self:hudX(geometry, geometry.barCenter), geometry.valueY, geometry.smallFont)
  end

  local issue = lsc.maintenance and "Has Problems!" or ""
  update(widgets.maintenance, "setText", issue)
  local issueX = geometry.mirrored and (topBorder + 2 * settings.fontSize * #issue) or topBorder
  update(widgets.maintenance, "setPosition", self:hudX(geometry, issueX), geometry.issueY)
end

local function formatDuration(seconds)
  if not seconds then return "--" end
  seconds = math.floor(seconds)
  if seconds < 3600 then return string.format("%dm", math.floor(seconds / 60)) end
  return string.format("%dh%02dm", math.floor(seconds / 3600), math.floor(seconds % 3600 / 60))
end

function Hud:dotColor(view)
  local settings = self.settings
  local summary = view.summary or {}
  if view.kind == "crit" then return settings.faultColor end
  if summary.heatState == "rising" or view.kind == "warn" then return settings.attentionColor end
  if view.active then return settings.onColor end
  return settings.offColor
end

function Hud:updateStrip(glass, app)
  local settings = self.settings
  local strip = self.strip
  for index, view in ipairs(app.views) do
    local dot, label = glass.dots[index], glass.labels[index]
    if dot and label then
      setColor(dot, self:dotColor(view))
      local blink = BLINKING_STATES[view.state] == true
      update(dot, "setAlpha", (blink and not self.blinkOn) and 0.25 or 1)
      local summary = view.summary or {}
      local text, color = "--", settings.infoColor
      if view.worker.lost then
        text = "--"
      elseif summary.heatState == "rising" or summary.heatState == "tripped" then
        text = string.format("%.1f", (view.heatPct or 0) * 100)
        color = summary.heatState == "tripped" and settings.faultColor or settings.attentionColor
      elseif summary.fuelMin then
        text = string.format("%d", math.floor(summary.fuelMin * 100 + 0.5))
      end
      setColor(label, color)
      centerText(label, text, label.centerX, settings.stripTop + math.floor((index - 1) / strip.perRow) * strip.rowHeight
        + settings.dotScale + 3, settings.stripFontSize)
    end
  end

  local totals = app:totals()
  local info = app.balancer.info or {}
  local line1 = string.format("%d/%d running  %s EU/t", totals.running, totals.total, util.si(totals.eu))
  if info.neededEU then
    local target = info.targetCount or 0
    line1 = line1 .. string.format("  need %s EU/t -> %d reactor%s", util.si(info.neededEU), target, target == 1 and "" or "s")
  elseif info.note then
    line1 = line1 .. "  " .. info.note
  end
  centerText(glass.info1, line1, strip.centerX, strip.infoY, settings.stripFontSize)

  local supply = app:supply()
  local freezerText = "freezer ?"
  local freezers = app.machines.freezers
  if #freezers > 0 then
    -- Working/idle changes between every batch of cells, so only problems are shown.
    local anyMaintenance, anyOffline = false, false
    for _, freezer in ipairs(freezers) do
      if freezer.maintenance then anyMaintenance = true end
      if not freezer.online then anyOffline = true end
    end
    freezerText = anyMaintenance and "freezer MAINT" or (anyOffline and "freezer offline" or "freezer ok")
  end
  -- Rod stock with how long it lasts at the current burn rate.
  local rodText = supply.rodStockSeconds
    and string.format("rods %d (~%s)", supply.freshRods, formatDuration(supply.rodStockSeconds))
    or string.format("rods %d", supply.freshRods)
  local line2 = string.format("%s  cells %d  %s", rodText, supply.freshCells, freezerText)
  centerText(glass.info2, line2, strip.centerX, strip.infoY + strip.textHeight + 2, settings.stripFontSize)

  local bannerText = ""
  local bannerAlerts = {}
  for _, alert in ipairs(app.alerts) do
    if alert.banner then bannerAlerts[#bannerAlerts + 1] = alert end
  end
  if bannerAlerts[1] then
    bannerText = bannerAlerts[1].banner
    if #bannerAlerts > 1 then bannerText = bannerText .. string.format("  (+%d)", #bannerAlerts - 1) end
  end
  centerText(glass.banner, bannerText, strip.centerX, strip.bannerY, settings.bannerFontSize)
  update(glass.banner, "setAlpha", (bannerText ~= "" and not self.blinkOn) and 0.35 or 1)
  self.bannerText = bannerAlerts[1] and bannerAlerts[1].banner or nil
end

-- Private chat message to everyone wearing linked glasses, once per new alert.
function Hud:chatAlert(now)
  local text = self.bannerText
  if not self.settings.chatAlerts or not text then return end
  local last = self.chatSent[text]
  if last and now - last < CHAT_REPEAT_SECONDS then return end
  self.chatSent[text] = now
  for _, glass in ipairs(self.glasses) do
    -- getBindPlayers returns one value per player (string...), not a table.
    local results = table.pack(pcall(glass.proxy.getBindPlayers))
    if results[1] then
      for index = 2, results.n do
        local player = results[index]
        if type(player) == "string" then
          pcall(glass.proxy.sendMessageTo, player, "[Nuclear Control] " .. text)
        end
      end
    end
  end
end

function Hud:update(app, now)
  if not self.settings.enabled then return end
  if now - (self.lastScan or 0) > RESCAN_SECONDS then self:findGlasses() end
  if #self.glasses == 0 then return end
  local count = #app.views
  if count ~= self.reactorCount then self:rebuild(count) end
  self.blinkOn = not self.blinkOn
  local lsc = app.machines.lsc
  if lsc.pct then
    self.rateText = rateChevrons(lsc.pct, self.lastPercentage, self.settings.rateThreshold)
    self.lastPercentage = lsc.pct
  end
  for _, glass in ipairs(self.glasses) do
    if self.settings.showPowerBar then pcall(self.updatePowerBar, self, glass, lsc) end
    if self.settings.reactorStrip and glass.dots then
      local ok, err = pcall(self.updateStrip, self, glass, app)
      if not ok then util.log("WARN", "hud strip: " .. tostring(err)) end
    end
  end
  self:chatAlert(now)
end

function Hud:clear()
  for _, glass in ipairs(self.glasses) do pcall(glass.proxy.removeAll) end
end

return Hud
