"""Reject App Store icons that carry an alpha channel, using macOS's built-in sips."""
import json
import re
import subprocess
import sys
from pathlib import Path


def is_opaque_png(icon):
    # sips trusts the file extension and reports "hasAlpha: no" for data it cannot decode,
    # so check the PNG signature here and require a decoded width. Match whole property lines:
    # sips also prints the path, which could contain the same words.
    if not icon.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"):
        return False
    probe = subprocess.run(["/usr/bin/sips", "-g", "pixelWidth", "-g", "hasAlpha", str(icon)],
                           capture_output=True, text=True)
    return probe.returncode == 0 and bool(
        re.search(r"^  pixelWidth: [1-9]\d*\n  hasAlpha: no$", probe.stdout, re.MULTILINE))


def rejected_icons(directory):
    images = json.loads((Path(directory) / "Contents.json").read_text())["images"]
    icons = [Path(directory) / image["filename"] for image in images if "filename" in image]
    if not icons:
        raise RuntimeError(f"The asset catalog in {directory} names no icons")
    return [icon for icon in icons if not is_opaque_png(icon)]


if __name__ == "__main__":
    rejected = rejected_icons(sys.argv[1])
    if rejected:
        sys.exit("App Store icons must be readable PNGs without transparency. Re-export: "
                 + ", ".join(icon.name for icon in rejected))
    print("App Store icons are opaque")
