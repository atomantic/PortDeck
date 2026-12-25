#!/usr/bin/env bash
# Select the newest stable Xcode under XCODE_APPLICATIONS_DIR (default /Applications)
# with xcode-select. Replaces maxim-lobanov/setup-xcode "latest-stable" (issue #78).
# Stable means: not beta/RC by file name, and LicenseInfo.plist licenseType present
# and not beta/candidate (the same test the action uses for "GM").
# Runs on macOS bash 3.2; uses plutil to read the bundle plists.
set -euo pipefail
export LC_ALL=C

applications_dir="${XCODE_APPLICATIONS_DIR:-/Applications}"
# An override is one executable path (it may contain spaces); the default needs sudo.
if [ -n "${XCODE_SELECT_COMMAND:-}" ]; then
  xcode_select=("$XCODE_SELECT_COMMAND")
else
  xcode_select=(sudo xcode-select)
fi

read_plist() {
  plutil -extract "$2" raw -o - "$1" 2>/dev/null || true
}

# "26.10" and "17F113" -> fixed-width keys, so string order matches numeric order.
sort_key() {
  printf '%s %s\n' "$1" "$2" | awk '{
    split($1, v, ".")
    printf "%06d%06d%06d", v[1], v[2], v[3]
    # Build: major number, letter, number, optional suffix.
    match($2, /^[0-9]+/); major = substr($2, 1, RLENGTH); rest = substr($2, RLENGTH + 1)
    letter = substr(rest, 1, 1); rest = substr(rest, 2)
    match(rest, /^[0-9]+/)
    printf " %06d%1s%06d%s\n", major, letter, substr(rest, 1, RLENGTH), substr(rest, RLENGTH + 1)
  }'
}

is_prerelease_name() {
  case "$(basename "$1" | tr '[:upper:]' '[:lower:]')" in
    *beta*|*candidate*|*_rc*|*-rc*|*.rc*|*" rc"*|*rc[0-9]*|*rc.app) return 0 ;;
  esac
  return 1
}

best_key="" best_version="" best_build="" best_path=""
for app in "$applications_dir"/Xcode*.app; do
  [ -d "$app" ] || continue     # an unmatched glob stays literal and lands here
  real="$app"
  # Hosted runners alias one copy as Xcode.app; judge and select the bundle itself.
  if [ -L "$app" ]; then real=$(CDPATH='' cd -P -- "$app" && pwd -P); fi
  if is_prerelease_name "$app" || is_prerelease_name "$real"; then
    echo "Skipping pre-release copy: $app" >&2
    continue
  fi

  version=$(read_plist "$real/Contents/version.plist" CFBundleShortVersionString)
  if ! [[ "$version" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
    echo "Skipping $app: no usable CFBundleShortVersionString" >&2
    continue
  fi

  license=$(read_plist "$real/Contents/Resources/LicenseInfo.plist" licenseType | tr '[:upper:]' '[:lower:]')
  if [ -z "$license" ] || [[ "$license" == *beta* ]] || [[ "$license" == *candidate* ]]; then
    echo "Skipping $app: licenseType '${license:-missing}' is not stable" >&2
    continue
  fi

  if [ ! -d "$real/Contents/Developer" ]; then
    echo "Skipping $app: no Contents/Developer directory" >&2
    continue
  fi

  build=$(read_plist "$real/Contents/version.plist" ProductBuildVersion)
  key=$(sort_key "$version" "$build")
  if [[ "$key" > "$best_key" ]]; then
    best_key="$key" best_version="$version" best_build="$build" best_path="$real"
  fi
done

if [ -z "$best_path" ]; then
  echo "error: no stable Xcode found in $applications_dir (beta and release-candidate copies are ignored)" >&2
  exit 1
fi

"${xcode_select[@]}" -s "$best_path"
echo "Selected Xcode $best_version ($best_build) at $best_path"
