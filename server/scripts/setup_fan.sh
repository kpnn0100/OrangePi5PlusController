#!/usr/bin/env bash
# The board's fan (FAN-01, FAN-02): one fan cools everything, so the hottest component - SoC,
# Wi-Fi, NVMe, ... - sets its speed: slow from 60 C, evenly faster to full speed at 90 C. A systemd service (arstro-fan) drives the board's
# own fan header through the kernel's pwm-fan.
#
#   ./install.sh --fan              set it up (slow from 60 C, full at 90 C, off again at 55 C)
#   ./install.sh --fan --on 55      start at another temperature, at once; it is remembered
#   ./install.sh --fan --full 80    full speed at another temperature; remembered too
#   ./install.sh --fan --check      show the service, the temperatures and the fan
#   ./install.sh --fan --remove     take it out (the kernel's SoC-only control is left)
set -euo pipefail
# Part of install.sh (SET-08): it refuses to run on its own - set the machine up with ./install.sh.
[ "${1:-}" = --from-install-sh ] && shift || { echo "$(basename "$0") is part of the installer - run ./install.sh --fan instead (./install.sh --fan --help)" >&2; exit 2; }

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN=/usr/local/lib/arstro/arstro-fan
UNIT=/etc/systemd/system/arstro-fan.service
die() { printf '\033[31merror: %s\033[0m\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"; exit "${1:-0}"; }

ON=$(grep -oP '^ExecStart=.*--on \K[0-9]+' "$UNIT" 2>/dev/null || echo 60)
FULL=$(grep -oP '^ExecStart=.*--full \K[0-9]+' "$UNIT" 2>/dev/null || echo 90)
ACTION=install
while [ $# -gt 0 ]; do
    case "$1" in
        --fan|-y|--yes) shift ;;
        --on) ON="${2:-}"; shift; [ $# = 0 ] || shift ;;
        --full) FULL="${2:-}"; shift; [ $# = 0 ] || shift ;;
        --check) ACTION=check; shift ;;
        --needed) ACTION=needed; shift ;;     # for install.sh: a fan here that is not set up yet?
        --remove) ACTION=remove; shift ;;
        -h|--help) usage 0 ;;
        *) echo "unknown option: $1" >&2; usage 1 ;;
    esac
done
[[ "$ON" =~ ^[0-9]+$ ]] && [ "$ON" -ge 40 ] && [ "$ON" -le 80 ] || die "--on takes 40 to 80 (degrees C)"
[[ "$FULL" =~ ^[0-9]+$ ]] && [ "$FULL" -gt "$ON" ] && [ "$FULL" -le 95 ] || die "--full takes a temperature above --on ($ON), up to 95 (degrees C)"
have_fan() { grep -qsx pwmfan /sys/class/hwmon/hwmon*/name; }

case "$ACTION" in
    needed)
        have_fan && ! { cmp -s "$SRC/arstro-fan" "$BIN" && systemctl is-active -q arstro-fan; }
        exit ;;
    check)
        state=$(systemctl is-active arstro-fan 2>/dev/null || true)
        echo "   service: ${state:-not installed}, slow from $ON C, full speed at $FULL C"
        python3 "$SRC/arstro-fan" --once | sed 's/^/   /'
        [ "$state" = active ]; exit ;;
    remove)
        sudo systemctl disable --now arstro-fan.service 2>/dev/null || true
        sudo rm -f "$UNIT" "$BIN"
        sudo systemctl daemon-reload
        echo "   removed - the kernel drives the fan again, from the SoC's temperature only (from its next step on)"
        exit 0 ;;
esac

have_fan || die "Linux shows no pwm-fan on this machine (a fan header in the device tree)"
sudo -v || die "sudo is needed for the fan service"
sudo install -D -m 755 "$SRC/arstro-fan" "$BIN"
sudo tee "$UNIT" >/dev/null <<UNITEOF
[Unit]
Description=Fan for the whole board, as fast as the hottest component needs (Arstro Remote)

[Service]
ExecStart=/usr/bin/python3 $BIN --on $ON --full $FULL
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
UNITEOF
sudo systemctl daemon-reload
sudo systemctl enable arstro-fan.service 2>/dev/null
sudo systemctl restart arstro-fan.service
sleep 1
systemctl is-active -q arstro-fan || die "the fan service did not start: journalctl -u arstro-fan"
echo "   the hottest component sets the fan: slow from $ON C, full speed at $FULL C, off again at $((ON - 5)) C"
