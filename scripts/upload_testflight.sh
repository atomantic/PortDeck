#!/usr/bin/env bash
set -euo pipefail

# Upload an exported Apple package (.ipa or .pkg) to TestFlight via xcrun altool.
#
# Usage: scripts/upload_testflight.sh <package-path> [log-path]
#
# Required environment variables:
#   APPSTORE_API_KEY_ID   App Store Connect API key ID (altool resolves AuthKey_<id>.p8)
#   APPSTORE_ISSUER_ID    App Store Connect API issuer ID

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || [ -z "${1:-}" ]; then
  echo "Usage: $0 <package-path> [log-path]" >&2
  exit 1
fi

PACKAGE_PATH="$1"
if [ ! -f "$PACKAGE_PATH" ]; then
  echo "❌ Package not found: $PACKAGE_PATH" >&2
  exit 1
fi

if [ "$#" -eq 2 ] && [ -z "${2:-}" ]; then
  echo "Usage: $0 <package-path> [log-path]" >&2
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

# altool exits 0 even when uploads fail — require an affirmative success banner
# and reject definitive failure banners.
# Do NOT grep plain "ERROR: " — altool emits normal retry events as ERRORs.
FAIL_MARKERS='UPLOAD FAILED|Validation failed \(|ERROR ITMS-|product-errors'
SUCCESS_MARKERS='UPLOAD SUCCEEDED|No errors uploading'

if [ "$#" -eq 2 ]; then
  UPLOAD_LOG="$2"
  case "$UPLOAD_LOG" in
    -*) UPLOAD_LOG="./$UPLOAD_LOG" ;;
  esac
  if [ "$UPLOAD_LOG" -ef "$PACKAGE_PATH" ]; then
    echo "❌ Upload log path must not point to the package file: $UPLOAD_LOG" >&2
    exit 1
  fi
  if [ -e "$UPLOAD_LOG" ] && [ ! -f "$UPLOAD_LOG" ]; then
    echo "❌ Upload log path must be a regular file: $UPLOAD_LOG" >&2
    exit 1
  fi
  if ! : > "$UPLOAD_LOG"; then
    echo "❌ Cannot open upload log: $UPLOAD_LOG" >&2
    exit 1
  fi
else
  TMP_BASE="${TMPDIR:-/tmp}"
  UPLOAD_LOG="$(mktemp "${TMP_BASE%/}/portdeck-altool-upload.XXXXXX")"
  trap 'rm -f "$UPLOAD_LOG"' EXIT
fi

set +e
# Xcode 26 resolves the App Store record reliably when the package is
# supplied through --file. The positional form can report that a valid
# bundle ID has no matching Apple ID.
xcrun altool --upload-package \
  --file "$PACKAGE_PATH" \
  --apiKey "$APPSTORE_API_KEY_ID" \
  --apiIssuer "$APPSTORE_ISSUER_ID" \
  2>&1 | tee "$UPLOAD_LOG"
PIPE_STATUSES=("${PIPESTATUS[@]}")
UPLOAD_STATUS=${PIPE_STATUSES[0]}
TEE_STATUS=${PIPE_STATUSES[1]}

if [ "$UPLOAD_STATUS" -ne 0 ] || [ "$TEE_STATUS" -ne 0 ]; then
  set -e
  echo "❌ TestFlight upload failed — see errors above" >&2
  exit 1
fi

# grep exits 0 on match, 1 on no match, and >=2 on error; only 1 is a clean fail scan.
grep -qE "$FAIL_MARKERS" "$UPLOAD_LOG"
FAIL_GREP_STATUS=$?
grep -qE "$SUCCESS_MARKERS" "$UPLOAD_LOG"
SUCCESS_GREP_STATUS=$?
set -e

if [ "$FAIL_GREP_STATUS" -ne 1 ]; then
  echo "❌ TestFlight upload failed — see errors above" >&2
  exit 1
fi

if [ "$SUCCESS_GREP_STATUS" -ne 0 ]; then
  echo "❌ TestFlight upload did not confirm success — see output above" >&2
  exit 1
fi
