#!/bin/bash
# Local validation only; never uploads or alters simulator account state.
set -euo pipefail
usage() {
    cat <<'EOF'
Usage: scripts/test-native.sh [--unit-only] [--only-testing PortDeckTests/SUITE[/TEST]]
                             [--simulator-id UDID] [--project-ready]
Default: the full local release gate (unit suite and both offline App Review UI tests).
Focused tests imply --unit-only. --project-ready skips bridge build and XcodeGen.
EOF
}
UNIT_ONLY=false
FOCUS=""
SIMULATOR=""
PROJECT_READY=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --unit-only) UNIT_ONLY=true; shift ;;
        --only-testing|--simulator-id)
            [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || { usage >&2; exit 2; }
            if [[ "$1" == --only-testing ]]; then FOCUS="$2"; UNIT_ONLY=true; else SIMULATOR="$2"; fi
            shift 2 ;;
        --project-ready) PROJECT_READY=true; shift ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
if [[ -n "$FOCUS" && "$FOCUS" != PortDeckTests/* ]]; then
    echo "Focused tests must select the PortDeckTests unit bundle." >&2; exit 2
fi

cd "$(dirname "$0")/.."
PROJECT="$PWD/PortDeck.xcodeproj"
# Optional local helper. An explicit bad path must fail rather than bypassing
# the host's shared native test lane.
HELPER="${SLASHDO_NATIVE_XCODE:-}"
if [[ -n "$HELPER" ]]; then
    [[ -f "$HELPER" && -r "$HELPER" ]] || { echo "Invalid SLASHDO_NATIVE_XCODE helper path." >&2; exit 2; }
else
    for candidate in "$HOME/.codex/skills/do-pr/lib/native-xcode.sh" \
        "$HOME/.claude/lib/native-xcode.sh" "$HOME/.config/opencode/lib/native-xcode.sh"; do
        if [[ -f "$candidate" && -r "$candidate" ]]; then HELPER="$candidate"; break; fi
    done
fi
if [[ -n "$HELPER" ]]; then
    RUNNER=(bash "$HELPER")
else
    echo "Warning: slashdo native lane unavailable; running serial local tests without a host-wide lock. A simulator may remain booted." >&2
    RUNNER=(xcodebuild)
fi

# This selector is local-only; the signed hosted CI selector and phase
# watchdogs are unchanged. Prefer a shutdown stock iPhone to avoid selecting
# a renamed personal/test simulator. Explicit UDID supports custom names.
SIMULATOR="${SIMULATOR:-${PORTDECK_TEST_SIMULATOR_ID:-}}"
UDID="$(xcrun simctl list devices available --json | python3 -c '
import json, re, sys
from itertools import takewhile
requested = sys.argv[1]
prefix = "com.apple.CoreSimulator.SimRuntime.iOS-"
devices = []
for runtime, entries in json.load(sys.stdin).get("devices", {}).items():
    if not runtime.startswith(prefix):
        continue
    version = tuple(map(int, takewhile(str.isdecimal, runtime[len(prefix):].split("-"))))
    for d in entries:
        if not d.get("isAvailable") or d.get("state") not in ("Shutdown", "Booted"):
            continue
        name = d.get("name", "")
        device_type = d.get("deviceTypeIdentifier", "")
        iphone = device_type.startswith("com.apple.CoreSimulator.SimDeviceType.iPhone-")
        stock_name = iphone and re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-") == device_type.rsplit(".", 1)[-1].lower()
        if requested:
            if d.get("udid") == requested and (iphone or (not device_type and name.startswith("iPhone "))):
                print(requested); sys.exit(0)
        elif stock_name or (not device_type and re.fullmatch(r"iPhone (?:[0-9]+[a-z]?(?: Pro(?: Max)?| Plus| mini| Max)?|Air|SE(?: \([0-9]+(?:st|nd|rd|th) generation\))?)", name, re.IGNORECASE)):
            devices.append((d.get("state") != "Shutdown", tuple(-n for n in version), d["udid"]))
if not requested and devices:
    print(min(devices)[-1]); sys.exit(0)
sys.exit("No available matching iPhone simulator; specify --simulator-id UDID or install an iOS runtime.")
' "$SIMULATOR")"

if ! $PROJECT_READY; then
    ./scripts/build_tailcat_bridge.sh
    xcodegen generate
fi
COMMON=(-project "$PROJECT" -scheme PortDeck
    -destination "platform=iOS Simulator,id=$UDID"
    -configuration Debug -derivedDataPath "$PWD/.build/TestDerivedData"
    -jobs 3 -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO -quiet)

echo "Running PortDeck unit tests..."
"${RUNNER[@]}" test "${COMMON[@]}" "-only-testing:${FOCUS:-PortDeckTests}"
if ! $UNIT_ONLY; then
    # Keep the existing two-stage local release contract, including both
    # offline App Review entry points. Do not substitute the hosted signed gate.
    echo "Verifying both offline App Review demo entry points..."
    "${RUNNER[@]}" test "${COMMON[@]}" \
        -only-testing:PortDeckUITests/PortDeckUITests/testOfflineDemoCanBeEnteredAndExited \
        -only-testing:PortDeckUITests/PortDeckUITests/testOfflineDemoCanBeEnteredFromSettingsWithoutLogin
fi
