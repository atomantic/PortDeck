"""Reject App Store icons that are not intact, opaque 1024x1024 RGB PNG files."""
import json
import re
import struct
import sys
import zlib
from pathlib import Path

SIZE = 1024
RGB = 2
ALPHA_COLOR_TYPES = (4, 6)
# One header, an optional suggested palette, consecutive image data, then the end.
# "-" is an optional chunk; anything else decoders must understand becomes "?".
LAYOUT = re.compile("H-*P?-*D+-*E")
LAYOUT_CODES = {b"IHDR": "H", b"PLTE": "P", b"IDAT": "D", b"IEND": "E"}


def png_problem(data):
    """Return why this image cannot be the App Store icon, or None."""
    if not data.startswith(b"\x89PNG\r\n\x1a\n") or data[12:16] != b"IHDR":
        return "not a PNG file"
    offset, layout, chunks = 8, "", {}
    try:
        while b"IEND" not in chunks:
            length, kind = struct.unpack_from(">I4s", data, offset)
            body = data[offset + 8:offset + 8 + length]
            if struct.unpack_from(">I", data, offset + 8 + length)[0] != zlib.crc32(kind + body):
                return "corrupt image data"
            chunks[kind] = chunks.get(kind, b"") + body
            layout += LAYOUT_CODES.get(kind, "?" if kind[:1].isupper() else "-")
            offset += 12 + length
        width, height, depth, color_type, *other = struct.unpack(">IIBBBBB", chunks[b"IHDR"])
        if color_type in ALPHA_COLOR_TYPES or b"tRNS" in chunks:
            return "has transparency"
        if (width, height, color_type) != (SIZE, SIZE, RGB) or depth not in (8, 16) or any(other):
            return "not a 1024x1024 RGB image without interlacing"
        palette = len(chunks.get(b"PLTE", b"RGB"))
        if (not LAYOUT.fullmatch(layout) or chunks[b"IEND"] or offset != len(data)
                or palette % 3 or not 3 <= palette <= 768):
            return "corrupt image data"
        # Every row is a filter number from 0 to 4 followed by its pixels.
        row = 1 + SIZE * 3 * depth // 8
        inflater = zlib.decompressobj()
        pixels = inflater.decompress(chunks[b"IDAT"], SIZE * row + 1)
        if not inflater.eof or len(pixels) != SIZE * row or max(pixels[::row]) > 4:
            return "corrupt image data"
    except (struct.error, zlib.error, KeyError):
        return "corrupt image data"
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
        sys.exit("App Store icons must be opaque 1024x1024 RGB PNGs. Re-export:\n"
                 + "\n".join(f"  {name!r}: {problem}" for name, problem in found.items()))
    print("App Store icons are opaque")
