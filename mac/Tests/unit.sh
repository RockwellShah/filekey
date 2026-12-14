#!/bin/bash
# Unit tests: plain functions of the core and the app (Tests/Unit), compiled with them into one binary and run. Each
# check names the user story it's for (STORIES.md). Quick; touches nothing outside its own temp folder (but for a mount
# point in the user's temp folder while a check has the release .dmg open, out of sight), and shows
# no windows. Ends with "unit: ALL PASS (<n> checks)".
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
MAC="$(dirname "$HERE")"
W="$(mktemp -d "${TMPDIR:-/tmp}/fkunit.XXXXXX")"
trap 'chmod -R u+rwx "$W" 2> /dev/null; rm -rf "$W"' EXIT
app=()
for f in "$MAC"/Sources/App/*.swift; do [ "$(basename "$f")" = main.swift ] || app+=("$f"); done
swiftc -Onone -swift-version 5 -sdk "$(xcrun --sdk macosx --show-sdk-path)" -module-name FileKey \
  "$MAC"/Sources/Core/*.swift "$MAC"/Sources/SecurityKey/*.swift "${app[@]}" "$HERE"/Unit/*.swift -o "$W/fkunit" || exit 1
# FK_UNIT_DMG: the release .dmg the download page offers, for the checks of what Install will and won't install.
FK_UNIT_TMP="$W" FK_UNIT_DMG="$MAC/../reference/web/mac/FileKey.dmg" "$W/fkunit"
