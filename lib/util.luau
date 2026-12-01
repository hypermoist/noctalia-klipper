--!nonstrict
-- Pure helpers shared by every entry: printer list parsing, URL handling,
-- webcam resolution and text formatting. No host calls except noctalia.tr.

local M = {}

M.STATE_KEY = "klipper.view"
M.CMD_KEY = "klipper.cmd"
M.PANEL_ID = "hypermist/klipper:panel"
-- Webcam pacing: entries showing a camera set CAM_WANT_PREFIX..<entry> = interval ms (0 = off);
-- the service then bumps CAM_TICK_KEY at the fastest requested rate.
M.CAM_WANT_PREFIX = "klipper.camWant."
M.CAM_TICK_KEY = "klipper.camTick"

local function trim(s)
  return (string.gsub(s or "", "^%s+", ""):gsub("%s+$", ""))
end
M.trim = trim

-- "http://host:7125/" | "host" | "host:7125" -> "http://host:7125"
function M.normalizeUrl(raw)
  local s = trim(raw)
  if s == "" then return nil end
  if not string.find(s, "^https?://") then s = "http://" .. s end
  s = string.gsub(s, "/+$", "")
  local scheme, hostport, path = string.match(s, "^(https?)://([^/]+)(.*)$")
  if not scheme then return nil end
  -- no explicit port: plain http means Moonraker's default 7125, https keeps 443
  if scheme == "http" and not string.find(hostport, ":%d+$") then
    hostport = hostport .. ":7125"
  end
  return scheme .. "://" .. hostport .. path
end

-- A configured entry is "url" or "Name=url".
function M.parseEntry(entry)
  local name, url = string.match(entry or "", "^%s*([^=]-)%s*=%s*(.+)$")
  if not url then url = entry end
  local norm = M.normalizeUrl(url)
  if not norm then return nil end
  if name == "" then name = nil end
  return { url = norm, name = name }
end

function M.hostOf(url)
  return string.match(url or "", "^https?://%[?([^%]/:]+)") or url
end

-- "http://host:7125" -> "http://host" (the web UI / nginx origin that serves webcams)
function M.originOf(url)
  local scheme, hostport = string.match(url or "", "^(https?)://([^/]+)")
  if not scheme then return url end
  local host = string.gsub(hostport, ":%d+$", "")
  return scheme .. "://" .. host
end

-- Moonraker webcam urls are absolute, or relative to the web UI origin.
function M.resolveCamUrl(printerUrl, camUrl, webcamOrigin)
  camUrl = trim(camUrl)
  if camUrl == "" then return nil end
  if string.find(camUrl, "^https?://") then return camUrl end
  local origin = (webcamOrigin and webcamOrigin ~= "") and webcamOrigin or M.originOf(printerUrl)
  if string.sub(camUrl, 1, 1) ~= "/" then camUrl = "/" .. camUrl end
  return origin .. camUrl
end

-- Stable short id for file names.
function M.slug(s)
  local h = 5381
  for i = 1, #s do
    h = (h * 33 + string.byte(s, i)) % 4294967296
  end
  return string.format("%08x", h)
end

function M.formatDuration(sec)
  if not sec or sec ~= sec or sec < 0 then return "--" end
  sec = math.floor(sec + 0.5)
  local h = sec // 3600
  local m = (sec % 3600) // 60
  if h > 0 then return string.format("%dh%02dm", h, m) end
  if m > 0 then return string.format("%dm", m) end
  return string.format("%ds", sec)
end

function M.formatTemp(t)
  if type(t) ~= "number" then return "--" end
  return string.format("%.0f°", t)
end

function M.formatTempPair(h)
  if not h then return "--" end
  if (h.target or 0) > 0 then
    return string.format("%.0f° / %.0f°", h.temp or 0, h.target)
  end
  return string.format("%.0f°", h.temp or 0)
end

function M.basename(path)
  return string.match(path or "", "([^/]+)$") or path or ""
end

function M.stripGcode(name)
  return (string.gsub(name or "", "%.gcode$", ""))
end

-- Short label for a heater object name.
function M.heaterLabel(name)
  if name == "extruder" then return noctalia.tr("heater.extruder") end
  local n = string.match(name, "^extruder(%d+)$")
  if n then return noctalia.tr("heater.extruder_n", { n = tostring(tonumber(n) + 1) }) end
  if name == "heater_bed" then return noctalia.tr("heater.bed") end
  local generic = string.match(name, "^%S+%s+(.+)$")
  if generic then
    generic = string.gsub(generic, "_", " ")
    return (string.gsub(generic, "^%l", string.upper))
  end
  return name
end

-- Active-state helpers.
function M.isBusy(p)
  return p and (p.state == "printing" or p.state == "paused")
end

function M.stateColor(state)
  if state == "printing" then return "primary" end
  if state == "paused" then return "tertiary" end
  if state == "error" or state == "shutdown" then return "error" end
  if state == "offline" or state == "unauthorized" then return "on_surface_variant" end
  return "on_surface"
end

function M.stateGlyph(state)
  if state == "offline" or state == "unauthorized" then return "printer-off" end
  if state == "error" or state == "shutdown" then return "alert-triangle" end
  if state == "paused" then return "player-pause" end
  return "printer"
end

function M.stateText(p)
  if not p then return noctalia.tr("state.none") end
  return noctalia.tr("state." .. (p.state or "unknown"))
end

function M.findPrinter(view, id)
  if not view or not view.printers then return nil end
  for _, p in view.printers do
    if p.id == id then return p end
  end
  return nil
end

function M.activePrinter(view)
  if not view or not view.printers or #view.printers == 0 then return nil end
  return M.findPrinter(view, view.active) or view.printers[1]
end

-- Child list without the holes that `cond and node or nil` leaves behind.
function M.kids(...)
  local out = {}
  for i = 1, select("#", ...) do
    local v = select(i, ...)
    if v then table.insert(out, v) end
  end
  return out
end

-- Commands carry a nonce so two identical commands in a row both fire the watcher.
local nonce = 0
function M.send(cmd)
  nonce += 1
  cmd.nonce = tostring(noctalia.nowMs()) .. ":" .. tostring(nonce)
  noctalia.state.set(M.CMD_KEY, cmd)
end

return M
