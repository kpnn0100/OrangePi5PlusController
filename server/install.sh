#!/bin/bash
# Arstro Remote server installer - THE one script that sets a machine up (SET-05, SET-08), for any
# Linux machine (Debian/Ubuntu family, Raspberry Pi OS, Orange Pi / Armbian images, x86 PCs). Run it
# ON the machine, from a checkout of this repository, as the user the server should run as (normally
# the desktop auto-login user), NOT as root; it asks for sudo only for system changes. Every step
# checks first and only does what is missing, so running it again is always safe:
#   packages for the chosen modules · device permissions (GPIO, I2C, SPI, serial, PWM, LEDs) ·
#   Bluetooth service + groups · the hotspot next to a dnsmasq service · camera: the HDMI RX
#   overlay and CMA (Orange Pi images, then reboot) and the GPU encoder / FFmpeg 9 (RK3588) ·
#   desktop auto-login (--autologin) · the slot's code, config, password, start at boot ·
#   the Android app from release/ for http://<machine>:<port>/app.apk · start + check.
# The scripts in server/scripts/ are its parts and refuse to run on their own.
#
#   ./install.sh                         install / update slot A on port 8080
#   ./install.sh --slot b                install / update slot B on port 8081 (A keeps running)
#
# Slots (A/B, ADM-06): two instances side by side, each with its own code, config, logs,
# socket, port and start-at-boot entry, so a new version goes into the slot you are NOT
# using, gets tested there, and only then do you switch (see --activate).
#
# Options
#   --slot a|b|...        instance to install (default a)
#   --port N              web port (default 8080 for a, 8081 for b, ...)
#   --password PW         web / remote-CLI password; without it a new slot asks for one
#                         (Enter = "admin"); an existing slot keeps its password
#   --modules LIST        comma list of modules or "all" (default all): monitor, system,
#                         camera, connection, terminal, screen, io, files, apps, relay
#   --relay URL           Internet access (module relay): advertise this slot to the device
#                         manager at URL (https://<server>/arstro/internal/devices) and switch
#                         it on; prints the slot's access key at the end
#   --relay-token T       the device manager's join token (needed with --relay)
#   --relay-name N        the name in the device manager's list (default: the host name)
#   --bluetooth on|off    own the app's Bluetooth link (default: on for a, off for others -
#                         only one instance per machine can own it)
#   --boot desktop|systemd|none
#                         start at boot through the desktop session's autostart (needed for
#                         Wi-Fi control without extra polkit rules and for the remote screen),
#                         a systemd user service (headless machines), or not at all.
#                         Default: desktop when a graphical session is installed, else systemd
#   --activate            make this slot the default for the `arstro-remote` command and
#                         give it the Bluetooth link (the other slots lose it)
#   --autologin           log the user in to the desktop at boot (LightDM), so the server starts
#                         with the session without anybody at the machine
#   --no-deps             do not install packages (nor the camera's GPU encoder)
#   --no-gpu              do not download the camera's GPU encoder / FFmpeg 9 (~185 MB)
#   --no-perms            no system changes: device permissions, groups, Bluetooth service,
#                         the hotspot's DNS, the HDMI RX overlay
#   --no-start            install only
#   --uninstall           stop and remove this slot (config and logs stay; --purge removes them)
#   --force-own-session   install into the slot that hosts THIS shell anyway (it gets killed)
#   -y, --yes             never ask (password defaults to "admin" for a new slot)
#
# The backup terminal (ADM-09): a terminal-only server on port 8181 that slot installs never touch -
#   --backup [...]        install it instead of a slot; see: install.sh --backup --help
#
# Battery monitor (BAT-01..04): an INA219 on the header's I2C as a standard Linux battery -
#   --battery [...]       set it up or change it (e.g. --capacity 3000 for another pack, live)
#                         instead of a slot; see: install.sh --battery --help
#
# The board's fan (FAN-01/02): the hottest component (SoC, Wi-Fi, NVMe) sets its speed, 0 % at 55 C, linear to 100 % at 90 C. A slot
# install sets it up where the board has a fan header; by hand, or with other temperatures -
#   --fan [...]           e.g. --fan --on 50 --full 80, --fan --check; see: install.sh --fan --help
#
# The power button (PWR-01/02): press = sleep, hold = shut down, without the desktop's question -
#   --power-button [...]  set it up instead of a slot; see: install.sh --power-button --help
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for a in "$@"; do
    if [ "$a" = --backup ]; then
        [ -x "$SRC/scripts/install_backup.sh" ] || { echo "error: run install.sh --backup from an Arstro Remote checkout" >&2; exit 1; }
        exec "$SRC/scripts/install_backup.sh" --from-install-sh "$@"
    fi
done
CODE="$SRC"                                   # the installed copy lives in <slot>/bin/
[ -d "$CODE/arstro_remote" ] || [ ! -d "$SRC/../arstro_remote" ] || CODE="$(cd "$SRC/.." && pwd)"
for a in "$@"; do
    if [ "$a" = --battery ]; then
        [ -d "$SRC/drivers/ina219_battery" ] || { echo "error: run install.sh --battery from an Arstro Remote checkout" >&2; exit 1; }
        ARSTRO_CODE="$CODE" exec "$SRC/scripts/setup_battery.sh" --from-install-sh "$@"
    fi
done
for a in "$@"; do
    if [ "$a" = --fan ]; then
        exec bash "$SRC/scripts/setup_fan.sh" --from-install-sh "$@"
    fi
done
for a in "$@"; do
    if [ "$a" = --power-button ]; then
        exec bash "$SRC/scripts/setup_powerkey.sh" --from-install-sh "$@"
    fi
done
SLOT=a PORT="" PASSWORD="" MODULES="all" BT="" BOOT="" ACTIVATE=0
RELAY_URL="" RELAY_TOKEN="" RELAY_NAME="" RELAY_KEY=""
DEPS=1 PERMS=1 START=1 UNINSTALL=0 PURGE=0 YES=0 FORCE_OWN=0 GPU=1 AUTOLOGIN=0 REBOOT_NEEDED=0

usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"; exit "${1:-0}"; }
while [ $# -gt 0 ]; do
    case "$1" in
        --slot) SLOT="$2"; shift 2 ;;
        --port) PORT="$2"; shift 2 ;;
        --password) PASSWORD="$2"; shift 2 ;;
        --modules) MODULES="$2"; shift 2 ;;
        --relay) RELAY_URL="$2"; shift 2 ;;
        --relay-token) RELAY_TOKEN="$2"; shift 2 ;;
        --relay-name) RELAY_NAME="$2"; shift 2 ;;
        --bluetooth) BT="$2"; shift 2 ;;
        --boot) BOOT="$2"; shift 2 ;;
        --activate) ACTIVATE=1; shift ;;
        --no-deps) DEPS=0; shift ;;
        --no-gpu) GPU=0; shift ;;
        --autologin) AUTOLOGIN=1; shift ;;
        --no-perms) PERMS=0; shift ;;
        --no-start) START=0; shift ;;
        --uninstall) UNINSTALL=1; shift ;;
        --purge) PURGE=1; shift ;;
        -y|--yes) YES=1; shift ;;
        --force-own-session) FORCE_OWN=1; shift ;;
        -h|--help) usage 0 ;;
        *) echo "unknown option $1" >&2; usage 2 ;;
    esac
done

say()  { printf '\033[1m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33mWARNING: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[31merror: %s\033[0m\n' "$*" >&2; exit 1; }

[ "$(id -u)" != 0 ] || die "run this as the user the server runs as (the desktop user), not root"
[[ "$SLOT" =~ ^[a-z]$ ]] || die "--slot must be one letter (a, b, ...)"
SLOT_UP=$(echo "$SLOT" | tr a-z A-Z)
IDX=$(( $(printf '%d' "'$SLOT") - 97 ))
PORT="${PORT:-$((8080 + IDX))}"
[[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || die "bad --port"
BACKUP_PORT=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("port", ""))' \
              "${XDG_CONFIG_HOME:-$HOME/.config}/arstro-backup/config.json" 2>/dev/null || true)
[ "$PORT" != "$BACKUP_PORT" ] || die "port $PORT is the backup terminal's (ADM-09) - give the slot another (--port)"
[ -n "$BT" ] || { [ "$SLOT" = a ] && BT=on || BT=off; }
[[ "$BT" =~ ^(on|off)$ ]] || die "--bluetooth on|off"

NAME="arstro-remote-$SLOT"
DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}"
RUN_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
APP_DIR="$DATA_HOME/$NAME"
CFG_DIR="$CONFIG_HOME/$NAME"
LOG_DIR="$STATE_HOME/$NAME"
BIN_DIR="$HOME/.local/bin"
AUTOSTART="$CONFIG_HOME/autostart/$NAME.desktop"
UNIT="$CONFIG_HOME/systemd/user/$NAME.service"
LEGACY_CFG="$CONFIG_HOME/arstro-remote"
ACTIVE_FILE="$CONFIG_HOME/arstro-remote-active"

ALL_MODULES="monitor system camera connection terminal screen io files apps relay"
if [ "$MODULES" = all ]; then MOD_LIST="$ALL_MODULES"; MOD_JSON=null
else
    MOD_LIST=$(echo "$MODULES" | tr ',' ' ')
    for m in $MOD_LIST; do [[ " $ALL_MODULES " == *" $m "* ]] || die "unknown module $m (have: $ALL_MODULES)"; done
    MOD_JSON="[$(for m in $MOD_LIST; do printf '"%s",' "$m"; done | sed 's/,$//')]"
fi
has_mod() { [[ " $MOD_LIST " == *" $1 "* ]]; }
if [ -n "$RELAY_URL$RELAY_TOKEN$RELAY_NAME" ]; then
    [ -n "$RELAY_URL" ] && [ -n "$RELAY_TOKEN" ] || die "--relay URL and --relay-token T go together"
    [[ "$RELAY_URL" =~ ^https?://[^/?#@]+ ]] || die "--relay needs an http(s)://host/... URL"
    has_mod relay || warn "--relay given but the relay module is not in --modules: it stays unused"
fi

launcher_pid() {  # pid of this slot's running launcher, or nothing
    local f="$RUN_DIR/$NAME-launcher.lock" pid
    [ -f "$f" ] || return 0
    if flock -n "$f" true 2>/dev/null; then return 0; fi     # lock free: not running
    pid=$(head -c 20 "$f" | tr -dc 0-9)
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && echo "$pid"
    return 0
}
daemon_pid() {
    local f="$RUN_DIR/$NAME.lock" pid
    [ -f "$f" ] || return 0
    if flock -n "$f" true 2>/dev/null; then return 0; fi
    pid=$(head -c 20 "$f" | tr -dc 0-9)
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && echo "$pid"
    return 0
}
stop_slot() {
    if [ -f "$UNIT" ] && command -v systemctl >/dev/null; then systemctl --user stop "$NAME.service" 2>/dev/null || true; fi
    local lp; lp=$(launcher_pid)
    [ -n "$lp" ] && kill "$lp" 2>/dev/null || true
    local dp; dp=$(daemon_pid)
    [ -n "$dp" ] && kill "$dp" 2>/dev/null || true
    for _ in $(seq 1 30); do [ -z "$(daemon_pid)" ] && break; sleep 0.5; done
}

# ------------------------------------------------------------------ rule zero (ADM-08)
# A shell in a slot's web terminal is that slot's child: reinstalling or restarting that slot
# kills the shell running this script (and whatever started it). Refuse, and name the idle slot.
HOST_SLOT=$(PYTHONPATH="$CODE" python3 -c "import os; from arstro_remote import slots; print(slots.current($$) or '-')" 2>/dev/null || echo -)
# (--no-start only swaps files; the running daemon keeps its code until it restarts, so that is safe)
if { [ "$HOST_SLOT" = "$SLOT" ] || { [ "$HOST_SLOT" = legacy ] && [ "$SLOT" = a ]; }; } &&
   { [ "$START" = 1 ] || [ "$UNINSTALL" = 1 ]; }; then
    IDLE=$(PYTHONPATH="$CODE" python3 -c "from arstro_remote import slots; print(slots.idle($$) or '-')" 2>/dev/null)
    if [ "$FORCE_OWN" = 1 ]; then
        warn "this shell runs inside slot $HOST_SLOT - it will be killed by this install (--force-own-session)"
    else
        die "this shell runs inside slot $HOST_SLOT: installing slot $SLOT_UP would kill it. Deploy into the idle slot (--slot ${IDLE:-?}), or pass --force-own-session"
    fi
fi

# ------------------------------------------------------------------ uninstall
if [ "$UNINSTALL" = 1 ]; then
    say "Removing slot $SLOT_UP"
    stop_slot
    [ -f "$UNIT" ] && { systemctl --user disable "$NAME.service" 2>/dev/null || true; rm -f "$UNIT"; }
    rm -f "$AUTOSTART" "$BIN_DIR/$NAME"
    rm -rf "$APP_DIR"
    [ "$PURGE" = 1 ] && rm -rf "$CFG_DIR" "$LOG_DIR"
    if [ -L "$BIN_DIR/arstro-remote" ] && [ "$(readlink "$BIN_DIR/arstro-remote")" = "$NAME" ]; then rm -f "$BIN_DIR/arstro-remote"; fi
    echo "Slot $SLOT_UP removed$([ "$PURGE" = 1 ] || echo " (config and logs kept in $CFG_DIR, $LOG_DIR)")."
    exit 0
fi

command -v python3 >/dev/null || die "python3 is required"
python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))' || die "python3 >= 3.9 is required"

# ------------------------------------------------------------------ boot mode
if [ -z "$BOOT" ]; then
    if ls /usr/share/xsessions/*.desktop >/dev/null 2>&1 || [ -n "${DISPLAY:-}" ]; then BOOT=desktop; else BOOT=systemd; fi
fi
[[ "$BOOT" =~ ^(desktop|systemd|none)$ ]] || die "--boot desktop|systemd|none"

SUDO_OK=""
need_sudo() {   # ask once
    [ -n "$SUDO_OK" ] && return 0
    if sudo -n true 2>/dev/null; then SUDO_OK=1; return 0; fi
    if [ "$YES" = 1 ] && ! [ -t 0 ]; then return 1; fi
    echo "   (sudo is needed for: $1)"
    sudo -v && SUDO_OK=1
}

# ------------------------------------------------------------------ 1. packages
if [ "$DEPS" = 1 ]; then
    say "Checking packages for: $MOD_LIST"
    missing=$(bash "$SRC/scripts/install_deps.sh" --from-install-sh --check $MOD_LIST)
    if [ -n "$missing" ]; then
        echo "   missing: $missing"
        if need_sudo "installing packages"; then
            sudo bash "$SRC/scripts/install_deps.sh" --from-install-sh $MOD_LIST || die "required packages could not be installed"
        else
            warn "cannot use sudo - install them yourself: sudo apt install $missing"
        fi
    fi
fi
python3 -c 'import dbus, psutil; from gi.repository import GLib' 2>/dev/null ||
    die "python3-dbus, python3-psutil and python3-gi are required (run without --no-deps)"

# ------------------------------------------------------------------ 2. device permissions
if [ "$PERMS" = 1 ] && has_mod io; then
    say "IO device permissions (GPIO, I2C, SPI, serial, PWM, LEDs)"
    want=$(grep -o 'arstro-io-rules v[0-9]*' "$SRC/scripts/setup_io_perms.sh" | head -1)
    if ! grep -qs "$want" /etc/udev/rules.d/70-arstro-io.rules || ! getent group gpio | grep -qw "$(id -un)"; then
        if need_sudo "udev rules and groups for the IO devices"; then
            sudo bash "$SRC/scripts/setup_io_perms.sh" --from-install-sh "$(id -un)" $([ "$BOOT" = systemd ] && echo --headless) ||
                warn "device permissions could not be set up"
        else
            warn "no sudo - IO Control stays read-only (run install.sh again where sudo works)"
        fi
    else
        echo "   already set up"
    fi
elif [ "$PERMS" = 1 ] && [ "$BOOT" = systemd ]; then
    need_sudo "polkit rule for NetworkManager" && sudo bash "$SRC/scripts/setup_io_perms.sh" --from-install-sh "$(id -un)" --headless || true
fi
# Bluetooth (the app's link) and NetworkManager: the groups and a running bluetoothd
if [ "$PERMS" = 1 ]; then
    add=""
    for g in bluetooth netdev; do
        getent group "$g" >/dev/null && ! id -nG "$(id -un)" | tr ' ' '\n' | grep -qx "$g" && add="$add${add:+,}$g"
    done
    if [ -n "$add" ]; then
        say "Adding $(id -un) to the groups: $add"
        if need_sudo "the groups $add"; then
            sudo usermod -aG "$add" "$(id -un)" && REBOOT_NEEDED=1 || warn "could not add the groups $add"
        else
            warn "no sudo - $(id -un) is not in the groups $add"
        fi
    fi
    if has_mod connection || [ "$BT" = on ]; then
        if command -v systemctl >/dev/null && systemctl list-unit-files bluetooth.service >/dev/null 2>&1 &&
           [ "$(systemctl is-active bluetooth 2>/dev/null)" != active ]; then
            say "Starting the Bluetooth service"
            need_sudo "the Bluetooth service" && sudo systemctl enable --now bluetooth || warn "bluetooth.service could not be started"
        fi
    fi
fi
# the hotspot (WIFI-08) cannot hand out addresses while a dnsmasq service holds port 53 on every address
if [ "$PERMS" = 1 ] && has_mod connection && ! bash "$SRC/scripts/setup_hotspot_dns.sh" --from-install-sh --check; then
    say "Hotspot: the dnsmasq service leaves the Wi-Fi to NetworkManager"
    if need_sudo "the hotspot next to the dnsmasq service"; then
        sudo bash "$SRC/scripts/setup_hotspot_dns.sh" --from-install-sh | sed 's/^/   /' || warn "the hotspot will not start (run install.sh again)"
    else
        warn "no sudo - the hotspot will not start until install.sh runs with sudo"
    fi
fi

# the board's fan: the hottest component sets its speed, not only the SoC (FAN-01)
if [ "$PERMS" = 1 ] && bash "$SRC/scripts/setup_fan.sh" --from-install-sh --needed; then
    say "Fan: follows the hottest component (SoC, Wi-Fi, NVMe)"
    if need_sudo "the fan service"; then
        bash "$SRC/scripts/setup_fan.sh" --from-install-sh || warn "the fan service could not be set up"
    else
        warn "no sudo - the fan follows only the SoC until you run: ./install.sh --fan"
    fi
fi

# camera: the HDMI RX port (Orange Pi images: device-tree overlay + CMA, then a reboot)
if [ "$PERMS" = 1 ] && has_mod camera && ! bash "$SRC/scripts/setup_hdmirx.sh" --from-install-sh --check; then
    say "Camera: the HDMI RX port (device-tree overlay, CMA)"
    if need_sudo "the HDMI RX overlay in /boot"; then
        sudo bash "$SRC/scripts/setup_hdmirx.sh" --from-install-sh | sed 's/^/   /' && REBOOT_NEEDED=1 ||
            warn "the HDMI RX port could not be enabled"
    else
        warn "no sudo - the HDMI RX port stays off"
    fi
fi
# camera: GPU FFV1 + FFmpeg 9 (MagicYUV lanes) on RK3588 boards - user files only, no sudo
if [ "$DEPS" = 1 ] && [ "$GPU" = 1 ] && has_mod camera && [ "$(uname -m)" = aarch64 ] &&
   tr '\0' '\n' </proc/device-tree/compatible 2>/dev/null | grep -q '^rockchip,rk3588' &&
   ! bash "$SRC/scripts/setup_gpu.sh" --from-install-sh --check; then
    say "Camera: GPU encoder and FFmpeg 9 (download ~185 MB; skip with --no-gpu)"
    bash "$SRC/scripts/setup_gpu.sh" --from-install-sh 2>&1 | sed 's/^/   /' ||
        warn "GPU encoding is not available - the recorder uses the CPU"
fi
# desktop auto-login (LightDM): the server starts with the session, nobody needs to log in
if [ "$AUTOLOGIN" = 1 ]; then
    me=$(id -un)
    if grep -rhs '^autologin-user=' /etc/lightdm/lightdm.conf /etc/lightdm/lightdm.conf.d /usr/share/lightdm/lightdm.conf.d |
       cut -d= -f2 | grep -qx "$me"; then
        echo "   auto-login for $me is on already"
    elif [ ! -d /etc/lightdm ]; then
        warn "--autologin works with LightDM only - turn on auto-login for $me in your display manager"
    elif need_sudo "desktop auto-login"; then
        say "Desktop auto-login for $me (from the next boot)"
        printf '[Seat:*]\nautologin-user=%s\nautologin-user-timeout=0\n' "$me" |
            sudo sh -c 'mkdir -p /etc/lightdm/lightdm.conf.d && cat > /etc/lightdm/lightdm.conf.d/60-arstro-autologin.conf' &&
            REBOOT_NEEDED=1 || warn "auto-login could not be set"
    else
        warn "no sudo - auto-login stays off"
    fi
fi

# ------------------------------------------------------------------ 3. code
say "Installing slot $SLOT_UP into $APP_DIR"
mkdir -p "$DATA_HOME" "$BIN_DIR" "$CFG_DIR" "$LOG_DIR"
rm -rf "$APP_DIR.new"
mkdir -p "$APP_DIR.new/bin"
cp -r "$CODE/arstro_remote" "$APP_DIR.new/"
find "$APP_DIR.new" -name '__pycache__' -prune -exec rm -rf {} +
install -m 755 "$SRC/scripts/arstro-remote-launcher" "$APP_DIR.new/bin/arstro-remote-launcher"
install -m 755 "$SRC/install.sh" "$APP_DIR.new/bin/install.sh"
mkdir -p "$APP_DIR.new/bin/scripts"
install -m 755 "$SRC/scripts/install_deps.sh" "$SRC/scripts/setup_io_perms.sh" "$SRC/scripts/setup_hotspot_dns.sh" \
    "$SRC/scripts/setup_hdmirx.sh" "$SRC/scripts/setup_gpu.sh" "$SRC/scripts/install_backup.sh" \
    "$SRC/scripts/setup_fan.sh" "$SRC/scripts/arstro-fan" \
    "$SRC/scripts/setup_powerkey.sh" "$SRC/scripts/arstro-powerkey" \
    "$SRC/scripts/arstro-remote-launcher" "$APP_DIR.new/bin/scripts/"
python3 - "$APP_DIR.new" <<'EOF'
import compileall, sys
compileall.compile_dir(sys.argv[1] + "/arstro_remote", quiet=1)
EOF
rm -rf "$APP_DIR.old"
[ -d "$APP_DIR" ] && mv "$APP_DIR" "$APP_DIR.old"
mv "$APP_DIR.new" "$APP_DIR"
rm -rf "$APP_DIR.old"
cat >"$BIN_DIR/$NAME" <<EOF
#!/bin/sh
# Arstro Remote CLI for slot $SLOT_UP (install.sh)
export ARSTRO_SLOT=$SLOT
export PYTHONPATH="$APP_DIR\${PYTHONPATH:+:\$PYTHONPATH}"
exec python3 -m arstro_remote "\$@"
EOF
chmod 755 "$BIN_DIR/$NAME"
# the newest Android app in the checkout's release/ is offered at http://<machine>:<port>/app.apk (SET-04)
apk=$(ls -t "$SRC"/../release/arstro-remote-v*.apk 2>/dev/null | head -1 || true)
if [ -n "$apk" ]; then
    d="$DATA_HOME/arstro-remote/app"
    mkdir -p "$d"
    cp -f "$apk" "$d/arstro-remote.apk.part" && mv -f "$d/arstro-remote.apk.part" "$d/arstro-remote.apk"
    basename "$apk" .apk | sed 's/^arstro-remote-v//' >"$d/version"
    echo "   app $(cat "$d/version") offered at /app.apk"
fi
# `arstro-remote` = the active slot; a first install makes itself active
if [ ! -e "$BIN_DIR/arstro-remote" ] && [ ! -e "$ACTIVE_FILE" ]; then
    ACTIVATE=1
fi

# ------------------------------------------------------------------ 4. config
NEW_SLOT=0
[ -f "$CFG_DIR/config.json" ] || NEW_SLOT=1
if [ "$NEW_SLOT" = 1 ]; then
    # seed a new slot from another installed one (or an old unslotted install): same
    # recorder / screen settings and the same web password
    for d in "$CONFIG_HOME"/arstro-remote-[a-z] "$LEGACY_CFG"; do
        [ -d "$d" ] && [ "$d" != "$CFG_DIR" ] || continue
        for f in recorder.json screen.json web_token web_open; do
            [ -f "$d/$f" ] && [ ! -f "$CFG_DIR/$f" ] && cp -p "$d/$f" "$CFG_DIR/$f"
        done
        echo "   settings and password copied from $d"
        break
    done
fi
python3 - "$CFG_DIR/config.json" "$PORT" "$BT" "$MOD_JSON" "$((22 + IDX))" "$NEW_SLOT" <<'EOF'
import json, os, sys
path, port, bt, mods, channel, new = sys.argv[1:7]
try:
    with open(path) as f:
        cfg = json.load(f)
except (OSError, ValueError):
    cfg = {"alias": "Arstro-{hostname}", "pairing": "window", "pair_window_sec": 600}
cfg["web_port"] = int(port)
cfg["bluetooth_enabled"] = bt == "on"
cfg["modules"] = json.loads(mods)
if new == "1" or "channel" not in cfg:
    cfg["channel"] = int(channel)
tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
os.replace(tmp, path)
EOF
echo "   $CFG_DIR/config.json: port $PORT, bluetooth $BT, modules ${MODULES}"

# password (SEC-03): asked for a new slot, default "admin"
TOKEN="$CFG_DIR/web_token"
if [ -z "$PASSWORD" ] && [ ! -s "$TOKEN" ]; then
    if [ "$YES" = 0 ] && [ -t 0 ]; then
        read -r -s -p "   Web / remote-CLI password for slot $SLOT_UP (Enter = admin): " PASSWORD; echo
        if [ -n "$PASSWORD" ]; then
            read -r -s -p "   Again: " again; echo
            [ "$again" = "$PASSWORD" ] || die "the passwords differ"
        fi
    fi
    PASSWORD="${PASSWORD:-admin}"
    [ "$PASSWORD" = admin ] && warn "the web password is 'admin' - change it (System › Web access, or: $NAME web --set-password)"
fi
if [ -n "$PASSWORD" ]; then
    [ ${#PASSWORD} -ge 5 ] || die "the password needs at least 5 characters"
    (umask 077; printf '%s\n' "$PASSWORD" >"$TOKEN.tmp" && mv -f "$TOKEN.tmp" "$TOKEN")
    echo "   web password set"
fi

# Internet access (RLY-02, RLY-08): relay.json (0600, on) and the slot's identity + access key
if [ -n "$RELAY_URL" ]; then
    RELAY_URL="$RELAY_URL" RELAY_TOKEN="$RELAY_TOKEN" RELAY_NAME="$RELAY_NAME" \
    python3 - "$CFG_DIR/relay.json" <<'PYEOF' || die "could not write the Internet access settings"
import json, os, sys
path = sys.argv[1]
try:
    with open(path) as f:
        cfg = json.load(f)
except (OSError, ValueError):
    cfg = {}
cfg.update(url=os.environ["RELAY_URL"].rstrip("/"), token=os.environ["RELAY_TOKEN"], enabled=True)
cfg.setdefault("ports", None)
if os.environ.get("RELAY_NAME"):
    cfg["name"] = os.environ["RELAY_NAME"]
cfg.setdefault("name", None)
tmp = path + ".tmp"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
os.chmod(tmp, 0o600)
os.replace(tmp, path)
PYEOF
    RELAY_KEY=$(ARSTRO_SLOT=$SLOT XDG_CONFIG_HOME="$CONFIG_HOME" PYTHONPATH="$APP_DIR" \
                python3 -m arstro_remote.relay.service key) || die "could not make the access key"
    echo "   Internet access on: ${RELAY_URL%/}"
fi

# --activate: this slot gets the default command and the Bluetooth link
if [ "$ACTIVATE" = 1 ]; then
    echo "$SLOT" >"$ACTIVE_FILE"
    ln -sfn "$NAME" "$BIN_DIR/arstro-remote"
    for d in "$CONFIG_HOME"/arstro-remote-[a-z]; do
        [ "$d" != "$CFG_DIR" ] && [ -f "$d/config.json" ] || continue
        python3 - "$d/config.json" <<'EOF'
import json, sys
p = sys.argv[1]
c = json.load(open(p)); c["bluetooth_enabled"] = False
json.dump(c, open(p, "w"), indent=2)
EOF
        echo "   Bluetooth link removed from ${d##*-} (restart that slot to apply)"
    done
    python3 - "$CFG_DIR/config.json" <<'EOF'
import json, sys
p = sys.argv[1]
c = json.load(open(p)); c["bluetooth_enabled"] = True
json.dump(c, open(p, "w"), indent=2)
EOF
fi

# ------------------------------------------------------------------ 5. start at boot
LAUNCH="$APP_DIR/bin/arstro-remote-launcher"
case "$BOOT" in
    desktop)
        mkdir -p "$(dirname "$AUTOSTART")"
        cat >"$AUTOSTART" <<EOF
[Desktop Entry]
Type=Application
Name=Arstro Remote $SLOT_UP
Comment=Arstro Remote server, slot $SLOT_UP (port $PORT)
Exec=env ARSTRO_SLOT=$SLOT $LAUNCH
Terminal=false
Hidden=false
X-GNOME-Autostart-enabled=true
EOF
        [ -f "$UNIT" ] && { systemctl --user disable --now "$NAME.service" 2>/dev/null || true; rm -f "$UNIT"; }
        echo "   starts with the desktop session: $AUTOSTART" ;;
    systemd)
        mkdir -p "$(dirname "$UNIT")"
        cat >"$UNIT" <<EOF
[Unit]
Description=Arstro Remote server, slot $SLOT_UP (port $PORT)
After=network-online.target

[Service]
Environment=ARSTRO_SLOT=$SLOT
ExecStart=$LAUNCH
Restart=always
RestartSec=3

[Install]
WantedBy=default.target
EOF
        rm -f "$AUTOSTART"
        systemctl --user daemon-reload
        systemctl --user enable "$NAME.service" >/dev/null
        echo "   systemd user service: $UNIT" ;;
    none)
        rm -f "$AUTOSTART"
        [ -f "$UNIT" ] && { systemctl --user disable "$NAME.service" 2>/dev/null || true; rm -f "$UNIT"; }
        echo "   not started at boot (--boot none)" ;;
esac

# an old, unslotted install (arstro-remote.desktop) that runs on the same port is replaced
LEGACY_AUTOSTART="$CONFIG_HOME/autostart/arstro-remote.desktop"
if [ -f "$LEGACY_AUTOSTART" ] && python3 -c "import json,sys; sys.exit(json.load(open('$LEGACY_CFG/config.json')).get('web_port', 8080) != $PORT)" 2>/dev/null; then
    say "Replacing the old unslotted install (same port $PORT)"
    mv -f "$LEGACY_AUTOSTART" "$LEGACY_AUTOSTART.replaced-by-$NAME"
    pkill -u "$(id -u)" -f '^/bin/bash .*/\.local/bin/arstro-remote-launcher' 2>/dev/null || true
    legacy_pid=$(head -c 20 "$RUN_DIR/arstro-remote.lock" 2>/dev/null | tr -dc 0-9)
    [ -n "$legacy_pid" ] && kill "$legacy_pid" 2>/dev/null || true
    sleep 2
fi

# ------------------------------------------------------------------ 6. (re)start
if [ "$START" = 1 ]; then
    if [ "$BOOT" = systemd ]; then
        say "Restarting $NAME.service"
        systemctl --user restart "$NAME.service"
    elif [ -n "$(launcher_pid)" ]; then
        say "Restarting the slot $SLOT_UP daemon (its launcher starts the new code)"
        dp=$(daemon_pid)
        if [ -n "$dp" ]; then
            kill "$dp" 2>/dev/null || true
            for _ in $(seq 1 60); do kill -0 "$dp" 2>/dev/null || break; sleep 0.5; done   # graceful stop
        fi
    elif [ "$BOOT" = desktop ] && { [ -n "${DISPLAY:-}" ] || [ -S /tmp/.X11-unix/X0 ]; } && [ -z "${SSH_CONNECTION:-}" ]; then
        say "Starting slot $SLOT_UP in this desktop session"
        ARSTRO_SLOT=$SLOT setsid "$LAUNCH" >/dev/null 2>&1 </dev/null &
    elif [ "$BOOT" = desktop ]; then
        say "Installed. Slot $SLOT_UP starts with the desktop session (reboot, or log out and in)."
        echo "   (started from SSH it would lack the session's rights for Wi-Fi control)"
        START=0
    else
        START=0
    fi
fi

if [ "$START" = 1 ]; then
    for _ in $(seq 1 120); do
        curl -fsS "http://127.0.0.1:$PORT/api/ping" >/dev/null 2>&1 && break
        sleep 0.5
    done
    if curl -fsS "http://127.0.0.1:$PORT/api/ping" >/dev/null 2>&1; then
        say "Slot $SLOT_UP is running"
        for a in $(hostname -I 2>/dev/null); do [[ "$a" == *:* ]] || echo "   http://$a:$PORT/"; done
    else
        warn "slot $SLOT_UP did not answer on port $PORT yet - see $LOG_DIR/launcher.log and arstro-remote.log"
    fi
fi
if [ -n "$RELAY_KEY" ]; then
    echo
    echo "Internet access key (give it only to people who may use this machine): $RELAY_KEY"
    echo "   (show it again: $NAME relay key · replace it: $NAME relay rotate --yes)"
    echo
fi
[ "$REBOOT_NEEDED" = 0 ] || warn "reboot the machine to finish (new groups, auto-login or the HDMI RX port count from the next boot)"
echo "Done. CLI: $NAME status · logs: $NAME log -f · remove: $APP_DIR/bin/install.sh --slot $SLOT --uninstall"
