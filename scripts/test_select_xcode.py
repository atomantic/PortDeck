"""Xcode selection: the newest stable copy wins, pre-releases and unusable bundles are ignored."""
import os
import plistlib
import shutil
import subprocess
import tempfile
import sys
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "select_xcode.sh"


def make_xcode(apps, folder, version, build="17A100", license_type="GM", developer=True):
    contents = apps / folder / "Contents"
    (contents / "Resources").mkdir(parents=True)
    if developer:
        (contents / "Developer").mkdir()
    (contents / "version.plist").write_bytes(plistlib.dumps(
        {"CFBundleShortVersionString": version, "ProductBuildVersion": build}, fmt=plistlib.FMT_XML))
    if license_type is not None:
        (contents / "Resources" / "LicenseInfo.plist").write_bytes(plistlib.dumps(
            {"licenseType": license_type}, fmt=plistlib.FMT_XML))
    return apps / folder


@unittest.skipUnless(sys.platform == "darwin", "Apple plutil and Xcode bundle semantics require macOS")
class SelectXcodeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name).resolve()
        # The applications directory has a space in it, like paths on some machines.
        self.apps = root / "Apps folder"
        self.apps.mkdir()
        self.log = root / "xcode-select.log"
        # The fake lives in a directory with a space, like a relocated tool would.
        fake_dir = root / "fake tools"
        fake_dir.mkdir()
        self.fake_select = fake_dir / "fake-xcode-select"
        self.fake_select.write_text(f'#!/bin/sh\nprintf "%s\\n" "$@" >> "{self.log}"\n')
        self.fake_select.chmod(0o755)

    def tearDown(self):
        self.tmp.cleanup()

    def run_select(self, cwd=None, **overrides):
        env = {**os.environ, "XCODE_APPLICATIONS_DIR": str(self.apps),
               "XCODE_SELECT_COMMAND": str(self.fake_select), **overrides}
        return subprocess.run(["/bin/bash", str(SCRIPT)], cwd=cwd, env=env, capture_output=True, text=True)

    def selected_path(self):
        self.assertEqual(self.run_select().returncode, 0)
        return self.log.read_text().splitlines()[-1]

    def test_numeric_ordering_picks_26_10_over_26_9(self):
        make_xcode(self.apps, "Xcode_26.9.app", "26.9")
        make_xcode(self.apps, "Xcode_26.10.app", "26.10")
        make_xcode(self.apps, "Xcode_26.6.app", "26.6")
        self.assertEqual(self.selected_path(), str(self.apps / "Xcode_26.10.app"))

    def test_patch_versions_sort_after_their_minor_release(self):
        make_xcode(self.apps, "Xcode_26.6.app", "26.6")
        make_xcode(self.apps, "Xcode_26.6.1.app", "26.6.1")
        self.assertEqual(self.selected_path(), str(self.apps / "Xcode_26.6.1.app"))

    def test_beta_and_rc_copies_are_skipped_by_name(self):
        make_xcode(self.apps, "Xcode_26.6.app", "26.6")
        make_xcode(self.apps, "Xcode_27.0_beta.app", "27.0", license_type="Beta")
        make_xcode(self.apps, "Xcode_27.0_RC.app", "27.0")
        self.assertEqual(self.selected_path(), str(self.apps / "Xcode_26.6.app"))

    def test_beta_license_is_skipped_even_without_a_beta_name(self):
        make_xcode(self.apps, "Xcode_26.6.app", "26.6")
        make_xcode(self.apps, "Xcode_27.1.app", "27.1", license_type="Beta")
        make_xcode(self.apps, "Xcode_27.2.app", "27.2", license_type="Release Candidate")
        self.assertEqual(self.selected_path(), str(self.apps / "Xcode_26.6.app"))

    def test_bundle_without_license_info_is_not_stable(self):
        make_xcode(self.apps, "Xcode_26.6.app", "26.6")
        make_xcode(self.apps, "Xcode_27.0.app", "27.0", license_type=None)
        self.assertEqual(self.selected_path(), str(self.apps / "Xcode_26.6.app"))

    def test_newer_bundle_without_developer_directory_falls_back(self):
        make_xcode(self.apps, "Xcode_26.6.app", "26.6")
        make_xcode(self.apps, "Xcode_27.0.app", "27.0", developer=False)
        self.assertEqual(self.selected_path(), str(self.apps / "Xcode_26.6.app"))

    def test_rc_with_space_delimited_name_is_skipped_even_with_gm_license(self):
        make_xcode(self.apps, "Xcode_26.6.app", "26.6")
        make_xcode(self.apps, "Xcode 27.0 RC 2.app", "27.0", license_type="GM")
        self.assertEqual(self.selected_path(), str(self.apps / "Xcode_26.6.app"))

    def test_same_version_picks_the_numerically_newest_build(self):
        make_xcode(self.apps, "Xcode_a.app", "26.6", build="17A100")
        make_xcode(self.apps, "Xcode_b.app", "26.6", build="17A99")
        make_xcode(self.apps, "Xcode_c.app", "26.6", build="9Z999")
        self.assertEqual(self.selected_path(), str(self.apps / "Xcode_a.app"))

    def test_symlink_to_the_only_installation_selects_its_target(self):
        elsewhere = self.apps.parent / "elsewhere"
        real = make_xcode(elsewhere, "Developer Tools.app", "26.6")
        (self.apps / "Xcode.app").symlink_to(real)
        self.assertEqual(self.selected_path(), str(real))

    def test_symlink_to_a_beta_copy_is_skipped(self):
        make_xcode(self.apps, "Xcode_26.6.app", "26.6")
        beta = make_xcode(self.apps, "Xcode_27.0_beta.app", "27.0")
        (self.apps / "Xcode.app").symlink_to(beta)
        self.assertEqual(self.selected_path(), str(self.apps / "Xcode_26.6.app"))

    def test_spelled_out_release_candidate_name_is_skipped(self):
        make_xcode(self.apps, "Xcode_26.6.app", "26.6")
        make_xcode(self.apps, "Xcode 27.0 Release Candidate.app", "27.0")
        self.assertEqual(self.selected_path(), str(self.apps / "Xcode_26.6.app"))

    def test_symlink_resolves_with_a_relative_directory_and_cdpath(self):
        real = make_xcode(self.apps.parent / "elsewhere", "Developer Tools.app", "26.6")
        (self.apps / "Xcode.app").symlink_to(real)
        result = self.run_select(cwd=self.apps.parent, XCODE_APPLICATIONS_DIR=self.apps.name, CDPATH=str(self.apps.parent))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.log.read_text().splitlines(), ["-s", str(real)])

    def test_path_with_a_tab_is_passed_intact(self):
        real = make_xcode(self.apps, "Xcode\t26.6.app", "26.6")
        self.assertEqual(self.selected_path(), str(real))

    def test_symlinked_duplicate_selects_the_real_bundle(self):
        real = make_xcode(self.apps, "Xcode_26.6.app", "26.6")
        (self.apps / "Xcode.app").symlink_to(real)
        self.assertEqual(self.selected_path(), str(real))

    def test_path_with_spaces_is_passed_to_xcode_select_intact(self):
        make_xcode(self.apps, "Xcode 26.10 Final.app", "26.10")
        self.assertEqual(self.selected_path(), str(self.apps / "Xcode 26.10 Final.app"))

    def test_reports_selected_version_and_build(self):
        make_xcode(self.apps, "Xcode_26.6.app", "26.6", build="17F113")
        result = self.run_select()
        self.assertEqual(result.returncode, 0)
        self.assertIn("Selected Xcode 26.6 (17F113)", result.stdout)

    def test_fails_clearly_when_no_stable_xcode_is_installed(self):
        make_xcode(self.apps, "Xcode_27.0_beta.app", "27.0", license_type="Beta")
        result = self.run_select()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no stable Xcode found", result.stderr)
        self.assertFalse(self.log.exists(), "xcode-select must not run without a stable copy")

    def test_fails_clearly_when_applications_directory_is_empty(self):
        result = self.run_select()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no stable Xcode found", result.stderr)


if __name__ == "__main__":
    unittest.main()
