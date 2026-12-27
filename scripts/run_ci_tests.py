#!/usr/bin/env python3
"""Build one signed simulator host; retain bounded phase and coverage evidence."""

import json
import os
from pathlib import Path
import signal
import subprocess
import time

from select_ios_simulator import select_ios_simulator

UI_TESTS = tuple(f"PortDeckUITests/{name}()" for name in (
    "testOfflineDemoCanBeEnteredAndExited",
    "testOfflineDemoCanBeEnteredFromSettingsWithoutLogin",
    "testDailyLogReminderSettingIsAvailable",
    "testTailcatSetupRejectsAnInvalidSecretLocally",
    "testPullToRefreshKeepsNeedsReviewSheetOpen",
))
EVIDENCE = Path("build/ci-evidence")
RESULT = EVIDENCE / "tests.xcresult"
# A cold hosted runner can take over a minute to open a completed result bundle.
RESULT_TIMEOUT = 180


def verify_results(summary, report):
    """Reject failed or skipped tests, and require each UI contract to have passed."""
    if summary["failedTests"] != 0 or summary["skippedTests"] != 0 or summary["passedTests"] == 0:
        raise ValueError(f"Tests failed, skipped or missing: {summary}")
    passed = set()

    def walk(nodes, bundle=None, suite=None):
        for node in nodes:
            kind = node["nodeType"]
            current_bundle = node["name"] if kind in ("Unit test bundle", "UI test bundle") else bundle
            current_suite = node["name"] if kind == "Test Suite" else suite
            if kind == "Test Case" and node.get("result") == "Passed":
                passed.add(f"{current_bundle}/{current_suite}/{node['name']}")
            walk(node.get("children", []), current_bundle, current_suite)

    walk(report["testNodes"])
    for name in UI_TESTS:
        # Each entry is "PortDeckUITests/<method>()"; the method lives in the PortDeckUITests suite.
        if f"PortDeckUITests/{name}" not in passed:
            raise ValueError(f"Required UI test did not pass: {name}")


def verify_test_diagnostics(log):
    if "During recovery, parent directory path reported as missing" in log:
        raise ValueError("Persistent-store parent directory was not initialized before opening the store.")


def run_phase(name, command, timeout, metrics):
    """Kill the command group on timeout; preserve raw output and report a tail."""
    log = EVIDENCE / f"{name}.log"
    started = time.monotonic()
    status = "failed"
    print(f"Starting {name} (limit {timeout}s)", flush=True)
    try:
        with log.open("w") as output:
            with subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT, start_new_session=True) as process:
                try:
                    code = process.wait(timeout=timeout)
                except subprocess.TimeoutExpired:
                    status = "timed out"
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait()
                    raise
                if code:
                    raise subprocess.CalledProcessError(code, command)
        status = "passed"
        return log.read_text()
    finally:
        metrics[name] = {"seconds": round(time.monotonic() - started, 3), "status": status}
        print(f"{name}: {status}, {metrics[name]['seconds']}s", flush=True)
        if status != "passed" and log.exists():
            print("\n".join(log.read_text(errors="replace").splitlines()[-80:]), flush=True)


def main():
    EVIDENCE.mkdir(parents=True, exist_ok=True)
    metrics = {"runner": {key: os.environ.get(key) for key in ("ImageOS", "ImageVersion", "RUNNER_ARCH")}}
    try:
        metrics["xcode"] = run_phase("xcode-version", ["xcodebuild", "-version"], 30, metrics).strip()
        inventory = json.loads(run_phase("simulator-inventory", ["xcrun", "simctl", "list", "devices", "available", "--json"], 30, metrics))["devices"]
        simulator = select_ios_simulator(inventory)
        device = next(d for devices in inventory.values() for d in devices if d["udid"] == simulator)
        metrics["simulator"] = {"name": device["name"], "runtime": next(r for r, devices in inventory.items() if device in devices)}
        if device["state"] != "Booted":
            run_phase("simulator-boot", ["xcrun", "simctl", "boot", simulator], 30, metrics)
        common = ["-project", "PortDeck.xcodeproj", "-scheme", "PortDeck",
                  "-destination", f"platform=iOS Simulator,id={simulator}", "-destination-timeout", "60",
                  "-configuration", "Debug", "-derivedDataPath", "build",
                  "CODE_SIGNING_ALLOWED=YES", "CODE_SIGN_IDENTITY=-", "CODE_SIGNING_REQUIRED=NO",
                  "-skipPackagePluginValidation", "-skipMacroValidation"]
        run_phase("build-for-testing", ["xcodebuild", "build-for-testing", *common, "-showBuildTimingSummary"], 1200, metrics)
        # Cold hosted runtimes migrate data while the signed products build.
        # The baseline spent ~612s in its first test operation; 180s was too short.
        run_phase("simulator-ready", ["xcrun", "simctl", "bootstatus", simulator, "-b"], 900, metrics)
        test_log = run_phase("test-without-building", ["xcodebuild", "test-without-building", *common,
                  "-parallel-testing-enabled", "NO", "-resultBundlePath", str(RESULT),
                  "-only-testing:PortDeckTests", *[f"-only-testing:PortDeckUITests/{name.removesuffix('()')}" for name in UI_TESTS]], 900, metrics)
        # Preserve the disk-backed first-launch diagnostic gate added in #37.
        verify_test_diagnostics(test_log)
        summary = json.loads(run_phase("test-summary", ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(RESULT)], RESULT_TIMEOUT, metrics))
        report = json.loads(run_phase("test-tree", ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", str(RESULT)], RESULT_TIMEOUT, metrics))
        verify_results(summary, report)
        metrics["passed_tests"] = summary["passedTests"]
        print(f"Verified {summary['passedTests']} passed, zero skipped; all {len(UI_TESTS)} UI smoke tests passed.", flush=True)
    finally:
        (EVIDENCE / "timings.json").write_text(json.dumps(metrics, indent=2) + "\n")
        lines = ["## Simulator test phases", "", "| Phase | Seconds | Status |", "| --- | ---: | --- |"]
        lines += [f"| {name} | {value['seconds']} | {value['status']} |" for name, value in metrics.items() if isinstance(value, dict) and "status" in value]
        lines += ["", f"Verified passed tests (zero skips): {metrics.get('passed_tests', 'not verified')}",
                  "", "Build includes signing. Test wall time includes installation/host launch and XCTest execution.",
                  "Raw logs, per-test results and runner/Xcode/runtime metadata: ci-test-evidence artifact."]
        text = "\n".join(lines) + "\n"
        (EVIDENCE / "timings.md").write_text(text)
        if os.environ.get("GITHUB_STEP_SUMMARY"):
            with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as output:
                output.write(text)


if __name__ == "__main__":
    main()
