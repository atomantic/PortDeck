"""Reject App Store icons that are not intact, opaque RGB PNG files of the size the catalog names."""
import json
import re
import struct
import sys
import zlib
from pathlib import Path

RGB = 2
ALPHA_COLOR_TYPES = (4, 6)
# One header, an optional suggested palette, consecutive image data, then the end.
# "-" is an optional chunk; anything else decoders must understand becomes "?".
LAYOUT = re.compile("H-*P?-*D+-*E")
LAYOUT_CODES = {b"IHDR": "H", b"PLTE": "P", b"IDAT": "D", b"IEND": "E"}


def png_problem(data, size):
    """Return why this image cannot be an icon this many pixels square, or None."""
    if not data.startswith(b"\x89PNG\r\n\x1a\n") or data[12:16] != b"IHDR":
        return "not a PNG file"
    offset, layout, chunks = 8, "", {}
    try:
        while b"IEND" not in chunks:
            length, kind = struct.unpack_from(">I4s", data, offset)
            body = data[offset + 8:offset + 8 + length]
            checksum, = struct.unpack_from(">I", data, offset + 8 + length)
            if checksum != zlib.crc32(kind + body) or not kind.isalpha():
                return "corrupt image data"
            chunks[kind] = chunks.get(kind, b"") + body
            layout += LAYOUT_CODES.get(kind, "?" if kind[:1].isupper() else "-")
            offset += 12 + length
        width, height, depth, color_type, *other = struct.unpack(">IIBBBBB", chunks[b"IHDR"])
        if color_type in ALPHA_COLOR_TYPES or b"tRNS" in chunks:
            return "has transparency"
        if (width, height, color_type) != (size, size, RGB) or depth not in (8, 16) or any(other):
            return f"not a {size}x{size} RGB image without interlacing"
        palette = len(chunks.get(b"PLTE", b"RGB"))
        if (not LAYOUT.fullmatch(layout) or chunks[b"IEND"] or offset != len(data)
                or palette % 3 or not 3 <= palette <= 768):
            return "corrupt image data"
        # Every row is a filter number from 0 to 4 followed by its pixels.
        row = 1 + size * 3 * depth // 8
        inflater = zlib.decompressobj()
        pixels = inflater.decompress(chunks[b"IDAT"], size * row + 1)
        if not inflater.eof or len(pixels) != size * row or max(pixels[::row]) > 4:
            return "corrupt image data"
    except (struct.error, zlib.error, KeyError):
        return "corrupt image data"
    return None


def icon_problems(directory):
    images = json.loads((Path(directory) / "Contents.json").read_text())["images"]
    icons = [image for image in images if "filename" in image]
    if not icons:
        raise RuntimeError(f"The asset catalog in {directory} names no icons")
    problems = {}
    for icon in icons:
        name = icon["filename"]
        # For example "60x60" at "2x" is 120 pixels.
        points = re.fullmatch(r"([\d.]+)x\1", icon["size"])
        if not points:
            problems[name] = f"catalog size {icon['size']} is not square"
            continue
        size = round(float(points[1]) * int(icon.get("scale", "1x")[:-1]))
        try:
            problem = png_problem((Path(directory) / name).read_bytes(), size)
        except OSError as error:
            problem = error.strerror
        if problem:
            problems[name] = problem
    return problems


if __name__ == "__main__":
    found = icon_problems(sys.argv[1])
    if found:
        sys.exit("App Store icons must be opaque RGB PNGs of the size in the asset catalog. Re-export:\n"
                 + "\n".join(f"  {name!r}: {problem}" for name, problem in found.items()))
    print("App Store icons are opaque")
