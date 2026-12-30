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
        for wifi, want in ((40, 0), (55, 0), (56, 7), (62, 51), (72.5, 128), (90, 255), (99, 255)):
            put(root, "class/hwmon/hwmon3/temp1_input", int(wifi * 1000))
            pwm = fan.target(fan.temperatures(root), 55, 90)
            fan.set_fan(d, pwm)
            check(abs(pwm - want) <= 1, "Wi-Fi at %s C: pwm %s, expected %s" % (wifi, pwm, want))
            check(fan.read(d + "/pwm1") == str(pwm), "the fan header follows")
        put(root, "class/hwmon/hwmon4/pwm1", 100)       # the kernel's SoC steps moved it
        fan.set_fan(d, 152)
        check(fan.read(d + "/pwm1") == "152", "taken back from the kernel")


@test("FAN-01")
def the_speed_glides():
    def path(pwm, want):
        out = [pwm]
        while out[-1] != want:
            out.append(fan.glide(out[-1], want))
            check(len(out) < 200, "never arrives: %s" % out[-5:])
        return out
    one_degree = path(100, 107)
    check(one_degree == list(range(100, 108)), "a degree is single steps: %s" % one_degree)
    check(path(107, 100) == one_degree[::-1], "the same way down")
    up = path(0, 255)
    check(max(b - a for a, b in zip(up, up[1:])) <= 25, "no jump: %s" % up)
    check(len(up) * fan.TICK < 10, "0 to full speed within 10 s: %d ticks" % len(up))


@test("FAN-01")
def broken_sensors():
    with tempfile.TemporaryDirectory() as root:
        put(root, "class/thermal/thermal_zone0/type", "x")
        put(root, "class/thermal/thermal_zone0/temp", -32768000)
        check(fan.temperatures(root) == {}, "an absurd reading does not count")
    check(fan.target({}, 55, 90) == 255, "no sensor at all: full speed")


@test("FAN-02")
def installer_fan_options():
    def sh(*a):
        return subprocess.run(["bash", INSTALL, "--fan"] + list(a), capture_output=True, text=True,
                              stdin=subprocess.DEVNULL)
    r = sh("--help")
    check(r.returncode == 0 and "--on 50" in r.stdout, r.stdout + r.stderr)
    for bad in ("20", "hot", "95"):
        r = sh("--on", bad)
        check(r.returncode != 0 and "--on takes" in r.stderr, "%s accepted: %s" % (bad, r.stderr))
    r = sh("--on", "70", "--full", "65")
    check(r.returncode != 0 and "--full takes" in r.stderr, r.stderr)
    r = sh("--check")
    check("service:" in r.stdout and "fan:" in r.stdout, r.stdout + r.stderr)


if __name__ == "__main__":
    raise SystemExit(run(description=__doc__))
