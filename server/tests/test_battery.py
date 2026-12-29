#!/usr/bin/env python3
"""The battery: the Monitor's reading of Linux batteries (STAT-03), the INA219 driver's battery
on a real machine (BAT-01, BAT-02) and the installer's battery options (BAT-03, BAT-04),
the percentage while charging and over a reboot (BAT-02, BAT-05).

    python3 tests/test_battery.py [-k NAME]

The sysfs and installer tests need nothing; the driver test runs only where the INA219
battery is set up (`./install.sh --battery`) and is skipped elsewhere.
"""

import os
import shutil
import subprocess
import tempfile
import time

from harness import check, run, test

from arstro_remote import stats

HERE = os.path.dirname(os.path.abspath(__file__))
INSTALL = os.path.join(HERE, "..", "install.sh")
BAT = "/sys/class/power_supply/BAT0"


def fake_supply(root, name, **attrs):
    d = os.path.join(root, name)
    os.makedirs(d)
    for k, v in attrs.items():
        with open(os.path.join(d, k), "w") as f:
            f.write("%s\n" % v)


@test("STAT-03")
def monitor_reads_the_ina219_battery():
    with tempfile.TemporaryDirectory() as root:
        fake_supply(root, "AC0", type="Mains", online=0)
        fake_supply(root, "BAT0", type="Battery", scope="System", present=1, status="Discharging",
                    model_name="INA219 battery", capacity=66, voltage_now=15600000, current_now=-250000,
                    power_now=3900000, time_to_empty_now=4800, charge_full_design=1300000)
        b = stats.battery(root)
        check(b["percent"] == 66 and b["status"] == "discharging", b)
        check(b["voltage"] == 15.6 and b["current"] == -0.25 and b["power"] == 3.9, b)
        check(b["time_to_empty"] == 4800 and b["capacity_mah"] == 1300, b)
        check(b["external_power"] is False, b)


@test("STAT-03")
def monitor_reads_a_laptop_style_battery():
    """No capacity file and no power_now: percent from energy, power and time left computed."""
    with tempfile.TemporaryDirectory() as root:
        fake_supply(root, "hidpp_battery_0", type="Battery", scope="Device", capacity=90, status="Discharging")
        fake_supply(root, "ADP1", type="Mains", online=1)
        fake_supply(root, "BAT1", type="Battery", status="Charging", energy_now=20000000,
                    energy_full=40000000, voltage_now=12000000, current_now=1000000)
        b = stats.battery(root)
        check(b["name"] == "BAT1", "a mouse battery (scope Device) is not the machine's: %s" % b)
        check(b["percent"] == 50 and b["power"] == 12.0, b)
        check(b["time_to_full"] == 6000 and b["time_to_empty"] is None, b)
        check(b["external_power"] is True, b)


@test("STAT-03")
def no_battery_is_none():
    with tempfile.TemporaryDirectory() as root:
        fake_supply(root, "tcpm-source-psy-6-0022", type="USB", scope="Device", online=1)
        check(stats.battery(root) is None, "no battery")
        check("battery" in stats.StatsCollector().collect(), "the snapshot always has the key")


@test("BAT-03", "BAT-04")
def installer_battery_options():
    env = dict(os.environ)
    r = subprocess.run(["bash", os.path.join(HERE, "..", "scripts", "setup_battery.sh")], capture_output=True, text=True)
    check(r.returncode == 2 and "install.sh --battery" in r.stderr, "the part refuses to run alone: %s" % r.stderr)
    r = subprocess.run(["bash", INSTALL, "--battery", "--help"], capture_output=True, text=True)
    check(r.returncode == 0 and "--capacity MAH" in r.stdout, r.stdout + r.stderr)
    for bad in (["--capacity", "big"], ["--cells", "0"], ["--addr", "64"], ["--reverse", "maybe"]):
        r = subprocess.run(["bash", INSTALL, "--battery"] + bad, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        check(r.returncode != 0 and "error" in r.stderr.lower(), "%s accepted: %s" % (bad, r.stderr))
    with tempfile.TemporaryDirectory() as d:     # the settings are remembered: --check shows them
        env["ARSTRO_BATTERY_CONF"] = conf = os.path.join(d, "arstro-battery.conf")
        with open(conf, "w") as f:
            f.write("# arstro-battery addr=0x41 shunt=50000 bus=i2c2 pinctrl=i2c2m0_xfer\n"
                    "options ina219_battery cells=3 capacity_mah=2600 reverse=1\n")
        r = subprocess.run(["bash", INSTALL, "--battery", "--check"], capture_output=True, text=True, env=env)
        check("cells=3 capacity_mah=2600 reverse=1" in r.stdout and "addr=0x41" in r.stdout, r.stdout)


SIM = r"""
#include <stdbool.h>
#include <stdio.h>
typedef long long s64;
static s64 div_s64(s64 a, int b) { return a / b; }
#include "ina219_soc.h"
static struct soc_state s;
static struct soc_input in = { .dt_ms = 1000, .idle_ma = 30, .capacity_mah = 1300, .restore_pct = -1 };
static int mode;
static void go(int secs, int ma, int volt_pct) {   /* ma > 0 discharging */
    while (secs--) { in.i_ua = ma * 1000LL; in.soc_v = volt_pct * SOC_PCT; in.high = volt_pct == 100;
                     mode = soc_step(&s, &in); }
}
static void show(const char *what) { printf("%s %.2f %d\n", what, s.soc / 1e6, mode); }
int main(void) {
    go(120, 500, 40); show("battery");
    go(1, -420, 100); show("plugged");             /* the voltage jumps to full at once */
    go(3600, -420, 100); show("hour");             /* + 420 mAh of 1300 = 32.3 % */
    go(1, 550, 100); go(1, -420, 100); show("blip");
    go(7200, -420, 100); show("late");
    for (int i = 0; i < 30; i++) { go(1, -420, 100); go(9, 0, 100); }
    show("full");
    go(1, -420, 100); show("pulse");
    go(30, 500, 90); show("unplugged");
    go(1800, 500, 70); show("used");
    s = (struct soc_state){0}; in.restore_pct = 55;
    go(5, -420, 100); show("rebooted");
    s = (struct soc_state){0};
    go(5, 500, 30); show("rebooted_on_battery");
    s = (struct soc_state){0}; in.capacity_mah = 0; in.restore_pct = 20;
    go(4500, -420, 100); show("no_capacity");
    return 0;
}
"""


@test("BAT-02", "BAT-05")
def charging_ignores_the_voltage():
    """The driver's own percentage logic, compiled here and fed a simulated pack."""
    if not shutil.which("cc"):
        print("   skipped: no C compiler")
        return
    DIS, CHG, FULL = 0, 1, 3
    with tempfile.TemporaryDirectory() as d:
        with open(d + "/sim.c", "w") as f:
            f.write(SIM)
        subprocess.run(["cc", "-Wall", "-Werror", "-I", os.path.join(HERE, "..", "drivers", "ina219_battery"),
                        "-o", d + "/sim", d + "/sim.c"], check=True)
        out = subprocess.run([d + "/sim"], capture_output=True, text=True, check=True).stdout
    r = {k: (float(p), int(m)) for k, p, m in (l.split() for l in out.splitlines())}
    def near(k, pct, mode, tol=0.5):
        check(abs(r[k][0] - pct) <= tol and r[k][1] == mode, "%s: %s, expected %s%%\n%s" % (k, r[k], pct, out))
    start = r["battery"][0]
    check(38 < start <= 40, out)
    near("plugged", start, CHG)
    near("hour", start + 32.3, CHG)
    near("blip", start + 32.3, CHG)
    near("late", 99, CHG, 0)
    near("full", 100, FULL, 0)
    near("pulse", 100, FULL, 0)
    check(r["unplugged"][1] == DIS and r["unplugged"][0] > 99, out)
    check(60 < r["used"][0] < 82, out)      # counted out, held near the voltage's 70 %
    near("rebooted", 55, CHG)
    near("rebooted_on_battery", 30, DIS)
    near("no_capacity", 70, CHG)


@test("BAT-05")
def the_percentage_survives_a_reboot():
    script = os.path.join(HERE, "..", "scripts", "battery-keep")
    with tempfile.TemporaryDirectory() as d:
        def put(name, v):
            with open(os.path.join(d, name), "w") as f:
                f.write("%s\n" % v)
        def get(name):
            with open(os.path.join(d, name)) as f:
                return f.read().strip()
        put("capacity", 99); put("param", -1); put("percent", 61)
        p = subprocess.Popen(["sh", script], env=dict(os.environ, ARSTRO_BAT=d, ARSTRO_BAT_PARAM=d + "/param",
                                                      STATE_DIRECTORY=d))
        time.sleep(1)
        check(get("param") == "61", "the driver gets the saved percentage: %s" % get("param"))
        check(get("percent") == "61", "a guess does not overwrite it")
        put("capacity", 62)
        time.sleep(3.5)
        check(get("percent") == "62", get("percent"))
        put("capacity", 63)
        p.terminate()
        check(p.wait(5) == 0 and get("percent") == "63", "saved at shutdown: %s" % get("percent"))


@test("BAT-01", "BAT-02")
def the_driver_is_a_linux_battery():
    model = open(BAT + "/model_name").read().strip() if os.path.exists(BAT + "/model_name") else ""
    if model != "INA219 battery":
        print("   skipped: no INA219 battery on this machine (./install.sh --battery)")
        return
    def rd(name):
        with open(os.path.join(BAT, name)) as f:
            return f.read().strip()
    cells = int(open("/sys/module/ina219_battery/parameters/cells").read())
    v = int(rd("voltage_now")) / 1e6
    check(cells * 2.5 < v < cells * 4.35, "voltage %.2f V for %d cells" % (v, cells))
    pct = int(rd("capacity"))
    check(0 <= pct <= 100, pct)
    status = rd("status")
    check(status in ("Charging", "Discharging", "Full", "Not charging"), status)
    i, p = int(rd("current_now")) / 1e6, int(rd("power_now")) / 1e6
    check(abs(p - abs(v * i)) < 0.05 + 0.05 * p, "power %.3f W vs %.2f V x %.3f A" % (p, v, i))
    check((status == "Discharging") == (i < 0), "discharging reads negative: %s %.3f A" % (status, i))
    ac = open("/sys/class/power_supply/AC0/online").read().strip()
    check((ac == "0") == (status == "Discharging"), "AC0 online=%s while %s" % (ac, status))
    upower = subprocess.run(["upower", "-i", "/org/freedesktop/UPower/devices/battery_BAT0"],
                            capture_output=True, text=True).stdout
    check("percentage" in upower and "INA219" in upower, "UPower sees the battery:\n" + upower)
    b = stats.battery()
    check(b and b["name"] == "BAT0" and abs(b["percent"] - pct) <= 1, b)
    s1 = int(rd("capacity")); time.sleep(3)
    check(abs(int(rd("capacity")) - s1) <= 1, "the percentage is steady")


if __name__ == "__main__":
    raise SystemExit(run(description=__doc__))
