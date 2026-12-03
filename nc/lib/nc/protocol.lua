-- Messages between workers and the coordinator, sent as one serialized table per packet.
--   worker -> coordinator  { kind = "status", worker, name, version, loopTime, reactors = {...}, problems = {...} }
--   coordinator -> workers { kind = "command", seq, workers = { [workerAddress] = { allowed = {...} } } }
--   coordinator -> workers { kind = "reset", id, worker, reactor }   (sent a few times, applied once)
local component = require("component")
local util = require("nc.util")

local protocol = {}

protocol.VERSION = 2
protocol.MAX_PACKET = 8000   -- OC's default limit is 8192 bytes

function protocol.encode(message)
  message.protocol = protocol.VERSION
  return util.serialize(message, true)
end

-- Returns the message table, or nil for anything that is not ours.
function protocol.decode(payload)
  local message = util.unserialize(payload)
  if type(message) ~= "table" or message.protocol ~= protocol.VERSION or type(message.kind) ~= "string" then
    return nil
  end
  return message
end

-- Opens the port on the first modem (wired or wireless). Returns the modem proxy or nil.
function protocol.openModem(cfg)
  local address = component.list("modem")()
  if not address then return nil end
  local modem = component.proxy(address)
  modem.open(cfg.network.port)
  if modem.isWireless and modem.isWireless() and modem.setStrength then
    modem.setStrength(cfg.network.wirelessStrength)
  end
  return modem
end

function protocol.broadcast(modem, cfg, message)
  local payload = protocol.encode(message)
  if #payload > protocol.MAX_PACKET then
    return false, "packet too large (" .. #payload .. " bytes)"
  end
  local ok, err = pcall(modem.broadcast, cfg.network.port, payload)
  return ok, err
end

return protocol
