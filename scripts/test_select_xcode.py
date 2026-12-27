"""Xcode selection: the newest stable Xcode_<version>.app wins; pre-releases and other names are ignored."""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "select_xcode.sh"


class SelectXcodeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name).resolve()
        self.apps = root / "Apps folder"
        self.apps.mkdir()
        self.log = root / "xcode-select.log"
        self.fake_select = root / "fake-xcode-select"
        self.fake_select.write_text(f'#!/bin/sh\nprintf "%s\\n" "$@" >> "{self.log}"\n')
        self.fake_select.chmod(0o755)

    def tearDown(self):
        self.tmp.cleanup()

    def make_xcode(self, name):
        (self.apps / name).mkdir()

    def run_select(self):
        env = {**os.environ, "XCODE_APPLICATIONS_DIR": str(self.apps),
               "XCODE_SELECT_COMMAND": str(self.fake_select)}
        return subprocess.run(["/bin/bash", str(SCRIPT)], env=env, capture_output=True, text=True)

    def test_numeric_ordering_picks_26_10_over_26_9(self):
        for name in ("Xcode_26.9.app", "Xcode_26.10.app", "Xcode_26.6.app"):
            self.make_xcode(name)
        result = self.run_select()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.log.read_text().splitlines(), ["-s", str(self.apps / "Xcode_26.10.app")])
        self.assertIn("Selected Xcode 26.10", result.stdout)

    def test_pre_release_copies_are_skipped(self):
        self.make_xcode("Xcode_26.6.app")
        self.make_xcode("Xcode_27.0_Release_Candidate.app")
        self.make_xcode("Xcode_27.0_beta.app")
        result = self.run_select()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.log.read_text().splitlines(), ["-s", str(self.apps / "Xcode_26.6.app")])

    def test_fails_clearly_without_a_stable_copy(self):
        self.make_xcode("Xcode_27.0_beta.app")
        self.make_xcode("Xcode.app")
        result = self.run_select()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no stable Xcode_<version>.app found", result.stderr)
        self.assertFalse(self.log.exists(), "xcode-select must not run without a stable copy")


if __name__ == "__main__":
    unittest.main()
