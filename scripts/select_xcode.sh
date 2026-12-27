#!/usr/bin/env bash
# Select the newest stable Xcode under XCODE_APPLICATIONS_DIR (default /Applications)
# with xcode-select. Replaces maxim-lobanov/setup-xcode "latest-stable" (issue #78).
# GitHub's macOS runners name stable copies Xcode_<version>.app and add a suffix to
# pre-releases, so only names that match that pattern exactly are considered.
set -euo pipefail

applications_dir="${XCODE_APPLICATIONS_DIR:-/Applications}"
# An override is one executable path (it may contain spaces); the default needs sudo.
if [ -n "${XCODE_SELECT_COMMAND:-}" ]; then
  xcode_select=("$XCODE_SELECT_COMMAND")
else
  xcode_select=(sudo xcode-select)
fi

candidates=""
for app in "$applications_dir"/Xcode_*.app; do
  if [[ "$(basename "$app")" =~ ^Xcode_([0-9.]+)\.app$ ]]; then
    candidates+="${BASH_REMATCH[1]}"$'\t'"$app"$'\n'
  fi
done

if [ -z "$candidates" ]; then
  echo "error: no stable Xcode_<version>.app found in $applications_dir" >&2
  exit 1
fi

selected=$(printf '%s' "$candidates" | sort -t$'\t' -k1,1V | tail -n 1)
version=${selected%%$'\t'*}
path=${selected#*$'\t'}

"${xcode_select[@]}" -s "$path"
echo "Selected Xcode $version at $path"
