"""Reject App Store icons that carry an alpha channel, using macOS's built-in sips."""
import subprocess
import sys
from pathlib import Path


def is_opaque_png(icon):
    # sips trusts the file extension and reports "hasAlpha: no" for data it cannot decode,
    # so check the PNG signature here and require a decoded width.
    if not icon.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"):
        return False
    properties = subprocess.run(["/usr/bin/sips", "-g", "pixelWidth", "-g", "hasAlpha", str(icon)],
                                capture_output=True, text=True).stdout
    return "pixelWidth: <nil>" not in properties and "hasAlpha: no" in properties


def rejected_icons(directory):
    icons = sorted(Path(directory).glob("*.png"))
    if not icons:
        raise RuntimeError(f"No PNG icons found in {directory}")
    return [icon for icon in icons if not is_opaque_png(icon)]


if __name__ == "__main__":
    rejected = rejected_icons(sys.argv[1])
    if rejected:
        sys.exit("App Store icons must be readable PNGs without transparency. Re-export: "
                 + ", ".join(icon.name for icon in rejected))
    print("App Store icons are opaque")
