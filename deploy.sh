#!/bin/bash
set -euo pipefail

# PortDeck - Local TestFlight Deploy
#
# Usage: ./deploy.sh [--skip-tests] [--ios] [--all]
#
#   Tests, archives, and uploads the iOS app to TestFlight.
#   --ios / --all : accepted synonyms for the default iOS deploy.
#   Unknown arguments are rejected before anything is built or uploaded.

SKIP_TESTS=false
for arg in "$@"; do
    case "$arg" in
        --skip-tests) SKIP_TESTS=true ;;
        --ios|--all) ;;
        *)
            echo "❌ Unknown argument: $arg" >&2
            echo "Usage: ./deploy.sh [--skip-tests] [--ios] [--all]" >&2
            exit 2
            ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

ENV_FILE="${PORTDECK_ENV_FILE:-.env}"
if [ -f "$ENV_FILE" ]; then
    set -a
    source "$ENV_FILE"
    set +a
else
    echo "❌ App Store environment file not found: $ENV_FILE"
    exit 1
fi

KEY_PATH="${APPSTORE_API_PRIVATE_KEY_PATH/#\~/$HOME}"
if [ ! -f "$KEY_PATH" ]; then
    echo "❌ API key not found at: $KEY_PATH"
    exit 1
fi

if [ -n "$(git status --porcelain --untracked-files=normal)" ]; then
    echo "❌ Working tree is not clean. Commit or stash changes before deploying."
    exit 1
fi

python3 scripts/check_app_icons.py PortDeck/Assets.xcassets/AppIcon.appiconset

mkdir -p ~/.private_keys
KEY_FILENAME="AuthKey_${APPSTORE_API_KEY_ID}.p8"
if [ ! -f ~/.private_keys/"$KEY_FILENAME" ]; then
    ln -sf "$KEY_PATH" ~/.private_keys/"$KEY_FILENAME"
    echo "🔑 Symlinked API key to ~/.private_keys/"
fi

PROJECT="PortDeck.xcodeproj"
./scripts/build_tailcat_bridge.sh
BUILD_DIR="$SCRIPT_DIR/build"

# Scheme names
SCHEME_IOS="PortDeck"
SCHEME_TEST="PortDeck"
TEST_BUNDLE="PortDeckTests"
APP_NAME="PortDeck"

echo "🎯 Deploying to: iOS"

# Allocate build number locally, restoring tracked project files on every exit.
CURRENT_BUILD=$(grep -m1 'CURRENT_PROJECT_VERSION:' project.yml | awk '{print $2}')
# Hosted releases do not commit their build number; consult Apple before a local upload too.
NEW_BUILD=$(APPSTORE_API_PRIVATE_KEY_PATH="$KEY_PATH" python3 scripts/testflight_build.py next "$CURRENT_BUILD")
echo "📦 Build number: $CURRENT_BUILD → $NEW_BUILD"

# XcodeGen may regenerate more than the pbxproj. Save every tracked
# project file (not user-local Xcode state) before changing the version.
# This is a temporary copy, not a Git stash or branch.
BUILD_METADATA=$(mktemp -d)
git ls-files -z -- project.yml "$PROJECT" > "$BUILD_METADATA/files"
while IFS= read -r -d '' file; do
    mkdir -p "$BUILD_METADATA/original/$(dirname "$file")"
    cp -p "$file" "$BUILD_METADATA/original/$file"
done < "$BUILD_METADATA/files"

restore_build_files() {
    local status=$? restored=true
    trap - EXIT
    # The uploaded build number lives in App Store Connect, not in Git.
    # Restore metadata even when upload succeeded.
    while IFS= read -r -d '' file; do
        if ! mkdir -p "$(dirname "$file")" || ! cp -p "$BUILD_METADATA/original/$file" "$file"; then
            restored=false
        fi
    done < "$BUILD_METADATA/files"
    if "$restored"; then
        rm -rf "$BUILD_METADATA"
        echo "📝 Restored local project build metadata"
    else
        echo "❌ Could not restore project metadata; original files retained at $BUILD_METADATA/original" >&2
        status=1
    fi
    exit "$status"
}
trap restore_build_files EXIT

python3 - "$CURRENT_BUILD" "$NEW_BUILD" <<'PY_VERSION'
from pathlib import Path
import sys

path = Path("project.yml")
data = path.read_bytes()
old = f"CURRENT_PROJECT_VERSION: {sys.argv[1]}".encode()
new = f"CURRENT_PROJECT_VERSION: {sys.argv[2]}".encode()
if data.count(old) != 1:
    raise SystemExit("Expected exactly one project build-number setting")
path.write_bytes(data.replace(old, new, 1))
PY_VERSION

echo "⚙️  Regenerating Xcode project..."
xcodegen generate

if ! $SKIP_TESTS; then
    echo "🧪 Running tests..."
    DEVICE_ID=$(python3 scripts/select_ios_simulator.py)
    if [ -z "$DEVICE_ID" ]; then
        echo "❌ No available iPhone simulator found for tests"
        exit 1
    fi
    DESTINATION="platform=iOS Simulator,id=$DEVICE_ID"
    echo "📱 Test destination: $DESTINATION"
    xcodebuild test \
        -project "$PROJECT" \
        -scheme "$SCHEME_TEST" \
        -only-testing:"$TEST_BUNDLE" \
        -destination "$DESTINATION" \
        -configuration Debug \
        CODE_SIGNING_ALLOWED=NO \
        -quiet
    echo "✅ Tests passed"

    echo "🧪 Verifying both offline App Review demo entry points..."
    xcodebuild test \
        -project "$PROJECT" \
        -scheme "$SCHEME_TEST" \
        -only-testing:PortDeckUITests/PortDeckUITests/testOfflineDemoCanBeEnteredAndExited \
        -only-testing:PortDeckUITests/PortDeckUITests/testOfflineDemoCanBeEnteredFromSettingsWithoutLogin \
        -destination "$DESTINATION" \
        -configuration Debug \
        CODE_SIGNING_ALLOWED=NO \
        -quiet
    echo "✅ Offline App Review demo passed"
fi

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"

EXPORT_PLIST="$BUILD_DIR/exportOptions.plist"
cat > "$EXPORT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>automatic</string>
</dict>
</plist>
EOF

# --- iOS ---
ARCHIVE_IOS="$BUILD_DIR/${APP_NAME}_iOS.xcarchive"
EXPORT_IOS="$BUILD_DIR/export_ios"

echo "📦 Archiving iOS..."
xcodebuild archive \
    -project "$PROJECT" \
    -scheme "$SCHEME_IOS" \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -archivePath "$ARCHIVE_IOS" \
    -allowProvisioningUpdates \
    -authenticationKeyPath "$KEY_PATH" \
    -authenticationKeyID "$APPSTORE_API_KEY_ID" \
    -authenticationKeyIssuerID "$APPSTORE_ISSUER_ID" \
    -quiet
echo "✅ iOS archive complete"

PRIVACY_MANIFEST="$ARCHIVE_IOS/Products/Applications/$APP_NAME.app/PrivacyInfo.xcprivacy"
if [ ! -f "$PRIVACY_MANIFEST" ]; then
    echo "❌ PrivacyInfo.xcprivacy is missing from the archived app"
    exit 1
fi
plutil -lint "$PRIVACY_MANIFEST"
echo "✅ Archived privacy manifest verified"

echo "📤 Exporting iOS IPA..."
xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_IOS" \
    -exportOptionsPlist "$EXPORT_PLIST" \
    -exportPath "$EXPORT_IOS" \
    -allowProvisioningUpdates \
    -authenticationKeyPath "$KEY_PATH" \
    -authenticationKeyID "$APPSTORE_API_KEY_ID" \
    -authenticationKeyIssuerID "$APPSTORE_ISSUER_ID" \
    -quiet

IPA_PATH=$(find "$EXPORT_IOS" -name '*.ipa' | head -1)
if [ -z "$IPA_PATH" ]; then
    echo "❌ iOS IPA not found in $EXPORT_IOS"
    ls -la "$EXPORT_IOS/"
    exit 1
fi

echo "🚀 Uploading iOS to TestFlight..."
./scripts/upload_testflight.sh "$IPA_PATH" "$BUILD_DIR/ios_upload.log"
echo "✅ iOS upload complete!"

echo "✅ Build $NEW_BUILD submitted to TestFlight."
echo "🔗 https://appstoreconnect.apple.com/teams/69a6de6e-c0f9-47e3-e053-5b8c7c11a4d1/apps/6792223291/testflight"

# The next allocation relies on Apple seeing this build, not a Git commit.
echo "⏳ Waiting for Apple processing..."
APPSTORE_API_PRIVATE_KEY_PATH="$KEY_PATH" python3 scripts/testflight_build.py wait "$NEW_BUILD"

rm -rf "$BUILD_DIR"
echo "🧹 Cleaned build artifacts"
