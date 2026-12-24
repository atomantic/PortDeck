"""Deployment regression: transparent icons are caught before Apple rejects the upload."""
import json
import struct
import subprocess
import tempfile
import unittest
import zlib
from pathlib import Path
from check_app_icons import rejected_icons

APP_ICONS = Path(__file__).resolve().parents[1] / "PortDeck/Assets.xcassets/AppIcon.appiconset"
RGB, PALETTE, RGBA = 2, 3, 6


def png(color_type, pixel, *extra_chunks):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    return b"".join([
        b"\x89PNG\r\n\x1a\n",
        chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, color_type, 0, 0, 0)),
        *(chunk(kind, data) for kind, data in extra_chunks),
        chunk(b"IDAT", zlib.compress(b"\0" + pixel)),
        chunk(b"IEND", b""),
    ])


def write_catalog(root, *names):
    images = [{"filename": name} for name in names] + [{"idiom": "universal"}]
    (root / "Contents.json").write_text(json.dumps({"images": images}))


class CheckIconsTests(unittest.TestCase):
    def test_committed_app_icons_are_opaque(self):
        self.assertEqual(rejected_icons(APP_ICONS), [])

    def test_only_transparent_or_non_png_icons_are_rejected(self):
        palette = (b"PLTE", bytes([1, 2, 3]))
        transparent = png(RGBA, bytes([255, 0, 0, 128]))
        opaque = {
            "opaque.png": png(RGB, bytes([1, 2, 3])),
            "opaque-palette.png": png(PALETTE, b"\0", palette),
        }
        unusable = {
            "alpha.PNG": transparent,
            "alpha hasAlpha: no.png": transparent,
            "alpha-palette.png": png(PALETTE, b"\0", palette, (b"tRNS", b"\x80")),
            "broken.png": b"\x89PNG\r\n\x1a\nnot an image",
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, data in {**opaque, **unusable, "unreferenced.png": transparent}.items():
                (root / name).write_bytes(data)
            subprocess.run(["/usr/bin/sips", "-s", "format", "jpeg", str(root / "opaque.png"),
                            "--out", str(root / "jpeg.png")], check=True, capture_output=True)
            self.assertEqual((root / "jpeg.png").read_bytes()[:2], b"\xff\xd8")
            write_catalog(root, *opaque, *unusable, "jpeg.png")
            self.assertEqual([icon.name for icon in rejected_icons(root)], [*unusable, "jpeg.png"])

    def test_catalog_without_icons_is_an_error(self):
        with tempfile.TemporaryDirectory() as directory:
            write_catalog(Path(directory))
            with self.assertRaises(RuntimeError):
                rejected_icons(directory)
