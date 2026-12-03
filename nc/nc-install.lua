-- Sets up a disk as a Nuclear Control worker or coordinator.
--
--   nc-install worker                 this computer runs a worker at boot
--   nc-install coordinator            this computer starts the coordinator when its shell opens
--   nc-install worker /mnt/1a2/       prepare ANOTHER disk (mounted at /mnt/1a2/) that already
--                                     has OpenOS on it: copies the program and sets it up there
--
-- A worker runs as an OpenOS rc service, so it starts at boot even without a screen.
-- The coordinator starts from /home/.shrc, because it needs the screen and keyboard.
local shell = require("shell")
local filesystem = require("filesystem")

local args = { ... }
local role = args[1]
local targetRoot = args[2] or "/"
if targetRoot:sub(-1) ~= "/" then targetRoot = targetRoot .. "/" end

if role ~= "worker" and role ~= "coordinator" then
  print("Usage: nc-install worker|coordinator [target disk root, e.g. /mnt/1a2/]")
  return
end

local sourceDir = shell.getWorkingDirectory()
do
  local programPath = shell.resolve(os.getenv("_") or "nc-install.lua")
  if programPath then sourceDir = filesystem.path(programPath) end
end
if sourceDir:sub(-1) ~= "/" then sourceDir = sourceDir .. "/" end
local installDir = "/home/nc/"                -- path as the target machine will see it
local targetDir = targetRoot .. "home/nc/"    -- path on the disk we are writing to

local function writeFile(path, text)
  filesystem.makeDirectory(filesystem.path(path))
  local file = assert(io.open(path, "w"))
  file:write(text)
  file:close()
end

local function readFile(path)
  local file = io.open(path, "r")
  if not file then return nil end
  local text = file:read("*a")
  file:close()
  return text
end

-- Copies the program folder, skipping files that belong to one machine (logs, learned state).
local MACHINE_FILES = { ["nc.log"] = true, ["nc.log.old"] = true, ["inspect.txt"] = true }
local function copyTree(fromDir, toDir)
  filesystem.makeDirectory(toDir)
  for name in filesystem.list(fromDir) do
    local fromPath, toPath = fromDir .. name, toDir .. name
    if name:sub(-1) == "/" then
      -- Never copy the target into itself (target disk mounted inside the program folder).
      if filesystem.canonical(fromPath) ~= filesystem.canonical(targetRoot) then copyTree(fromPath, toPath) end
    elseif not MACHINE_FILES[name] and not name:match("^worker%-") and not name:match("^coordinator%-") then
      if filesystem.exists(toPath) then filesystem.remove(toPath) end
      filesystem.copy(fromPath, toPath)
    end
  end
end

if filesystem.canonical(sourceDir) ~= filesystem.canonical(targetDir) then
  print("Copying program to " .. targetDir)
  copyTree(sourceDir, targetDir)
end

-- rc.cfg is a Lua file of assignments such as: enabled = {"nc_worker"}
local function setRcEnabled(serviceName, enabled)
  local path = targetRoot .. "etc/rc.cfg"
  local settings = {}
  local text = readFile(path)
  if text then
    local chunk = load(text, "=rc.cfg", "t", settings)
    if chunk then pcall(chunk) end
  end
  settings.enabled = settings.enabled or {}
  local list = {}
  for _, name in ipairs(settings.enabled) do
    if name ~= serviceName then list[#list + 1] = name end
  end
  if enabled then list[#list + 1] = serviceName end
  settings.enabled = list
  local lines = {}
  for key, value in pairs(settings) do
    if type(value) == "table" then
      local items = {}
      for _, item in ipairs(value) do items[#items + 1] = string.format("%q", tostring(item)) end
      lines[#lines + 1] = key .. " = {" .. table.concat(items, ", ") .. "}"
    elseif type(value) == "string" then
      lines[#lines + 1] = key .. " = " .. string.format("%q", value)
    else
      lines[#lines + 1] = key .. " = " .. tostring(value)
    end
  end
  table.sort(lines)
  writeFile(path, table.concat(lines, "\n") .. "\n")
end

local SHRC_LINE = installDir .. "nc-coordinator.lua"
local function setShrc(enabled)
  local path = targetRoot .. "home/.shrc"
  local kept = {}
  for line in ((readFile(path) or "") .. "\n"):gmatch("(.-)\n") do
    if line ~= "" and line ~= SHRC_LINE then kept[#kept + 1] = line end
  end
  if enabled then kept[#kept + 1] = SHRC_LINE end
  writeFile(path, table.concat(kept, "\n") .. "\n")
end

local SERVICE = [[
-- Nuclear Control worker service, written by nc-install.
-- Start/stop by hand: rc nc_worker start | rc nc_worker stop
local thread = require("thread")
local computer = require("computer")
local worker

function start()
  if worker and worker:status() ~= "dead" then return end
  worker = thread.create(function() dofile("]] .. installDir .. [[nc-worker.lua") end)
  worker:detach()
end

function stop()
  -- The worker switches its reactors off before it ends.
  computer.pushSignal("nc_stop")
end
]]

if role == "worker" then
  writeFile(targetRoot .. "etc/rc.d/nc_worker.lua", SERVICE)
  setRcEnabled("nc_worker", true)
  setShrc(false)
  print("Worker installed: it starts at every boot.")
  print("On first start it pairs the reactors cabled to this server by itself.")
else
  if filesystem.exists(targetRoot .. "etc/rc.d/nc_worker.lua") then setRcEnabled("nc_worker", false) end
  setShrc(true)
  print("Coordinator installed: it starts when the computer boots to its shell.")
end
if targetRoot == "/" then
  print("Reboot to start, or run " .. installDir .. (role == "worker" and "nc-worker" or "nc-coordinator") .. " now.")
end
