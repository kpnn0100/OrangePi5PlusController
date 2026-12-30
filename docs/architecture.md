# Architecture

**One server, three controllers that stay in sync.** The `arstro-remote` daemon on the
board (Orange Pi 5 Plus, or any Linux machine - ARC-08) owns every piece of hardware and state (ARC-01). The Android app, the CLI and the
web UI are thin controllers: they send ops and render the state events the server pushes
(ARC-02, ARC-03). A change made anywhere shows up everywhere within a second.

```
 Android app ──Bluetooth RFCOMM (control)──┐
     └────────Wi-Fi HTTP/WS (media)───┐    │
 Browser ─────HTTP + WebSocket────────┤    │
 CLI (remote) ─WebSocket──────────────┤    │
 CLI (on Pi) ──unix socket────────────┼────┤
                                      ▼    ▼
 ┌──────────────────────── arstro-remote daemon (python, desktop user) ─────────────────┐
 │  web/server.py        bluez.py (RFCOMM profile, pairing window)    control socket    │
 │        │                     │                                          │             │
 │        └──────────► Session (one per connection: ops, replies, events) ◄┘             │
 │                         │                  ▲ state events                           │
 │   Hub (state topics) ◄──┼──────────────────┘  recorder · recorder.settings · jobs    │
 │                         │                     gallery · wifi · terminals · pairing   │
 │                         │                     controllers · web                     │
 │   TerminalPool (shared PTYs, replay ring)   stats.py   wifi.py (nmcli)              │
 │   RecorderService ── worker IPC ──► recorder worker process (GStreamer, HDMI RX)    │
 │        │   └── JobManager ──► transcode processes (VPU / x265 / FFV1 lanes / GPU FFV1)│
 │        └── Preview fan-out ──► /ws/preview viewers (one encoder, many viewers)       │
 │   input helper process (X11 XTEST)                                                   │
 └──────────────────────────────────────────────────────────────────────────────────────┘
```

## Modules (MOD-01..04)

Features are grouped in modules; `config.json` → `modules` (null = all) decides which start.
`modules.py` maps op prefixes to modules; `Session.dispatch` refuses ops of a disabled module
and routes the rest to the owning service (`ROUTES`). Every service has `start()`,
`shutdown()` and `handle(session, op, msg)`.

| Module | Ops | Service (daemon attribute) | Standard interface |
|---|---|---|---|
| monitor | `stats.*` | `StatsCollector` | psutil, /proc, /sys |
| system | `admin.*`, `web.*`, `system.*`, `log.*` | `SystemService` (`system`), `WebServer` (`web`) | log files, systemctl |
| camera | `recorder.*`, `gallery.*`, `jobs.*`, `camera.*` | `RecorderService` (`recorder`) | V4L2 + GStreamer, ffmpeg |
| connection | `wifi.*`, `net.*`, `bt.*` | Session ops + `ConnectionService` (`conn`) | NetworkManager (nmcli), BlueZ (bluetoothctl) |
| terminal | `term.*` | `TerminalPool` (`terms`) | PTYs |
| screen | `screen.*`, `in.*` | `ScreenService` (`screen`), input helper | X11 (ximagesrc, XTEST) |
| io | `io.*` | `IoService` (`io`, `hwio/`) | GPIO chardev uAPI v2, i2c-dev, spidev, termios, sysfs PWM / LEDs / IIO |
| files | `files.*` + `/api/files/*` | `FilesService` (`files`) | the file system, inside `files_roots` |
| apps | `apps.*` + `/apps/<id>/`, `/ws/app/<id>`, `/ntwb/ntwb.js` | `AppsService` (`apps`, `ntwb/host.py`) | NTWB: Unix socket to app processes, WebSocket to browsers |
| relay | `relay.*` | `RelayService` (`relay`, `relay/agent.py`) | an outbound WebSocket (`wss://`) to the device manager; `127.0.0.1:<port>` locally |

Board-specific knowledge is only *information* in `boards/` (detected by the device-tree
`compatible`): the Orange Pi 5 Plus 40-pin header (pin → GPIO chip/line, alternate
functions generated from the board's pinctrl groups). Controller names (`i2c2`, `pwm14`,
`serial9`) come from the device tree's `aliases` / `__symbols__` (`hwio/dt.py`), which is standard.
A UART opened by `io.uart.open` is a `SerialTerminal` in the shared `TerminalPool`, so every
controller attaches to it like to a shell.

## Apps: the NTWB host (APP-01..09, NTWB-01..12)

```
 browser: /apps/<id>/?session=S (a view + view-model) + /ntwb/ntwb.js ──WS /ws/app/<id>?session=S──┐
 CLI / agent: apps.call, apps.state [--session S] ─────────────────────────────────── OpClient ──┤
                                                                                                  ▼
 AppsService ── {app id: {session: AppInstance}}: `main`, s2, s3 ... (manifest single: false)
      │         AppInstance = ONE session = one process = one model: clients, retained state,
      │         pending calls (host ids), presence (`status.clients` on every join / leave)
      │  launches manifest.exec with NTWB_SOCKET / NTWB_TOKEN / NTWB_SESSION
      └── $XDG_RUNTIME_DIR/<instance>-ntwb.sock (0600) ◄── hello (token -> its session) / result / event / state / blobs ── app process(es)
```

MVVM (NTWB-11): the app process is the model, every browser builds its own view and view-model
from the model's `state` / `event`s / blobs, and view state never travels - so a phone and a
desktop in one session look different and see each other's edits.

The protocol is defined once in `ntwb/spec.py` (validation + generated `docs/ntwb/API.md`,
`api.json`); `ntwb/wire.py` is the framing, `ntwb/registry.py` the manifests, `ntwb/app.py` the
Python SDK for apps, `web/static/ntwb/ntwb.js` the web SDK. The host never interprets an app's
methods: it validates, rewrites call ids, routes, retains `state`, coalesces blobs per client
and supervises the process. See [ntwb/NTWB.md](ntwb/NTWB.md).

## Internet access: the device manager (RLY-01..26)

```
 viewer (browser: sw.js + shim.js + e2e.js | agent: relay/client.py)
     │  WS B/api/connect/<id>              end-to-end: AES-256-GCM, keys from the access key
     ▼
 device manager (relay/arstro_relay, Docker)  ── forwards ciphertext, lists devices ──
     ▲  WS B/api/agent (control)   WS B/api/agent/data (one per viewer)
     │
 RelayService ── agent.py: handshake, streams (http | ws | tcp | ports) ──► 127.0.0.1:<port>
                 (8080 = this server's own web UI, or any other local port)
```

The machine dials out, so it needs no public address. The device manager never holds an
access key; the protocol is defined once in `server/arstro_remote/relay/e2e.py` with test vectors the browser's
WebCrypto code must match. See [relay/RELAY.md](relay/RELAY.md) (design, security model) and
[relay/PROTOCOL.md](relay/PROTOCOL.md).

## Share this phone (PHN-01..19)

A phone can be a *device* too, with its own app, Arstro Remote Client (`client_app/`; Arstro
Remote in `app/` stays the Pi's remote control and asks for none of the phone's permissions):
`PhoneService` (Kotlin) runs the relay protocol's device side (`core/RelayAgent.kt`, the same
protocol and vectors as the Python agent) and hands every http / ws stream to an in-process
`Router` (no local port) that serves the phone's web UI (`assets/phone/`) and the features
(`features/`). The contract is `core/Api.kt` + [phone/PHONE.md](phone/PHONE.md).

## Arstro Devices (MGR-01..07)

A third app, Arstro Devices (`devices_app/`), is a *viewer*: the device list and the device pages are
Flutter (`lib/src/`), everything else Kotlin (`android/.../core/`) behind one method channel
(`MainActivity`, `"arstro/devices"`). `Hub` keeps the device managers (`Store`: plain JSON, keys and
passwords AES-GCM under an Android Keystore key, recent ports, per-port origins), one `Channel`
(`Viewer.kt`, the viewer side of PROTOCOL.md 4 over client_app's `Transport.kt`) per device, and a
`Gateway` per open port: an HTTP/1.1 + WebSocket server on 127.0.0.1 that the `WebActivity`'s
WebView reaches as `http://<secret>.localhost:<port>/`, so a device's pages run with a real origin
(PROTOCOL.md 5b).

## Slots A/B (ADM-06)

```
 slot A  ~/.local/share/arstro-remote-a/  ~/.config/arstro-remote-a/  ~/.local/state/arstro-remote-a/
         $XDG_RUNTIME_DIR/arstro-remote-a.sock|.lock   port 8080   autostart arstro-remote-a.desktop
 slot B  ... arstro-remote-b ...                                    port 8081   autostart arstro-remote-b.desktop
```

`ARSTRO_SLOT` (set by the autostart entry / systemd unit / `arstro-remote-<slot>` wrapper)
selects the instance in `paths.py`; without it the paths are the plain `arstro-remote` ones of
an old, unslotted install. Both slots run at boot. Only the *active* slot (`install.sh
--activate`, `~/.config/arstro-remote-active`) owns the app's Bluetooth link and the plain
`arstro-remote` command. Recordings live in the recorder's storage folder (shared); the
Android app offered at `/app.apk` is shared (`~/.local/share/arstro-remote/app`). Shared
hardware is handled carefully: the HDMI EDID is re-written only when it changes (a write
re-plugs the source), capture only runs while someone watches or records.

## The backup terminal (ADM-09, ADM-10)

```
 backup   ~/.local/share/arstro-backup/  ~/.config/arstro-backup/  ~/.local/state/arstro-backup/
          port 8181   systemd user unit arstro-backup.service (Restart=always)   $XDG_RUNTIME_DIR/arstro-backup.json
          arstro_backup/            its own code: web.py (login, /api/terms, /ws/term), terms.py (PTYs), relay.py
          arstro_backup/vendor/     COPIED at install: relay/agent.py, e2e.py, pipe.py, web/ws.py
          arstro_backup/static/     its page + COPIED xterm.js, xterm.css, addon-fit.js
```

A separate, small, standard-library server (plus `cryptography` for the device manager) that the
slots never touch: `install.sh --backup` assembles it in a temp folder (checking it imports nothing
of `arstro_remote`) and swaps it in; a second run keeps its code (`--force` replaces it). It has its
own password (slot A's at install), its own device-manager identity (`<host>-backup-…`, only its own
port reachable) and a systemd unit that restarts it whenever it stops, so the machine keeps a shell
on the network and from the internet while the main server is stopped, broken or being updated.
A slot never takes its port and it never takes a slot's (both installers check).

## Look and feel (UX-01)

One definition, [design.md](design.md): the colour tokens, type, shapes and components every screen
uses. Each UI carries its own copy of the tokens (`:root` of `relay/arstro_relay/static/style.css`,
`server/arstro_remote/web/static/app.css`, `server/arstro_backup/static/backup.css`; the theme in each
app's `lib/main.dart`) and its own copy of the Geist fonts - the pages never load anything from the
internet. `server/tests/test_design.py` checks every copy against design.md. `scripts/preview.sh`
shows all of them on localhost; `scripts/bundle.sh` packs the device manager kit, the client (server
+ installer, phone APK) and the apps for a new server.

## Logging (LOG-01..03)

`<state>/arstro-remote.log` (rotating, 5 × 5 MB; format `time level component [thread]: msg`),
`launcher.log`, `recorder.log`, `screen.log` (helper processes' stderr) and `crash.log`
(faulthandler: Python stacks of a hard crash). Every failed op is a WARNING with op, session
and controller (traceback at DEBUG); uncaught exceptions of any thread are logged. `log.*`
ops read them from any controller; `log.level` changes the level live.

## Processes (fault isolation, ARC-06)

| Process | Role | If it dies |
|---|---|---|
| `arstro-remote run` | the daemon: sessions, hub, shells, Wi-Fi, Bluetooth, web | the launcher restarts it within seconds (ARC-07) |
| `recorder.worker` | HDMI RX capture pipeline: tee → preview branch (H.264), recording branch (H.265 / RAW `.arh`) | the service ends the recording with a reason, keeps the file, restarts the worker with back-off |
| `recorder.transcode` | one per conversion job | the job is marked failed; nothing else notices |
| `input_x11 --serve` | mouse/keyboard via XTEST | respawned on the next input op |
| `screen.worker` | remote screen: X desktop (`ximagesrc`, with the pointer) → x264 → the daemon; only while someone watches | the service retries with back-off and tells the viewers why |
| `arstro-remote-launcher` | per-slot supervisor started by the desktop autostart entry or systemd user unit; restarts the daemon (quickly after a requested restart, with back-off after crashes) | - (it is the session's child) |

The daemon never loads GStreamer: capture and encoding live in the worker, and the gallery
uses `ffprobe`/`ffmpeg` subprocesses. The daemon runs in the auto-login desktop session because
that is where polkit allows `nmcli` Wi-Fi changes and where the X display is.

## State and sync (ARC-03)

* Every mutable thing is a **topic** in the `Hub`. Whoever changes it calls
  `hub.publish(topic, data)`; the hub drops unchanged values (JSON fingerprint) and every
  session queues a `state` event. Several updates before a session's sender runs collapse into
  the newest, so a slow link never falls behind.
* `hello` returns a snapshot of all topics, so a controller that (re)connects is complete at once.
* Controllers never keep their own copy of server state; they render the topic.

## Media path (REC-02)

HDMI RX (`rk_hdmirx`, V4L2) → GStreamer tee in the worker:

* **preview** (smooth and live first): leaky 1-frame queue → nearest-neighbour scale (reads only
  the pixels it keeps - capture memory is uncached) → `x264enc` ultrafast/zerolatency, one slice
  per frame, keyframe every 0.5 s → access units over the worker IPC → `Preview` fan-out
  (per-viewer queue of 8 frames and a 64 KB socket buffer; a late viewer skips to the next,
  immediately requested keyframe) → `/ws/preview`. Measured from a 4K 4:2:2 source: 30 fps at
  360p/720p, 28 fps at 1080p. (Without x264 the VPU encoder is used in VBR mode; its CBR mode
  re-encodes frames and manages only ~22 fps.) Browsers decode with WebCodecs (secure context)
  or MSE (jmuxer, kept at the live edge). The app shows no picture: it is Bluetooth-only (CON-06).
* **recording**: `mpph265enc` to MP4/MKV, or RAW `.arh` (uncompressed frames + audio) with
  optional HQ H.265 / FFV1 copies made during or after recording by transcode jobs.
* **conversions on the VPU** (`recorder/mppenc.py`): the H.264 / H.265 jobs drive the encoder
  through `librockchip_mpp` (ctypes) between an `appsink` and an `appsrc` of the job's own
  pipeline (decode, scale, mux and audio stay in GStreamer). gst-rockchip 1.14's
  `mpph264enc` keeps one frame in the encoder at a time and waits ~20 ms per 1080p frame for
  its packet: 7-9 fps for a 4K -> 1080p copy, against ~100 fps this way (the VPU alone: ~190
  fps at 1080p). The elements stay as the fallback when the library cannot be loaded.
* **MagicYUV from a RAW** (the default lossless copy): the same lanes on the CPU only (no GPU
  encoder) when FFmpeg 9 is set up, else - and always while the take is still being recorded - one
  FFmpeg fed by `jobs.transcode_magicyuv` (frames re-laid into planes in Python when that FFmpeg
  cannot take the capture format). Decodes 3-4x faster than FFV1 in players and editors.
* **FFV1 from a RAW** (`recorder/ffv1lanes.py`): three FFmpeg 9 *lanes* encode at once - two on
  the CPU, one on the GPU (Vulkan) - each fed by its own thread that reads the lane's frames
  from the RAW with O_DIRECT into one reused buffer; frames go to whichever lane has room. All
  lanes write the same FFV1 settings (their Matroska headers are compared), so the job parses
  their packets, puts them back in frame order and streams them into a fourth FFmpeg that only
  muxes (`-c:v copy`, the RAW's audio, the timecode). A dead or hung lane's frames go to the
  others or to a fresh CPU lane. 4K 4:2:2 from the SSD: ~16 fps (one GStreamer encoder: 9.5).
  Without FFmpeg 9 (installed by `install.sh`) the GStreamer encoder makes the copy.

The app gets the web addresses and the password over Bluetooth (`web.info`), probes
`/api/ping` on each address and uses the first that answers; if none does it says why.

## Security (SEC-01..05)

* Bluetooth: the adapter is discoverable/pairable only in the pairing window; only bonded,
  trusted devices may connect.
* Local CLI: unix socket 0600 in the user's runtime dir.
* Web / remote CLI: the access password (user-chosen, random until set, 0600 file); the browser
  keeps a cookie derived from it; Origin must match Host; open mode is an explicit choice and
  then only LAN host names are accepted (DNS rebinding).
* Passwords are never logged; secrets are never in the repo (`test_repo_policy.py`).

## Repository

| Path | |
|---|---|
| `install.sh`, `server/install.sh` | the one installer and the only setup script (SET-08): slots, modules, password, packages, permissions, Bluetooth, hotspot DNS, HDMI RX, GPU encoder, auto-login, boot, app download; its parts in `server/scripts/` refuse to run alone; `--backup` → `server/scripts/install_backup.sh`; `--battery` → `server/scripts/setup_battery.sh`; `--fan` → `server/scripts/setup_fan.sh` |
| `server/scripts/arstro-fan` | system service: the hottest component sets the fan speed (FAN-01) |
| `server/scripts/arstro-powerkey` | system service: the power button sleeps / shuts down (PWR-01), set up by `install.sh --power-button` |
| `server/scripts/battery-keep` | system service: the battery percentage over a reboot (BAT-05) |
| `server/drivers/ina219_battery/` | kernel driver: an INA219 as a Linux battery (`BAT0` + `AC0` in `/sys/class/power_supply`, BAT-01/02), built on the machine by `install.sh --battery` |
| `server/arstro_backup/` | the backup terminal (ADM-09/10): its own small server, installed frozen next to the slots |
| `server/arstro_remote/` | the daemon + CLI (`python3 -m arstro_remote`) |
| `server/arstro_remote/modules.py`, `system.py`, `files.py`, `netconf.py` | module table, System/Logs, Files, Connection services |
| `server/arstro_remote/hwio/` | IO Control: `gpio.py`, `i2c.py`, `spi.py`, `uart.py`, `sysfs.py` (PWM, LEDs, ADC), `dt.py`, `service.py` |
| `server/arstro_remote/boards/` | board modules (pin headers) |
| `server/arstro_remote/ntwb/` | the NTWB protocol (`spec.py`), framing, manifests, the Apps host, the Python app SDK |
| `server/examples/ntwb/hello/` | the example NTWB app (Python SDK + web UI), also the test fixture |
| `docs/ntwb/` | NTWB narrative (`NTWB.md`) and the generated reference (`API.md`, `api.json`) |
| `server/arstro_remote/recorder/` | recorder service, worker, capture pipeline, jobs, gallery library; for film work: `timecode.py` (time-of-day timecode, the MOV/MP4 `tmcd` track), `takes.py` (slate names, the take sidecar, the editor's CSV), `storage.py` (data rates, disk speed test, time left), `monitor.py` (exposure data, LUTs), `gpio_ctl.py` (record button, tally light) |
| `server/arstro_remote/web/` | HTTP/WebSocket server and the web UI (`static/`, no build step) |
| `server/tests/` | requirement-tagged tests (`harness.py`; `test_modules.py` starts its own throwaway instance), browser tests in `tests/web/` |
| `app/` | Flutter Android app (`lib/src/ui/recorder/` = Recorder tab, native code in `android/.../kotlin`) |
| `client_app/` | Arstro Remote Client: share this phone as a device (PHN, `docs/phone/PHONE.md`) |
| `devices_app/` | Arstro Devices: every device of a device manager on a phone (MGR); `tool/fake_device.py` = a test device |
| `scripts/` | `build_apk.sh`, `setup_android_dev.sh` (Flutter + Android SDK, also on the ARM64 board), `dev_tunnel.sh`, `req_coverage.py` |
| `docs/` | requirements, parity, protocol, architecture, traceability |
| `legacy/hdmi-recorder/` | the original standalone recorder, kept for reference (its setup scripts are gone: `install.sh` is the one setup script) |
