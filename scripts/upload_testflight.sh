#!/usr/bin/env bash
set -euo pipefail

# Upload an exported Apple package (.ipa or .pkg) to TestFlight via xcrun altool.
#
# Usage: scripts/upload_testflight.sh <package-path>
#
# Required environment variables:
#   APPSTORE_API_KEY_ID   App Store Connect API key ID (altool resolves AuthKey_<id>.p8)
#   APPSTORE_ISSUER_ID    App Store Connect API issuer ID

if [ "$#" -ne 1 ] || [ -z "${1:-}" ]; then
  echo "Usage: $0 <package-path>" >&2
  exit 1
fi

PACKAGE_PATH="$1"
if [ ! -f "$PACKAGE_PATH" ]; then
  echo "❌ Package not found: $PACKAGE_PATH" >&2
  exit 1
fi

if [ -z "${APPSTORE_API_KEY_ID:-}" ]; then
  echo "❌ APPSTORE_API_KEY_ID is required" >&2
  exit 1
fi

if [ -z "${APPSTORE_ISSUER_ID:-}" ]; then
  echo "❌ APPSTORE_ISSUER_ID is required" >&2
  exit 1
fi

# altool exits 0 even when uploads fail — grep for definitive banners only.
# Do NOT grep plain "ERROR: " — altool emits normal retry events as ERRORs.
FAIL_MARKERS='UPLOAD FAILED|Validation failed \(|ERROR ITMS-|product-errors'

TMP_BASE="${TMPDIR:-/tmp}"
UPLOAD_LOG="$(mktemp "${TMP_BASE%/}/portdeck-altool-upload.XXXXXX")"
trap 'rm -f "$UPLOAD_LOG"' EXIT

set +e
# Xcode 26 resolves the App Store record reliably when the package is
# supplied through --file. The positional form can report that a valid
# bundle ID has no matching Apple ID.
xcrun altool --upload-package \
  --file "$PACKAGE_PATH" \
  --apiKey "$APPSTORE_API_KEY_ID" \
  --apiIssuer "$APPSTORE_ISSUER_ID" \
  2>&1 | tee "$UPLOAD_LOG"
UPLOAD_STATUS=${PIPESTATUS[0]}
set -e

if [ "$UPLOAD_STATUS" -ne 0 ] || grep -qE "$FAIL_MARKERS" "$UPLOAD_LOG"; then
  echo "❌ TestFlight upload failed — see errors above" >&2
  exit 1
fi
