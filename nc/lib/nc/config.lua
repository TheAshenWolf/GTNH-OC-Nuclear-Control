-- Built-in defaults and loading of config.lua and the state files.
-- Anything missing from the user's config.lua falls back to the values below.
local util = require("nc.util")

local config = {}

config.VERSION = "2.0.0"

-- Colour names usable in config.lua (same names as GTNH-PowerDisplay).
config.COLORS = {
  red = 0xFF0000, orange = 0xFFA500, yellow = 0xFFFF00, green = 0x008000, blue = 0x0000FF,
  indigo = 0x4B0082, violet = 0x800080, maroon = 0x800000, golden = 0xDAA520, lime = 0x00FF00,
  olive = 0x556B2F, cyan = 0x00FFFF, magenta = 0xFF00FF, black = 0x000000, white = 0xFFFFFF,
  gray = 0x3C5B72, lightGray = 0xA9A9A9, darkGray = 0x181828, electricBlue = 0x00A6FF,
  dodgerBlue = 0x1E90FF, steelBlue = 0x4682B4, midnightBlue = 0x191970, darkBlue = 0x000080,
  darkSlateGreen = 0x2F4F4F, darkSlateBlue = 0x303850,
  reactorOff = 0x7A7A7A, reactorOn = 0x2BD94A, reactorFault = 0xFF2A2A, reactorAttention = 0xFFB000,
}

config.defaults = {
  network = {
    port = 4711,
    wirelessStrength = 400,
  },

  worker = {
    name = nil,
    loopSeconds = 0.5,
    statusSeconds = 2,
    coordinatorTimeoutSeconds = 300,
    maxRodSwapsPerLoop = 4,
    idleCheckSeconds = 30,
    maxCheckSeconds = 10,
    minCheckSeconds = 1,
    inputRefreshSeconds = 15,
    interfaceSlots = { freshCells = { 1, 2, 3, 4 }, dump = { 5, 6, 7, 8 }, rods = { 9 } },
    defaultSides = nil,
  },

  coolant = {
    replaceBelowDurability = 0.30,
    emergencyBelowDurability = 0.10,
    freshAboveDurability = 0.98,
    safetySeconds = 10,
    reserve = 14,
  },

  heat = {
    hotRiseTolerance = 30,
    hotCeilingPct = 0.995,
    coldTripPct = 0.05,
  },

  fuel = {
    warnBelow = 20,
  },

  coordinator = {
    loopSeconds = 1,
    workerLostSeconds = 10,
    lscAddress = nil,
    freezerAddresses = nil,
    stopAt = 0.90,
    resumeAt = 0.80,
    balancer = "optimizer",
    optimizer = {
      targetPct = 0.60,
      bandPct = 0.10,
      deadbandPct = 0.02,
      catchUpSeconds = 120,
      drainAverageSeconds = 60,
      settleSeconds = 5,
      minDwellSeconds = 20,
      emergencyLowPct = 0.15,
      smoothing = 0.2,
    },
  },

  hud = {
    enabled = true,
    resolution = { 1920, 1080 },
    fullscreen = true,
    GUIscale = 3,
    showPowerBar = true,
    mirror = false,
    offsetX = 0,
    offsetY = 0,
    showCurrentEU = true,
    showRate = true,
    showMaxEU = true,
    showNetRate = true,
    rateThreshold = 0.003,
    metric = true,
    height = 12,
    length = 168,
    borderBottom = 2,
    borderTop = 2,
    fontSize = 3,
    shapeAlpha = 0.9,
    textAlpha = 1.0,
    primaryColor = 0x00A6FF,
    secondaryColor = 0x303850,
    textColor = 0x000000,
    netTextColor = 0xFFFFFF,
    issueColor = 0xFF0000,
    borderColor = 0x181828,

    reactorStrip = true,
    stripTop = 4,
    reactorsPerRow = 16,
    dotSpacing = 14,
    dotScale = 6,
    stripFontSize = 2,
    infoColor = 0xFFFFFF,
    offColor = 0x7A7A7A,
    onColor = 0x2BD94A,
    faultColor = 0xFF2A2A,
    attentionColor = 0xFFB000,
    bannerFontSize = 6,
    bannerColor = 0xFF2A2A,
    chatAlerts = true,
  },

  ui = {
    perPage = 16,
    autoPageSeconds = 0,
    beepOnCritical = true,
    maxEvents = 60,
    useBuffer = true,
  },

  log = { file = "nc.log", maxBytes = 32768 },
}

local function path(dir, name) return dir .. name end

function config.load(dir)
  local user, err = util.readTable(path(dir, "config.lua"), { colors = config.COLORS })
  if not user and err ~= "missing" then
    error("config.lua: " .. tostring(err), 0)
  end
  local cfg = util.merge(config.defaults, user or {})
  cfg.dir = dir
  return cfg
end

-- Small state files next to the program (pairing, learned heat, fleet order, disabled reactors).
function config.loadState(dir, name)
  return util.readTable(path(dir, name .. ".lua")) or {}
end

function config.saveState(dir, name, state)
  return util.writeTable(path(dir, name .. ".lua"), state, "-- Written by Nuclear Control. Delete to reset.")
end

local SIDE_NAMES = {
  down = 0, bottom = 0, negy = 0,
  up = 1, top = 1, posy = 1,
  north = 2, back = 2, negz = 2,
  south = 3, front = 3, posz = 3,
  west = 4, right = 4, negx = 4,
  east = 5, left = 5, posx = 5,
}
config.SIDE_LABEL = { [0] = "down", "up", "north", "south", "west", "east" }

function config.side(value)
  if type(value) == "number" then return value end
  if type(value) == "string" then
    local number = tonumber(value)
    if number then return number end
    return SIDE_NAMES[value:lower()]
  end
  return nil
end

return config
