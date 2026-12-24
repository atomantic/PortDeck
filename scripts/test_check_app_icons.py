"""Deployment regression: unusable icons are caught before Apple rejects the upload."""
import json
import struct
import tempfile
import unittest
import zlib
from pathlib import Path
from check_app_icons import icon_problems

APP_ICONS = Path(__file__).resolve().parents[1] / "PortDeck/Assets.xcassets/AppIcon.appiconset"
GRAY, RGB, PALETTE, GRAY_ALPHA, RGBA = 0, 2, 3, 4, 6
CHANNELS = {GRAY: 1, RGB: 3, PALETTE: 1, GRAY_ALPHA: 2, RGBA: 4}


def png(color_type, *extra_chunks, size=1024, depth=8, interlace=0, pixels=None, image_data=None, ending=b""):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    if pixels is None:
        pixels = bytes(size * (1 + size * CHANNELS[color_type] * depth // 8))
    return b"".join([
        b"\x89PNG\r\n\x1a\n",
        chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, depth, color_type, 0, 0, interlace)),
        *(chunk(kind, data) for kind, data in extra_chunks),
        chunk(b"IDAT", image_data or zlib.compress(pixels)),
        chunk(b"IEND", ending),
    ])


def write_catalog(root, names):
    images = [{"filename": name, "size": "60x60", "scale": "2x"} if name.startswith("120-")
              else {"filename": name, "size": "1024x1024"} for name in names]
    images.append({"idiom": "universal", "size": "1024x1024"})
    (root / "Contents.json").write_text(json.dumps({"images": images}))


class CheckIconsTests(unittest.TestCase):
    def test_committed_app_icons_are_usable(self):
        self.assertEqual(icon_problems(APP_ICONS), {})

    def test_each_unusable_catalog_icon_is_reported_with_its_reason(self):
        opaque = png(RGB)
        transparent = png(RGBA)
        rows = 1024 * (1 + 1024 * 3)
        shape = "not a 1024x1024 RGB image without interlacing"
        icons = {
            "opaque.png": (opaque, None),
            "opaque-with-metadata.png": (png(RGB, (b"tEXt", b"Title\0Icon"), (b"IDAT", b"")), None),
            "opaque-with-palette.png": (png(RGB, (b"PLTE", bytes(6))), None),
            "120-opaque.png": (png(RGB, size=120), None),
            "120-alpha.png": (png(RGBA, size=120), "has transparency"),
            "120-oversized.png": (opaque, "not a 120x120 RGB image without interlacing"),
            "opaque-16-bit.png": (png(RGB, depth=16), None),
            "alpha.PNG": (transparent, "has transparency"),
            "alpha\n  hasAlpha: no\n.png": (transparent, "has transparency"),
            "alpha-gray.png": (png(GRAY_ALPHA), "has transparency"),
            "alpha-color-key.png": (png(RGB, (b"tRNS", bytes(6))), "has transparency"),
            "small.png": (png(RGB, size=512), shape),
            "gray.png": (png(GRAY), shape),
            "palette.png": (png(PALETTE), shape),
            "interlaced.png": (png(RGB, interlace=1), shape),
            "jpeg.png": (b"\xff\xd8\xff\xe0 JFIF", "not a PNG file"),
            "bad-pixels.png": (png(RGB, image_data=b"not compressed pixels"), "corrupt image data"),
            "short.png": (png(RGB, pixels=bytes(rows - 1)), "corrupt image data"),
            "oversized.png": (png(RGB, pixels=bytes(rows * 4)), "corrupt image data"),
            "bad-filter.png": (png(RGB, pixels=b"\5" + bytes(rows - 1)), "corrupt image data"),
            "unknown-critical.png": (png(RGB, (b"ABCD", b"")), "corrupt image data"),
            "bad-chunk-name.png": (png(RGB, (b"a123", b"")), "corrupt image data"),
            "split-pixels.png": (png(RGB, (b"IDAT", b""), (b"tEXt", b"Title\0Icon")), "corrupt image data"),
            "bad-palette.png": (png(RGB, (b"PLTE", bytes(4))), "corrupt image data"),
            "two-headers.png": (png(RGB, (b"IHDR", b"")), "corrupt image data"),
            "after-end.png": (opaque + opaque[-12:], "corrupt image data"),
            "filled-end.png": (png(RGB, ending=b"x"), "corrupt image data"),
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

    def test_catalog_slot_must_be_square(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "icon.png").write_bytes(png(RGB, size=120))
            image = {"filename": "icon.png", "size": "60x40", "scale": "2x"}
            (root / "Contents.json").write_text(json.dumps({"images": [image]}))
            self.assertEqual(icon_problems(root), {"icon.png": "catalog size 60x40 is not square"})

    def test_catalog_without_icons_is_an_error(self):
        with tempfile.TemporaryDirectory() as directory:
            write_catalog(Path(directory), [])
            with self.assertRaises(RuntimeError):
                icon_problems(directory)
