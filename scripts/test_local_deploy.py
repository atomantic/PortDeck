"""Run local deployment control flow using synthetic files and tools only."""
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "deploy.sh"


class LocalDeployTests(unittest.TestCase):
    def run_deploy(self, upload_success, processing_success=True):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            repo = root / "repo"
            repo.mkdir()
            home = root / "home"
            home.mkdir()
            bin_dir = root / "bin"
            bin_dir.mkdir()
            key = root / "fake.p8"
            key.write_text("not a credential")
            scripts = repo / "scripts"
            scripts.mkdir()
            project = repo / "PortDeck.xcodeproj"
            project.mkdir()
            shutil.copy2(SCRIPT, repo / "deploy.sh")
            project_yml = b"name: PortDeck\n    CURRENT_PROJECT_VERSION: 14\n"
            pbx = b"original project bytes\n"
            (repo / "project.yml").write_bytes(project_yml)
            (project / "project.pbxproj").write_bytes(pbx)
            (project / "scheme").write_bytes(b"original scheme")
            (repo / ".gitignore").write_text("build/\n.env\n")
            (repo / ".env").write_text(
                f"APPSTORE_API_PRIVATE_KEY_PATH={shlex.quote(str(key))}\n"
                "APPSTORE_API_KEY_ID=FAKEKEY\nAPPSTORE_ISSUER_ID=FAKEISSUER\nTEAM_ID=FAKETEAM\n"
            )

            def executable(path, body):
                path.write_text("#!/bin/bash\nset -euo pipefail\n" + body + "\n")
                path.chmod(0o755)

            # No real App Store API, Go compilation, simulator, signing or upload.
            (scripts / "check_app_icons.py").write_text("pass\n")
            (scripts / "testflight_build.py").write_text(
                "import sys\n"
                "if sys.argv[1:] == ['next', '14']: print(21)\n"
                "elif sys.argv[1:] == ['wait', '21']: "
                f"sys.exit({0 if processing_success else 8})\n"
                "else: sys.exit(9)\n"
            )
            executable(scripts / "build_tailcat_bridge.sh", "exit 0")
            executable(bin_dir / "xcodegen",
                       'grep -q "CURRENT_PROJECT_VERSION: 21" project.yml\n'
                       'echo regenerated > PortDeck.xcodeproj/project.pbxproj\n'
                       'echo regenerated > PortDeck.xcodeproj/scheme')
            executable(bin_dir / "plutil", 'test -f "$2"')
            executable(bin_dir / "xcodebuild", """
if [[ "$1" == archive ]]; then
    mkdir -p build/PortDeck_iOS.xcarchive/Products/Applications/PortDeck.app
    touch build/PortDeck_iOS.xcarchive/Products/Applications/PortDeck.app/PrivacyInfo.xcprivacy
elif [[ "$1" == -exportArchive ]]; then
    mkdir -p build/export_ios
    touch build/export_ios/PortDeck.ipa
else
    exit 9
fi
""")
            executable(scripts / "upload_testflight.sh", f'test -f "$1"\nexit {0 if upload_success else 7}')

            env = {**os.environ, "HOME": str(home), "GIT_CONFIG_GLOBAL": "/dev/null",
                   "GIT_CONFIG_NOSYSTEM": "1", "PATH": f"{bin_dir}:{os.environ['PATH']}",
                   "PORTDECK_ENV_FILE": ".env"}

            def git(*args):
                return subprocess.check_output(["git", *args], cwd=repo, env=env,
                                               stderr=subprocess.DEVNULL).decode().strip()

            git("init")
            git("config", "user.name", "Fixture")
            git("config", "user.email", "fixture@example.invalid")
            git("add", ".")
            git("commit", "-m", "fixture")
            original_head = git("rev-parse", "HEAD")
            result = subprocess.run(["bash", "deploy.sh", "--skip-tests"], cwd=repo,
                                    env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, (0 if processing_success else 8) if upload_success else 7,
                             result.stdout + result.stderr)
            self.assertEqual(git("rev-parse", "HEAD"), original_head)
            self.assertEqual(git("status", "--porcelain"), "")
            self.assertEqual((repo / "project.yml").read_bytes(), project_yml)
            self.assertEqual((project / "project.pbxproj").read_bytes(), pbx)
            self.assertEqual((project / "scheme").read_bytes(), b"original scheme")
            if upload_success:
                self.assertIn("Build 21 submitted", result.stdout)
                self.assertEqual((repo / "build").exists(), not processing_success)
            else:
                self.assertNotIn("submitted to TestFlight", result.stdout)

    def test_success_restores_metadata_without_committing_or_pushing(self):
        self.run_deploy(True)

    def test_failed_upload_restores_metadata_and_preserves_failure_status(self):
        self.run_deploy(False)

    def test_processing_failure_restores_metadata_without_retrying_upload(self):
        self.run_deploy(True, False)
