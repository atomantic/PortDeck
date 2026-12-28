# PortDeck

PortDeck is the iOS companion app for PortOS. `PortDeck` is the technical project and bundle identity; the App Store display name is `PortOS`.

## Tech stack

- SwiftUI + SwiftData (iOS 17.0+)
- XcodeGen: `project.yml` is the source of truth, not the generated `.xcodeproj`
- Bundle ID: `net.shadowpuppet.PortDeck`; Team: `TYQ32QCF6K`

## Build commands

```bash
./scripts/build_tailcat_bridge.sh # Go 1.27.3+, Xcode; builds the pinned native dependency
xcodegen generate

xcodebuild build -project PortDeck.xcodeproj -scheme PortDeck \
  -destination "platform=iOS Simulator,id=$(python3 scripts/select_ios_simulator.py)" CODE_SIGNING_ALLOWED=NO

# Fast unsigned unit loop; use the shared native lane when installed.
./scripts/test-native.sh --project-ready --unit-only
# Focused iteration (run the complete applicable gate before shipping).
./scripts/test-native.sh --project-ready --only-testing PortDeckTests/SomeTestSuite
# Complete local release test gate: unit suite and both offline UI entry points.
./scripts/test-native.sh --project-ready
# Signed hosted CI equivalent: the existing runner owns its phase timeouts.
# Use only on an isolated/idle machine, not in a simultaneous local swarm.
python3 scripts/run_ci_tests.py

./take_screenshots.sh --iphone-only
```

The local native test script uses per-checkout DerivedData, serial XCTest and
the optional installed slashdo host-wide lane; see README for exact simulator
selection. Do not start several direct-Xcode fallback jobs concurrently.
Do not impose a short external watchdog on the shared lane's queue wait.

Use the `-demo-data` launch argument for a deterministic in-memory fleet with simulated API responses. `./take_screenshots.sh` enables it automatically.

## Product scope

The integration contract is [`docs/COMPANION_APP_API.md`](https://github.com/atomantic/PortOS/blob/main/docs/COMPANION_APP_API.md) in PortOS. The work began as PortOS issue [#2678](https://github.com/atomantic/PortOS/issues/2678), which is kept as history only.

Product order:

1. Multi-instance PortOS management (first).
2. Dictated daily logs.
3. Brain entries.
4. Palette-safe quick actions.
5. MeatSpace POST support.

PortDeck has no recording code. A future audio capture mode uploads directly to the user's own PortOS instance (see the README's privacy boundary).
