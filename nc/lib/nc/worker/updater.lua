-- Receives a program update from the coordinator (nc-push) over the network.
--   { kind = "update", stage = "begin", id, files = { { path, size }, ... } }
--   { kind = "update", stage = "chunk", id, path, offset, data }
--   { kind = "update", stage = "finish", id }
-- Only the coordinator this worker takes orders from may update it. Files are staged in
-- update-staging/ first and copied into place only when every one arrived complete, so a
-- lost packet changes nothing. Learned state, logs and your own files are never touched.
local filesystem = require("filesystem")

local STAGING = "update-staging/"

local Updater = {}
Updater.__index = Updater

function Updater.new(dir)
  local self = setmetatable({}, Updater)
  self.dir = dir
  self.id = nil
  return self
end

-- Program files only: no absolute paths, no "..", nothing outside lib/ and the nc programs.
local function validPath(path)
  if type(path) ~= "string" or path:sub(1, 1) == "/" or path:find("..", 1, true) then return false end
  if not path:match("^[%w_%-%./]+$") then return false end
  return path:sub(1, 4) == "lib/" or path:match("^nc%-[%w_%-]+%.lua$") ~= nil
    or path == "files.lua" or path == "config.lua"
end

local function removeTree(path)
  if filesystem.isDirectory(path) then
    for name in filesystem.list(path) do removeTree(path .. name) end
  end
  if filesystem.exists(path) then filesystem.remove(path) end
end

-- Program files that are no longer in the list (same rule as nc-get).
local function removeStale(directory, relative, listed)
  for name in filesystem.list(directory) do
    local path = relative .. name
    if name:sub(-1) == "/" then
      if path ~= STAGING then removeStale(directory .. name, path, listed) end
    elseif not listed[path] and (path:sub(1, 4) == "lib/" or path:match("^nc[%-%.][^/]*%.lua$")) then
      filesystem.remove(directory .. name)
    end
  end
end

function Updater:fail(text)
  self.failure = self.failure or text
end

function Updater:begin(message)
  if type(message.files) ~= "table" or #message.files == 0 then return { ok = false, text = "empty file list" } end
  for _, file in ipairs(message.files) do
    if not validPath(file.path) or type(file.size) ~= "number" then
      return { ok = false, text = "refused: bad path " .. tostring(file.path) }
    end
  end
  removeTree(self.dir .. STAGING)
  filesystem.makeDirectory(self.dir .. STAGING)
  self.id = message.id
  self.files = message.files
  self.written = {}
  for _, file in ipairs(message.files) do
    self.written[file.path] = 0
    -- An empty file gets no chunk; create it now.
    local stagedPath = self.dir .. STAGING .. file.path
    filesystem.makeDirectory(filesystem.path(stagedPath))
    local handle = io.open(stagedPath, "wb")
    if handle then handle:close() else self:fail("cannot write " .. file.path) end
  end
  self.failure = nil
  return nil
end

function Updater:chunk(message)
  local path = message.path
  local expected = self.written[path]
  if not expected then return self:fail("unexpected file " .. tostring(path)) end
  if message.offset ~= expected or type(message.data) ~= "string" then
    return self:fail(string.format("%s: data missing at byte %d", path, expected))
  end
  local handle = io.open(self.dir .. STAGING .. path, "ab")
  if not handle then return self:fail("cannot write " .. path) end
  handle:write(message.data)
  handle:close()
  self.written[path] = expected + #message.data
end

-- Copies the staged files into place. Returns the number of files installed.
function Updater:install()
  local listed = {}
  for _, file in ipairs(self.files) do
    local target = self.dir .. file.path
    filesystem.makeDirectory(filesystem.path(target))
    if filesystem.exists(target) then filesystem.remove(target) end
    filesystem.copy(self.dir .. STAGING .. file.path, target)
    listed[file.path] = true
  end
  -- Only a full program (with its file list) may remove files.
  if listed["files.lua"] then removeStale(self.dir, "", listed) end
  removeTree(self.dir .. STAGING)
  return #self.files
end

function Updater:finish()
  if self.failure then
    removeTree(self.dir .. STAGING)
    return { ok = false, text = self.failure .. " - nothing changed, run nc-push again" }
  end
  for _, file in ipairs(self.files) do
    if self.written[file.path] ~= file.size then
      removeTree(self.dir .. STAGING)
      return { ok = false, text = string.format("%s incomplete (%d of %d bytes) - nothing changed, run nc-push again",
        file.path, self.written[file.path], file.size) }
    end
  end
  local ok, installed = pcall(self.install, self)
  if not ok then return { ok = false, text = "install failed: " .. tostring(installed) } end
  return { ok = true, restart = true, text = string.format("installed %d files, restarting", installed) }
end

-- Handles one update message. Returns a result { ok, text, restart } to report, or nil.
function Updater:handle(message, sender, coordinatorAddress)
  if message.stage == "begin" then
    if not sender or sender ~= coordinatorAddress then
      return { ok = false, text = "refused: not from the coordinator this worker takes orders from" }
    end
    return self:begin(message)
  end
  -- Chunks and the finish of an update this worker did not accept are ignored.
  if not self.id or message.id ~= self.id or sender ~= coordinatorAddress then return nil end
  if message.stage == "chunk" then
    self:chunk(message)
    return nil
  elseif message.stage == "finish" then
    self.id = nil
    return self:finish()
  end
  return nil
end

return Updater
