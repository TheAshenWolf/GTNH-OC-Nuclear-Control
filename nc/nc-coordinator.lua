-- Nuclear Control coordinator: balances the reactors of every worker against the LSC and
-- shows everything on its screen and on AR glasses. Started from /home/.shrc by install.lua.
-- Quitting it does not stop the reactors at once: workers keep their last orders and switch
-- everything off after worker.coordinatorTimeoutSeconds without hearing from it.
local dir = (debug.getinfo(1, "S").source:match("^@(.*/)") or "/home/nc/")
package.path = dir .. "lib/?.lua;" .. package.path

local event = require("event")
local term = require("term")
local util = require("nc.util")
local config = require("nc.config")
local protocol = require("nc.protocol")
local UI = require("nc.ui")
local App = require("nc.coordinator.app")
local Hud = require("nc.coordinator.hud")

local cfg = config.load(dir)
util.openLog(dir .. cfg.log.file, cfg.log.maxBytes)
util.log("INFO", "Nuclear Control coordinator " .. config.VERSION .. " starting")

local ui = UI.new(cfg)
local splash = ui:splash(config.VERSION)
splash.step("Opening network", 0.2)
local app = App.new(cfg)
splash.step("Looking for the LSC and vacuum freezer", 0.4)
app.machines:poll(util.now())
splash.step("Connecting AR glasses", 0.6)
local hud = Hud.new(cfg)
splash.step("Listening for workers", 0.8)
-- Give workers a moment to report before the first decision.
local listenUntil = util.now() + math.max(2, cfg.worker.statusSeconds + 1)
while util.now() < listenUntil do
  local signal, _, _, port, _, payload = event.pull(listenUntil - util.now(), "modem_message")
  if signal and port == cfg.network.port then
    local message = protocol.decode(payload)
    if message then app:onMessage(message, util.now()) end
  end
end
app:emit("info", string.format("coordinator %s started, %d worker(s) answered", config.VERSION, app.fleet:onlineCount()))
splash.finish()

local running = true
local KEY_Q, KEY_LEFT, KEY_RIGHT, KEY_PAGE_UP, KEY_PAGE_DOWN = 16, 203, 205, 201, 209

-- Returns true when the screen should be redrawn right away.
local function handleSignal(signalName, _, column, rowOrCode, distanceOrPlayer, payload)
  if signalName == "modem_message" then
    if rowOrCode == cfg.network.port then
      local message = protocol.decode(payload)
      if message then app:onMessage(message, util.now()) end
    end
  elseif signalName == "touch" then
    local action = ui:hit(column, rowOrCode)
    if action then
      if action.kind == "page" then
        ui:flip(action.delta)
      elseif action.kind == "reactor" then
        app:toggle(action.reactor)
      end
      return true
    end
  elseif signalName == "key_down" then
    if rowOrCode == KEY_Q then
      running = false
    elseif rowOrCode == KEY_LEFT or rowOrCode == KEY_PAGE_UP then
      ui:flip(-1)
      return true
    elseif rowOrCode == KEY_RIGHT or rowOrCode == KEY_PAGE_DOWN then
      ui:flip(1)
      return true
    end
  elseif signalName == "interrupted" then
    running = false
  end
  return false
end

local function mainLoop()
  while running do
    local loopStart = util.now()
    app:tick(loopStart)
    pcall(hud.update, hud, app, loopStart)
    ui:render(app)
    local deadline = loopStart + cfg.coordinator.loopSeconds
    -- Every queued signal is handled before the next loop, also when the loop ran long.
    local signalName
    repeat
      -- modem_message: name, receiver, sender, port, distance, payload
      -- touch:         name, screen, column, row, button, player
      -- key_down:      name, keyboard, char, code, player
      local address, third, fourth, fifth, sixth
      signalName, address, third, fourth, fifth, sixth = event.pull(math.max(0, deadline - util.now()))
      if signalName and handleSignal(signalName, address, third, fourth, fifth, sixth) then ui:render(app) end
    until not running or (signalName == nil and util.now() >= deadline)
  end
end

local ok, err = xpcall(mainLoop, debug.traceback)
local timeoutText = string.format("Workers keep their last orders for %ds, then switch reactors off.",
  cfg.worker.coordinatorTimeoutSeconds)
local interrupted = not ok and tostring(err):find("interrupted", 1, true)
hud:clear()
if ok or interrupted then
  util.log("INFO", "coordinator stopped by operator")
  ui:message({ "Nuclear Control coordinator stopped", timeoutText })
  os.sleep(2)
else
  util.log("CRIT", tostring(err))
  ui:message({ "Nuclear Control coordinator crashed", timeoutText, "See " .. dir .. cfg.log.file }, UI.colors.crit)
  os.sleep(4)
end
ui:restore()
term.clear()
if not ok and not interrupted then io.stderr:write(tostring(err) .. "\n") end
