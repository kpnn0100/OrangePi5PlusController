# OrangePi5PlusController

Control an Orange Pi 5 Plus - or any Linux machine - from an **Android app**, a **web page** or the
**command line**. Features come in modules you switch on per machine:

| Module | What |
|---|---|
| **Monitor** | CPU, memory, temperatures, disks, network, processes |
| **System** | server info, logs (live tail, level, markers), modules, pairing, web access, restart / reboot |
| **Camera** | HDMI input, USB (V4L2) camera or test pattern: live H.264 preview, recording (H.265 MOV with PCM audio, or RAW), gallery with conversion and verified-lossless FFV1 - and an external recorder for film: time-of-day timecode in every file, slate names and markers, audio meters and an audio-interface input, zebras / false colour / waveform / LUTs, click-to-zoom focus check, disk speed check and time left, a GPIO record button and tally light, a CSV of the takes for the editor |
| **Connection** | Wi-Fi (and the machine's own hotspot - the way in without a router), Ethernet and every NetworkManager profile (DHCP / static), Bluetooth devices |
| **Terminal** | shared shells |
| **Screen** | watch and control the desktop (like TeamViewer) one monitor at a time, remote keyboard and mouse, Win+L to lock |
| **IO Control** | GPIO (header view, edges), I2C scan / transfer / dump, SPI, UART consoles, PWM, LEDs, ADC - a bring-up and debugging bench |
| **Files** | browse, upload, download, edit |
| **Apps** | native programs (e.g. the Cosmo photo editor) with their own web UI, through the **NTWB** bridge: the core runs on the machine, the UI in the browser |

One server runs on the Pi. The three controllers use the same protocol and stay in sync: start
a recording from the CLI and the record button turns red in the app and on the web page.

| | Android app | Web UI | CLI |
|---|---|---|---|
| Reaches the Pi over | Bluetooth only (no network permission; the picture, gallery files, screen and apps are the web UI's) | the network, `http://<pi>:8080/` (slot B: 8081) - also inside the Pi's hotspot | the Pi itself, or `--url` from anywhere |
| Sign-in | pairing (Bluetooth) | password, once per browser | none on the Pi / password remotely |

## Install the server on a machine (one script)

On the machine itself, as the user the server should run as (the desktop user, not root):

```bash
git clone <this repository> && cd OrangePi5PlusController
./install.sh                                   # slot A, port 8080, all modules; asks for the web password (Enter = admin)
./install.sh --modules monitor,system,terminal,io,files     # only what this machine needs
./install.sh --slot b                          # a second instance on port 8081 next to A (try a new version)
./install.sh --help                            # --password, --bluetooth, --boot desktop|systemd|none, --activate, --uninstall ...
```

It installs the missing packages (sudo), gives the user access to GPIO / I2C / SPI / serial / PWM /
LEDs (udev rules + groups), installs the code into `~/.local/share/arstro-remote-<slot>`, writes
the slot's config and password, registers the start at boot (desktop autostart, or a systemd user
service with `--boot systemd` on machines without a desktop), starts it and checks it answers.

**A/B slots.** Two slots run side by side, each with its own code, config, logs, port and boot entry.
Install a new version into the slot you are not using (`--slot b`), test it on its port, then make
it the active one (`./install.sh --slot b --activate`: the plain `arstro-remote` command and the
app's Bluetooth link move to it). Commands per slot: `arstro-remote-a`, `arstro-remote-b`
(or `arstro-remote --slot b`). Logs: `arstro-remote-b log -f`, or System › Logs in the web UI,
or `~/.local/state/arstro-remote-b/`.

**The backup terminal.** `./install.sh --backup` adds a terminal-only server on port 8181 with its own
copy of the code, password (slot A's), start-at-boot service and device-manager identity
(`<host> (backup terminal)` in the device list; its key: `arstro-backup key`). Installing or updating
the slots never touches it, so a broken or updating main server still leaves a shell, on the network
and from the internet. It changes only on purpose: `./install.sh --backup --force`;
`arstro-backup status` shows it, `server/uninstall.sh --backup` removes it.

## Setting up the Pi: one script

`install.sh` is the only script that sets up a machine (SET-08). Run it **on the Pi**, from a
checkout of this repository, as the desktop user:

```bash
git clone <this repository> arstro && cd arstro
./install.sh --autologin          # first time; later updates: git pull && ./install.sh --slot <idle slot>
```

It does everything, and only what is missing, so running it again is safe: packages, device
permissions, the Bluetooth service and groups, the hotspot's DNS, for the camera the HDMI RX port
(overlay + CMA) and the GPU encoder / FFmpeg 9 (`--no-gpu` skips the ~185 MB download), desktop
auto-login, the server slot with its password and start at boot, and the Android app for
`http://<pi>:8080/app.apk` when `release/` holds one. It asks for sudo once, and tells you when a
reboot is needed. The scripts in `server/scripts/` are its parts and refuse to run on their own.
`./install.sh --help` lists every option.

The Android apps are built on a PC (or on the Pi, below):

```bash
./build_apk.sh [--install SERIAL]             # build release/arstro-remote-vX.Y.Z.apk
./build_apk.sh --client                       # build release/arstro-remote-client-vX.Y.Z.apk (share this phone)
```

The app can also be developed on the Pi itself: `scripts/setup_android_dev.sh` (once) installs
Flutter, the Android SDK and JDK 17, then `./build_apk.sh` works there too. Google ships three of
the build tools for x86-64 PCs only; on ARM64 they run under qemu (no system change beyond a few
packages). Copy `app/android/key.properties` and its keystore from the PC that has them first, so the
APK updates the installed app (a new key would need an uninstall).

The server starts with the Pi's desktop session (auto-login) and restarts itself if it stops.

### A battery (INA219)

An INA219 board in the battery's positive lead turns the pack into a normal Linux battery - the
desktop's battery icon, `upower` and the Monitor (web, app, `stats`) show its percentage, power
and time left. Wire battery+ → VIN+, VIN− → the load, battery− → GND, VCC → **3.3 V** (pin 1),
SDA → pin 3, SCL → pin 5, then:

```bash
./install.sh --battery --capacity 1300        # driver + overlay; reboot once
./install.sh --battery --capacity 3000        # another pack later: applies at once
./install.sh --battery --check                # what is set up, and the reading
```

`--cells N` (default 4), `--reverse on` (discharging reads as charging), `--shunt UOHM` (default
0.1 ohm) and `--addr 0xNN` cover other packs and boards. Run it again after a kernel update.

While charging, the pack shows the charger's voltage, so the percentage then counts the charge
going in (from the last value, also over a reboot) and reaches 100 % when the charger is done.

### The fan

One fan cools the whole board, so the hottest component (SoC, Wi-Fi, NVMe) sets its speed: 0 % at
55 °C, in a straight line to 100 % at 90 °C. `install.sh` sets this up; to do it
alone or change it:

```bash
./install.sh --fan                 # 0 % at 55 C, 100 % at 90 C
./install.sh --fan --on 50 --full 80   # other temperatures
./install.sh --fan --check         # temperatures and the service
```

### The power button

`./install.sh --power-button` makes a short press sleep and a 2 second hold shut down, without the
desktop's question; press again to wake. `--hold 3` changes the time, `--remove` undoes it.

## Using it

**App** - open Arstro Remote, tap *Scan*, pick `Arstro-<hostname>` (new phones can pair during the
first 10 minutes after the Pi boots, or after `arstro-remote pair`). Tabs: Dashboard, **Recorder**
(Live + Gallery), Wi-Fi, Terminal, Remote. The live picture, thumbnails and playback come over
Wi-Fi: keep the phone on the same network as the Pi (the app tells you when it is not).
Settings holds web access (password), the pairing window and the connected controllers.

**Web** - open `http://<pi-address>:8080/` and sign in with the password
(`arstro-remote web --show` on the Pi prints it; change it with `arstro-remote web --set-password`).
Everything the app does, in the browser.

**CLI** - on the Pi: `arstro-remote status`. From another machine (in `server/`):
`python3 -m arstro_remote --url http://<pi-address>:8080 --token <password> status`
(or `ARSTRO_URL` / `ARSTRO_TOKEN`). A few commands:

```bash
arstro-remote rec status | start | stop            # recorder
arstro-remote rec slate --scene 12A --shot 3 --take 1   # names the next takes; rec mark [label] while recording
arstro-remote rec disktest                         # can the storage disk keep up with the mode?
arstro-remote gallery note TAKE --good --notes "..."; gallery csv --day 2026-10-27   # the editor's sheet
arstro-remote rec set mode=raw raw.ffv1=true raw.lossless_codec=magicyuv   # settings (shared with app and web)
arstro-remote gallery list                         # recordings, by month and day
arstro-remote gallery download --day 2026-09-30 --zip   # a whole day as one ZIP
arstro-remote gallery convert REC_<take>.arh --to h264-vpu --scale 720 --wait
arstro-remote gallery verify REC_<take>_FFV1.mkv --delete-raw --wait   # prove the FFV1 is lossless, free the RAW
arstro-remote term run "uptime"                    # one command in a fresh shell
arstro-remote watch recorder jobs                  # live state changes
arstro-remote io header                            # the pin header with live GPIO states
arstro-remote io i2c scan 2                        # i2cdetect-like scan
arstro-remote io uart open ttyS3 --baud 115200     # serial console (Ctrl+] detaches, shared with the web)
arstro-remote files put firmware.bin ~/uploads     # upload / download (files get PATH)
arstro-remote net set <uuid> --method manual --addresses 192.0.2.50/24 --gateway 192.0.2.1
arstro-remote log -f --grep error                  # follow the server log
```

`docs/parity.md` shows how every feature is reached from each controller.

**Apps (NTWB).** A native program becomes an app by installing a manifest into
`~/.local/share/ntwb/apps/<id>/ntwb.json` and speaking NTWB 1.0.0 over the socket the server
gives it - see [docs/ntwb/NTWB.md](docs/ntwb/NTWB.md) (reference: [docs/ntwb/API.md](docs/ntwb/API.md),
example: `server/examples/ntwb/hello/`). `arstro-remote apps list | call ID METHOD JSON | spec`.

**Over the internet (device manager).** Run the device manager on a public server
(`DOMAIN=abc.example.com docker compose -f relay/docker-compose.yml up -d`, see
[relay/README.md](relay/README.md)), point each machine at it
(`install.sh --relay https://abc.example.com/arstro/internal/devices --relay-token <token>`, or
the *Internet access* page), then open `https://abc.example.com/arstro/internal/devices/`, pick
the machine, type its access key (`arstro-remote relay key`) and a port - 8080 opens this web
UI, any other port that port's page. End-to-end encrypted; the server never sees the key.
Each computer is one item in the list - its model, processor, memory and system, with a row for
*Main* (its slot) and one for the *Backup terminal* - so the backup is right there when the main
server is down. Agents and scripts: `arstro-remote relay forward <id> 8080 --listen 127.0.0.1:18080` -
[docs/relay/AGENT_API.md](docs/relay/AGENT_API.md). Design and security: [docs/relay/RELAY.md](docs/relay/RELAY.md).

**Share this phone (Android): Arstro Remote Client.** A second app (`client_app/`, apart from the
Pi remote) manages the phone from a browser, like an Arstro machine: it serves its web UI on
`http://<phone>:8080/` (and `https://<phone>:8443/` for live video), behind a password shown in the
app. On first start a wizard lets you pick features (front and back camera, find and ring the phone,
screen view and control, device controls, messages, files, notifications and more), asks for exactly
their permissions, starts the server and shows the address and password; each feature has its own
switch in the app. Optionally the phone also joins your device manager. Android 12 and later. Build it with
`scripts/build_apk.sh --client`. [docs/phone/PHONE.md](docs/phone/PHONE.md).

**Every device on your phone (Android): Arstro Devices.** A third app (`devices_app/`) is the device
manager on a phone: type its address (the domain is enough), and the native list shows every
machine, backup terminal and phone with its state. Give a device's access key once (kept encrypted
on the phone), then *Open* shows the device's own pages - this web UI with its screen, terminal and
files, or any other port - inside the app, end-to-end encrypted, over the HTTP fallback too. Ports
that answered stay under *Recent* for one tap. Build it with `scripts/build_apk.sh --devices`
(requirements MGR-01..07).

**One look everywhere.** The device manager, this web UI, the backup terminal and the three apps
share one dark, minimal design defined in [docs/design.md](docs/design.md) (warm near-black,
off-white text, one primary action per view, colour only for status, the bundled Geist fonts).
`scripts/preview.sh` runs all of it on this computer to look at - a device manager on
`http://localhost:8099/arstro/internal/devices/` with this repository's Arstro Remote, backup
terminal and a few demo devices (`scripts/preview.sh keys` for their keys, `stop` to clean up);
nothing installed is touched.

**Everything for a new server in one folder.** `scripts/bundle.sh [--arm64-host user@host]` writes
`release/arstro-bundle-<date>/` with `device-manager/` (the Docker kit), `client/` (Arstro Remote and
its installer for computers, the Arstro Remote Client APK for phones) and `app/` (Arstro Devices,
the Pi remote).

## Development

| | |
|---|---|
| Requirements | `docs/requirements.md` - every change starts here |
| How each feature is reached | `docs/parity.md` |
| Wire protocol | `docs/protocol.md` |
| Architecture | `docs/architecture.md` |
| Look and feel (every screen) | `docs/design.md` |
| Requirement → test map | `docs/traceability.md` (`scripts/req_coverage.py --check`) |

Tests (all tagged with the requirements they prove):

```bash
# on the Pi (server running)
cd server/tests && ARSTRO_SLOT=b python3 test_daemon.py && ARSTRO_SLOT=b python3 test_sync_web.py && ARSTRO_SLOT=b python3 test_recorder.py
python3 server/tests/test_modules.py               # starts its own throwaway instance (modules, IO, files, logs)
# anywhere
python3 server/tests/test_repo_policy.py && scripts/check_scripts.sh
cd app && flutter analyze && flutter test
cd server/tests/web && npm install && ARSTRO_URL=http://<pi>:8080/ ARSTRO_TOKEN=<password> node ui_test.mjs
```

Without Bluetooth (developer): `scripts/dev_tunnel.sh up <user@pi>` forwards the control socket
and the web port to a USB-attached phone; connect the app to `tcp:127.0.0.1:7788`.
The server also runs on a PC with a test pattern (`python3 -m arstro_remote run --no-bluetooth
--simulate 1280x720@30`): the preview then uses x264 instead of the Pi's VPU.

For agents: the skills `.claude/skills/arstro.embedded_server.implement` (workflow: requirements
first, all controllers, tests, commit and push), `.claude/skills/arstro.embedded_server.test`
(which suite proves what, how to run it against a slot) and `.claude/skills/arstro.embedded_server.deploy`
(the A/B procedure: `arstro-remote slots` names the slot hosting your shell and the idle one to
install into, verify, switch) and `.claude/skills/arstro.ntwb.implement` (the NTWB protocol and
adapting apps - one definition, everything else generated or tested against it) describe how to
work here.

Nothing machine-specific is committed (addresses, serials, passwords): scripts take arguments,
environment variables or `local.env` (gitignored); the signing key stays in `app/android/`
(gitignored). `server/tests/test_repo_policy.py` checks this.
