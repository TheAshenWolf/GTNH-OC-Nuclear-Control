-- Sends this computer's program to every worker over the network; each one installs it and
-- restarts. Run it on the coordinator while the coordinator program is stopped (press Q),
-- usually through "nc-get push", which downloads the update first.
--
--   nc-push            every program file except config.lua (each worker keeps its own)
--   nc-push --config   config.lua too: every worker gets this computer's config
--
-- Workers only accept it from the coordinator they take orders from. A worker installed
-- before network updates existed ignores it: update that one's disk once by hand.
local dir = (debug.getinfo(1, "S").source:match("^@(.*/)") or "/home/nc/")
package.path = dir .. "lib/?.lua;" .. package.path

local computer = require("computer")
local event = require("event")
local shell = require("shell")
local config = require("nc.config")
local protocol = require("nc.protocol")

local CHUNK_BYTES = 2500        -- data per packet; escaping can nearly double it, the limit is 8000
local SEND_PAUSE_SECONDS = 0.05 -- between packets, so busy workers' signal queues keep up
local ANSWER_SECONDS = 20       -- how long to wait for the workers' answers

local _, options = shell.parse(...)
local cfg = config.load(dir)

local modem = protocol.openModem(cfg)
if not modem then
  io.stderr:write("nc-push needs a network card.\n")
  return
end

local listChunk = loadfile(dir .. "files.lua", "t", {})
local listOk, fileList = pcall(listChunk or error)
if not listOk or type(fileList) ~= "table" then
  io.stderr:write("Cannot read " .. dir .. "files.lua\n")
  return
end

local function readFile(path)
  local handle = io.open(dir .. path, "rb")
  if not handle then return nil end
  local text = handle:read("*a")
  handle:close()
  return text
end

local files, contents = {}, {}
for _, path in ipairs(fileList) do
  if path ~= "config.lua" or options.config then
    local text = readFile(path)
    if not text then
      io.stderr:write("Missing " .. dir .. path .. " - run nc-get first. Nothing was sent.\n")
      return
    end
    files[#files + 1] = { path = path, size = #text }
    contents[path] = text
  end
end

local function send(message)
  local ok, err = protocol.broadcast(modem, cfg, message)
  if not ok then error("send failed: " .. tostring(err), 0) end
  os.sleep(SEND_PAUSE_SECONDS)
end

local id = string.format("%s-%d", computer.address():sub(1, 8), math.floor(computer.uptime() * 1000))
local fileCount = #files
print(string.format("Sending %d files to the workers%s ...", fileCount, options.config and " (with config.lua)" or ""))
local sendOk, sendError = pcall(function()
  send({ kind = "update", stage = "begin", id = id, files = files })
  for i = 1, fileCount do
    local path = files[i].path
    local text = contents[path]
    for offset = 0, #text - 1, CHUNK_BYTES do
      send({ kind = "update", stage = "chunk", id = id, path = path, offset = offset,
        data = text:sub(offset + 1, offset + CHUNK_BYTES) })
    end
  end
  send({ kind = "update", stage = "finish", id = id })
end)
if not sendOk then
  io.stderr:write(tostring(sendError) .. "\nWorkers discard an unfinished update; nothing changed.\n")
  return
end

-- Answers, and every worker heard from meanwhile, so the silent ones can be named.
print("Waiting for the workers' answers ...")
local answered, seen = {}, {}
local waitUntil = computer.uptime() + ANSWER_SECONDS
while computer.uptime() < waitUntil do
  local signal, _, _, port, _, payload = event.pull(waitUntil - computer.uptime(), "modem_message")
  if signal and port == cfg.network.port then
    local message = protocol.decode(payload)
    if message and message.kind == "updateResult" and message.id == id and not answered[message.worker] then
      answered[message.worker] = message
      print(string.format("  %-8s %s  %s", tostring(message.name), message.ok and "OK    " or "FAILED", tostring(message.text)))
    elseif message and message.kind == "status" and message.worker then
      seen[message.worker] = message.name or message.worker:sub(1, 4)
    end
  end
end

local okCount, total = 0, 0
for _, answer in pairs(answered) do
  total = total + 1
  if answer.ok then okCount = okCount + 1 end
end
for address, name in pairs(seen) do
  if not answered[address] then
    print(string.format("  %-8s no answer (installed before network updates? update its disk once by hand)", name))
  end
end
print(string.format("%d of %d answering worker(s) updated.", okCount, total))
print("Start the coordinator again (reboot) when you are done.")
