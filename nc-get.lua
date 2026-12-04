-- Downloads Nuclear Control from GitHub into /home/nc/, and can set up a disk right after.
--
--   nc-get                         download or update the program in /home/nc/
--   nc-get worker /mnt/1a2/        update, then nc-install worker /mnt/1a2/
--   nc-get coordinator             update, then set this computer up as the coordinator
--   nc-get push                    update, then send the program to every worker over the network
--                                  (on the coordinator, with the coordinator program stopped)
--
-- Options:
--   --branch=name   download another branch (default: development)
--   -c              replace config.lua with the repository's; normally your edited one is kept
--   --config        with push: send this computer's config.lua to the workers too
--
-- Needs an internet card. Nothing is written until every file has downloaded.
-- First time, put this file into /home/bin/ (on the PATH, so it runs as plain "nc-get"):
--   wget https://raw.githubusercontent.com/TheAshenWolf/GTNH-OC-Nuclear-Control/development/nc-get.lua /home/bin/nc-get.lua
local component = require("component")
local computer = require("computer")
local filesystem = require("filesystem")
local shell = require("shell")

local REPOSITORY = "TheAshenWolf/GTNH-OC-Nuclear-Control"
local DEFAULT_BRANCH = "development"
local INSTALL_DIR = "/home/nc/"
local CONNECT_TIMEOUT_SECONDS = 20

local args, options = shell.parse(...)
-- Read before running nc-install, which sets the same variable.
local ownPath = os.getenv("_") and shell.resolve(os.getenv("_"))

local role, targetRoot = args[1], args[2]
if role and role ~= "worker" and role ~= "coordinator" and role ~= "push" then
  print("Usage: nc-get [worker|coordinator [target disk root] | push [--config]] [--branch=name] [-c]")
  return
end
if not component.isAvailable("internet") then
  io.stderr:write("nc-get needs an internet card.\n")
  return
end
local internetCard = component.internet
local branch = type(options.branch) == "string" and options.branch or DEFAULT_BRANCH
local baseUrl = "https://raw.githubusercontent.com/" .. REPOSITORY .. "/" .. branch .. "/"

-- Returns the whole body, or nil and a reason. A missing file (404) fails in finishConnect.
local function fetch(url)
  local handle, requestError = internetCard.request(url, nil, { ["User-Agent"] = "nc-get" })
  if not handle then return nil, requestError or "request refused" end
  local deadline = computer.uptime() + CONNECT_TIMEOUT_SECONDS
  while true do
    local ok, connected = pcall(handle.finishConnect)
    if not ok then
      handle.close()
      local reason = tostring(connected)
      -- OpenComputers reports a 404 as an error whose text is just the URL.
      if reason:find(url, 1, true) then reason = "not found (wrong branch, or not pushed yet?)" end
      return nil, reason
    end
    if connected then break end
    if computer.uptime() > deadline then
      handle.close()
      return nil, "timed out"
    end
    os.sleep(0.05)
  end
  local code, message = handle.response()
  if code and code ~= 200 then
    handle.close()
    return nil, "HTTP " .. tostring(code) .. " " .. tostring(message or "")
  end
  local chunks = {}
  while true do
    local ok, data = pcall(handle.read)
    if not ok then
      handle.close()
      return nil, tostring(data)
    end
    if data == nil then break end           -- end of the body
    if data == "" then os.sleep(0.05) else chunks[#chunks + 1] = data end
  end
  handle.close()
  return table.concat(chunks)
end

local function fail(text)
  io.stderr:write(text .. "\nNothing was changed.\n")
end

-- 1. The file list.
print("Nuclear Control from " .. REPOSITORY .. " (" .. branch .. ")")
local listText, listError = fetch(baseUrl .. "nc/files.lua")
if not listText then return fail("Could not download the file list: " .. listError) end
local listChunk = load(listText, "=files.lua", "t", {})
local listOk, fileList = pcall(listChunk or error)
if not listOk or type(fileList) ~= "table" or #fileList == 0 then
  return fail("The downloaded file list is not valid.")
end
for _, path in ipairs(fileList) do
  if type(path) ~= "string" or path:sub(1, 1) == "/" or path:find("..", 1, true) then
    return fail("The file list contains a bad path: " .. tostring(path))
  end
end

-- 2. Every file, into memory first.
local downloaded = {}
local fileCount = #fileList
for i = 1, fileCount do
  local path = fileList[i]
  io.write(string.format("[%d/%d] %s ... ", i, fileCount, path))
  local body, fetchError = fetch(baseUrl .. "nc/" .. path)
  if not body then
    print("failed")
    return fail(path .. ": " .. fetchError)
  end
  print(#body .. " bytes")
  downloaded[path] = body
end
local newSelf = ownPath and fetch(baseUrl .. "nc-get.lua")

-- 3. Write them.
local function writeFile(path, text)
  filesystem.makeDirectory(filesystem.path(path))
  local file = assert(io.open(path, "wb"))
  file:write(text)
  file:close()
end

local keptConfig = false
for _, path in ipairs(fileList) do
  local destination = INSTALL_DIR .. path
  if path == "config.lua" and filesystem.exists(destination) and not options.c then
    keptConfig = true
  else
    writeFile(destination, downloaded[path])
  end
end

-- Program files that are no longer in the list (renamed or deleted in the repository).
-- Only libraries and nc-*.lua programs: logs, learned state and your own files stay.
local listed = {}
for _, path in ipairs(fileList) do listed[path] = true end
local function removeStale(directory, relative)
  for name in filesystem.list(directory) do
    local path = relative .. name
    if name:sub(-1) == "/" then
      removeStale(directory .. name, path)
    elseif not listed[path] and (path:sub(1, 4) == "lib/" or path:match("^nc[%-%.][^/]*%.lua$")) then
      filesystem.remove(directory .. name)
      print("Removed old file " .. path)
    end
  end
end
removeStale(INSTALL_DIR, "")

if newSelf and newSelf ~= "" then writeFile(ownPath, newSelf) end

print("Downloaded " .. fileCount .. " files to " .. INSTALL_DIR)
if keptConfig then print("Kept your config.lua (nc-get -c replaces it with the repository's).") end

-- 4. Optionally send it to the workers, or set up a disk.
if role == "push" then
  if options.config then
    shell.execute(INSTALL_DIR .. "nc-push.lua", nil, "--config")
  else
    shell.execute(INSTALL_DIR .. "nc-push.lua")
  end
elseif role then
  local installArgs = { role }
  if targetRoot then installArgs[2] = targetRoot end
  shell.execute(INSTALL_DIR .. "nc-install.lua", nil, table.unpack(installArgs))
end
