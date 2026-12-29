#!/usr/bin/env bash
# Battery monitor (BAT-01..04): an INA219 current/voltage monitor on the header's I2C becomes a
# standard Linux battery (/sys/class/power_supply/BAT0 + AC0), so the desktop's battery icon,
# UPower and the Arstro Monitor show its percentage, power and time left.
#
#   ./install.sh --battery [options]       first setup: driver, settings, overlay (then reboot)
#   ./install.sh --battery --capacity 3000 another pack: changes the setting live, no reboot
#   ./install.sh --battery --check         show what is set up and the battery's reading
#   ./install.sh --battery --remove        take it all out again (then reboot)
#
# Wiring: battery+ -> INA219 VIN+, VIN- -> the load (and the charger's output), battery- -> GND,
# INA219 VCC -> 3.3 V (NOT 5 V: its SDA/SCL pull-ups go to VCC), SDA/SCL -> the header's I2C
# (Orange Pi 5 Plus: pin 3 SDA, pin 5 SCL - I2C2 M0).
#
# Options (each one is remembered; give only what changes):
#   --capacity MAH     pack capacity in mAh (cells in series: one cell's mAh); 0 = unknown -
#                      the percentage then comes from the voltage only and there is no time left
#   --cells N          cells in series (default 4)
#   --reverse on|off   the shunt is wired the other way round (discharging reads negative)
#   --shunt UOHM       shunt resistor in micro-ohms (default 100000 = the usual R100, 0.1 ohm)
#   --addr 0xNN        the INA219's I2C address (default 0x40)
#   --bus L --pinctrl L  device-tree labels of the I2C controller and its pins (default: from the
#                      board module, e.g. i2c2 / i2c2m0_xfer on the Orange Pi 5 Plus)
set -euo pipefail
# Part of install.sh (SET-08): it refuses to run on its own - set the machine up with ./install.sh.
[ "${1:-}" = --from-install-sh ] && shift || { echo "$(basename "$0") is part of the installer - run ./install.sh --battery instead (./install.sh --battery --help)" >&2; exit 2; }

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DRV="$SRC/drivers/ina219_battery"
CODE="${ARSTRO_CODE:-$SRC}"
CONF=${ARSTRO_BATTERY_CONF:-/etc/modprobe.d/arstro-battery.conf}   # tests point it elsewhere
NAME=arstro-ina219-battery
KVER=$(uname -r)
MODDIR=/lib/modules/$KVER/updates/arstro
PARAMS=/sys/module/ina219_battery/parameters
KEEP=/usr/local/lib/arstro/battery-keep       # keeps the percentage over a reboot (BAT-05)
UNIT=/etc/systemd/system/arstro-battery.service

say() { printf '\033[1m==> %s\033[0m\n' "$*"; }
die() { printf '\033[31merror: %s\033[0m\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"; exit "${1:-0}"; }

# ---------------------------------------------------------------- settings (remembered in $CONF)
conf_get() {  # conf_get KEY DEFAULT - from "options ina219_battery k=v" or "# arstro-battery k=v"
    local v
    v=$(grep -hoE "(^| )$1=[^ ]+" "$CONF" 2>/dev/null | tail -1 | cut -d= -f2) || true
    echo "${v:-$2}"
}
CAPACITY=$(conf_get capacity_mah 0) CELLS=$(conf_get cells 4) REVERSE=$(conf_get reverse 0)
SHUNT=$(conf_get shunt 100000) ADDR=$(conf_get addr 0x40) BUS=$(conf_get bus "") PINCTRL=$(conf_get pinctrl "")
ACTION=install
while [ $# -gt 0 ]; do
    case "$1" in
        --battery) shift ;;
        --capacity) CAPACITY="$2"; shift 2 ;;
        --cells) CELLS="$2"; shift 2 ;;
        --reverse) case "$2" in on|1|yes) REVERSE=1 ;; off|0|no) REVERSE=0 ;; *) die "--reverse on|off" ;; esac; shift 2 ;;
        --shunt) SHUNT="$2"; shift 2 ;;
        --addr) ADDR="$2"; shift 2 ;;
        --bus) BUS="$2"; shift 2 ;;
        --pinctrl) PINCTRL="$2"; shift 2 ;;
        --check) ACTION=check; shift ;;
        --remove) ACTION=remove; shift ;;
        -y|--yes) shift ;;
        -h|--help) usage 0 ;;
        *) echo "unknown option: $1" >&2; usage 1 ;;
    esac
done
[[ "$CAPACITY" =~ ^[0-9]+$ ]] || die "--capacity takes mAh, e.g. --capacity 1300"
[[ "$CELLS" =~ ^[1-9][0-9]?$ ]] || die "--cells takes the number of cells in series, e.g. --cells 4"
[[ "$SHUNT" =~ ^[1-9][0-9]*$ ]] || die "--shunt takes micro-ohms, e.g. --shunt 100000 for 0.1 ohm"
[[ "$ADDR" =~ ^0x[0-9a-fA-F]{2}$ ]] || die "--addr takes a 7-bit address like 0x40"
ADDR_HEX=$(printf '%x' "$ADDR")

ENV=""
for f in /boot/orangepiEnv.txt /boot/armbianEnv.txt; do [ -f "$f" ] && ENV=$f && break; done

reading() {   # what Linux sees now
    local b=/sys/class/power_supply/BAT0
    if [ "$(cat $b/model_name 2>/dev/null)" = "INA219 battery" ]; then
        awk -v s="$(cat $b/status)" -v c="$(cat $b/capacity 2>/dev/null || echo ?)" \
            -v u="$(cat $b/voltage_now 2>/dev/null || echo 0)" -v i="$(cat $b/current_now 2>/dev/null || echo 0)" \
            -v p="$(cat $b/power_now 2>/dev/null || echo 0)" \
            'BEGIN { printf "   battery: %s%%  %s  %.2f V  %+.3f A  %.2f W\n", c, s, u/1e6, i/1e6, p/1e6 }'
        return 0
    fi
    return 1
}

if [ "$ACTION" = check ]; then
    ok=0
    [ -f "$MODDIR/ina219_battery.ko" ] && echo "   driver: installed for $KVER" || { echo "   driver: not installed for $KVER"; ok=1; }
    [ -f "$CONF" ] && echo "   settings: $(grep '^options' "$CONF" | cut -d' ' -f3-)  ($(grep '^# arstro-battery' "$CONF" | cut -d' ' -f3-))" ||
        { echo "   settings: none"; ok=1; }
    if [ -n "$ENV" ] && grep -qE "^user_overlays=.*\b$NAME\b" "$ENV"; then echo "   overlay: $NAME in $ENV"; else echo "   overlay: not enabled"; ok=1; fi
    echo "   percentage kept over reboots: $(systemctl is-active arstro-battery 2>/dev/null || true)"
    reading || { echo "   battery: not in /sys/class/power_supply yet (reboot after the setup?)"; ok=1; }
    exit $ok
fi

sudo -v || die "sudo is needed for the kernel driver and /boot"

if [ "$ACTION" = remove ]; then
    say "Removing the INA219 battery"
    if [ -n "$ENV" ] && grep -q '^user_overlays=' "$ENV"; then
        sudo sed -i -E "/^user_overlays=/{s/\b$NAME\b//; s/  +/ /g; s/= +/=/; s/ +$//}; /^user_overlays=$/d" "$ENV"
    fi
    sudo systemctl disable --now arstro-battery.service 2>/dev/null || true
    sudo rm -f "$KEEP" "$UNIT"
    sudo systemctl daemon-reload
    sudo rm -f "/boot/overlay-user/$NAME.dtbo" "$CONF" "$MODDIR/ina219_battery.ko"
    sudo depmod -a "$KVER"
    sudo modprobe -r ina219_battery 2>/dev/null || true
    echo "   done - reboot to free the I2C pins"
    exit 0
fi

# ---------------------------------------------------------------- 1. where the INA219 sits
if [ -z "$BUS" ] || [ -z "$PINCTRL" ]; then
    read -r BUS PINCTRL PINS < <(python3 - "$CODE" <<'EOF'
import sys
sys.path.insert(0, sys.argv[1])
from arstro_remote.boards import detect
b = detect()
i = getattr(b, "BATTERY_I2C", None) if b else None
print("%s %s %s" % (i["bus"], i["pinctrl"], i["pins"]) if i else "- - -")
EOF
    )
    [ "$BUS" != - ] || die "this board has no default I2C for the battery - give --bus and --pinctrl (device-tree labels of the I2C controller and its pin group)"
    echo "   INA219 on $BUS ($PINS), address $ADDR"
fi
[ -n "$ENV" ] || die "no /boot/orangepiEnv.txt or /boot/armbianEnv.txt - add the overlay $NAME by hand on this image"

# ---------------------------------------------------------------- 2. kernel headers + driver
if [ ! -e "/lib/modules/$KVER/build/Makefile" ]; then
    say "Kernel headers for $KVER"
    img=$(dpkg -S "/boot/vmlinuz-$KVER" 2>/dev/null | cut -d: -f1 || true)
    ver=$([ -n "$img" ] && dpkg-query -W -f '${Version}' "$img" 2>/dev/null || true)
    deb=$(ls /opt/linux-headers-*_"${ver:-none}"_*.deb 2>/dev/null | head -1 || true)
    if [ -n "$deb" ]; then
        sudo dpkg -i "$deb" | sed 's/^/   /'
    else
        sudo apt-get install -y "linux-headers-$KVER" || sudo apt-get install -y "${img/linux-image/linux-headers}" ||
            die "no kernel headers for $KVER - install them and run this again"
    fi
fi
say "Building the battery driver for $KVER"
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
cp "$DRV/ina219_battery.c" "$DRV/ina219_soc.h" "$DRV/Makefile" "$build/"
make -s -C "/lib/modules/$KVER/build" M="$build" modules >"$build/log" 2>&1 || { cat "$build/log" >&2; die "the driver did not build"; }
if ! cmp -s "$build/ina219_battery.ko" "$MODDIR/ina219_battery.ko"; then
    sudo install -D -m 644 "$build/ina219_battery.ko" "$MODDIR/ina219_battery.ko"
    sudo depmod -a "$KVER"
    if lsmod | grep -q '^ina219_battery '; then NEW_DRIVER=1; fi
    echo "   installed $MODDIR/ina219_battery.ko"
else
    echo "   up to date"
fi

# ---------------------------------------------------------------- 3. settings (live + remembered)
say "Battery: $CELLS cells, $([ "$CAPACITY" = 0 ] && echo "capacity unknown" || echo "$CAPACITY mAh"), shunt $SHUNT uohm$([ "$REVERSE" = 1 ] && echo ", reversed")"
printf '# Arstro Remote battery (./install.sh --battery ... changes it)\n# arstro-battery addr=%s shunt=%s bus=%s pinctrl=%s\noptions ina219_battery cells=%s capacity_mah=%s reverse=%s\n' \
    "$ADDR" "$SHUNT" "$BUS" "$PINCTRL" "$CELLS" "$CAPACITY" "$REVERSE" | sudo tee "$CONF" >/dev/null
if [ -d "$PARAMS" ]; then
    if [ -n "${NEW_DRIVER:-}" ]; then
        sudo systemctl stop arstro-battery.service 2>/dev/null || true    # saves the percentage
        sudo modprobe -r ina219_battery && sudo modprobe ina219_battery && echo "   reloaded the new driver"
    else
        for kv in "cells=$CELLS" "capacity_mah=$CAPACITY" "reverse=$([ "$REVERSE" = 1 ] && echo Y || echo N)"; do
            echo "${kv#*=}" | sudo tee "$PARAMS/${kv%%=*}" >/dev/null
        done
        echo "   applied now (no reboot needed)"
    fi
fi

# With a charger on, the voltage does not tell the percentage: it has to survive a reboot (BAT-05)
sudo install -D -m 755 "$SRC/scripts/battery-keep" "$KEEP"
sudo tee "$UNIT" >/dev/null <<EOF
[Unit]
Description=Keep the INA219 battery percentage over a reboot (Arstro Remote)

[Service]
ExecStart=$KEEP
StateDirectory=arstro-battery
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable arstro-battery.service 2>/dev/null
sudo systemctl restart arstro-battery.service

# ---------------------------------------------------------------- 4. device-tree overlay
say "Device-tree overlay $NAME ($BUS)"
cat >"$build/$NAME.dts" <<EOF
/dts-v1/;
/plugin/;

/ {
	fragment@0 {
		target = <&$BUS>;
		__overlay__ {
			status = "okay";
			pinctrl-names = "default";
			pinctrl-0 = <&$PINCTRL>;
			clock-frequency = <100000>;
			#address-cells = <1>;
			#size-cells = <0>;

			battery@$ADDR_HEX {
				compatible = "arstro,ina219-battery";
				reg = <$ADDR>;
				shunt-resistor = <$SHUNT>;
			};
		};
	};
};
EOF
dtc -q -@ -I dts -O dtb -o "$build/$NAME.dtbo" "$build/$NAME.dts" || die "the overlay did not compile"
base=/boot/dtb/$(grep -oP '^fdtfile=\K.*' "$ENV" 2>/dev/null || true)
if command -v fdtoverlay >/dev/null && [ -f "$base" ]; then   # prove it applies before the boot loader tries
    fdtoverlay -i "$base" -o "$build/test.dtb" "$build/$NAME.dtbo" 2>"$build/log" ||
        { cat "$build/log" >&2; die "the overlay does not fit $base (wrong --bus / --pinctrl?)"; }
fi
REBOOT=0
if ! cmp -s "$build/$NAME.dtbo" "/boot/overlay-user/$NAME.dtbo"; then
    sudo install -D -m 644 "$build/$NAME.dtbo" "/boot/overlay-user/$NAME.dtbo"
    REBOOT=1
fi
if ! grep -qE "^user_overlays=.*\b$NAME\b" "$ENV"; then
    sudo cp -n "$ENV" "$ENV.bak-battery"
    if grep -q '^user_overlays=' "$ENV"; then
        sudo sed -i -E "s/^user_overlays=(.*)$/user_overlays=\1 $NAME/; s/^user_overlays= /user_overlays=/" "$ENV"
    else
        echo "user_overlays=$NAME" | sudo tee -a "$ENV" >/dev/null
    fi
    REBOOT=1
fi

if reading && [ "$REBOOT" = 0 ]; then
    echo "   the battery is live: the desktop's battery icon and the Arstro Monitor show it"
else
    printf '\033[33m   reboot to finish: the I2C bus and the battery appear from the next boot\033[0m\n'
fi
