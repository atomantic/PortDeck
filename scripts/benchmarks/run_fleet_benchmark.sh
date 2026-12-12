#!/usr/bin/env bash
# Run the same probe against two commits without switching the active checkout.
set -euo pipefail
cd "$(dirname "$0")/../.."
revision="$(git rev-parse --verify "${1:-HEAD}^{commit}")"
device="${2:?Pass a revision and a booted iPhone simulator UDID}"
root="$PWD"
test -d Vendor/PortDeckTailcat.xcframework || { echo "Build the Tailcat bridge first." >&2; exit 1; }
mkdir -p build/fleet-study
snapshot="$(mktemp -d "$PWD/build/fleet-study/source.XXXXXX")"
trap 'python3 -c "import shutil, sys; shutil.rmtree(sys.argv[1])" "$snapshot"' EXIT
git archive "$revision" PortDeck PortDeckTests PortDeckUITests project.yml | tar -x -C "$snapshot"
ln -s "$root/Vendor" "$snapshot/Vendor"
cp scripts/benchmarks/FleetSyncBenchmark.swift "$snapshot/PortDeckTests/"
cd "$snapshot"
xcodegen generate
xcodebuild test -project PortDeck.xcodeproj -scheme PortDeck \
    -derivedDataPath "$root/build/fleet-study/derived" \
    -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO -jobs 4 \
    CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO \
    -only-testing:PortDeckTests/FleetSyncBenchmark
