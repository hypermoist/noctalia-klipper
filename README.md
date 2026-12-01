# Klipper Printers

Klipper / Moonraker 3D printers in Noctalia: a bar chip with print progress and ETA, a panel with a live webcam preview, temperatures and print controls, a desktop tile, and a control-center shortcut. Supports any number of printers and finds them on your network by itself.

## Features

- **Auto-discovery**: finds Moonraker on the LAN through mDNS (`_moonraker._tcp`) plus a quick port scan of your local subnets (Docker and VPN interfaces are skipped). Runs at startup and from the radar button in the panel. Found printers are remembered.
- **Manual printers**: add `http://voron.local:7125` or `Name=http://192.168.1.50:7125` entries under *Printers* in the plugin settings. No port means 7125.
- **Bar chip**: progress and time left while printing; icon, temperatures, state or name when idle. Click opens the panel; right click or scroll steps through printers. Each chip can be pinned to one printer (*Printer* widget setting), so several printers can sit on the bar side by side.
- **Panel**: printer picker, live webcam (cameras come from Moonraker's webcam config, with flip and rotation applied and the real frame aspect ratio), job card with the G-code thumbnail, elapsed / remaining / done-at / layer, heaters and part fan, Pause / Resume / Cancel / E-stop (destructive actions ask for a second click), Firmware restart when the printer is shut down, a link to the web UI.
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

## IPC

```sh
noctalia msg plugin hypermist/klipper:service all discover
noctalia msg plugin hypermist/klipper:service all select sv08      # name, host or URL
noctalia msg plugin hypermist/klipper:service all next|prev|refresh
noctalia msg plugin hypermist/klipper:service all pause|resume|cancel
noctalia msg plugin hypermist/klipper:service all dump              # writes view.json to the data dir
noctalia msg panel-toggle hypermist/klipper:panel
```

## Requirements

`python3` (standard library only) for discovery and the live webcam, `libjpeg-turbo` for live decoding (or `ffmpeg`), `avahi-browse` optionally for mDNS, `xdg-open` for the web UI and stream links.
