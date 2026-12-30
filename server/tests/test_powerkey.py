#!/usr/bin/env python3
"""The power button: press = sleep, hold = shut down (PWR-01), and its installer options (PWR-02).

    python3 tests/test_powerkey.py [-k NAME]

Nothing sleeps or shuts down here: the logic runs on made-up times.
"""

import importlib.machinery
import importlib.util
import os
import subprocess
import tempfile

from harness import check, run, test

HERE = os.path.dirname(os.path.abspath(__file__))
INSTALL = os.path.join(HERE, "..", "install.sh")
loader = importlib.machinery.SourceFileLoader("arstro_powerkey", os.path.join(HERE, "..", "scripts", "arstro-powerkey"))
spec = importlib.util.spec_from_loader("arstro_powerkey", loader)
pk = importlib.util.module_from_spec(spec)
loader.exec_module(pk)


@test("PWR-01")
def press_sleeps_and_hold_shuts_down():
    b = pk.Button(2)
    check(b.key(True, 10) is None and b.tick(10.3) is None, "nothing on the press itself")
    check(b.key(False, 10.4) == "sleep", "a short press sleeps")
    b.key(True, 20)
    check(b.tick(21.9) is None and b.tick(22) == "off", "off while still held")
    check(b.tick(23) is None and b.key(False, 23) is None, "and only once")
    b.key(True, 30)
    check(b.key(False, 33) == "off", "a hold seen only at its release")


@test("PWR-01")
def the_waking_press_does_nothing():
    b = pk.Button(2)
    b.woke(100)
    check(b.key(True, 100) is None and b.tick(102.5) is None and b.key(False, 102.6) is None, "waking press")
    b.key(True, 104)
    check(b.key(False, 104.2) == "sleep", "the next press counts again")
    b.key(True, 200)
    b.woke(201)
    check(b.key(False, 201.1) is None, "a press from before the sleep is forgotten")


@test("PWR-01")
def only_real_power_buttons():
    with tempfile.TemporaryDirectory() as root:
        for ev, name, keys in (("event0", "rk805 pwrkey", "10000000000000 0"),
                               ("event1", "keyboard", "10000000000000 fffffffffffffffe"),
                               ("event2", "volume keys", "c000000000000 0")):
            d = os.path.join(root, "class/input", ev, "device")
            os.makedirs(d + "/capabilities")
            for f, v in (("name", name), ("capabilities/key", keys)):
                with open(os.path.join(d, f), "w") as out:
                    out.write(v + "\n")
        found = pk.power_buttons(root)
        check(found == [("/dev/input/event0", "rk805 pwrkey")], found)


@test("PWR-02")
def installer_power_button_options():
    def sh(*a):
        return subprocess.run(["bash", INSTALL, "--power-button"] + list(a), capture_output=True, text=True,
                              stdin=subprocess.DEVNULL)
    r = sh("--help")
    check(r.returncode == 0 and "--hold 3" in r.stdout, r.stdout + r.stderr)
    for bad in ("0", "9", "long"):
        r = sh("--hold", bad)
        check(r.returncode != 0 and "--hold takes" in r.stderr, "%s accepted: %s" % (bad, r.stderr))
    r = sh("--check")
    check("service:" in r.stdout and "button:" in r.stdout, r.stdout + r.stderr)


if __name__ == "__main__":
    raise SystemExit(run(description=__doc__))
