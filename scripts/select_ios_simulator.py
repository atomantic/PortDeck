#!/usr/bin/env python3
"""Select an available iPhone by UUID for CI's active Xcode installation."""

import json
from itertools import takewhile
import subprocess


def select_ios_simulator(device_groups):
    prefix = "com.apple.CoreSimulator.SimRuntime.iOS-"
    # Xcode can append a device variant, e.g. iOS-27-2-iPhone19-4.
    def version(runtime):
        parts = runtime[len(prefix):].split("-")
        return tuple(map(int, takewhile(str.isdecimal, parts)))

    runtimes = sorted(
        (runtime for runtime in device_groups if runtime.startswith(prefix)),
        key=version,
        reverse=True,
    )
    for runtime in runtimes:
        for device in device_groups[runtime]:
            if device.get("isAvailable") and device["name"].startswith("iPhone"):
                return device["udid"]
    raise ValueError("No available iPhone simulator found")


if __name__ == "__main__":
    inventory = json.loads(subprocess.check_output(
        ["xcrun", "simctl", "list", "devices", "available", "--json"], text=True
    ))
    try:
        print(select_ios_simulator(inventory["devices"]))
    except ValueError as error:
        raise SystemExit(str(error)) from error
