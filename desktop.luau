--!nonstrict
-- Desktop tile: webcam frame with the job status underneath.

local U = require("./lib/util.luau")
local Cam = require("./lib/webcam.luau")

local view = noctalia.state.get(U.STATE_KEY)
local stream = Cam.Stream.new()
local streamFailed = {}
local useStream = false
local cam = Cam.new("desk-" .. U.slug(tostring(noctalia.nowMs()) .. tostring(math.random(1, 1e9))))

local function cfg(key, fallback)
  local v = noctalia.getConfig(key)
  if v == nil then return fallback end
  return v
end

local function target()
  local pin = string.lower(U.trim(cfg("printer", "")))
  if pin ~= "" and view and view.printers then
    local norm = U.normalizeUrl(pin)
    for _, p in view.printers do
      if string.lower(p.name) == pin or string.lower(p.host) == pin or p.id == norm then return p end
    end
    return nil
  end
  return U.activePrinter(view)
end

local function wantCam(p)
  if not p or not cfg("show_webcam", true) then return nil end
  if cfg("webcam_only_while_printing", false) and not U.isBusy(p) then return nil end
  if p.state == "offline" then return nil end
  return p.webcams and p.webcams[1] or nil
end

local setWanted
local interval
local function render()
  local p = target()
  local width = cfg("width", 320)
  if not p then
    cam:setUrl(nil)
    stream:clear()
    setWanted(0)
    desktopWidget.render(ui.column({ gap = 6, padding = 12, align = "center", fill = "surface/0.8", radius = 14, width = width }, {
      ui.glyph({ name = "printer-off", size = 28, color = "on_surface_variant" }),
      ui.label({ text = noctalia.tr("state.none"), color = "on_surface_variant", fontSize = 12 }),
    }))
    return
  end

  local c = wantCam(p)
  local mode = cfg("webcam_mode", "auto")
  useStream = c ~= nil and mode ~= "snapshot" and Cam.Stream.supported(c) and not (mode == "auto" and streamFailed[c.stream])
  if useStream then
    stream:setSource(c, cfg("stream_width", 640), cfg("stream_fps", 30))
    cam:setUrl(nil)
    setWanted(1000)
  else
    stream:clear()
    cam:setUrl(c and c.snapshot or nil)
    setWanted(c and interval() or 0)
  end
  local children = {}
  if c then
    local inner = width - 16
    local rot = (c.rotation or 0) % 360
    local aspect = (useStream and stream:aspect()) or cam.aspect or (c.aspect or (4 / 3))
    if rot == 90 or rot == 270 then aspect = 1 / aspect end
    local h = math.floor(inner / aspect + 0.5)
    if useStream then
      table.insert(children, stream:node({ width = inner, height = h, radius = 10, flipH = c.flipH, flipV = c.flipV, rotation = rot }))
    elseif cam.path then
      table.insert(children, cam:node({ width = inner, height = h, radius = 10, flipH = c.flipH, flipV = c.flipV, rotation = rot }))
    else
      local status = cam:status()
      table.insert(children, ui.column({ width = inner, height = h, radius = 10, fill = "surface_container", align = "center", justify = "center", gap = 6 }, {
        ui.glyph({ name = status == "offline" and "camera-off" or "loader-2", size = 26, color = "on_surface_variant" }),
        ui.label({ text = noctalia.tr(status == "offline" and "webcam.offline_short" or "webcam.loading"), fontSize = 11, color = "on_surface_variant" }),
      }))
    end
  end

  local busy = U.isBusy(p)
  local title = ui.row({ gap = 6, align = "center" }, {
    ui.glyph({ name = U.stateGlyph(p.state), size = 16, color = U.stateColor(p.state) }),
    ui.label({ text = p.name, fontSize = 13, fontWeight = "bold", flexGrow = 1, maxLines = 1 }),
    ui.label({ text = busy and string.format("%d%%", math.floor((p.progress or 0) * 100)) or U.stateText(p), fontSize = 13, fontWeight = "bold", color = U.stateColor(p.state) }),
  })
  table.insert(children, title)
  if busy then
    table.insert(children, ui.label({ text = U.stripGcode(U.basename(p.filename)), fontSize = 11, color = "on_surface_variant", maxLines = 1, maxWidth = width - 16 }))
    table.insert(children, ui.progress({ progress = math.clamp(p.progress or 0, 0, 1), height = 5, radius = 3, fill = p.state == "paused" and "tertiary" or "primary" }))
  end
  local temps = {}
  for _, h in (p.heaters or {}) do
    if h.name == "extruder" or h.name == "heater_bed" then
      table.insert(temps, ui.glyph({ name = (h.target or 0) > 0 and "flame" or "temperature", size = 12, color = (h.target or 0) > 0 and "primary" or "on_surface_variant" }))
      table.insert(temps, ui.label({ text = U.formatTempPair(h), fontSize = 11, color = "on_surface_variant" }))
    end
  end
  if busy then
    table.insert(temps, ui.spacer({ flexGrow = 1 }))
    table.insert(temps, ui.glyph({ name = "hourglass-high", size = 12, color = "on_surface_variant" }))
    table.insert(temps, ui.label({ text = U.formatDuration(p.eta), fontSize = 11, color = "on_surface_variant" }))
  end
  if #temps > 0 then table.insert(children, ui.row({ gap = 4, align = "center" }, temps)) end

  desktopWidget.render(ui.column({ gap = 6, padding = 8, fill = "surface/0.85", radius = 14, width = width }, children))
end

noctalia.state.watch(U.STATE_KEY, function(v)
  view = v
  render()
end)

function interval()
  return math.max(250, cfg("desktop_webcam_refresh_ms", 1000))
end

-- The service ticks CAM_TICK_KEY while some entry asks for webcam frames.
local wanted = nil
function setWanted(ms)
  if ms == wanted then return end
  wanted = ms
  noctalia.state.set(U.CAM_WANT_PREFIX .. "desktop", ms)
end

noctalia.state.watch(U.CAM_TICK_KEY, function()
  if not wanted or wanted == 0 then return end
  if useStream then
    local changed = stream:poll()
    if stream:state() == "error" and cfg("webcam_mode", "auto") == "auto" then
      local p = target()
      local c = p and wantCam(p)
      if c then streamFailed[c.stream] = true end
      changed = true
    end
    if changed then render() end
  else
    cam:tick(interval() - 20, render)
  end
end)

function onExit()
  cam:cleanup()
  noctalia.state.set(U.CAM_WANT_PREFIX .. "desktop", 0)
end

render()
