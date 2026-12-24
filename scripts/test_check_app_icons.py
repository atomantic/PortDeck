"""Deployment regression: transparent icons are caught before Apple rejects the upload."""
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


class CheckIconsTests(unittest.TestCase):
    def test_committed_app_icons_are_opaque(self):
        self.assertEqual(rejected_icons(APP_ICONS), [])

    def test_only_transparent_or_non_png_icons_are_rejected(self):
        palette = (b"PLTE", bytes([1, 2, 3]))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "opaque.png").write_bytes(png(RGB, bytes([1, 2, 3])))
            (root / "opaque-palette.png").write_bytes(png(PALETTE, b"\0", palette))
            (root / "alpha.png").write_bytes(png(RGBA, bytes([255, 0, 0, 128])))
            (root / "alpha hasAlpha: no.png").write_bytes(png(RGBA, bytes([255, 0, 0, 128])))
            (root / "alpha-palette.png").write_bytes(png(PALETTE, b"\0", palette, (b"tRNS", b"\x80")))
            (root / "broken.png").write_bytes(b"\x89PNG\r\n\x1a\nnot an image")
            subprocess.run(["/usr/bin/sips", "-s", "format", "jpeg", str(root / "opaque.png"),
                            "--out", str(root / "jpeg.png")], check=True, capture_output=True)
            self.assertEqual((root / "jpeg.png").read_bytes()[:2], b"\xff\xd8")
            self.assertEqual([icon.name for icon in rejected_icons(root)],
                             ["alpha hasAlpha: no.png", "alpha-palette.png", "alpha.png", "broken.png", "jpeg.png"])

    def test_missing_icons_are_an_error(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(RuntimeError):
                rejected_icons(directory)
