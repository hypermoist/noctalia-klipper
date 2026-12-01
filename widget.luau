--!nonstrict
-- Bar chip: state glyph + progress/ETA while printing, temps or name when idle.
-- Click opens the panel, right click / scroll steps through printers.
-- A widget can be pinned to one printer (by name, host or URL) with the `printer` setting.

local U = require("./lib/util.luau")

local view = noctalia.state.get(U.STATE_KEY)

local function cfg(key, fallback)
  local v = noctalia.getConfig(key)
  if v == nil then return fallback end
  return v
end

local function pinnedPrinter()
  local pin = string.lower(U.trim(cfg("printer", "")))
  if pin == "" or not view or not view.printers then return nil, false end
  local norm = U.normalizeUrl(pin)
  for _, p in view.printers do
    if string.lower(p.name) == pin or string.lower(p.host) == pin or p.id == norm then return p, true end
  end
  return nil, true
end

local function target()
  local p, pinned = pinnedPrinter()
  if pinned then return p, true end
  return U.activePrinter(view), false
end

local function tempsText(p)
  local parts = {}
  for _, want in { "extruder", "heater_bed" } do
    for _, h in (p.heaters or {}) do
      if h.name == want then table.insert(parts, U.formatTemp(h.temp)) end
    end
  end
  return table.concat(parts, " · ")
end

local function idleText(p, mode)
  if mode == "temps" then return tempsText(p) end
  if mode == "state" then return U.stateText(p) end
  if mode == "name" then return p.name end
  return ""
end

local function busyText(p, mode)
  local pct = string.format("%d%%", math.floor((p.progress or 0) * 100))
  if mode == "percent" then return pct end
  if mode == "eta" then return U.formatDuration(p.eta) end
  if mode == "name" then return p.name .. " " .. pct end
  if mode == "icon" then return "" end
  if p.state == "paused" then return pct end
  return pct .. " · " .. U.formatDuration(p.eta)
end

local function tooltip(p)
  local rows = {
    { p.name, U.stateText(p) },
  }
  if p.filename ~= "" and (U.isBusy(p) or p.state == "complete" or p.state == "cancelled") then
    table.insert(rows, { noctalia.tr("label.file"), U.stripGcode(U.basename(p.filename)) })
  end
  if U.isBusy(p) then
    table.insert(rows, { noctalia.tr("label.progress"), string.format("%.1f%%", (p.progress or 0) * 100) })
    table.insert(rows, { noctalia.tr("label.elapsed"), U.formatDuration(p.printDuration) })
    table.insert(rows, { noctalia.tr("label.remaining"), U.formatDuration(p.eta) })
    if p.layer and p.totalLayer then
      table.insert(rows, { noctalia.tr("label.layer"), string.format("%d / %d", p.layer, p.totalLayer) })
    end
  end
  for _, h in (p.heaters or {}) do
    table.insert(rows, { h.label, U.formatTempPair(h) })
  end
  if p.stateMessage ~= "" and (p.state == "error" or p.state == "shutdown" or p.state == "offline") then
    table.insert(rows, { noctalia.tr("label.message"), (string.gsub(p.stateMessage, "\n.*", "")) })
  end
  return rows
end

local function render()
  local p = target()
  if not p then
    if cfg("hide_when_offline", false) then
      barWidget.setVisible(false)
      return
    end
    barWidget.setVisible(true)
    barWidget.setGlyph("printer-off")
    barWidget.setGlyphColor("on_surface_variant", "script")
    barWidget.setText("")
    barWidget.setTooltip(view and view.discovering and noctalia.tr("discovery.running") or noctalia.tr("state.none"))
    return
  end

  local busy = U.isBusy(p)
  local offline = p.state == "offline" or p.state == "unauthorized" or p.state == "connecting"
  local idle = not busy and not offline and p.state ~= "error" and p.state ~= "shutdown"
  if (offline and cfg("hide_when_offline", false)) or (idle and cfg("hide_when_idle", false)) then
    barWidget.setVisible(false)
    return
  end
  barWidget.setVisible(true)

  local glyph = U.stateGlyph(p.state)
  if glyph == "printer" then glyph = cfg("glyph", "printer") end
  barWidget.setGlyph(glyph)

  local text
  if busy then
    text = busyText(p, cfg("display", "progress"))
  elseif offline then
    text = ""
  elseif p.state == "error" or p.state == "shutdown" then
    text = U.stateText(p)
  else
    text = idleText(p, cfg("idle_display", "icon"))
  end
  barWidget.setText(text)

  local color = U.stateColor(p.state)
  if color == "on_surface" then
    barWidget.setGlyphColor("on_surface")
    barWidget.setColor("on_surface")
  else
    barWidget.setGlyphColor(color, "script")
    barWidget.setColor(busy and "on_surface" or color, busy and nil or "script")
  end
  barWidget.setTooltip(tooltip(p))
end

noctalia.state.watch(U.STATE_KEY, function(v)
  view = v
  render()
end)

function onClick()
  local p, pinned = target()
  if pinned and p then U.send({ op = "select", id = p.id }) end
  noctalia.togglePanel(U.PANEL_ID)
end

function onRightClick()
  local _, pinned = target()
  if not pinned then U.send({ op = "cycle", dir = 1 }) end
end

function onScroll(axis, steps, startsGesture)
  local _, pinned = target()
  if pinned or axis ~= "vertical" or not startsGesture then return end
  local n = tonumber(steps) or 0
  if n ~= 0 then U.send({ op = "cycle", dir = n > 0 and 1 or -1 }) end
end

render()
