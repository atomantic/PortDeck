"""Deployment regression: transparent icons are caught before Apple rejects the upload."""
import json
import struct
import tempfile
import unittest
import zlib
from pathlib import Path
from check_app_icons import icon_problems

APP_ICONS = Path(__file__).resolve().parents[1] / "PortDeck/Assets.xcassets/AppIcon.appiconset"
RGB, RGBA = 2, 6


def png(color_type, *extra_chunks):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    size = 4
    pixels = bytes(size * (1 + size * 4))
    return b"".join([
        b"\x89PNG\r\n\x1a\n",
        chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, color_type, 0, 0, 0)),
        *(chunk(kind, data) for kind, data in extra_chunks),
        chunk(b"IDAT", zlib.compress(pixels)),
        chunk(b"IEND", b""),
    ])


def write_catalog(root, names):
    images = [{"filename": name, "size": "1024x1024"} for name in names]
    images.append({"idiom": "universal", "size": "1024x1024"})
    (root / "Contents.json").write_text(json.dumps({"images": images}))


class CheckIconsTests(unittest.TestCase):
    def test_committed_app_icons_are_opaque(self):
        self.assertEqual(icon_problems(APP_ICONS), {})

    def test_opaque_icon_passes_and_transparent_icons_are_reported(self):
        icons = {
            "opaque.png": (png(RGB), None),
            "alpha-channel.png": (png(RGBA), "has transparency"),
            "color-key.png": (png(RGB, (b"tRNS", bytes(6))), "has transparency"),
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, (data, _) in icons.items():
                (root / name).write_bytes(data)
            write_catalog(root, icons)
            self.assertEqual(icon_problems(root),
                             {name: problem for name, (_, problem) in icons.items() if problem})

    def test_catalog_without_icons_is_an_error(self):
        with tempfile.TemporaryDirectory() as directory:
            write_catalog(Path(directory), [])
            with self.assertRaises(RuntimeError):
                icon_problems(directory)
