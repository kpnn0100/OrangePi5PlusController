#!/usr/bin/env bash
# The power button (PWR-01, PWR-02): a short press puts the machine to sleep, holding it shuts it
# down - at once, without the desktop's question. Press it again to wake the machine.
#
#   ./install.sh --power-button             set it up (hold 2 seconds to shut down)
#   ./install.sh --power-button --hold 3    another time (1-4 s), at once; it is remembered
#   ./install.sh --power-button --check     show the service and the button
#   ./install.sh --power-button --remove    give the button back to the desktop
set -euo pipefail
# Part of install.sh (SET-08): it refuses to run on its own - set the machine up with ./install.sh.
[ "${1:-}" = --from-install-sh ] && shift || { echo "$(basename "$0") is part of the installer - run ./install.sh --power-button instead (./install.sh --power-button --help)" >&2; exit 2; }

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN=/usr/local/lib/arstro/arstro-powerkey
UNIT=/etc/systemd/system/arstro-powerkey.service
die() { printf '\033[31merror: %s\033[0m\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"; exit "${1:-0}"; }

HOLD=$(grep -oP '^ExecStart=.*--hold \K[0-9]+' "$UNIT" 2>/dev/null || echo 2)
ACTION=install
while [ $# -gt 0 ]; do
    case "$1" in
        --power-button|-y|--yes) shift ;;
        --hold) HOLD="${2:-}"; shift; [ $# = 0 ] || shift ;;
        --check) ACTION=check; shift ;;
        --remove) ACTION=remove; shift ;;
        -h|--help) usage 0 ;;
        *) echo "unknown option: $1" >&2; usage 1 ;;
    esac
done
# the board's power chip cuts the power by itself when the button is held for long
[[ "$HOLD" =~ ^[1-4]$ ]] || die "--hold takes 1 to 4 (seconds)"

case "$ACTION" in
    check)
        state=$(systemctl is-active arstro-powerkey 2>/dev/null || true)
        echo "   service: ${state:-not installed}, press = sleep, hold $HOLD s = shut down"
        python3 "$SRC/arstro-powerkey" --list | sed 's/^/   button: /' || echo "   button: none"
        [ "$state" = active ]; exit ;;
    remove)
        sudo systemctl disable --now arstro-powerkey.service 2>/dev/null || true
        sudo rm -f "$UNIT" "$BIN"
        sudo systemctl daemon-reload
        echo "   removed - the desktop handles the power button again"
        exit 0 ;;
esac

python3 "$SRC/arstro-powerkey" --list >/dev/null || die "Linux shows no power button on this machine"
grep -qw mem /sys/power/state || die "this kernel cannot sleep (no 'mem' in /sys/power/state)"
sudo -v || die "sudo is needed for the power button service"
sudo install -D -m 755 "$SRC/arstro-powerkey" "$BIN"
sudo tee "$UNIT" >/dev/null <<UNITEOF
[Unit]
Description=Power button: press to sleep, hold to shut down (Arstro Remote)

[Service]
ExecStart=/usr/bin/python3 $BIN --hold $HOLD
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
UNITEOF
sudo systemctl daemon-reload
sudo systemctl enable arstro-powerkey.service 2>/dev/null
sudo systemctl restart arstro-powerkey.service
sleep 1
systemctl is-active -q arstro-powerkey || die "the service did not start: journalctl -u arstro-powerkey"
echo "   power button: press = sleep, hold $HOLD s = shut down"
