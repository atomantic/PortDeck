"""Reject App Store icons that carry an alpha channel or are not intact PNG files."""
import json
import struct
import sys
import zlib
from pathlib import Path

SAMPLES_PER_PIXEL = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}
ALPHA_COLOR_TYPES = (4, 6)
# Column offset, row offset, column step and row step of each pass.
PLAIN = [(0, 0, 1, 1)]
ADAM7 = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]


def complete_scanlines(header, pixels):
    """Check that the decompressed data holds exactly the rows the header promises."""
    width, height, depth, color_type, _, _, interlace = struct.unpack(">IIBBBBB", header)
    offset = 0
    for x, y, dx, dy in (ADAM7 if interlace else PLAIN):
        columns, rows = (width - x + dx - 1) // dx, (height - y + dy - 1) // dy
        if columns > 0 and rows > 0:
            stride = 1 + (columns * depth * SAMPLES_PER_PIXEL[color_type] + 7) // 8
            # Each row starts with its filter number, 0 to 4.
            if any(row_filter > 4 for row_filter in pixels[offset:offset + rows * stride:stride]):
                return False
            offset += rows * stride
    return 0 < offset == len(pixels)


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
        header = chunks[b"IHDR"]
        if not complete_scanlines(header, zlib.decompress(chunks[b"IDAT"])):
            return "corrupt image data"
    except (struct.error, zlib.error, KeyError):
        return "corrupt image data"
    if header[9] in ALPHA_COLOR_TYPES or b"tRNS" in chunks:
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
