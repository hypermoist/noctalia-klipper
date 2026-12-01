--!nonstrict
-- Headless owner of every printer connection.
--
--   state "klipper.view" <- published here: { printers = {...}, active, discovering, discoveryMsg, actionMsg }
--   state "klipper.cmd"  -> from the widget / panel / desktop widget:
--     { op = "select", id } | { op = "cycle", dir = 1 } | { op = "discover" } | { op = "refresh" }
--     { op = "forget", id } | { op = "action", id, action = "pause"|"resume"|"cancel"|"estop"|"firmware_restart"|"restart" }
--
-- Printers come from the `printers` setting ("url" or "Name=url") plus anything
-- discover.py finds on the LAN (persisted in the plugin data dir).
--
-- IPC: noctalia msg plugin hypermist/klipper:service all discover|refresh|next|prev|pause|resume|cancel
--      noctalia msg plugin hypermist/klipper:service all select <name|host|url>

local U = require("./lib/util.luau")

local TICK_MS = 500
local OTHER_POLL_MS = 15000
local META_REFRESH_MS = 120000
local META_RETRY_MS = 10000
local INFLIGHT_TIMEOUT_MS = 15000
local META_TIMEOUT_MS = 45000 -- some printers (K1-class boards) answer slowly
local OFFLINE_AFTER_FAILURES = 2

local dataDir = noctalia.pluginDataDir()
local STORE_PATH = dataDir .. "/printers.json"
local THUMB_DIR = dataDir .. "/thumbs"
noctalia.mkdirAll(THUMB_DIR)

local store = { active = nil, discovered = {} }
local records = {} -- id -> record
local order = {} -- ids in display order
local discovering = false
local discoveryMsg = ""
local actionMsg = ""
local actionMsgUntil = 0
local dirty = true
local gen = 0

---------------------------------------------------------------- persistence

local function loadStore()
  local raw = noctalia.readFile(STORE_PATH)
  if raw then
    local ok, decoded = pcall(noctalia.json.decode, raw)
    if ok and type(decoded) == "table" then
      store.active = decoded.active
      store.discovered = type(decoded.discovered) == "table" and decoded.discovered or {}
    end
  end
end

local function saveStore()
  noctalia.writeFile(STORE_PATH, noctalia.json.encode(store, true))
end

---------------------------------------------------------------- config

local function cfg(key, fallback)
  local v = noctalia.getConfig(key)
  if v == nil then return fallback end
  return v
end

local function apiHeaders()
  local h = { "Accept: application/json" }
  local key = U.trim(cfg("api_key", ""))
  if key ~= "" then table.insert(h, "X-Api-Key: " .. key) end
  return h
end

local function pollInterval()
  return math.max(1, cfg("poll_interval_seconds", 3)) * 1000
end

---------------------------------------------------------------- records

local function newRecord(id, url)
  return {
    id = id, url = url, name = U.hostOf(url), host = U.hostOf(url), source = "discovered",
    online = false, state = "connecting", stateMessage = "",
    filename = "", progress = 0, printDuration = 0, totalDuration = 0, eta = nil,
    layer = nil, totalLayer = nil, filamentUsed = 0,
    heaters = {}, heaterNames = { "extruder", "heater_bed" }, webcams = {}, fan = nil, speedFactor = 1,
    thumbnail = "", estimatedTime = nil, metaFile = nil,
    nextPoll = 0, nextMeta = 0, inflight = nil, metaInflight = nil, failures = 0, lastState = nil,
    hostname = nil, app = "Klipper",
  }
end

local function rebuild()
  local wanted = {}
  local newOrder = {}
  local configured = cfg("printers", {}) or {}
  for _, entry in configured do
    local parsed = U.parseEntry(entry)
    if parsed and not wanted[parsed.url] then
      wanted[parsed.url] = { name = parsed.name, source = "config" }
      table.insert(newOrder, parsed.url)
    end
  end
  for _, d in store.discovered do
    local url = U.normalizeUrl(d.url)
    if url and not wanted[url] then
      wanted[url] = { name = nil, discoveredName = d.name, source = "discovered" }
      table.insert(newOrder, url)
    end
  end
  local newRecords = {}
  for _, id in newOrder do
    local rec = records[id] or newRecord(id, id)
    local w = wanted[id]
    rec.source = w.source
    rec.configName = w.name
    rec.name = w.name or rec.hostname or w.discoveredName or rec.host
    newRecords[id] = rec
  end
  records = newRecords
  order = newOrder
  if store.active and not records[store.active] then store.active = nil end
  if not store.active and #order > 0 then store.active = order[1] end
  dirty = true
end

---------------------------------------------------------------- publishing

local PUBLIC_FIELDS = {
  "id", "url", "name", "host", "source", "online", "state", "stateMessage", "filename", "progress",
  "printDuration", "totalDuration", "eta", "layer", "totalLayer", "filamentUsed", "heaters", "webcams",
  "fan", "speedFactor", "thumbnail", "estimatedTime", "app",
}

local function publish()
  local list = {}
  for _, id in order do
    local rec = records[id]
    local p = {}
    for _, k in PUBLIC_FIELDS do p[k] = rec[k] end
    table.insert(list, p)
  end
  if actionMsg ~= "" and noctalia.nowMs() > actionMsgUntil then actionMsg = "" end
  noctalia.state.set(U.STATE_KEY, {
    printers = list,
    active = store.active,
    discovering = discovering,
    discoveryMsg = discoveryMsg,
    actionMsg = actionMsg,
    webcamOrigin = U.trim(cfg("webcam_origin", "")),
  })
  dirty = false
end

local function setAction(msg)
  actionMsg = msg
  actionMsgUntil = noctalia.nowMs() + 5000
  dirty = true
end

---------------------------------------------------------------- http

local function getJson(url, cb)
  return noctalia.http({ url = url, method = "GET", headers = apiHeaders() }, function(r)
    local body = nil
    if r and r.body and r.body ~= "" then
      local ok, decoded = pcall(noctalia.json.decode, r.body)
      if ok then body = decoded end
    end
    cb(r or { ok = false, status = 0 }, body)
  end)
end

local function postJson(url, cb)
  return noctalia.http({ url = url, method = "POST", body = "", headers = apiHeaders() }, function(r)
    local body = nil
    if r and r.body and r.body ~= "" then
      local ok, decoded = pcall(noctalia.json.decode, r.body)
      if ok then body = decoded end
    end
    cb(r or { ok = false, status = 0 }, body)
  end)
end

local function errorMessage(r, body)
  if body and body.error then
    return tostring(body.error.message or body.error)
  end
  if r.status == 0 then return noctalia.tr("error.unreachable") end
  return "HTTP " .. tostring(r.status)
end

---------------------------------------------------------------- notifications

local function notifyTransition(rec, old, new)
  if old == nil or old == new or old == "connecting" then return end
  local subst = { printer = rec.name, file = U.stripGcode(U.basename(rec.filename)) }
  local wasBusy = old == "printing" or old == "paused"
  if cfg("notify_on_complete", true) then
    if wasBusy and new == "complete" then
      noctalia.notify(noctalia.tr("notify.complete", subst), subst.file)
    elseif wasBusy and new == "cancelled" then
      noctalia.notify(noctalia.tr("notify.cancelled", subst), subst.file)
    end
  end
  if cfg("notify_on_start", false) and new == "printing" and not wasBusy then
    noctalia.notify(noctalia.tr("notify.started", subst), subst.file)
  end
  if cfg("notify_on_error", true) then
    if new == "error" or (new == "shutdown" and old ~= "offline") then
      noctalia.notifyError(noctalia.tr("notify.error", subst), rec.stateMessage ~= "" and rec.stateMessage or noctalia.tr("state." .. new))
    elseif new == "offline" and wasBusy then
      noctalia.notifyError(noctalia.tr("notify.offline", subst), subst.file)
    end
  end
end

local function setState(rec, state, message)
  local old = rec.lastState
  rec.state = state
  rec.stateMessage = message or ""
  notifyTransition(rec, old, state)
  rec.lastState = state
  dirty = true
end

---------------------------------------------------------------- metadata

local function encodePath(path)
  local parts = {}
  for seg in string.gmatch(path, "[^/]+") do
    table.insert(parts, noctalia.string.urlEncode(seg))
  end
  return table.concat(parts, "/")
end

local function fetchFileMeta(rec, filename)
  rec.metaFile = filename
  rec.thumbnail = ""
  rec.estimatedTime = nil
  if filename == "" then return end
  getJson(rec.url .. "/server/files/metadata?filename=" .. noctalia.string.urlEncode(filename), function(r, body)
    if rec.metaFile ~= filename or not (body and body.result) then return end
    local meta = body.result
    rec.estimatedTime = tonumber(meta.estimated_time)
    if meta.layer_height and meta.object_height and tonumber(meta.layer_height) and tonumber(meta.layer_height) > 0 then
      rec.metaLayers = math.ceil((tonumber(meta.object_height) - (tonumber(meta.first_layer_height) or tonumber(meta.layer_height))) / tonumber(meta.layer_height)) + 1
    else
      rec.metaLayers = tonumber(meta.layer_count)
    end
    -- largest thumbnail up to 400px wide
    local best = nil
    for _, t in (meta.thumbnails or {}) do
      if t.relative_path and (not best or ((t.width or 0) > (best.width or 0) and (t.width or 0) <= 400)) then best = t end
    end
    if best then
      local dir = string.match(filename, "^(.*)/[^/]+$")
      local rel = dir and (dir .. "/" .. best.relative_path) or best.relative_path
      local dest = THUMB_DIR .. "/" .. U.slug(rec.id .. "|" .. filename) .. ".png"
      if noctalia.fileExists(dest) then
        rec.thumbnail = dest
        dirty = true
      else
        noctalia.download(rec.url .. "/server/files/gcodes/" .. encodePath(rel), dest, function(ok)
          if ok and rec.metaFile == filename then
            rec.thumbnail = dest
            dirty = true
          end
        end)
      end
    end
    dirty = true
  end)
end

local function parseWebcams(rec, body)
  local cams = {}
  local origin = U.trim(cfg("webcam_origin", ""))
  for _, c in (body and body.result and body.result.webcams or {}) do
    if c.enabled ~= false then
      local snap = c.snapshot_url or ""
      local stream = c.stream_url or ""
      if snap == "" and string.find(stream, "action=stream") then
        snap = string.gsub(stream, "action=stream", "action=snapshot")
      end
      local aw, ah = string.match(c.aspect_ratio or "", "^(%d+):(%d+)$")
      table.insert(cams, {
        name = c.name or "webcam",
        snapshot = U.resolveCamUrl(rec.url, snap, origin) or "",
        stream = U.resolveCamUrl(rec.url, stream, origin) or "",
        flipH = c.flip_horizontal == true,
        flipV = c.flip_vertical == true,
        rotation = tonumber(c.rotation) or 0,
        aspect = (aw and tonumber(ah) > 0) and (tonumber(aw) / tonumber(ah)) or (4 / 3),
        service = c.service or "",
      })
    end
  end
  -- fallback: one snapshot url for printers without a webcam in Moonraker
  local manual = U.trim(cfg("webcam_snapshot_url", ""))
  if #cams == 0 and manual ~= "" then
    table.insert(cams, { name = "webcam", snapshot = U.resolveCamUrl(rec.url, manual, origin), stream = "", flipH = false, flipV = false, rotation = 0, aspect = 4 / 3, service = "manual" })
  end
  return cams
end

-- Printer identity, heater list and webcams. The requests run one after another:
-- some Moonraker hosts (K1-class boards) stall when several arrive at once.
local function fetchPrinterMeta(rec, now)
  if rec.metaInflight and now - rec.metaInflight < META_TIMEOUT_MS then return end
  local started = now
  rec.metaInflight = started
  local allOk = true

  local steps = {
    { "/printer/info", function(body)
      local res = body and body.result
      if not res then return false end
      rec.hostname = res.hostname
      rec.app = res.app or "Klipper"
      if not rec.configName and rec.hostname and rec.hostname ~= "" then rec.name = rec.hostname end
      return true
    end },
    { "/printer/objects/query?heaters", function(body)
      local h = body and body.result and body.result.status and body.result.status.heaters
      if not (h and h.available_heaters) then return false end
      local names, seen = {}, {}
      rec.heaterControl = {}
      for _, n in h.available_heaters do
        table.insert(names, n)
        seen[n] = true
        rec.heaterControl[n] = true
      end
      if cfg("show_sensors", false) then
        for _, n in (h.available_sensors or {}) do
          if not seen[n] then table.insert(names, n) end
        end
      end
      rec.heaterNames = names
      return true
    end },
    { "/server/webcams/list", function(body)
      if not (body and body.result) then return false end
      rec.webcams = parseWebcams(rec, body)
      return true
    end },
  }
  -- Heater limits come from the (large) parsed config, so they are read once per printer.
  if not rec.limitsLoaded then
    table.insert(steps, { "/printer/objects/query?configfile=settings", function(body)
      local settings = body and body.result and body.result.status and body.result.status.configfile and body.result.status.configfile.settings
      if not settings then return false end
      local limits = {}
      for name, sec in settings do
        if type(sec) == "table" and tonumber(sec.max_temp) then
          limits[name] = { min = tonumber(sec.min_temp) or 0, max = tonumber(sec.max_temp) }
        end
      end
      rec.heaterLimits = limits
      rec.limitsLoaded = true
      return true
    end })
  end

  local function step(i)
    if rec.metaInflight ~= started then return end -- superseded by a newer run
    if i > #steps then
      rec.metaInflight = nil
      rec.nextMeta = noctalia.nowMs() + (allOk and META_REFRESH_MS or META_RETRY_MS)
      dirty = true
      return
    end
    local path, apply = steps[i][1], steps[i][2]
    local accepted = getJson(rec.url .. path, function(r, body)
      local ok = r.ok and r.status == 200 and apply(body)
      if not ok then
        allOk = false
        noctalia.log(`{rec.name}: {path} failed ({r.status}), retrying in {META_RETRY_MS // 1000}s`)
      end
      dirty = true
      step(i + 1)
    end)
    if not accepted then
      allOk = false
      step(i + 1)
    end
  end
  step(1)
end

---------------------------------------------------------------- polling

local function computeEta(rec)
  local p = rec.progress or 0
  local dur = rec.printDuration or 0
  local fileEta = nil
  if p > 0.001 and dur > 0 then fileEta = dur / p - dur end
  local slicerEta = nil
  if rec.estimatedTime and rec.estimatedTime > 0 then
    slicerEta = math.max(0, rec.estimatedTime - dur)
  end
  if fileEta and slicerEta then
    if p < 0.05 then return slicerEta end
    return (fileEta + slicerEta) / 2
  end
  return fileEta or slicerEta
end

local function applyStatus(rec, status)
  local wh = status.webhooks or {}
  local ps = status.print_stats or {}
  local vs = status.virtual_sdcard or {}
  local ds = status.display_status or {}

  rec.online = true
  rec.failures = 0
  local filename = ps.filename or ""
  if filename ~= rec.metaFile then fetchFileMeta(rec, filename) end
  rec.filename = filename
  rec.printDuration = tonumber(ps.print_duration) or 0
  rec.totalDuration = tonumber(ps.total_duration) or 0
  rec.filamentUsed = tonumber(ps.filament_used) or 0
  rec.progress = tonumber(ds.progress) or tonumber(vs.progress) or 0
  local info = ps.info or {}
  rec.layer = tonumber(info.current_layer)
  rec.totalLayer = tonumber(info.total_layer) or rec.metaLayers
  if status.fan then rec.fan = tonumber(status.fan.speed) end
  if status.gcode_move then rec.speedFactor = tonumber(status.gcode_move.speed_factor) or 1 end

  local heaters = {}
  for _, name in rec.heaterNames do
    local h = status[name]
    if h and h.temperature ~= nil then
      local lim = rec.heaterLimits and rec.heaterLimits[name]
      local fallbackMax = (name == "heater_bed") and 120 or (string.find(name, "^extruder") and 300 or 100)
      table.insert(heaters, {
        name = name,
        label = U.heaterLabel(name),
        temp = tonumber(h.temperature) or 0,
        target = tonumber(h.target) or 0,
        power = tonumber(h.power) or 0,
        settable = rec.heaterControl ~= nil and rec.heaterControl[name] == true,
        max = lim and lim.max or fallbackMax,
      })
    end
  end
  rec.heaters = heaters
  rec.eta = computeEta(rec)

  local whState = wh.state or "ready"
  if whState ~= "ready" then
    setState(rec, whState, wh.state_message)
  else
    setState(rec, ps.state or "standby", ps.message)
  end
end

local function markFailure(rec, state, message)
  rec.failures += 1
  if state then
    rec.online = state ~= "offline"
    setState(rec, state, message)
  elseif rec.failures >= OFFLINE_AFTER_FAILURES then
    rec.online = false
    setState(rec, "offline", message)
  end
end

local function poll(rec, now)
  gen += 1
  local myGen = gen
  rec.inflight = { gen = myGen, at = now }
  local function finish()
    if rec.inflight and rec.inflight.gen == myGen then rec.inflight = nil end
    local interval = (rec.id == store.active) and pollInterval() or OTHER_POLL_MS
    rec.nextPoll = noctalia.nowMs() + interval
  end

  if now >= rec.nextMeta then fetchPrinterMeta(rec, now) end

  local q = { "webhooks", "print_stats", "virtual_sdcard", "display_status", "fan", "gcode_move=speed_factor" }
  for _, name in rec.heaterNames do
    table.insert(q, noctalia.string.urlEncode(name) .. "=temperature,target,power")
  end
  local accepted = getJson(rec.url .. "/printer/objects/query?" .. table.concat(q, "&"), function(r, body)
    if not rec.inflight or rec.inflight.gen ~= myGen then return end
    if r.ok and r.status == 200 and body and body.result and body.result.status then
      applyStatus(rec, body.result.status)
      finish()
      return
    end
    if r.status == 401 or r.status == 403 then
      markFailure(rec, "unauthorized", noctalia.tr("error.unauthorized"))
      finish()
      return
    end
    if r.status == 0 then
      markFailure(rec, nil, errorMessage(r, body))
      finish()
      return
    end
    -- Moonraker is up but Klippy is not ready: ask the server why.
    getJson(rec.url .. "/server/info", function(r2, b2)
      if b2 and b2.result then
        rec.online = true
        rec.failures = 0
        local ks = b2.result.klippy_state or "disconnected"
        if ks == "ready" then ks = "startup" end
        setState(rec, ks, errorMessage(r, body))
      else
        markFailure(rec, nil, errorMessage(r2, b2))
      end
      finish()
    end)
  end)
  if not accepted then finish() end
end

---------------------------------------------------------------- discovery

local function runDiscovery()
  if discovering then return end
  if not noctalia.commandExists("python3") then
    discoveryMsg = noctalia.tr("discovery.no_python")
    dirty = true
    return
  end
  discovering = true
  discoveryMsg = noctalia.tr("discovery.running")
  dirty = true
  local argv = { "python3", "-I", noctalia.pluginDir() .. "/discover.py", "--port", tostring(cfg("discovery_port", 7125)) }
  for _, s in (cfg("discovery_subnets", {}) or {}) do
    s = U.trim(s)
    if s ~= "" then
      table.insert(argv, "--subnet")
      table.insert(argv, s)
    end
  end
  if not cfg("discovery_mdns", true) then table.insert(argv, "--no-mdns") end
  local started = noctalia.runAsync(argv, function(result)
    discovering = false
    local ok, decoded = pcall(noctalia.json.decode, result.stdout or "")
    if result.exitCode ~= 0 or not ok or type(decoded) ~= "table" then
      discoveryMsg = noctalia.tr("discovery.failed")
      noctalia.log("discovery failed: " .. tostring(result.stderr))
      dirty = true
      return
    end
    local known = {}
    for i, d in store.discovered do known[d.url] = i end
    local fresh = 0
    for _, p in (decoded.printers or {}) do
      local url = U.normalizeUrl(p.url)
      if url then
        if known[url] then
          store.discovered[known[url]].name = p.name
        else
          table.insert(store.discovered, { url = url, name = p.name })
          fresh += 1
        end
      end
    end
    local count = #(decoded.printers or {})
    discoveryMsg = noctalia.trp("discovery.found", count, { count = tostring(count), new = tostring(fresh) })
    saveStore()
    rebuild()
    for _, rec in records do rec.nextPoll = 0 end
  end)
  if not started then
    discovering = false
    discoveryMsg = noctalia.tr("discovery.failed")
    dirty = true
  end
end

---------------------------------------------------------------- commands

local ACTIONS = {
  pause = "/printer/print/pause",
  resume = "/printer/print/resume",
  cancel = "/printer/print/cancel",
  estop = "/printer/emergency_stop",
  firmware_restart = "/printer/firmware_restart",
  restart = "/printer/restart",
}

local function runAction(id, action)
  local rec = records[id or store.active]
  local path = ACTIONS[action]
  if not rec or not path then return end
  setAction(noctalia.tr("action.sending", { action = noctalia.tr("action." .. action), printer = rec.name }))
  postJson(rec.url .. path, function(r, body)
    if r.ok and r.status == 200 then
      setAction(noctalia.tr("action.done", { action = noctalia.tr("action." .. action), printer = rec.name }))
    else
      local msg = errorMessage(r, body)
      setAction(noctalia.tr("action.failed", { action = noctalia.tr("action." .. action), error = msg }))
      noctalia.notifyError(noctalia.tr("action.failed", { action = noctalia.tr("action." .. action), error = rec.name }), msg)
    end
    rec.nextPoll = 0
  end)
end

-- "heater_generic chamber" -> "chamber"; extruder / heater_bed keep their names.
local function heaterParam(name)
  return string.match(name, "^%S+%s+(%S+)$") or name
end

local function runGcode(rec, script, label)
  setAction(noctalia.tr("action.sending", { action = label, printer = rec.name }))
  postJson(rec.url .. "/printer/gcode/script?script=" .. noctalia.string.urlEncode(script), function(r, body)
    if r.ok and r.status == 200 then
      setAction(noctalia.tr("action.done", { action = label, printer = rec.name }))
    else
      local msg = errorMessage(r, body)
      setAction(noctalia.tr("action.failed", { action = label, error = msg }))
      noctalia.notifyError(noctalia.tr("action.failed", { action = label, error = rec.name }), msg)
    end
    rec.nextPoll = 0
  end)
end

-- targets: { [heater object name] = celsius }
local function setTemps(id, targets, label)
  local rec = records[id or store.active]
  if not rec then return end
  local lines = {}
  for name, target in targets do
    local t = math.floor((tonumber(target) or 0) + 0.5)
    if rec.heaterControl and rec.heaterControl[name] and t >= 0 then
      table.insert(lines, string.format("SET_HEATER_TEMPERATURE HEATER=%s TARGET=%d", heaterParam(name), t))
    end
  end
  if #lines == 0 then return end
  table.sort(lines)
  runGcode(rec, table.concat(lines, "\n"), label)
end

local function cooldown(id)
  local rec = records[id or store.active]
  if not rec or not rec.heaterControl then return end
  local targets = {}
  for name in rec.heaterControl do targets[name] = 0 end
  setTemps(id, targets, noctalia.tr("action.cooldown"))
end

local function selectPrinter(id)
  if not records[id] then return end
  store.active = id
  saveStore()
  records[id].nextPoll = 0
  dirty = true
end

local function cycle(dir)
  if #order == 0 then return end
  local idx = table.find(order, store.active) or 1
  idx = ((idx - 1 + (dir or 1)) % #order) + 1
  selectPrinter(order[idx])
end

local function forget(id)
  for i, d in store.discovered do
    if U.normalizeUrl(d.url) == id then
      table.remove(store.discovered, i)
      break
    end
  end
  saveStore()
  rebuild()
end

local function refreshAll()
  for _, rec in records do
    rec.nextPoll = 0
    rec.nextMeta = 0
  end
end

local function handle(cmd)
  if type(cmd) ~= "table" then return end
  local op = cmd.op
  if op == "select" then selectPrinter(cmd.id)
  elseif op == "cycle" then cycle(cmd.dir)
  elseif op == "discover" then runDiscovery()
  elseif op == "refresh" then refreshAll()
  elseif op == "forget" then forget(cmd.id)
  elseif op == "action" then runAction(cmd.id, cmd.action)
  elseif op == "set_temp" then
    setTemps(cmd.id, { [cmd.heater] = cmd.target }, noctalia.tr("action.set_temp", { heater = U.heaterLabel(cmd.heater), target = tostring(cmd.target) }))
  elseif op == "preset" then
    setTemps(cmd.id, cmd.targets or {}, noctalia.tr("action.preset", { name = cmd.name or "" }))
  elseif op == "cooldown" then cooldown(cmd.id)
  end
end

noctalia.state.watch(U.CMD_KEY, handle)

---------------------------------------------------------------- webcam pacing

local camWants = {} -- entry -> interval ms
local camTick = 0
local lastCamTick = 0

local function camRate()
  local best = nil
  for _, ms in camWants do
    if ms and ms > 0 and (not best or ms < best) then best = ms end
  end
  return best
end

local function retime()
  local rate = camRate()
  noctalia.setUpdateInterval(rate and math.min(TICK_MS, math.max(50, rate)) or TICK_MS)
end

for _, entry in { "panel", "desktop" } do
  noctalia.state.watch(U.CAM_WANT_PREFIX .. entry, function(ms)
    camWants[entry] = tonumber(ms) or 0
    retime()
  end)
end

---------------------------------------------------------------- lifecycle

function update()
  local now = noctalia.nowMs()
  local rate = camRate()
  if rate and now - lastCamTick >= rate - 20 then
    lastCamTick = now
    camTick += 1
    noctalia.state.set(U.CAM_TICK_KEY, camTick)
  end
  for _, id in order do
    local rec = records[id]
    if rec.inflight and now - rec.inflight.at > INFLIGHT_TIMEOUT_MS then
      rec.inflight = nil
      markFailure(rec, nil, noctalia.tr("error.timeout"))
    end
    if not rec.inflight and now >= rec.nextPoll then poll(rec, now) end
  end
  if actionMsg ~= "" and now > actionMsgUntil then dirty = true end
  if dirty then publish() end
end

function onConfigChanged()
  rebuild()
  refreshAll()
end

function onResume()
  refreshAll()
end

function onIpc(event, payload)
  payload = U.trim(payload or "")
  if event == "discover" then runDiscovery()
  elseif event == "refresh" then refreshAll()
  elseif event == "next" then cycle(1)
  elseif event == "prev" then cycle(-1)
  elseif ACTIONS[event] then runAction(store.active, event)
  elseif event == "select" then
    local needle = string.lower(payload)
    for _, id in order do
      local rec = records[id]
      if string.lower(rec.name) == needle or string.lower(rec.host) == needle or id == U.normalizeUrl(payload) then
        selectPrinter(id)
        return "selected " .. rec.name
      end
    end
    return "no printer matches '" .. payload .. "'"
  elseif event == "cooldown" then
    cooldown(store.active)
  elseif event == "temp" then
    -- temp <hotend|bed|heater name> <celsius>
    local which, value = string.match(payload, "^(%S+)%s+(%d+)$")
    local names = { hotend = "extruder", bed = "heater_bed" }
    if not which then return "usage: temp <hotend|bed|heater> <celsius>" end
    setTemps(store.active, { [names[which] or which] = tonumber(value) }, noctalia.tr("action.set_temp", { heater = U.heaterLabel(names[which] or which), target = value }))
  elseif event == "preheat" then
    for _, entry in (cfg("temperature_presets", {}) or {}) do
      local name, hot, bed = string.match(entry, "^%s*([^=]-)%s*=%s*(%d+)%s*/?%s*(%d*)%s*$")
      if name and string.lower(name) == string.lower(payload) then
        local targets = { extruder = tonumber(hot) }
        if bed ~= "" then targets.heater_bed = tonumber(bed) end
        setTemps(store.active, targets, noctalia.tr("action.preset", { name = name }))
        return "preheating " .. name
      end
    end
    return "no preset named '" .. payload .. "'"
  elseif event == "dump" then
    -- debugging aid: writes the published view to <data dir>/view.json
    noctalia.writeFile(dataDir .. "/view.json", noctalia.json.encode(noctalia.state.get(U.STATE_KEY), true))
    return "ok"
  elseif event == "list" then
    local lines = {}
    for _, id in order do
      local rec = records[id]
      table.insert(lines, string.format("%s%s\t%s\t%s", id == store.active and "* " or "  ", rec.name, rec.state, id))
    end
    return table.concat(lines, "\n")
  end
  return "ok"
end

loadStore()
rebuild()
retime()
if cfg("auto_discover", true) then runDiscovery() end
publish()
