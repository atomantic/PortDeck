"""Tests for scripts/upload_testflight.sh using a stub xcrun executable."""
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("upload_testflight.sh")


class UploadTestFlightTests(unittest.TestCase):
    def run_upload(self, stub_body, *, env_overrides=None, create_package=True, extra_args=None):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            args_log = root / "xcrun_args.txt"
            stub = bin_dir / "xcrun"
            stub.write_text(
                "#!/usr/bin/env bash\n"
                f'printf "%s\\n" "$@" > "{args_log}"\n'
                f"{stub_body}\n"
            )
            stub.chmod(stub.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

            package = root / "PortDeck.ipa"
            if create_package:
                package.write_bytes(b"stub-ipa")

            env = os.environ.copy()
            env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
            env["APPSTORE_API_KEY_ID"] = "KEY1234567"
            env["APPSTORE_ISSUER_ID"] = "00000000-0000-0000-0000-000000000000"
            if env_overrides:
                for key, value in env_overrides.items():
                    if value is None:
                        env.pop(key, None)
                    else:
                        env[key] = value

            cmd = [str(SCRIPT), str(package)] if extra_args is None else [str(SCRIPT), *extra_args]
            result = subprocess.run(cmd, env=env, capture_output=True, text=True)
            recorded_args = args_log.read_text().splitlines() if args_log.exists() else None
            return result, recorded_args, str(package)

    def test_clean_upload_succeeds_and_ignores_retry_error_lines(self):
        stub_body = (
            'echo "ERROR: transient network retry"\n'
            'echo "UPLOAD SUCCEEDED with no errors."\n'
            "exit 0"
        )
        result, recorded_args, package = self.run_upload(stub_body)
        self.assertEqual(result.returncode, 0, msg=result.stdout + result.stderr)
        self.assertEqual(
            recorded_args,
            [
                "altool",
                "--upload-package",
                "--file",
                package,
                "--apiKey",
                "KEY1234567",
                "--apiIssuer",
                "00000000-0000-0000-0000-000000000000",
            ],
        )

    def test_failure_banner_with_exit_zero_fails_script(self):
        banners = [
            "UPLOAD FAILED with 1 error.",
            "Validation failed (409) Invalid bundle version",
            'ERROR ITMS-90000: "Redundant Binary Upload"',
            "product-errors = ( { code = 409; } );",
        ]
        for banner in banners:
            with self.subTest(banner=banner):
                result, _, _ = self.run_upload(f'echo {banner!r} >&2\nexit 0')
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("TestFlight upload failed", result.stderr)

    def test_zero_exit_without_success_confirmation_fails_script(self):
        cases = [
            ("empty output", "exit 0"),
            (
                "retry messages only",
                'echo "ERROR: transient network retry" >&2\n'
                'echo "ERROR: Checksums do not match, retrying" >&2\n'
                "exit 0",
            ),
        ]
        for label, stub_body in cases:
            with self.subTest(case=label):
                result, _, _ = self.run_upload(stub_body)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("did not confirm success", result.stderr)

    def test_nonzero_xcrun_exit_fails_script(self):
        result, _, _ = self.run_upload('echo "altool crashed" >&2\nexit 1')
        self.assertNotEqual(result.returncode, 0)

    def test_missing_package_or_credentials_fails_without_running_xcrun(self):
        result, recorded_args, _ = self.run_upload("exit 0", create_package=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIsNone(recorded_args)

        for missing_var in ("APPSTORE_API_KEY_ID", "APPSTORE_ISSUER_ID"):
            with self.subTest(missing_var=missing_var):
                result, recorded_args, _ = self.run_upload(
                    "exit 0", env_overrides={missing_var: None}
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIsNone(recorded_args)

        result, recorded_args, _ = self.run_upload("exit 0", extra_args=[])
        self.assertNotEqual(result.returncode, 0)
        self.assertIsNone(recorded_args)
