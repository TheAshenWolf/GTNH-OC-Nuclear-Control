-- Nuclear Control configuration. The same file is used by workers and the coordinator;
-- each only reads its own sections. Every value is optional: anything you delete falls back
-- to the built-in default in lib/nc/config.lua.
--
-- Colours can be written as numbers (0xFF0000) or by name (colors.red, see lib/nc/config.lua).
-- Sides are numbers 0-5 or names: down, up, north, south, west, east.

return {
  network = {
    port = 4711,              -- workers and coordinator must use the same port
    wirelessStrength = 400,   -- range of wireless network cards in blocks (max 400)
  },

  ----------------------------------------------------------------------------
  -- Worker (one per server, runs the reactors cabled to it)
  ----------------------------------------------------------------------------
  worker = {
    name = nil,                       -- shown on the screen; nil = first 4 characters of the server address
    loopSeconds = 0.5,                -- shortest time per loop
    statusSeconds = 2,                -- how often the coordinator gets a report
    coordinatorTimeoutSeconds = 300,  -- no word from the coordinator this long -> all reactors off
    maxRodSwapsPerLoop = 4,           -- fuel rod swaps per loop, so they never delay coolant
    idleCheckSeconds = 30,            -- inventory check of a reactor that is off
    maxCheckSeconds = 10,             -- longest gap between checks of a running reactor
    minCheckSeconds = 1,              -- shortest gap (cells close to the replace line)
    inputRefreshSeconds = 15,         -- how often the input/output inventories are counted
    -- One ME interface for everything: when it is the only inventory next to a reactor's
    -- transposer, its slots are used like this.
    interfaceSlots = {
      freshCells = { 1, 2, 3, 4 },    -- stock fresh coolant cells here
      dump = { 5, 6, 7, 8 },          -- leave empty: hot cells and depleted rods, the interface sends them into ME
      rods = { 9 },                   -- stock fresh fuel rods here
    },
    -- Three separate inventories instead (rods, fresh cells, hot cells) are told apart by their
    -- contents. Used only when that fails (e.g. all empty):
    -- defaultSides = { rods = "north", coolantIn = "east", coolantOut = "west" },
  },

  coolant = {
    replaceBelowDurability = 0.30,    -- swap a cell when less than 30 % durability is left
    emergencyBelowDurability = 0.10,  -- a cell this low that cannot be swapped stops the reactor
    freshAboveDurability = 0.98,      -- cells in the fresh inventory count as fresh above this
    safetySeconds = 10,               -- also swap / stop when a cell would burn out within this time
    reserve = 14,                     -- fresh cells needed before an idle reactor may start
                                      -- (with an interface: at most its fresh-cell slots)
  },

  heat = {
    -- Hot designs (MOX, HD Plutonium) run preheated. Each reactor's steady hull heat is learned
    -- once and saved; it trips when the hull rises more than hotRiseTolerance above it, or at
    -- the ceiling. A trip stays until you click the reactor twice on the coordinator screen.
    hotRiseTolerance = 30,            -- heat units (a plain hull has 10000)
    hotCeilingPct = 0.995,
    -- Cold designs trip above this and clear on their own once the hull is cold again.
    coldTripPct = 0.05,
  },

  fuel = {
    warnBelow = 20,                   -- warn when fewer fresh rods are in reach (a full refuel is 40)
  },

  ----------------------------------------------------------------------------
  -- Coordinator (one computer with a wireless card, the LSC/freezer adapters and the glasses)
  ----------------------------------------------------------------------------
  coordinator = {
    loopSeconds = 1,
    workerLostSeconds = 10,           -- a worker silent this long is shown as offline
    lscAddress = nil,                 -- nil = the gt_machine whose name contains "supercapacitor"
    freezerAddresses = nil,           -- nil = every gt_machine whose name contains "freezer"
    stopAt = 0.90,                    -- every reactor off at this LSC charge ...
    resumeAt = 0.80,                  -- ... until it drops back to this
    -- "optimizer": run only as many reactors as the load needs, keep the charge near targetPct
    -- "threshold": run everything below stopAt (like an LSC redstone cut-off)
    balancer = "optimizer",
    optimizer = {
      targetPct = 0.60,
      bandPct = 0.10,                 -- at targetPct - bandPct every reactor runs, at targetPct + bandPct none
      deadbandPct = 0.02,             -- this close to targetPct, run just what covers the drain
      catchUpSeconds = 120,           -- outside it, also make up the EU missing to targetPct within this time
      drainAverageSeconds = 60,       -- the drain is averaged over about this long (bursty loads)
      settleSeconds = 5,              -- start more reactors at most this soon after the last change
      minDwellSeconds = 20,           -- stop reactors at most this soon after the last change, and only
                                      -- while the LSC is still charging
      emergencyLowPct = 0.15,         -- below this every available reactor runs
      smoothing = 0.2,
    },
  },

  -- AR glasses (coordinator). The power bar options match GTNH-PowerDisplay's config.
  hud = {
    enabled = true,
    resolution = { 1920, 1080 },
    fullscreen = true,
    GUIscale = 3,

    -- LSC power bar, bottom corner
    showPowerBar = true,
    mirror = false,                   -- true = bottom-right corner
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
    primaryColor = colors.electricBlue,
    secondaryColor = colors.darkSlateBlue,
    textColor = colors.black,
    netTextColor = colors.white,
    issueColor = colors.red,
    borderColor = colors.darkGray,

    -- Reactor strip, top middle: one dot per reactor, fuel % under it
    reactorStrip = true,
    stripTop = 4,                     -- GUI pixels from the top of the screen
    reactorsPerRow = 16,
    dotSpacing = 14,
    dotScale = 6,                     -- dot size; adjust if the dots look too big or small
    stripFontSize = 2,
    infoColor = colors.white,
    offColor = colors.reactorOff,         -- grey: off / standby
    onColor = colors.reactorOn,           -- green: running
    faultColor = colors.reactorFault,     -- red: fault (blinks when dangerous)
    attentionColor = colors.reactorAttention, -- amber: low stock, heat creeping up
    bannerFontSize = 6,
    bannerColor = colors.reactorFault,
    chatAlerts = true,                -- private chat message to glasses wearers on a new alert
  },

  -- Coordinator screen
  ui = {
    perPage = 16,
    autoPageSeconds = 0,
    beepOnCritical = true,
    maxEvents = 60,
    useBuffer = true,
  },

  log = { file = "nc.log", maxBytes = 32768 },
}
