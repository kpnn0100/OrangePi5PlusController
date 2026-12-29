#!/usr/bin/env python3
"""The fan: one threshold for every component (FAN-01) and the installer's options (FAN-02).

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
def any_hot_component_turns_the_fan_on():
    with tempfile.TemporaryDirectory() as root:
        put(root, "class/thermal/thermal_zone0/type", "soc-thermal")
        put(root, "class/thermal/thermal_zone0/temp", 45000)
        put(root, "class/hwmon/hwmon3/name", "iwlwifi_1")
        put(root, "class/hwmon/hwmon4/name", "pwmfan")
        put(root, "class/hwmon/hwmon4/pwm1", 0)
        d = fan.fan_dir(root)
        running = False
        for wifi, want in ((59, False), (60, True), (56, True), (55, False), (59, False), (72, True)):
            put(root, "class/hwmon/hwmon3/temp1_input", wifi * 1000)
            running = fan.wanted(fan.temperatures(root), running, 60)
            fan.set_fan(d, running)
            check(running is want, "Wi-Fi at %d C: fan %s" % (wifi, running))
            check(fan.read(d + "/pwm1") == ("255" if want else "0"), "the fan header follows")
        put(root, "class/hwmon/hwmon4/pwm1", 50)        # the kernel's SoC steps moved it
        fan.set_fan(d, True)
        check(fan.read(d + "/pwm1") == "255", "taken back from the kernel")


@test("FAN-01")
def broken_sensors():
    with tempfile.TemporaryDirectory() as root:
        put(root, "class/thermal/thermal_zone0/type", "x")
        put(root, "class/thermal/thermal_zone0/temp", -32768000)
        check(fan.temperatures(root) == {}, "an absurd reading does not count")
    check(fan.wanted({}, False, 60) is True, "no sensor at all: fan on")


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
    r = sh("--check")
    check("service:" in r.stdout and "fan:" in r.stdout, r.stdout + r.stderr)


if __name__ == "__main__":
    raise SystemExit(run(description=__doc__))
