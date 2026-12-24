"""Reject App Store icons that carry an alpha channel or are not intact PNG files."""
import json
import struct
import sys
import zlib
from pathlib import Path

ALPHA_COLOR_TYPES = (4, 6)


def png_problem(data):
    """Return why this image cannot be an App Store icon, or None."""
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        return "not a PNG file"
    offset, chunks = 8, {}
    try:
        while b"IEND" not in chunks:
            length, kind = struct.unpack_from(">I4s", data, offset)
            body = data[offset + 8:offset + 8 + length]
            if struct.unpack_from(">I", data, offset + 8 + length)[0] != zlib.crc32(kind + body):
                return "corrupt image data"
            chunks[kind] = chunks.get(kind, b"") + body
            offset += 12 + length
        color_type = chunks[b"IHDR"][9]
        zlib.decompress(chunks[b"IDAT"])
    except (struct.error, zlib.error, KeyError, IndexError):
        return "corrupt image data"
    if color_type in ALPHA_COLOR_TYPES or b"tRNS" in chunks:
        return "has transparency"
    return None


def icon_problems(directory):
    images = json.loads((Path(directory) / "Contents.json").read_text())["images"]
    names = [image["filename"] for image in images if "filename" in image]
    if not names:
        raise RuntimeError(f"The asset catalog in {directory} names no icons")
    problems = {}
    for name in names:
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
        sys.exit("App Store icons must be PNGs without transparency. Re-export:\n"
                 + "\n".join(f"  {name!r}: {problem}" for name, problem in found.items()))
    print("App Store icons are opaque")
