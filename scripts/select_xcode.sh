#!/usr/bin/env bash
# Select the newest stable Xcode under XCODE_APPLICATIONS_DIR (default /Applications)
# with xcode-select. Replaces maxim-lobanov/setup-xcode "latest-stable" (issue #78).
# Stable means: not beta/RC by file name, and LicenseInfo.plist licenseType present
# and not beta/candidate (the same test the action uses for "GM").
# Runs on macOS bash 3.2; uses plutil to read the bundle plists.
set -euo pipefail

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

# "26.10" -> 000026000010000000, so string order matches numeric order.
sort_key() {
  printf '%s\n' "$1" | awk -F. '{ printf "%06d%06d%06d\n", $1 + 0, $2 + 0, $3 + 0 }'
}

candidates=""
for app in "$applications_dir"/Xcode*.app; do
  [ -d "$app" ] || continue     # an unmatched glob stays literal and lands here
  [ -L "$app" ] && continue     # symlinked duplicates such as Xcode.app
  lower=$(basename "$app" | tr '[:upper:]' '[:lower:]')
  case "$lower" in
    *beta*|*_rc*|*-rc*|*.rc*|*" rc"*|*rc[0-9]*|*rc.app)
      echo "Skipping pre-release copy: $app" >&2
      continue ;;
  esac

  version=$(read_plist "$app/Contents/version.plist" CFBundleShortVersionString)
  if ! [[ "$version" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
    echo "Skipping $app: no usable CFBundleShortVersionString" >&2
    continue
  fi

  license=$(read_plist "$app/Contents/Resources/LicenseInfo.plist" licenseType | tr '[:upper:]' '[:lower:]')
  if [ -z "$license" ] || [[ "$license" == *beta* ]] || [[ "$license" == *candidate* ]]; then
    echo "Skipping $app: licenseType '${license:-missing}' is not stable" >&2
    continue
  fi

  if [ ! -d "$app/Contents/Developer" ]; then
    echo "Skipping $app: no Contents/Developer directory" >&2
    continue
  fi

  build=$(read_plist "$app/Contents/version.plist" ProductBuildVersion)
  candidates="$candidates$(sort_key "$version")"$'\t'"$version"$'\t'"$build"$'\t'"$app"$'\n'
done

selected=$(printf '%s' "$candidates" | sort -r | sed -n '1p')
if [ -z "$selected" ]; then
  echo "error: no stable Xcode found in $applications_dir (beta and release-candidate copies are ignored)" >&2
  exit 1
fi

version=$(printf '%s\n' "$selected" | cut -f2)
build=$(printf '%s\n' "$selected" | cut -f3)
path=$(printf '%s\n' "$selected" | cut -f4)

"${xcode_select[@]}" -s "$path"
echo "Selected Xcode $version ($build) at $path"
