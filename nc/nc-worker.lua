-- Nuclear Control worker: runs the reactors cabled to this server. Usually started at boot
-- by the rc service that install.lua sets up; can also be run by hand from a terminal.
local dir = (debug.getinfo(1, "S").source:match("^@(.*/)") or "/home/nc/")
package.path = dir .. "lib/?.lua;" .. package.path

local event = require("event")
local util = require("nc.util")
local config = require("nc.config")
local protocol = require("nc.protocol")
local App = require("nc.worker.app")

local RESTART_SECONDS = 5

local cfg = config.load(dir)
util.openLog(dir .. cfg.log.file, cfg.log.maxBytes)

local stopRequested = false

local function runOnce()
  local app = App.new(cfg)
  local function loop()
    while not stopRequested do
      local loopStart = util.now()
      app:tick(loopStart)
      app.loopTime = util.now() - loopStart
      local deadline = loopStart + cfg.worker.loopSeconds
      -- Every queued message is handled before the next loop, also when the loop ran long:
      -- one per loop would let commands pile up and the reactors follow old ones.
      local signal
      repeat
        -- modem_message: name, receiver, sender, port, distance, payload
        local _, sender, port, payload
        signal, _, sender, port, _, payload = event.pull(math.max(0, deadline - util.now()))
        if signal == "modem_message" and port == cfg.network.port then
          local message = protocol.decode(payload)
          if message then app:onMessage(message, util.now(), sender) end
        elseif signal == "interrupted" or signal == "nc_stop" then
          -- nc_stop comes from "rc nc_worker stop".
          stopRequested = true
        end
      until stopRequested or (signal == nil and util.now() >= deadline)
    end
  end
  local ok, err = xpcall(loop, debug.traceback)
  -- Whatever happened, never leave reactors running without a controller.
  app:shutdownAll(ok and "worker stopped" or "worker crashed")
  return ok, err
end

util.log("INFO", "Nuclear Control worker " .. config.VERSION .. " starting")
while not stopRequested do
  -- runOnce returns (ok, err) of the loop; the outer xpcall catches errors while starting up.
  local started, loopOk, loopError = xpcall(runOnce, debug.traceback)
  if stopRequested then break end
  local reason = not started and loopOk or loopError or "loop returned"
  util.log("CRIT", "worker loop ended: " .. tostring(reason) .. " - restarting in " .. RESTART_SECONDS .. "s")
  local wakeAt = util.now() + RESTART_SECONDS
  while util.now() < wakeAt and not stopRequested do
    local signal = event.pull(wakeAt - util.now())
    if signal == "interrupted" or signal == "nc_stop" then stopRequested = true end
  end
end
util.log("INFO", "worker stopped")
