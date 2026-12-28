"""Test local native command and simulator selection contracts with mocked tools."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("test-native.sh")
SHUTDOWN = "11111111-1111-1111-1111-111111111111"
BOOTED = "22222222-2222-2222-2222-222222222222"
CUSTOM = "33333333-3333-3333-3333-333333333333"
UI_TESTS = [
    "-only-testing:PortDeckUITests/PortDeckUITests/testOfflineDemoCanBeEnteredAndExited",
    "-only-testing:PortDeckUITests/PortDeckUITests/testOfflineDemoCanBeEnteredFromSettingsWithoutLogin",
]


def device(name, udid, state="Shutdown", available=True):
    return {"name": name, "udid": udid, "state": state, "isAvailable": available,
            "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"}


class NativeScriptTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.repo = root / "checkout with spaces"
        (self.repo / "scripts").mkdir(parents=True)
        shutil.copy2(SCRIPT, self.repo / "scripts")
        self.home = root / "home"
        self.home.mkdir()
        self.bin = root / "bin"
        self.bin.mkdir()
        self.log = root / "calls.jsonl"
        self.inventory = root / "inventory.json"
        self.write_inventory([
            device("iPhone 17 Pro", BOOTED, "Booted"),
            device("iPhone 17 Pro", SHUTDOWN),
            device("iPhone Custom", CUSTOM),
        ])
        mock = '''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
name = Path(sys.argv[0]).name
with open(os.environ["MOCK_LOG"], "a") as f:
    print(json.dumps([name, *sys.argv[1:]]), file=f)
if name == "xcrun":
    assert sys.argv[1:] == ["simctl", "list", "devices", "available", "--json"]
    print(Path(os.environ["MOCK_INVENTORY"]).read_text())
if name == "xcodebuild":
    ui_phase = any(arg.startswith("-only-testing:PortDeckUITests/") for arg in sys.argv)
    if os.environ.get("MOCK_FAIL") == ("ui" if ui_phase else "unit"):
        sys.exit(7)
'''
        for path in [*(self.bin / c for c in ("xcrun", "xcodegen", "xcodebuild")),
                     self.repo / "scripts/build_tailcat_bridge.sh"]:
            path.write_text(mock)
            path.chmod(0o755)
        self.env = {**os.environ, "HOME": str(self.home),
                    "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
                    "MOCK_LOG": str(self.log), "MOCK_INVENTORY": str(self.inventory)}
        self.env.pop("SLASHDO_NATIVE_XCODE", None)
        self.env.pop("PORTDECK_TEST_SIMULATOR_ID", None)

    def write_inventory(self, devices):
        self.inventory.write_text(json.dumps({"devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4": devices,
        }}))

    def invoke(self, *args, **overrides):
        return subprocess.run(["bash", str(self.repo / "scripts/test-native.sh"), *args],
                              cwd=self.home, env={**self.env, **overrides},
                              capture_output=True, text=True, timeout=10)

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def builds(self):
        return [call for call in self.calls() if call[0] == "xcodebuild"]

    def helper(self, path):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('#!/bin/bash\necho "mock shared lane" >&2\nexec xcodebuild "$@"\n')
        return path

    def assert_test(self, call, selectors, udid=SHUTDOWN):
        self.assertEqual(call[1], "test")
        self.assertEqual([x for x in call if x.startswith("-only-testing:")], selectors)
        self.assertEqual(call[call.index("-scheme") + 1], "PortDeck")
        self.assertEqual(call[call.index("-destination") + 1], f"platform=iOS Simulator,id={udid}")
        self.assertEqual(call[call.index("-derivedDataPath") + 1], str(self.repo / ".build/TestDerivedData"))
        self.assertEqual(call[call.index("-jobs") + 1], "3")
        self.assertEqual(call[call.index("-parallel-testing-enabled") + 1], "NO")
        self.assertIn("CODE_SIGNING_ALLOWED=NO", call)

    def test_complete_gate_builds_bridge_then_both_phases_with_same_destination(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("without a host-wide lock", result.stderr)
        self.assertEqual([c[0] for c in self.calls()],
                         ["xcrun", "build_tailcat_bridge.sh", "xcodegen", "xcodebuild", "xcodebuild"])
        unit, ui = self.builds()
        self.assert_test(unit, ["-only-testing:PortDeckTests"])
        self.assert_test(ui, UI_TESTS)

    def test_explicit_helper_covers_both_phases_no_regeneration(self):
        helper = self.helper(self.home / "native helper.sh")
        result = self.invoke("--project-ready", SLASHDO_NATIVE_XCODE=str(helper))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr.count("mock shared lane"), 2)
        self.assertEqual([c[0] for c in self.calls()], ["xcrun", "xcodebuild", "xcodebuild"])
        unit, ui = self.builds()
        self.assert_test(unit, ["-only-testing:PortDeckTests"])
        self.assert_test(ui, UI_TESTS)

    def test_auto_helper_unit_only(self):
        self.helper(self.home / ".codex/skills/do-pr/lib/native-xcode.sh")
        result = self.invoke("--project-ready", "--unit-only")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("mock shared lane", result.stderr)
        self.assertEqual(len(self.builds()), 1)
        self.assert_test(self.builds()[0], ["-only-testing:PortDeckTests"])

    def test_invalid_helper_never_falls_back(self):
        self.helper(self.home / ".claude/lib/native-xcode.sh")
        result = self.invoke(SLASHDO_NATIVE_XCODE=str(self.home / "missing"))
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.calls(), [])

    def test_focus_implies_unit_only_and_explicit_custom_udid(self):
        result = self.invoke("--project-ready", "--only-testing", "PortDeckTests/ReadingTests/testOne",
                             "--simulator-id", CUSTOM)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.builds()), 1)
        self.assert_test(self.builds()[0], ["-only-testing:PortDeckTests/ReadingTests/testOne"], CUSTOM)

    def test_explicit_deploy_environment_override_keeps_full_gate(self):
        result = self.invoke("--project-ready", PORTDECK_TEST_SIMULATOR_ID=CUSTOM)
        self.assertEqual(result.returncode, 0, result.stderr)
        unit, ui = self.builds()
        self.assert_test(unit, ["-only-testing:PortDeckTests"], CUSTOM)
        self.assert_test(ui, UI_TESTS, CUSTOM)

    def test_fallback_preserves_prebooted(self):
        self.write_inventory([device("iPhone 17 Pro", BOOTED, "Booted")])
        result = self.invoke("--project-ready", "--unit-only")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([c[0] for c in self.calls()], ["xcrun", "xcodebuild"])
        self.assert_test(self.builds()[0], ["-only-testing:PortDeckTests"], BOOTED)

    def test_no_stock_candidate_fails_before_preparation(self):
        self.write_inventory([device("iPhone Custom", CUSTOM), device("iPhone 17 Pro", SHUTDOWN, available=False)])
        result = self.invoke()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("No available matching", result.stderr)
        self.assertEqual([c[0] for c in self.calls()], ["xcrun"])

    def test_legacy_inventory_without_type_does_not_choose_renamed_device(self):
        custom = device("iPhone Custom", CUSTOM)
        stock = device("iPhone 17 Pro", SHUTDOWN)
        del custom["deviceTypeIdentifier"], stock["deviceTypeIdentifier"]
        self.write_inventory([custom, stock])
        result = self.invoke("--project-ready", "--unit-only")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_test(self.builds()[0], ["-only-testing:PortDeckTests"])

    def test_unit_failure_stops_before_ui(self):
        result = self.invoke("--project-ready", MOCK_FAIL="unit")
        self.assertEqual(result.returncode, 7)
        self.assertEqual(len(self.builds()), 1)

    def test_ui_failure_propagates_via_helper(self):
        helper = self.helper(self.home / "native-xcode.sh")
        result = self.invoke("--project-ready", SLASHDO_NATIVE_XCODE=str(helper), MOCK_FAIL="ui")
        self.assertEqual(result.returncode, 7)
        self.assertEqual(len(self.builds()), 2)

    def test_invalid_focus_does_not_run_tools(self):
        result = self.invoke("--only-testing", "PortDeckUITests/Suite")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.calls(), [])


if __name__ == "__main__":
    unittest.main()
