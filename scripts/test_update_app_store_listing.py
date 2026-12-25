"""Offline regression tests for App Store screenshot reuse decisions."""

from __future__ import annotations

import contextlib
import hashlib
import io
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(Path(__file__).parent))
import update_app_store_listing as listing  # noqa: E402


class FakeClient:
    def __init__(self, existing_by_type: dict[str, list[dict[str, Any]]]) -> None:
        self.existing_by_type = existing_by_type
        self.calls: list[tuple[str, str, dict[str, Any] | None]] = []
        self.next_id = 0

    def get(self, path: str, params: dict[str, str] | None = None) -> dict[str, Any]:
        self.calls.append(("GET", path, params))
        if path.endswith("/appScreenshotSets"):
            return {"data": [
                {"id": f"set-{display_type}", "attributes": {"screenshotDisplayType": display_type}}
                for display_type in self.existing_by_type
            ]}
        if path.endswith("/appScreenshots") and "/appScreenshotSets/" in path:
            display_type = path.split("/appScreenshotSets/")[1].split("/")[0].removeprefix("set-")
            return {"data": self.existing_by_type[display_type]}
        if path.startswith("/appScreenshots/"):
            screenshot_id = path.rsplit("/", 1)[1]
            return {"data": {"id": screenshot_id, "attributes": {"assetDeliveryState": {"state": "COMPLETE"}}}}
        raise AssertionError(f"Unexpected GET {path}")

    def post(self, path: str, payload: dict[str, Any]) -> dict[str, Any]:
        self.calls.append(("POST", path, payload))
        self.next_id += 1
        resource_type = "appScreenshotSets" if path == "/appScreenshotSets" else "appScreenshots"
        return {"data": {"id": f"new-{self.next_id}", "attributes": {"uploadOperations": []}, "type": resource_type}}

    def patch(self, path: str, payload: dict[str, Any]) -> dict[str, Any]:
        self.calls.append(("PATCH", path, payload))
        return {}

    def delete(self, path: str) -> None:
        self.calls.append(("DELETE", path, None))


def screenshot(name: str, checksum: str | None, state: str = "COMPLETE") -> dict[str, Any]:
    attributes: dict[str, Any] = {"fileName": name, "assetDeliveryState": {"state": state}}
    if checksum is not None:
        attributes["sourceFileChecksum"] = checksum
    return {"id": f"old-{name}", "attributes": attributes}


class UploadScreenshotSetsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.local: dict[str, list[tuple[str, bytes]]] = {}
        for display_type, relative in listing.SCREENSHOT_SPECS.items():
            directory = self.root / relative
            directory.mkdir(parents=True)
            image = directory / "01-home.png"
            image.write_bytes(f"current image for {display_type}".encode())
            self.local[display_type] = [(image.name, image.read_bytes())]

    def tearDown(self) -> None:
        self.temp.cleanup()

    def existing(self, checksum_transform=lambda value: value, state: str = "COMPLETE") -> dict[str, list[dict[str, Any]]]:
        return {
            display_type: [
                screenshot(name, checksum_transform(hashlib.md5(content).hexdigest()), state)
                for name, content in entries
            ]
            for display_type, entries in self.local.items()
        }

    def run_upload(self, client: FakeClient, replace: bool = False) -> str:
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            listing.upload_screenshot_sets(client, "localization-id", self.root, replace)
        return output.getvalue()

    def test_matching_order_content_and_complete_sets_are_reused(self) -> None:
        client = FakeClient(self.existing(lambda checksum: checksum.upper()))
        output = self.run_upload(client)
        self.assertIn("Kept existing APP_IPHONE_67 screenshot set", output)
        self.assertIn("Kept existing APP_IPAD_PRO_3GEN_129 screenshot set", output)
        self.assertFalse(any(method in {"POST", "PATCH", "DELETE"} for method, _, _ in client.calls))

    def test_changed_bytes_with_same_filename_requires_explicit_replacement(self) -> None:
        existing = self.existing()
        existing["APP_IPHONE_67"][0]["attributes"]["sourceFileChecksum"] = hashlib.md5(b"old bytes").hexdigest()
        client = FakeClient(existing)
        with self.assertRaisesRegex(RuntimeError, "rerun with --replace-screenshots"):
            self.run_upload(client)
        self.assertFalse(any(method in {"POST", "PATCH", "DELETE"} for method, _, _ in client.calls))

    def test_missing_remote_checksum_requires_explicit_replacement(self) -> None:
        client = FakeClient(self.existing(lambda checksum: None))
        with self.assertRaisesRegex(RuntimeError, "rerun with --replace-screenshots"):
            self.run_upload(client)
        self.assertFalse(any(method in {"POST", "PATCH", "DELETE"} for method, _, _ in client.calls))

    def test_different_filename_is_not_reused(self) -> None:
        existing = self.existing()
        existing["APP_IPHONE_67"][0]["attributes"]["fileName"] = "old-home.png"
        client = FakeClient(existing)
        with self.assertRaisesRegex(RuntimeError, "rerun with --replace-screenshots"):
            self.run_upload(client)
        self.assertFalse(any(method in {"POST", "PATCH", "DELETE"} for method, _, _ in client.calls))

    def test_incomplete_delivery_is_not_reused(self) -> None:
        client = FakeClient(self.existing(state="PROCESSING"))
        with self.assertRaisesRegex(RuntimeError, "rerun with --replace-screenshots"):
            self.run_upload(client)
        self.assertFalse(any(method in {"POST", "PATCH", "DELETE"} for method, _, _ in client.calls))

    def test_order_mismatch_is_not_reused(self) -> None:
        for display_type, relative in listing.SCREENSHOT_SPECS.items():
            directory = self.root / relative
            second = directory / "02-next.png"
            second.write_bytes(f"second image for {display_type}".encode())
            self.local[display_type].append((second.name, second.read_bytes()))
        existing = self.existing()
        existing["APP_IPHONE_67"].reverse()
        client = FakeClient(existing)
        with self.assertRaisesRegex(RuntimeError, "rerun with --replace-screenshots"):
            self.run_upload(client)
        self.assertFalse(any(method in {"POST", "PATCH", "DELETE"} for method, _, _ in client.calls))

    def test_explicit_replacement_deletes_and_uploads_current_bytes(self) -> None:
        client = FakeClient(self.existing(lambda checksum: "stale"))
        self.run_upload(client, replace=True)
        deleted_sets = {path for method, path, _ in client.calls if method == "DELETE"}
        self.assertEqual(deleted_sets, {
            "/appScreenshotSets/set-APP_IPHONE_67",
            "/appScreenshotSets/set-APP_IPAD_PRO_3GEN_129",
        })
        uploaded_names = [
            payload["data"]["attributes"]["fileName"]
            for method, path, payload in client.calls
            if method == "POST" and path == "/appScreenshots"
        ]
        self.assertEqual(uploaded_names, ["01-home.png", "01-home.png"])
        checksum_patches = [
            payload["data"]["attributes"]["sourceFileChecksum"]
            for method, path, payload in client.calls
            if method == "PATCH" and path.startswith("/appScreenshots/")
        ]
        expected_checksums = [
            hashlib.md5(content).hexdigest()  # noqa: S324 - required by App Store Connect
            for display_type in listing.SCREENSHOT_SPECS
            for _, content in self.local[display_type]
        ]
        self.assertEqual(checksum_patches, expected_checksums)
        self.assertEqual(sum(method == "PATCH" for method, _, _ in client.calls), 4)


class MarketingVersionTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.project = Path(self.temp.name) / "project.yml"
        patcher = mock.patch.object(listing, "PROJECT_FILE", self.project)
        patcher.start()
        self.addCleanup(patcher.stop)

    def tearDown(self) -> None:
        self.temp.cleanup()

    def write_project(self, setting_line: str) -> None:
        self.project.write_text(f"name: PortDeck\nsettings:\n  base:\n    {setting_line}\n    CURRENT_PROJECT_VERSION: 3\n")

    def test_reads_unquoted_double_quoted_single_quoted_and_trailing_comment(self) -> None:
        cases = {
            "MARKETING_VERSION: 4.5.6": "4.5.6",
            'MARKETING_VERSION: "4.5.6"': "4.5.6",
            "MARKETING_VERSION: '4.5.6'": "4.5.6",
            'MARKETING_VERSION: "4.5.6"  # shipped build': "4.5.6",
            "MARKETING_VERSION: 4.5.6 # shipped build": "4.5.6",
        }
        for line, expected in cases.items():
            with self.subTest(line=line):
                self.write_project(line)
                self.assertEqual(listing.read_marketing_version(), expected)

    def test_missing_value_is_a_clear_error(self) -> None:
        for line in ("MARKETING_VERSION:", 'MARKETING_VERSION: ""', "MARKETING_VERSION: # none"):
            with self.subTest(line=line):
                self.write_project(line)
                with self.assertRaisesRegex(RuntimeError, "MARKETING_VERSION has no value"):
                    listing.read_marketing_version()

    def test_non_version_values_are_rejected_locally(self) -> None:
        for line in (
            "MARKETING_VERSION: ~",
            "MARKETING_VERSION: null",
            "MARKETING_VERSION: $(VERSION)",
            "MARKETING_VERSION: 9.8.7#draft",
        ):
            with self.subTest(line=line):
                self.write_project(line)
                with self.assertRaisesRegex(RuntimeError, "not a dotted version number"):
                    listing.read_marketing_version()

    def test_only_project_settings_base_is_read(self) -> None:
        self.project.write_text(
            'targets:\n  Ext:\n    settings:\n      MARKETING_VERSION: "2.0.0"\n'
            'settings:\n  base:\n    MARKETING_VERSION: "1.1.0" # project\n'
        )
        self.assertEqual(listing.read_marketing_version(), "1.1.0")

    def test_comments_and_block_scalars_do_not_hide_or_fake_the_version(self) -> None:
        self.project.write_text(
            "settings:\n"
            "# column-zero comment before base\n"
            "  base:\n"
            "    OTHER_FLAGS: |\n"
            "      MARKETING_VERSION: 9.9.9\n"
            "    # comment aligned with keys\n"
            '    MARKETING_VERSION: "1.1.0"\n'
        )
        self.assertEqual(listing.read_marketing_version(), "1.1.0")

    def test_base_must_be_a_direct_child_of_root_settings(self) -> None:
        self.project.write_text(
            'settings:\n  configs:\n    base:\n      MARKETING_VERSION: "9.9.9"\n'
            '  base:\n    MARKETING_VERSION: "1.1.0"\n'
        )
        self.assertEqual(listing.read_marketing_version(), "1.1.0")

    def test_quoted_root_and_base_keys_are_accepted(self) -> None:
        self.project.write_text('"settings":\n  "base":\n    MARKETING_VERSION: "1.1.0"\n')
        self.assertEqual(listing.read_marketing_version(), "1.1.0")

    def test_flow_mapping_fails_closed(self) -> None:
        self.project.write_text('settings: {base: {MARKETING_VERSION: "1.1.0"}}\n')
        with self.assertRaisesRegex(RuntimeError, "not found in settings.base"):
            listing.read_marketing_version()

    def test_quoted_version_key_is_accepted(self) -> None:
        self.write_project('"MARKETING_VERSION": "1.2.3"')
        self.assertEqual(listing.read_marketing_version(), "1.2.3")

    def test_multi_line_value_is_rejected(self) -> None:
        self.write_project("MARKETING_VERSION: 1.2.3\n      draft")
        with self.assertRaisesRegex(RuntimeError, "single-line value"):
            listing.read_marketing_version()

    def test_target_only_setting_is_not_used(self) -> None:
        self.project.write_text('targets:\n  Ext:\n    settings:\n      MARKETING_VERSION: "2.0.0"\n')
        with self.assertRaisesRegex(RuntimeError, "not found in settings.base"):
            listing.read_marketing_version()

    def test_duplicate_setting_in_base_is_ambiguous(self) -> None:
        self.write_project('MARKETING_VERSION: "1.1.0"\n    MARKETING_VERSION: "1.2.0"')
        with self.assertRaisesRegex(RuntimeError, "set more than once"):
            listing.read_marketing_version()

    def test_missing_key_is_a_clear_error(self) -> None:
        self.project.write_text("name: PortDeck\nsettings:\n  base:\n    CURRENT_PROJECT_VERSION: 3\n")
        with self.assertRaisesRegex(RuntimeError, "MARKETING_VERSION not found"):
            listing.read_marketing_version()

    def test_missing_file_is_a_clear_error(self) -> None:
        with self.assertRaisesRegex(RuntimeError, "Project file not found"):
            listing.read_marketing_version()


class RepositoryProjectTests(unittest.TestCase):
    def test_default_path_is_repository_project_yml(self) -> None:
        self.assertEqual(listing.PROJECT_FILE, ROOT / "project.yml")
        self.assertRegex(listing.read_marketing_version(), r"^\d+(\.\d+)*$")


class MainVersionTests(unittest.TestCase):
    """Drives main() with a fake client; every network step is stubbed."""

    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.project = Path(self.temp.name) / "project.yml"
        self.project.write_text('settings:\n  base:\n    MARKETING_VERSION: "9.8.7"\n')
        self.client = FakeClient({})
        self.patches = {
            "PROJECT_FILE": mock.patch.object(listing, "PROJECT_FILE", self.project),
            "load_env": mock.patch.object(listing, "load_env", return_value={
                "APPSTORE_API_KEY_ID": "key", "APPSTORE_ISSUER_ID": "issuer",
                "APPSTORE_API_PRIVATE_KEY_PATH": "/unused.p8",
            }),
            "sign_token": mock.patch.object(listing, "sign_token", return_value="token"),
            "AppStoreConnect": mock.patch.object(listing, "AppStoreConnect", return_value=self.client),
            "parse_metadata": mock.patch.object(listing, "parse_metadata", return_value={"review_notes": ""}),
            "update_listing": mock.patch.object(listing, "update_listing"),
            "find_app": mock.patch.object(listing, "find_app", return_value={"id": "app-1"}),
            "find_app_info": mock.patch.object(listing, "find_app_info", return_value={"id": "info-1"}),
            "find_app_info_localization": mock.patch.object(listing, "find_app_info_localization", return_value={"id": "infoloc-1"}),
            "find_version": mock.patch.object(listing, "find_version", return_value={"id": "version-1"}),
            "find_version_localization": mock.patch.object(listing, "find_version_localization", return_value={"id": "loc-1"}),
        }
        self.mocks = {name: patcher.start() for name, patcher in self.patches.items()}
        for patcher in self.patches.values():
            self.addCleanup(patcher.stop)
        self.client.get = self.fake_get
        self.addCleanup(self.temp.cleanup)

    def fake_get(self, path: str, params: dict[str, str] | None = None) -> dict[str, Any]:
        self.client.calls.append(("GET", path, params))
        if path == "/builds":
            return {"data": [{"id": "build-20"}]}
        raise AssertionError(f"Unexpected GET {path}")

    def run_main(self, *args: str) -> str:
        output = io.StringIO()
        with mock.patch.object(sys, "argv", ["update_app_store_listing.py", *args]), \
                contextlib.redirect_stdout(output):
            result = listing.main()
        self.assertEqual(result, 0)
        return output.getvalue()

    def test_default_uses_marketing_version_from_project(self) -> None:
        output = self.run_main("--build-number", "20", "--skip-screenshots", "--skip-age-rating", "--skip-review-detail")
        self.assertEqual(self.mocks["find_version"].call_args.args[2], "9.8.7")
        self.assertIn("Selected build 20 for App Store version 9.8.7", output)
        self.assertIn(("PATCH", "/appStoreVersions/version-1", {
            "data": {"type": "appStoreVersions", "id": "version-1",
                     "relationships": {"build": {"data": {"type": "builds", "id": "build-20"}}}}
        }), self.client.calls)

    def test_version_override_wins_and_does_not_read_project(self) -> None:
        self.project.unlink()
        output = self.run_main("--version", "2.3.4", "--build-number", "20", "--skip-screenshots",
                               "--skip-age-rating", "--skip-review-detail")
        self.assertEqual(self.mocks["find_version"].call_args.args[2], "2.3.4")
        self.assertIn("Selected build 20 for App Store version 2.3.4", output)
        self.assertNotIn("9.8.7", output)

    def test_confirmation_line_is_printed_only_with_build_number(self) -> None:
        output = self.run_main("--skip-screenshots", "--skip-age-rating", "--skip-review-detail")
        self.assertNotIn("Selected build", output)
        self.assertEqual(self.mocks["find_version"].call_args.args[2], "9.8.7")


if __name__ == "__main__":
    unittest.main()
