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

# Auto-increment build # with rollback on failure.
CURRENT_BUILD=$(grep -m1 'CURRENT_PROJECT_VERSION:' project.yml | awk '{print $2}')
# Hosted releases do not commit their build number; consult Apple before a local upload too.
NEW_BUILD=$(APPSTORE_API_PRIVATE_KEY_PATH="$KEY_PATH" python3 scripts/testflight_build.py next "$CURRENT_BUILD")
echo "📦 Build number: $CURRENT_BUILD → $NEW_BUILD"

ORIG_PROJECT_YML=$(mktemp)
ORIG_PBXPROJ=$(mktemp)
cp project.yml "$ORIG_PROJECT_YML"
cp "$PROJECT/project.pbxproj" "$ORIG_PBXPROJ"


DEPLOY_SUCCESS=false
rollback_build_bump() {
    if [ "$DEPLOY_SUCCESS" = "false" ]; then
        echo "↩️  Rolling back build number bump (deploy did not complete)..."
        cp "$ORIG_PROJECT_YML" project.yml 2>/dev/null || true
        cp "$ORIG_PBXPROJ" "$PROJECT/project.pbxproj" 2>/dev/null || true
    fi
    rm -f "$ORIG_PROJECT_YML" "$ORIG_PBXPROJ"
}
trap rollback_build_bump EXIT

/usr/bin/sed -i '' "s/CURRENT_PROJECT_VERSION: ${CURRENT_BUILD}/CURRENT_PROJECT_VERSION: ${NEW_BUILD}/" project.yml

echo "⚙️  Regenerating Xcode project..."
xcodegen generate

if ! $SKIP_TESTS; then
    echo "🧪 Running tests..."
    DEVICE_ID=$(xcrun simctl list devices available -j | python3 -c "
import json, sys
data = json.load(sys.stdin)
preferred = ['iPhone 17 Pro', 'iPhone 17', 'iPhone 16 Pro', 'iPhone 16', 'iPhone 15']
for name in preferred:
    for runtime, devices in data.get('devices', {}).items():
        for d in devices:
            if d['name'] == name and d.get('isAvailable', False):
                print(d['udid']); sys.exit(0)
for runtime, devices in data.get('devices', {}).items():
    for d in devices:
        if 'iPhone' in d['name'] and d.get('isAvailable', False):
            print(d['udid']); sys.exit(0)
" 2>/dev/null)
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

# altool exits 0 even when uploads fail — grep for definitive banners only.
# Do NOT grep plain "ERROR: " — altool emits normal retry events as ERRORs.
FAIL_MARKERS="UPLOAD FAILED|Validation failed \(|ERROR ITMS-|product-errors"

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
    IOS_UPLOAD_LOG="$BUILD_DIR/ios_upload.log"
    set +e
    # Xcode 26 resolves the App Store record reliably when the package is
    # supplied through --file. The positional form can report that a valid
    # bundle ID has no matching Apple ID.
    xcrun altool --upload-package \
        --file "$IPA_PATH" \
        --apiKey "$APPSTORE_API_KEY_ID" \
        --apiIssuer "$APPSTORE_ISSUER_ID" \
        2>&1 | tee "$IOS_UPLOAD_LOG"
    IOS_UPLOAD_STATUS=${PIPESTATUS[0]}
    set -e
    if [ "$IOS_UPLOAD_STATUS" -ne 0 ] || grep -qE "$FAIL_MARKERS" "$IOS_UPLOAD_LOG"; then
        echo "❌ iOS upload failed — see errors above"
        exit 1
    fi
    echo "✅ iOS upload complete!"

echo "✅ Build $NEW_BUILD submitted to TestFlight."
echo "🔗 https://appstoreconnect.apple.com/teams/69a6de6e-c0f9-47e3-e053-5b8c7c11a4d1/apps/6792223291/testflight"

git add project.yml "$PROJECT/project.pbxproj"
# This local workflow already uploaded; its bookkeeping push must not upload again.
git commit -m "build: bump to build $NEW_BUILD [skip ci]"
DEPLOY_SUCCESS=true
echo "📝 Committed build number bump"
git pull --rebase --autostash
git push
echo "📤 Pushed build number bump"

rm -rf "$BUILD_DIR"
echo "🧹 Cleaned build artifacts"
