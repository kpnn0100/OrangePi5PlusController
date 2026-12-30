#!/usr/bin/env python3
"""The fan: the hottest component sets its speed (FAN-01) and the installer's options (FAN-02).

    python3 tests/test_fan.py [-k NAME]

Works on a fake /sys; the real fan is only read.
"""

import importlib.machinery
import importlib.util
import os
import subprocess
import tempfile

from harness import check, run, test

HERE = os.path.dirname(os.path.abspath(__file__))
INSTALL = os.path.join(HERE, "..", "install.sh")
loader = importlib.machinery.SourceFileLoader("arstro_fan", os.path.join(HERE, "..", "scripts", "arstro-fan"))
spec = importlib.util.spec_from_loader("arstro_fan", loader)
fan = importlib.util.module_from_spec(spec)
loader.exec_module(fan)


def put(root, path, value):
    p = os.path.join(root, path)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w") as f:
        f.write("%s\n" % value)


@test("FAN-01")
def the_hottest_component_sets_the_speed():
    with tempfile.TemporaryDirectory() as root:
        put(root, "class/thermal/thermal_zone0/type", "soc-thermal")
        put(root, "class/thermal/thermal_zone0/temp", 45000)
        put(root, "class/hwmon/hwmon3/name", "iwlwifi_1")
        put(root, "class/hwmon/hwmon4/name", "pwmfan")
        put(root, "class/hwmon/hwmon4/pwm1", 0)
        d = fan.fan_dir(root)
        pwm = 0
        # rising: slow at 60, half way at 75, full from 90; falling: 5 per round
        for wifi, want in ((59, 0), (60, 50), (75, 152), (90, 255), (95, 255), (60, 250)):
            put(root, "class/hwmon/hwmon3/temp1_input", wifi * 1000)
            pwm = fan.wanted(fan.temperatures(root), pwm, 60, 90)
            fan.set_fan(d, pwm)
            check(pwm == want, "Wi-Fi at %d C: pwm %s, expected %s" % (wifi, pwm, want))
            check(fan.read(d + "/pwm1") == str(want), "the fan header follows")
        for _ in range(60):
            pwm = fan.wanted({"wifi": 56}, pwm, 60, 90)
        check(pwm == 50, "slowest speed between 55 and 60: %s" % pwm)
        check(fan.wanted({"wifi": 55}, pwm, 60, 90) == 0, "off at 55")
        check(fan.wanted({"wifi": 59}, 0, 60, 90) == 0, "stays off below 60")
        put(root, "class/hwmon/hwmon4/pwm1", 100)       # the kernel's SoC steps moved it
        fan.set_fan(d, 152)
        check(fan.read(d + "/pwm1") == "152", "taken back from the kernel")


@test("FAN-01")
def broken_sensors():
    with tempfile.TemporaryDirectory() as root:
        put(root, "class/thermal/thermal_zone0/type", "x")
        put(root, "class/thermal/thermal_zone0/temp", -32768000)
        check(fan.temperatures(root) == {}, "an absurd reading does not count")
    check(fan.wanted({}, 0, 60, 90) == 255, "no sensor at all: full speed")


@test("FAN-02")
def installer_fan_options():
    def sh(*a):
        return subprocess.run(["bash", INSTALL, "--fan"] + list(a), capture_output=True, text=True,
                              stdin=subprocess.DEVNULL)
    r = sh("--help")
    check(r.returncode == 0 and "--on 55" in r.stdout, r.stdout + r.stderr)
    for bad in ("20", "hot", "95"):
        r = sh("--on", bad)
        check(r.returncode != 0 and "--on takes" in r.stderr, "%s accepted: %s" % (bad, r.stderr))
    r = sh("--on", "70", "--full", "65")
    check(r.returncode != 0 and "--full takes" in r.stderr, r.stderr)
    r = sh("--check")
    check("service:" in r.stdout and "fan:" in r.stdout, r.stdout + r.stderr)


if __name__ == "__main__":
    raise SystemExit(run(description=__doc__))
