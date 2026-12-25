import copy
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import run_ci_tests as ci


def results():
    bundles = []
    for bundle, names in (("PortDeckTests", ci.NATIVE_TESTS), ("PortDeckUITests", ci.UI_TESTS)):
        suites = {}
        for name in names:
            suite, method = name.split("/")
            suites.setdefault(suite, []).append({"nodeType": "Test Case", "name": method, "result": "Passed", "durationInSeconds": 0.1})
        bundles.append({"nodeType": "Unit test bundle" if bundle == "PortDeckTests" else "UI test bundle", "name": bundle,
                        "children": [{"nodeType": "Test Suite", "name": suite, "children": cases} for suite, cases in suites.items()]})
    total = len(ci.NATIVE_TESTS) + len(ci.UI_TESTS)
    return {"failedTests": 0, "skippedTests": 0, "passedTests": total, "totalTestCount": total}, {"testNodes": bundles}


class SimulatorSelectionTests(unittest.TestCase):
    def test_device_specific_ios_runtime_uses_its_numeric_version(self):
        prefix = "com.apple.CoreSimulator.SimRuntime.iOS-"
        devices = {
            prefix + "26-5": [dict(name="iPhone 17", udid="old", isAvailable=True)],
            prefix + "27-2-iPhone19-4": [dict(name="iPhone 18", udid="new", isAvailable=True)],
        }
        self.assertEqual(ci.select_ios_simulator(devices), "new")
        devices[prefix + "27-2-1"] = [dict(name="iPhone 18", udid="patch", isAvailable=True)]
        self.assertEqual(ci.select_ios_simulator(devices), "patch")


class CoverageGateTests(unittest.TestCase):
    def test_accepts_explicit_native_and_ui_passes(self):
        summary, tree = results()
        self.assertEqual(len(ci.verify_results(summary, tree)), len(ci.NATIVE_TESTS) + len(ci.UI_TESTS))

    def test_rejects_missing_native_even_when_aggregate_counts_pass(self):
        summary, tree = results()
        tree["testNodes"][0]["children"][0]["children"][0]["name"] = "testUnrelated()"
        with self.assertRaisesRegex(ValueError, "Required test did not pass"):
            ci.verify_results(summary, tree)

    def test_rejects_skip_failure_and_missing_ui(self):
        summary, tree = results()
        for result in ("Skipped", "Failed", "Expected Failure"):
            changed = copy.deepcopy(tree)
            changed["testNodes"][0]["children"][0]["children"][0]["result"] = result
            with self.subTest(result=result), self.assertRaises(ValueError):
                ci.verify_results(summary, changed)
        tree["testNodes"][1]["children"][0]["children"].pop()
        with self.assertRaises(ValueError):
            ci.verify_results(summary, tree)
        summary["skippedTests"] = 1
        with self.assertRaises(ValueError):
            ci.verify_results(summary, tree)

    def test_rejects_duplicate_or_inconsistent_results(self):
        summary, tree = results()
        tree["testNodes"].append(tree["testNodes"][0])
        with self.assertRaisesRegex(ValueError, "Duplicate"):
            ci.verify_results(summary, tree)
        summary, tree = results()
        summary["totalTestCount"] = summary["passedTests"] = len(ci.NATIVE_TESTS) + len(ci.UI_TESTS) + 1
        with self.assertRaisesRegex(ValueError, "disagree"):
            ci.verify_results(summary, tree)


class PhaseTests(unittest.TestCase):
    def test_rejects_persistent_store_recovery_even_if_tests_pass(self):
        ci.verify_test_diagnostics("All tests passed")
        with self.assertRaisesRegex(ValueError, "Persistent-store parent directory"):
            ci.verify_test_diagnostics("CoreData: During recovery, parent directory path reported as missing\nAll tests passed")

    def test_failed_command_retains_status_and_log(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(ci, "EVIDENCE", Path(directory)):
            metrics = {}
            with self.assertRaises(subprocess.CalledProcessError):
                ci.run_phase("failure", ["/bin/sh", "-c", "echo diagnostic; exit 7"], 5, metrics)
            self.assertEqual(metrics["failure"]["status"], "failed")
            self.assertEqual((Path(directory) / "failure.log").read_text(), "diagnostic\n")

    def test_timeout_is_bounded_and_recorded(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(ci, "EVIDENCE", Path(directory)):
            metrics = {}
            with self.assertRaises(subprocess.TimeoutExpired):
                ci.run_phase("timeout", ["/bin/sleep", "30"], 0.01, metrics)
            self.assertEqual(metrics["timeout"]["status"], "timed out")
            self.assertLess(metrics["timeout"]["seconds"], 5)


if __name__ == "__main__":
    unittest.main()
