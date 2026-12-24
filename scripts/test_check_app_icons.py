"""Deployment regression: unusable icons are caught before Apple rejects the upload."""
import json
import struct
import tempfile
import unittest
import zlib
from pathlib import Path
from check_app_icons import icon_problems

APP_ICONS = Path(__file__).resolve().parents[1] / "PortDeck/Assets.xcassets/AppIcon.appiconset"
RGB, PALETTE, GRAY_ALPHA, RGBA = 2, 3, 4, 6


def png(color_type, pixel, *extra_chunks, image_data=None, size=1, interlace=0):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    return b"".join([
        b"\x89PNG\r\n\x1a\n",
        chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, color_type, 0, 0, interlace)),
        *(chunk(kind, data) for kind, data in extra_chunks),
        chunk(b"IDAT", image_data or zlib.compress(b"\0" + pixel)),
        chunk(b"IEND", b""),
    ])


def write_catalog(root, names):
    images = [{"filename": name} for name in names] + [{"idiom": "universal"}]
    (root / "Contents.json").write_text(json.dumps({"images": images}))


class CheckIconsTests(unittest.TestCase):
    def test_committed_app_icons_are_usable(self):
        self.assertEqual(icon_problems(APP_ICONS), {})

    def test_each_unusable_catalog_icon_is_reported_with_its_reason(self):
        palette = (b"PLTE", bytes([1, 2, 3]))
        opaque = png(RGB, bytes([1, 2, 3]))
        transparent = png(RGBA, bytes([255, 0, 0, 128]))
        icons = {
            "opaque.png": (opaque, None),
            "opaque-palette.png": (png(PALETTE, b"\0", palette), None),
            # A 2x2 Adam7 image: one pixel, then one pixel, then a row of two.
            "opaque-interlaced.png": (
                png(RGB, bytes(3) + b"\0" + bytes(3) + b"\0" + bytes(6), size=2, interlace=1), None),
            "alpha.PNG": (transparent, "has transparency"),
            "alpha\n  hasAlpha: no\n.png": (transparent, "has transparency"),
            "alpha-gray.png": (png(GRAY_ALPHA, b"\1\x80"), "has transparency"),
            "alpha-palette.png": (png(PALETTE, b"\0", palette, (b"tRNS", b"\x80")), "has transparency"),
            "jpeg.png": (b"\xff\xd8\xff\xe0 JFIF", "not a PNG file"),
            "bad-pixels.png": (png(RGB, b"", image_data=b"not compressed pixels"), "corrupt image data"),
            "short-row.png": (png(RGB, b""), "corrupt image data"),
            "missing-row.png": (png(RGB, bytes(6), size=2), "corrupt image data"),
            "bad-filter.png": (png(RGB, b"", image_data=zlib.compress(b"\5" + bytes(3))), "corrupt image data"),
            "bad-checksum.png": (opaque.replace(b"IDAT", b"IDAt"), "corrupt image data"),
            "truncated.png": (opaque[:-12], "corrupt image data"),
            "missing.png": (None, "No such file or directory"),
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, (data, _) in icons.items():
                if data is not None:
                    (root / name).write_bytes(data)
            (root / "unreferenced.png").write_bytes(transparent)
            write_catalog(root, icons)
            self.assertEqual(icon_problems(root),
                             {name: problem for name, (_, problem) in icons.items() if problem})

    def test_catalog_without_icons_is_an_error(self):
        with tempfile.TemporaryDirectory() as directory:
            write_catalog(Path(directory), [])
            with self.assertRaises(RuntimeError):
                icon_problems(directory)
