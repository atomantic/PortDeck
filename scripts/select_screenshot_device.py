#!/usr/bin/env python3
"""Pick the simulators used for App Store screenshots from `simctl list devices available -j`."""

import json
import re
import sys

RUNTIME_PREFIX = "com.apple.CoreSimulator.SimRuntime.iOS-"
IPHONE_PRO_MAX = re.compile(r"iPhone (\d+) Pro Max")
FIRST_6_9_INCH_GENERATION = 16
IPAD_RANKS = (
    # 13-inch iPad Pro first, then a 13-inch iPad Air, then the 12.9-inch iPad Pro.
    re.compile(r"iPad Pro 13-inch(?: \(.+\))?"),
    re.compile(r"iPad Air 13-inch(?: \(.+\))?"),
    re.compile(r"iPad Pro \(12\.9-inch\).*"),
)
KINDS = {
    "iphone": ("iphone_6.9", "testCaptureIPhoneScreenshots"),
    "ipad": ("ipad_13", "testCaptureIPadScreenshots"),
}


def _candidates(data):
    for runtime, devices in data.get("devices", {}).items():
        if "iOS" not in runtime:
            continue
        os_version = runtime.replace(RUNTIME_PREFIX, "").replace("-", ".")
        for device in devices:
            if device.get("isAvailable"):
                yield device.get("name", ""), device.get("udid", ""), os_version


def _iphone_rank(name):
    match = IPHONE_PRO_MAX.fullmatch(name)
    # iPhone 16 Pro Max and later share the 1320x2868 6.9-inch screen the slot expects;
    # the 15 Pro Max is 6.7-inch (1290x2796).
    # Higher generation number wins.
    if not match or int(match.group(1)) < FIRST_6_9_INCH_GENERATION:
        return None
    return (0, -int(match.group(1)))


def _ipad_rank(name):
    for index, pattern in enumerate(IPAD_RANKS):
        if pattern.fullmatch(name):
            return (index,)
    return None


def select(data, kind):
    """Return `udid|name|os|folder|test method` for the best device, or None."""
    rank = _iphone_rank if kind == "iphone" else _ipad_rank
    ranked = []
    for name, udid, os_version in _candidates(data):
        position = rank(name)
        if position is not None:
            ranked.append((position, name, udid, os_version))
    if not ranked:
        return None
    # Newest name first within a rank, so "(M5)" wins over "(M4)".
    newest_first = sorted(ranked, key=lambda item: item[1], reverse=True)
    _, name, udid, os_version = min(newest_first, key=lambda item: item[0])
    folder, method = KINDS[kind]
    return "|".join([udid, name, os_version, folder, method])


if __name__ == "__main__":
    kind = sys.argv[1] if len(sys.argv) > 1 else ""
    if kind not in KINDS:
        raise SystemExit("usage: select_screenshot_device.py iphone|ipad < simctl-json")
    spec = select(json.load(sys.stdin), kind)
    if spec is None:
        raise SystemExit(1)
    print(spec)
