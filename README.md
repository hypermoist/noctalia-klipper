# Klipper Printers

Klipper / Moonraker 3D printers in Noctalia: a bar chip with print progress and ETA, a panel with a live webcam preview, temperatures and print controls, a desktop tile, and a control-center shortcut. Supports any number of printers and finds them on your network by itself.

## Installation

### Requirements

- **Noctalia 5.6 or newer** (the plugin targets plugin API 52).
- **python3**, standard library only. It runs network discovery and the live webcam helper.
- **libjpeg-turbo** for the live webcam (or **ffmpeg** as a heavier fallback). Without either, the webcam falls back to snapshots.
- Optional: **avahi** (`avahi-browse`) to find printers that advertise themselves over mDNS, and **xdg-utils** for the web UI and stream links.
- A Klipper printer running **Moonraker** (Mainsail, Fluidd, KlipperScreen setups all have it), reachable from this machine.

```sh
# Arch / CachyOS / EndeavourOS
sudo pacman -S --needed python libjpeg-turbo avahi xdg-utils
# Debian / Ubuntu
sudo apt install python3 libturbojpeg0 avahi-utils xdg-utils
# Fedora
sudo dnf install python3 turbojpeg avahi-tools xdg-utils
```

### Install the plugin

Clone it into Noctalia's local plugin folder (the folder name must be `klipper`) and enable it:

```sh
git clone https://github.com/hypermoist/noctalia-klipper ~/.local/share/noctalia/plugins/klipper
noctalia msg plugins enable hypermist/klipper
```

(`~/.local/share` is `$XDG_DATA_HOME` if you have changed it.) On first start the plugin searches your network and lists every Moonraker it finds. Nothing else is required.

### Add it to the bar

Add the **Klipper Printers** widget in Noctalia's bar settings, or put it in your config (`~/.config/noctalia/config.toml`):

```toml
[bar.default]
end = ["klipper", "tray", "notifications", "volume", "control-center"]  # keep your own list, just add "klipper"

[widget.klipper]
type = "hypermist/klipper:bar"
idle_display = "temps"        # icon | temps | state | name
# printer = "voron"           # pin this chip to one printer; leave out to follow the panel's selection
```

To show several printers side by side, add more widgets (`[widget.klipper-voron]`, `[widget.klipper-ender]`, ...) with the same `type` and a different `printer`.

### Pick or add printers

Open **Settings → Plugins → Klipper Printers** (the gear on the plugin row):

- **Printers**: add Moonraker URLs that discovery does not find, e.g. `http://voron.local:7125` or `Ender=http://192.168.1.50:7125` (no port means 7125).
- **Discovery subnets**: set this when the printers are on another subnet or VLAN, e.g. `10.0.20.0/24`.
- **Moonraker API key**: only needed when Moonraker's `[authorization]` does not trust this machine.

In the panel, the dropdown switches printers, the radar button runs discovery again, and the trash button forgets a discovered printer.

### Open the panel from a key (niri)

```kdl
binds {
    Mod+Shift+P { spawn "noctalia" "msg" "panel-toggle" "hypermist/klipper:panel"; }
}
```

### Desktop tile and control-center tile

- **Desktop tile**: switch to an empty workspace, turn on the desktop-widget editor (**Settings → Desktop → Toggle Editor**, or `noctalia msg desktop-widgets-edit`), add the **Klipper Printers** widget, drag and resize it, then press **Done**. Its settings (printer, webcam, width) are in the editor's inspector.
- **Control-center tile**: add the **Klipper Printers** shortcut in the control-center settings. Click opens the panel, right click switches printer.

### Update

```sh
git -C ~/.local/share/noctalia/plugins/klipper pull
```

Script changes reload by themselves. After an update that adds settings, reload the plugin once:

```sh
noctalia msg plugins disable hypermist/klipper && noctalia msg plugins enable hypermist/klipper
```

### Uninstall

```sh
noctalia msg plugins disable hypermist/klipper
rm -rf ~/.local/share/noctalia/plugins/klipper ~/.local/state/noctalia/plugins/data/hypermist/klipper
```

Then remove the `klipper` widget from your bar config.

## Features

- **Auto-discovery**: finds Moonraker on the LAN through mDNS (`_moonraker._tcp`) plus a quick port scan of your local subnets (Docker and VPN interfaces are skipped). Runs at startup and from the radar button in the panel. Found printers are remembered.
- **Manual printers**: add `http://voron.local:7125` or `Name=http://192.168.1.50:7125` entries under *Printers* in the plugin settings. No port means 7125.
- **Bar chip**: progress and time left while printing; icon, temperatures, state or name when idle. Click opens the panel; right click or scroll steps through printers. Each chip can be pinned to one printer (*Printer* widget setting), so several printers can sit on the bar side by side.
- **Panel**: printer picker, live webcam (cameras come from Moonraker's webcam config, with flip and rotation applied and the real frame aspect ratio), job card with the G-code thumbnail, elapsed / remaining / done-at / layer, heaters and part fan with **temperature controls** (type a target and press Enter, ±5° and off per heater, plus PLA / PETG / ABS presets and Cool down; targets are clamped to each heater's `max_temp` from your Klipper config), Pause / Resume / Cancel / E-stop (destructive actions ask for a second click), Firmware restart when the printer is shut down, a link to the web UI.
- **Desktop tile**: webcam plus job status, optionally only while printing.
- **Notifications**: print complete, cancelled, error / shutdown, printer lost mid-print (and print start, off by default).

## Webcam

**Live mode** (default when possible): `camstream.py` reads the camera's MJPEG stream (`?action=stream`), decodes each frame with libturbojpeg straight at preview size (a 1280×720 camera is decoded at 640×360 in one step), and hands the frames to Noctalia's `ui.pixelStream` through shared memory. Nothing is written to disk and no frame data passes through Luau. On the test printers this runs at the camera's full rate (15 fps) with about 22 MB for the companion and ~4% of a core for Noctalia.

- One companion per camera, shared by the panel and the desktop tile.
- The camera is only read while something shows it; the companion exits ~20 s after the last view closes.
- Memory is `width × height × 4 bytes × 4 buffers` (≈3.7 MB at 640×360) plus the Python process; lower *Live stream width* to shrink it.
- Without libturbojpeg it uses ffmpeg (≈50 MB more). WebRTC / HLS cameras, or a stream that fails, fall back to snapshots automatically.

**Snapshot mode** polls `snapshot_url`, double-buffered so frame swaps never flicker. Relative camera URLs resolve against the printer host on port 80, as Mainsail and Fluidd do; change that with *Webcam base URL*.

## Settings worth knowing

| Setting | Default | |
| --- | --- | --- |
| Printers | empty | extra Moonraker URLs |
| Discover printers at startup | on | |
| Discovery subnets | auto | e.g. `10.0.0.0/24` when the printers live elsewhere |
| Moonraker API key | empty | only for Moonraker setups that require one |
| Refresh interval | 3 s | selected printer; the others refresh every 15 s |
| Webcam mode | Auto | Auto / Live stream / Snapshots |
| Live stream width | 640 px | frames are decoded at or below this width |
| Live stream FPS cap | 30 | 0 = the camera's own rate |
| Snapshot refresh | 300 ms | snapshot mode only |
| Temperature presets | PLA=200/60, PETG=240/80, ABS=250/100 | `Name=hotend/bed`, one per entry |
| Temperature controls | on | hide the sliders and presets if you only want to watch |

## IPC

```sh
noctalia msg plugin hypermist/klipper:service all discover
noctalia msg plugin hypermist/klipper:service all select sv08      # name, host or URL
noctalia msg plugin hypermist/klipper:service all next|prev|refresh
noctalia msg plugin hypermist/klipper:service all pause|resume|cancel
noctalia msg plugin hypermist/klipper:service all temp hotend 210      # or: temp bed 60, temp chamber 45
noctalia msg plugin hypermist/klipper:service all preheat PETG         # a preset by name
noctalia msg plugin hypermist/klipper:service all cooldown
noctalia msg plugin hypermist/klipper:service all dump              # writes view.json to the data dir
noctalia msg panel-toggle hypermist/klipper:panel
```

## Troubleshooting

- **No printers found**: check that `http://<printer>:7125/server/info` opens in a browser from this machine. If the printers are on another subnet, set *Discovery subnets* or add them under *Printers*.
- **"Needs API key"**: add this machine to `trusted_clients` in Moonraker's `[authorization]` section, or set *Moonraker API key*.
- **Webcam says "not responding"**: the camera service on the printer is down (crowsnest, ustreamer, ...). Open the snapshot URL shown in the panel in a browser to confirm. If your web UI is not on port 80, set *Webcam base URL*.
- **Live webcam not used**: the panel shows `snapshots` under the video when it fell back. Install `libjpeg-turbo` (or `ffmpeg`), or check the log.
- **Logs**: `grep -i klipper ~/.cache/noctalia/noctalia.log`. `noctalia msg plugin hypermist/klipper:service all dump` writes the current printer data to `~/.local/state/noctalia/plugins/data/hypermist/klipper/view.json`.

## License

MIT, see [LICENSE](LICENSE).
