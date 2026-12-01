--!nonstrict
-- Control-center tile: active printer state, click opens the panel, right click steps printers.

local U = require("./lib/util.luau")

local view = noctalia.state.get(U.STATE_KEY)

local function render()
  local p = U.activePrinter(view)
  if not p then
    shortcut.setLabel(noctalia.tr("title"))
    shortcut.setIcon("printer-off")
    shortcut.setActive(false)
    return
  end
  local label = p.name
  if U.isBusy(p) then
    label = string.format("%s %d%%", p.name, math.floor((p.progress or 0) * 100))
  end
  shortcut.setLabel(label)
  shortcut.setIcon(U.stateGlyph(p.state))
  shortcut.setActive(U.isBusy(p))
end

noctalia.state.watch(U.STATE_KEY, function(v)
  view = v
  render()
end)

function onClick()
  noctalia.togglePanel(U.PANEL_ID)
end

function onRightClick()
  U.send({ op = "cycle", dir = 1 })
end

render()
