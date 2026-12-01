--!nonstrict
-- Printer panel: printer picker + discovery, live webcam, job progress,
-- temperatures and print controls. Everything comes from the service's
-- "klipper.view"; commands go back through "klipper.cmd".

local U = require("./lib/util.luau")
local Cam = require("./lib/webcam.luau")

local PANEL_W = 440
local PAD = 16
local INNER_W = PANEL_W - PAD * 2 - 28 -- the host panel adds ~14px padding per side
local CONFIRM_MS = 4000
local NEEDS_CONFIRM = { cancel = true, estop = true, firmware_restart = true, restart = true }

local view = noctalia.state.get(U.STATE_KEY)
local isOpen = false
local cam = Cam.new("panel")
local stream = Cam.Stream.new()
local streamFailed = {} -- stream url -> true: fell back to snapshots for this camera
local useStream = false
local camWant = nil
local camIndex = {} -- printer id -> selected webcam index
local camPaused = false
local confirm = nil -- { action, at }

local function cfg(key, fallback)
  local v = noctalia.getConfig(key)
  if v == nil then return fallback end
  return v
end

local function camInterval()
  return math.max(100, cfg("webcam_refresh_ms", 500))
end

local function currentCam(p)
  if not p or not p.webcams or #p.webcams == 0 then return nil, 0 end
  local idx = camIndex[p.id] or 1
  if idx > #p.webcams then idx = 1 end
  return p.webcams[idx], idx
end

local function webcamMode()
  return cfg("webcam_mode", "auto")
end

local function setCamWant(ms)
  if ms ~= camWant then
    camWant = ms
    noctalia.state.set(U.CAM_WANT_PREFIX .. "panel", ms)
  end
end

-- Picks live stream or snapshot polling for the visible camera.
local function syncCam()
  local p = U.activePrinter(view)
  local c = currentCam(p)
  local active = isOpen and c and not camPaused and cfg("panel_webcam", true) and p.state ~= "offline"
  local mode = webcamMode()
  useStream = active and mode ~= "snapshot" and Cam.Stream.supported(c) and not (mode == "auto" and streamFailed[c.stream]) or false
  if useStream then
    stream:setSource(c, cfg("stream_width", 640), cfg("stream_fps", 30))
    cam:setUrl(nil)
    setCamWant(1000) -- heartbeat checks only; frames do not go through Luau
  else
    stream:clear()
    cam:setUrl(active and c.snapshot or nil)
    setCamWant(active and camInterval() or 0)
  end
end

---------------------------------------------------------------- pieces

local function header(p)
  local names = {}
  local selected = 0
  for i, q in (view and view.printers or {}) do
    local mark = q.state == "printing" and string.format(" · %d%%", math.floor((q.progress or 0) * 100)) or (" · " .. U.stateText(q))
    table.insert(names, q.name .. mark)
    if p and q.id == p.id then selected = i - 1 end
  end
  local discovering = view and view.discovering
  return ui.row({ gap = 6, align = "center" }, U.kids(
    #names > 0 and ui.select({
      key = "printer-select",
      options = names,
      selectedIndex = selected,
      controlSize = "sm",
      flexGrow = 1,
      onChange = function(idx)
        local q = view.printers[(tonumber(idx) or 0) + 1]
        if q then U.send({ op = "select", id = q.id }) end
      end,
    }) or ui.label({ text = noctalia.tr("title"), fontSize = 16, fontWeight = "bold", flexGrow = 1 }),
    ui.button({
      glyph = discovering and "loader-2" or "radar",
      variant = "ghost",
      controlSize = "sm",
      enabled = not discovering,
      tooltip = noctalia.tr("button.discover"),
      onClick = function() U.send({ op = "discover" }) end,
    }),
    p and ui.button({
      glyph = "world-www",
      variant = "ghost",
      controlSize = "sm",
      tooltip = noctalia.tr("button.web_ui"),
      onClick = function() noctalia.runAsync({ "xdg-open", U.originOf(p.url) }) end,
    }) or nil,
    ui.button({
      glyph = "settings",
      variant = "ghost",
      controlSize = "sm",
      tooltip = noctalia.tr("button.settings"),
      onClick = function() noctalia.openSettings() end,
    }),
    ui.button({ glyph = "x", variant = "ghost", controlSize = "sm", tooltip = noctalia.tr("button.close"), onClick = function() panel.close() end })
  ))
end

local function camPlaceholder(w, h, glyph, text)
  return ui.column({ width = w, height = h, fill = "surface_container", radius = 12, align = "center", justify = "center", gap = 8 }, {
    ui.glyph({ name = glyph, size = 32, color = "on_surface_variant" }),
    ui.label({ text = text, fontSize = 12, color = "on_surface_variant", textAlign = "center", maxWidth = w - 32, maxLines = 3 }),
  })
end

local function webcamSection(p)
  if not cfg("panel_webcam", true) then return nil end
  local c, idx = currentCam(p)
  local rot = c and (c.rotation % 360) or 0
  local aspect = (useStream and stream:aspect()) or cam.aspect or (c and c.aspect or (4 / 3))
  if rot == 90 or rot == 270 then aspect = 1 / aspect end
  local w = INNER_W
  local h = math.min(math.floor(w / aspect + 0.5), cfg("webcam_max_height", 420))

  local frame
  if not c then
    frame = camPlaceholder(w, math.floor(w * 0.45), "camera-off", noctalia.tr("webcam.none"))
  elseif camPaused then
    frame = camPlaceholder(w, h, "player-pause", noctalia.tr("webcam.paused"))
  elseif useStream then
    frame = stream:node({
      width = w, height = h, radius = 12, flipH = c.flipH, flipV = c.flipV, rotation = rot,
      onClick = function() noctalia.runAsync({ "xdg-open", c.stream }) end,
      tooltip = noctalia.tr("webcam.open_stream"),
    })
  else
    local status = cam:status()
    if status == "live" then
      frame = cam:node({
        width = w, height = h, radius = 12, flipH = c.flipH, flipV = c.flipV, rotation = rot,
        onClick = c.stream ~= "" and function() noctalia.runAsync({ "xdg-open", c.stream }) end or nil,
        tooltip = c.stream ~= "" and noctalia.tr("webcam.open_stream") or nil,
      })
    elseif status == "offline" then
      frame = camPlaceholder(w, h, "camera-off", noctalia.tr("webcam.offline", { url = c.snapshot }))
    else
      frame = camPlaceholder(w, h, "loader-2", noctalia.tr("webcam.loading"))
    end
  end

  local controls = {}
  if c then
    table.insert(controls, ui.glyph({ name = "video", size = 14, color = "on_surface_variant" }))
    if #p.webcams > 1 then
      local names = {}
      for _, wc in p.webcams do table.insert(names, wc.name) end
      table.insert(controls, ui.select({
        key = "cam-select",
        options = names,
        selectedIndex = idx - 1,
        controlSize = "sm",
        flexGrow = 1,
        onChange = function(v)
          camIndex[p.id] = (tonumber(v) or 0) + 1
          syncCam()
          render()
        end,
      }))
    else
      table.insert(controls, ui.label({ text = c.name, fontSize = 12, color = "on_surface_variant", flexGrow = 1 }))
    end
    if not camPaused then
      local info
      if useStream then
        local st = stream:state()
        info = st == "streaming" and noctalia.tr("webcam.live_fps", { fps = string.format("%.0f", stream:fps()) }) or noctalia.tr("webcam.connecting")
      else
        info = noctalia.tr("webcam.snapshot_mode")
      end
      table.insert(controls, ui.label({ text = info, fontSize = 11, color = "on_surface_variant" }))
    end
    table.insert(controls, ui.button({
      glyph = camPaused and "player-play" or "player-pause",
      variant = "ghost",
      controlSize = "sm",
      tooltip = noctalia.tr(camPaused and "webcam.resume" or "webcam.pause"),
      onClick = function()
        camPaused = not camPaused
        syncCam()
        render()
      end,
    }))
    if c.stream ~= "" then
      table.insert(controls, ui.button({
        glyph = "external-link",
        variant = "ghost",
        controlSize = "sm",
        tooltip = noctalia.tr("webcam.open_stream"),
        onClick = function() noctalia.runAsync({ "xdg-open", c.stream }) end,
      }))
    end
  end

  return ui.column({ gap = 4 }, U.kids(
    frame,
    #controls > 0 and ui.row({ gap = 6, align = "center" }, controls) or nil
  ))
end

local function stat(glyph, label, value)
  return ui.column({ gap = 2, flexGrow = 1 }, {
    ui.row({ gap = 4, align = "center" }, {
      ui.glyph({ name = glyph, size = 12, color = "on_surface_variant" }),
      ui.label({ text = label, fontSize = 11, color = "on_surface_variant" }),
    }),
    ui.label({ text = value, fontSize = 14, fontWeight = "bold" }),
  })
end

local function jobSection(p)
  local busy = U.isBusy(p)
  local showJob = p.filename ~= "" and (busy or p.state == "complete" or p.state == "cancelled" or p.state == "error")
  local stateRow = ui.row({ gap = 8, align = "center" }, {
    ui.glyph({ name = U.stateGlyph(p.state), size = 18, color = U.stateColor(p.state) }),
    ui.label({ text = U.stateText(p), fontSize = 15, fontWeight = "bold", color = U.stateColor(p.state), flexGrow = 1 }),
    ui.label({ text = p.app .. " · " .. p.host, fontSize = 11, color = "on_surface_variant" }),
  })

  local children = { stateRow }
  if p.stateMessage ~= "" and p.state ~= "printing" then
    table.insert(children, ui.label({ text = U.trim(p.stateMessage), fontSize = 12, color = U.stateColor(p.state), maxLines = 4, maxWidth = INNER_W - 24 }))
  end

  if showJob then
    local textCol = ui.column({ gap = 2, flexGrow = 1, justify = "center" }, {
      ui.label({ text = U.stripGcode(U.basename(p.filename)), fontSize = 13, fontWeight = "semibold", maxLines = 2, maxWidth = INNER_W - 100 }),
      ui.label({
        text = string.format("%.1f%%  ·  %s", (p.progress or 0) * 100, p.filamentUsed > 0 and string.format("%.2f m", p.filamentUsed / 1000) or ""),
        fontSize = 12,
        color = "on_surface_variant",
      }),
    })
    local row = {}
    if p.thumbnail ~= "" and cfg("show_thumbnail", true) then
      table.insert(row, ui.image({ path = p.thumbnail, width = 56, height = 56, radius = 8, fit = "contain" }))
    end
    table.insert(row, textCol)
    table.insert(children, ui.row({ gap = 10, align = "center" }, row))
    table.insert(children, ui.progress({ progress = math.clamp(p.progress or 0, 0, 1), height = 6, radius = 3, fill = p.state == "paused" and "tertiary" or "primary" }))
    if busy then
      local doneAt = p.eta and noctalia.formatTime(noctalia.timeFormat(), os.time() + math.floor(p.eta)) or "--"
      table.insert(children, ui.row({ gap = 8 }, U.kids(
        stat("clock", noctalia.tr("label.elapsed"), U.formatDuration(p.printDuration)),
        stat("hourglass-high", noctalia.tr("label.remaining"), U.formatDuration(p.eta)),
        stat("circle-check", noctalia.tr("label.done_at"), doneAt),
        (p.layer and p.totalLayer) and stat("stack-2", noctalia.tr("label.layer"), string.format("%d/%d", p.layer, p.totalLayer)) or nil
      )))
    end
  end
  return ui.column({ gap = 8, padding = 12, fill = "surface_container", radius = 12 }, children)
end

-- Temperature targets: a value the user just set wins over the polled
-- target for a few seconds, so the controls answer at once.
local PENDING_MS = 6000
local pendingTarget = {} -- "printer|heater" -> { value, at }
local drafts = {} -- "printer|heater" -> text typed into the target field, not yet applied

local function controlsAllowed(p)
  local st = p.state
  return st == "standby" or st == "printing" or st == "paused" or st == "complete" or st == "cancelled" or st == "ready"
end

local function shownTarget(p, h)
  local key = p.id .. "|" .. h.name
  local pend = pendingTarget[key]
  if pend then
    if noctalia.nowMs() - pend.at < PENDING_MS and math.abs((h.target or 0) - pend.value) > 0.5 then
      return pend.value
    end
    pendingTarget[key] = nil
  end
  return h.target or 0
end

local function setTarget(p, h, value)
  value = math.clamp(math.floor(value + 0.5), 0, h.max or 300)
  local key = p.id .. "|" .. h.name
  local pend = pendingTarget[key]
  -- never resend the value that is already set or still on its way
  if (pend and pend.value == value and noctalia.nowMs() - pend.at < PENDING_MS) or (not pend and math.abs((h.target or 0) - value) < 0.5) then
    render()
    return
  end
  pendingTarget[key] = { value = value, at = noctalia.nowMs() }
  U.send({ op = "set_temp", id = p.id, heater = h.name, target = value })
  render()
end

local function heaterRow(p, h, allowed)
  local target = shownTarget(p, h)
  local heating = target > 0
  local pct = heating and math.clamp((h.temp or 0) / target, 0, 1) or 0
  local top = ui.row({ gap = 8, align = "center" }, U.kids(
    ui.glyph({ name = heating and "flame" or "temperature", size = 16, color = heating and "primary" or "on_surface_variant" }),
    ui.label({ text = h.label, fontSize = 13, flexGrow = 1 }),
    -- how far the heater has come towards its target (current / target)
    heating and ui.row({ align = "center", tooltip = noctalia.tr("temp.progress", { pct = tostring(math.floor(pct * 100 + 0.5)), target = tostring(math.floor(target + 0.5)) }) }, {
      ui.progress({ progress = pct, width = 48, height = 4, radius = 2 }),
    }) or nil,
    ui.label({ text = U.formatTempPair({ temp = h.temp, target = target }), fontSize = 13, fontWeight = "bold" })
  ))
  if not (h.settable and allowed and cfg("show_temp_controls", true)) then
    return ui.column({ key = "h-" .. h.name, gap = 4 }, { top })
  end
  local key = p.id .. "|" .. h.name
  local step = cfg("temp_step", 5)
  local maxT = h.max or 300
  -- Applies the typed value. Nothing is sent on re-render, only on Enter / the check button.
  local function applyDraft(text)
    local value = tonumber(U.trim(text or drafts[key] or ""))
    drafts[key] = nil
    if value then setTarget(p, h, value) else render() end
  end
  local controls = ui.row({ gap = 4, align = "center" }, {
    ui.button({ glyph = "minus", variant = "ghost", controlSize = "sm", enabled = target > 0,
      tooltip = noctalia.tr("temp.down", { step = tostring(step) }),
      onClick = function() drafts[key] = nil; setTarget(p, h, target - step) end }),
    ui.input({
      -- the key carries the target, so the field re-seeds when the target changes elsewhere
      key = "in-" .. key .. "-" .. tostring(target),
      value = tostring(math.floor(target + 0.5)),
      placeholder = "0",
      controlSize = "sm",
      flexGrow = 1,
      onChange = function(v) drafts[key] = v end,
      onSubmit = function(v) applyDraft(v) end,
    }),
    ui.label({ text = string.format("°C  (max %d)", maxT), fontSize = 11, color = "on_surface_variant" }),
    ui.button({ glyph = "check", variant = "ghost", controlSize = "sm",
      tooltip = noctalia.tr("temp.apply"),
      onClick = function() applyDraft() end }),
    ui.button({ glyph = "plus", variant = "ghost", controlSize = "sm", enabled = target < maxT,
      tooltip = noctalia.tr("temp.up", { step = tostring(step) }),
      onClick = function() drafts[key] = nil; setTarget(p, h, target + step) end }),
    ui.button({ glyph = "power", variant = heating and "outline" or "ghost", controlSize = "sm", enabled = heating,
      tooltip = noctalia.tr("temp.off"),
      onClick = function() drafts[key] = nil; setTarget(p, h, 0) end }),
  })
  return ui.column({ key = "h-" .. h.name, gap = 2 }, { top, controls })
end

-- "PLA=200/60" -> { name = "PLA", extruder = 200, bed = 60 }
local function parsePresets()
  local list = {}
  for _, entry in (cfg("temperature_presets", {}) or {}) do
    local name, hot, bed = string.match(entry, "^%s*([^=]-)%s*=%s*(%d+)%s*/?%s*(%d*)%s*$")
    if name and name ~= "" then
      table.insert(list, { name = name, extruder = tonumber(hot), bed = tonumber(bed) })
    end
  end
  return list
end

local function presetRow(p)
  local buttons = {}
  for _, pr in parsePresets() do
    local tip = pr.bed and string.format("%d° / %d°", pr.extruder, pr.bed) or string.format("%d°", pr.extruder)
    table.insert(buttons, ui.button({
      key = "preset-" .. pr.name, text = pr.name, variant = "outline", controlSize = "sm", flexGrow = 1, tooltip = tip,
      onClick = function()
        local targets = { extruder = pr.extruder }
        if pr.bed then targets.heater_bed = pr.bed end
        for name, value in targets do
          pendingTarget[p.id .. "|" .. name] = { value = value, at = noctalia.nowMs() }
        end
        U.send({ op = "preset", id = p.id, name = pr.name, targets = targets })
        render()
      end,
    }))
  end
  table.insert(buttons, ui.button({
    key = "preset-cool", text = noctalia.tr("action.cooldown"), glyph = "temperature-snow", variant = "ghost", controlSize = "sm",
    tooltip = noctalia.tr("temp.cooldown_tip"),
    onClick = function()
      for _, h in (p.heaters or {}) do
        if h.settable then pendingTarget[p.id .. "|" .. h.name] = { value = 0, at = noctalia.nowMs() } end
      end
      U.send({ op = "cooldown", id = p.id })
      render()
    end,
  }))
  return ui.row({ gap = 6 }, buttons)
end

local function heaterSection(p)
  if not p.heaters or #p.heaters == 0 then return nil end
  local allowed = controlsAllowed(p)
  local rows = {}
  for _, h in p.heaters do
    table.insert(rows, heaterRow(p, h, allowed))
  end
  if p.fan and p.fan > 0 then
    table.insert(rows, ui.row({ gap = 8, align = "center" }, {
      ui.glyph({ name = "propeller", size = 16, color = "on_surface_variant" }),
      ui.label({ text = noctalia.tr("label.fan"), fontSize = 13, flexGrow = 1 }),
      ui.label({ text = string.format("%d%%", math.floor(p.fan * 100 + 0.5)), fontSize = 13, fontWeight = "bold" }),
    }))
  end
  if allowed and cfg("show_temp_controls", true) then
    table.insert(rows, presetRow(p))
  end
  return ui.column({ gap = 10, padding = 12, fill = "surface_container", radius = 12 }, rows)
end

local function actionButton(p, action, glyph, variant)
  local confirming = confirm and confirm.action == action and noctalia.nowMs() - confirm.at < CONFIRM_MS
  return ui.button({
    key = "act-" .. action,
    text = confirming and noctalia.tr("button.confirm", { action = noctalia.tr("action." .. action) }) or noctalia.tr("action." .. action),
    glyph = glyph,
    variant = confirming and "destructive" or variant,
    controlSize = "sm",
    flexGrow = 1,
    onClick = function()
      if NEEDS_CONFIRM[action] and not confirming then
        confirm = { action = action, at = noctalia.nowMs() }
        render()
        return
      end
      confirm = nil
      U.send({ op = "action", id = p.id, action = action })
      render()
    end,
  })
end

local function controls(p)
  if p.state == "offline" or p.state == "unauthorized" or p.state == "connecting" then return nil end
  local buttons = {}
  if p.state == "printing" then
    table.insert(buttons, actionButton(p, "pause", "player-pause", "secondary"))
    table.insert(buttons, actionButton(p, "cancel", "player-stop", "outline"))
  elseif p.state == "paused" then
    table.insert(buttons, actionButton(p, "resume", "player-play", "primary"))
    table.insert(buttons, actionButton(p, "cancel", "player-stop", "outline"))
  elseif p.state == "shutdown" or p.state == "error" or p.state == "disconnected" then
    table.insert(buttons, actionButton(p, "firmware_restart", "restore", "primary"))
    table.insert(buttons, actionButton(p, "restart", "refresh", "outline"))
  end
  if cfg("show_estop", true) and p.state ~= "shutdown" then
    table.insert(buttons, actionButton(p, "estop", "hand-stop", "outline"))
  end
  if #buttons == 0 then return nil end
  return ui.row({ gap = 6 }, buttons)
end

local function footer(p)
  local msgs = {}
  if view and view.actionMsg and view.actionMsg ~= "" then table.insert(msgs, view.actionMsg) end
  if view and view.discoveryMsg and view.discoveryMsg ~= "" then table.insert(msgs, view.discoveryMsg) end
  local items = {
    ui.label({ text = table.concat(msgs, "  ·  "), fontSize = 11, color = "on_surface_variant", flexGrow = 1, maxLines = 2, maxWidth = INNER_W - 40 }),
  }
  if p and p.source == "discovered" then
    table.insert(items, ui.button({
      glyph = "trash",
      variant = "ghost",
      controlSize = "sm",
      tooltip = noctalia.tr("button.forget"),
      onClick = function() U.send({ op = "forget", id = p.id }) end,
    }))
  end
  return ui.row({ gap = 6, align = "center" }, items)
end

local function emptyState()
  local discovering = view and view.discovering
  return ui.column({ gap = 10, padding = 20, align = "center", fill = "surface_container", radius = 12 }, {
    ui.glyph({ name = discovering and "loader-2" or "printer-off", size = 36, color = "on_surface_variant" }),
    ui.label({ text = noctalia.tr(discovering and "discovery.running" or "empty.title"), fontSize = 14, fontWeight = "bold" }),
    ui.label({ text = noctalia.tr("empty.body"), fontSize = 12, color = "on_surface_variant", textAlign = "center", maxWidth = INNER_W - 40, maxLines = 4 }),
    ui.row({ gap = 8 }, {
      ui.button({ text = noctalia.tr("button.discover"), glyph = "radar", variant = "primary", controlSize = "sm", enabled = not discovering, onClick = function() U.send({ op = "discover" }) end }),
      ui.button({ text = noctalia.tr("button.settings"), glyph = "settings", variant = "outline", controlSize = "sm", onClick = function() noctalia.openSettings() end }),
    }),
  })
end

function render()
  if not isOpen then return end
  local p = U.activePrinter(view)
  local children = { header(p) }
  if not p then
    table.insert(children, emptyState())
  else
    table.insert(children, webcamSection(p))
    table.insert(children, jobSection(p))
    table.insert(children, heaterSection(p))
    table.insert(children, controls(p))
  end
  table.insert(children, footer(p))
  local compact = {}
  for _, c in children do
    if c then table.insert(compact, c) end
  end
  panel.render(ui.column({ gap = 10, padding = PAD }, compact))
end

noctalia.state.watch(U.STATE_KEY, function(v)
  view = v
  if isOpen then
    syncCam()
    render()
  end
end)

function onOpen()
  isOpen = true
  view = noctalia.state.get(U.STATE_KEY) or view
  confirm = nil
  camWant = nil
  U.send({ op = "refresh" })
  syncCam()
  if useStream then stream:poll() end
  render()
  if not useStream then cam:tick(0, render) end
end

function onClose()
  isOpen = false
  cam:cleanup()
  cam:setUrl(nil)
  stream:clear()
  setCamWant(0)
end

-- Panels are not driven by setUpdateInterval, and a frame tick redraws every vsync,
-- so the service paces the webcam with a tick while the panel says it wants one.
local function onCamTick()
  if not isOpen then return end
  if useStream then
    local changed = stream:poll()
    if stream:state() == "error" and webcamMode() == "auto" then
      local c = currentCam(U.activePrinter(view))
      if c then
        noctalia.log("live stream failed (" .. stream:error() .. "), using snapshots for " .. c.stream)
        streamFailed[c.stream] = true
      end
      syncCam()
      changed = true
    end
    if changed then render() end
  else
    cam:tick(camInterval() - 20, render)
  end
  if confirm and noctalia.nowMs() - confirm.at >= CONFIRM_MS then
    confirm = nil
    render()
  end
end

noctalia.state.watch(U.CAM_TICK_KEY, onCamTick)

function onExit()
  cam:cleanup()
  noctalia.state.set(U.CAM_WANT_PREFIX .. "panel", 0)
end
