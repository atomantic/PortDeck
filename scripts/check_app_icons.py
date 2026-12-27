"""Reject App Store icons that carry transparency. actool rejects the rest when it compiles the catalog."""
import json
import struct
import sys
from pathlib import Path

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
ALPHA_COLOR_TYPES = (4, 6)  # gray+alpha and RGBA


def png_problem(data):
    """Return why this PNG has transparency, or None."""
    if not data.startswith(PNG_SIGNATURE):
        return "not a PNG file"
    offset, color_type = len(PNG_SIGNATURE), None
    try:
        while True:
            length, kind = struct.unpack_from(">I4s", data, offset)
            if kind == b"IHDR":
                color_type = data[offset + 8 + 9]  # width, height, bit depth, then color type
            elif kind == b"tRNS":
                return "has transparency"
            elif kind == b"IDAT":
                break
            offset += 12 + length
    except (struct.error, IndexError):
        return "corrupt image data"
    if color_type is None:
        return "corrupt image data"
    return "has transparency" if color_type in ALPHA_COLOR_TYPES else None


def icon_problems(directory):
    images = json.loads((Path(directory) / "Contents.json").read_text())["images"]
    icons = [image["filename"] for image in images if "filename" in image]
    if not icons:
        raise RuntimeError(f"The asset catalog in {directory} names no icons")
    problems = {}
    for name in icons:
        try:
            problem = png_problem((Path(directory) / name).read_bytes())
        except OSError as error:
            problem = error.strerror
        if problem:
            problems[name] = problem
    return problems


if __name__ == "__main__":
    found = icon_problems(sys.argv[1])
    if found:
        sys.exit("App Store icons must be opaque. Re-export:\n"
                 + "\n".join(f"  {name!r}: {problem}" for name, problem in found.items()))
    print("App Store icons are opaque")
