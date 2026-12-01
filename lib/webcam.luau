--!nonstrict
-- Snapshot-polling webcam feed. ui.image only reads local files, so each frame
-- is downloaded to a fresh file name (a new path is what makes the image node
-- reload) and the older frames are deleted behind it.

local Cam = {}
Cam.__index = Cam

local KEEP_FILES = 3
local FAIL_BACKOFF_MS = 3000
local OFFLINE_AFTER = 3

-- Pixel size from a JPEG's SOF marker, or nil.
local function jpegSize(data)
  if not data or string.byte(data, 1) ~= 0xFF or string.byte(data, 2) ~= 0xD8 then return nil end
  local i = 3
  local n = #data
  while i + 8 <= n do
    if string.byte(data, i) ~= 0xFF then return nil end
    local marker = string.byte(data, i + 1)
    if marker == 0xFF then
      i += 1
    else
      local len = string.byte(data, i + 2) * 256 + string.byte(data, i + 3)
      if marker >= 0xC0 and marker <= 0xCF and marker ~= 0xC4 and marker ~= 0xC8 and marker ~= 0xCC then
        local h = string.byte(data, i + 5) * 256 + string.byte(data, i + 6)
        local w = string.byte(data, i + 7) * 256 + string.byte(data, i + 8)
        if w > 0 and h > 0 then return w, h end
        return nil
      end
      i += 2 + len
    end
  end
  return nil
end

local function camDir()
  local dir = noctalia.pluginDataDir() .. "/cam"
  noctalia.mkdirAll(dir)
  return dir
end

function Cam.new(prefix)
  local self = setmetatable({
    prefix = prefix,
    dir = camDir(),
    seq = 0,
    url = nil,
    path = nil,
    files = {},
    inflight = false,
    inflightAt = 0,
    lastAttempt = 0,
    failures = 0,
    lastFrameAt = 0,
    token = 0,
  }, Cam)
  -- leftovers from earlier runs: any frame not touched for a minute is stale
  local cutoff = os.time() - 60
  for _, name in (noctalia.listDir(self.dir) or {}) do
    local path = self.dir .. "/" .. name
    local info = noctalia.fileInfo(path)
    if info and not info.isDir and (info.mtime or 0) < cutoff then
      noctalia.removeFile(path)
    end
  end
  return self
end

function Cam:setUrl(url)
  if url == "" then url = nil end
  if url == self.url then return end
  self.url = url
  self.path = nil
  self.aspect = nil
  self.failures = 0
  self.lastAttempt = 0
  self.token += 1 -- drop the result of a request for the old camera
  self.inflight = false
end

-- "none" | "loading" | "live" | "offline"
function Cam:status()
  if not self.url then return "none" end
  if self.failures >= OFFLINE_AFTER then return "offline" end
  if not self.path then return "loading" end
  return "live"
end

-- Starts a download when one is due. onFrame() runs when what should be shown changed.
function Cam:tick(intervalMs, onFrame)
  if not self.url then return end
  local now = noctalia.nowMs()
  if self.inflight and now - self.inflightAt < 10000 then return end
  local interval = intervalMs
  if self.failures >= OFFLINE_AFTER then interval = math.max(interval, FAIL_BACKOFF_MS) end
  if now - self.lastAttempt < interval then return end

  self.seq += 1
  local dest = string.format("%s/%s-%d.jpg", self.dir, self.prefix, self.seq)
  local token = self.token
  self.inflight = true
  self.inflightAt = now
  self.lastAttempt = now
  local accepted = noctalia.download(self.url, dest, function(ok)
    if token ~= self.token then
      noctalia.removeFile(dest)
      return
    end
    self.inflight = false
    local info = ok and noctalia.fileInfo(dest)
    if info and info.size and info.size > 64 then
      self.path = dest
      self.failures = 0
      if not self.aspect then
        local w, h = jpegSize(noctalia.readFile(dest))
        if w then self.aspect = w / h end
      end
      self.lastFrameAt = noctalia.nowMs()
      table.insert(self.files, dest)
      while #self.files > KEEP_FILES do
        noctalia.removeFile(table.remove(self.files, 1))
      end
      onFrame()
    else
      noctalia.removeFile(dest)
      self.failures += 1
      if self.failures == OFFLINE_AFTER then
        self.path = nil
        onFrame()
      end
    end
  end)
  if not accepted then self.inflight = false end
end

-- Frame node, double-buffered: the previous frame stays painted underneath (same key and
-- path, so its texture is kept) while the newest one decodes on top. Swapping a single
-- image's path instead blanks it for a frame, which shows as flicker.
--   o = { width, height, radius, flipH, flipV, rotation, onClick, tooltip, fill }
function Cam:node(o)
  local w, h = o.width, o.height
  local rot = (o.rotation or 0) % 360
  local iw, ih = w, h
  if rot == 90 or rot == 270 then iw, ih = h, w end
  local base = (h - ih) / 2
  local kids = {}
  local n = #self.files
  local first = math.max(1, n - 1)
  for i = first, n do
    local path = self.files[i]
    local top = i == n and n > first
    table.insert(kids, ui.image({
      key = path,
      path = path,
      width = iw,
      height = ih,
      radius = o.radius,
      fit = "contain",
      scaleX = o.flipH and -1 or 1,
      scaleY = o.flipV and -1 or 1,
      rotation = rot,
      translateY = top and (base - ih) or base,
    }))
  end
  return ui.column({
    width = w, height = h, radius = o.radius, clip = true, align = "center", justify = "start",
    fill = o.fill or "#000000", onClick = o.onClick, tooltip = o.tooltip,
  }, kids)
end

function Cam:cleanup()
  self.token += 1
  for _, f in self.files do noctalia.removeFile(f) end
  self.files = {}
  self.path = nil
  self.inflight = false
end

return Cam
