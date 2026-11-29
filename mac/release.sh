#!/bin/bash
# Make a FileKey for Mac release: the app Developer ID signed (secure timestamp, hardened runtime), notarized and
# stapled, inside a .dmg that is signed, notarized and stapled too, then checked the way Gatekeeper checks a download.
#
#   ./release.sh
#
# Needs (set up once, see README, "Making a release"):
#   - the Developer ID Application certificate and its private key in the login Keychain,
#   - signing/FileKey_Mac_Developer_ID.provisionprofile, the Developer ID profile for app.filekey.mac,
#   - the notarytool profile "filekey-notary" in the login Keychain (an App Store Connect API key).
# Signing uses the private key twice, for the app and then for the .dmg, and macOS may ask each time
# (a Keychain box: "codesign wants to sign using key ...").
#
# Output in build-release.noindex/: FileKey-<version>-<build>.dmg, its SHA-256, release-info.txt, and Apple's
# notarization results and logs. The loose app is unregistered and removed at the end, so this Mac doesn't register
# it with Launch Services next to the development app: the release is the app inside the .dmg.
set -euo pipefail
cd "$(dirname "$0")"

PROFILE=${PROFILE:-signing/FileKey_Mac_Developer_ID.provisionprofile}
NOTARY_PROFILE=${NOTARY_PROFILE:-filekey-notary}
OUT=build-release.noindex
APP="$OUT/FileKey.app"
BIN="$APP/Contents/MacOS/FileKey"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister

fail() { echo "release: $*" >&2; exit 1; }

[ -f "$PROFILE" ] || fail "no profile at $PROFILE"
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" > /dev/null 2>&1 ||
  fail "the notarytool profile '$NOTARY_PROFILE' doesn't work (README, Making a release)"
COMMIT=$(git rev-parse --short HEAD)
# Only mac/ counts: the app is built from this folder alone, so changes elsewhere in the repo don't change the build.
if ! git diff --quiet -- . || ! git diff --cached --quiet -- . || [ -n "$(git ls-files --others --exclude-standard -- .)" ]; then
  echo "release: warning: mac/ has changes that aren't committed; this build isn't $COMMIT alone" >&2
  COMMIT="$COMMIT (with uncommitted changes)"
fi

# Anything left from an earlier run goes first, so none of it is mistaken for this one.
if [ -d "$APP" ]; then "$LSREGISTER" -u "$APP" 2> /dev/null || true; fi
rm -rf "$OUT"
WORK=$(mktemp -d)
# The unregister and detach are for a run stopped while the .dmg is mounted (step 5 explains the unregister); after a
# normal run they have nothing to do. Under set -e a failing command in the trap would end it early and fail the run,
# hence the || true.
trap 'if [ -d "$WORK/mnt" ]; then "$LSREGISTER" -u "$WORK/mnt/FileKey.app" 2> /dev/null || true; hdiutil detach -quiet "$WORK/mnt" 2> /dev/null || true; fi; rm -rf "$WORK"' EXIT

# 1. Build and sign. build.sh refuses test hooks and anything but the Developer ID profile and certificate, and
#    signs with a secure timestamp and the hardened runtime.
RELEASE=1 PROFILE="$PROFILE" ./build.sh
rm -f "$OUT/fkcli"

# 2. Check the signature before anything goes to Apple.
codesign --verify --strict --deep "$APP" || fail "the app's signature doesn't verify"
INFO=$(codesign -dvv "$APP" 2>&1)
grep -q '^Authority=Developer ID Application: ' <<< "$INFO" || fail "not signed with a Developer ID Application certificate"
grep -q '^Timestamp=' <<< "$INFO" || fail "the signature has no secure timestamp"
grep -q 'flags=0x10000(runtime)' <<< "$INFO" || fail "the hardened runtime is off"
ENTITLEMENTS=$(codesign -d --entitlements - --xml "$APP" 2> /dev/null)
grep -q '<string>webcredentials:filekey.app</string>' <<< "$ENTITLEMENTS" || fail "the entitlements don't name webcredentials:filekey.app"
if grep -q 'get-task-allow' <<< "$ENTITLEMENTS"; then fail "the entitlements allow debugging (get-task-allow)"; fi
cmp -s "$APP/Contents/embedded.provisionprofile" "$PROFILE" || fail "the embedded profile isn't $PROFILE"
# The same check build.sh makes before signing, on the binary that ships.
if grep -q -a "app.filekey.mac.test" "$BIN"; then fail "the binary has the test hooks compiled in"; fi
lipo "$BIN" -verify_arch arm64 x86_64 || fail "the binary isn't universal"

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP/Contents/Info.plist")
DMG="$OUT/FileKey-$VERSION-$BUILD.dmg"

# The .dmg is signed with the same certificate as the app: its leaf certificate, found by SHA-1 in the Keychain.
codesign -d --extract-certificates="$WORK/cert" "$APP" 2> /dev/null
SIGN_ID=$(shasum -a 1 "$WORK/cert0" | awk '{print toupper($1)}')
security find-identity -v -p codesigning | grep -q "$SIGN_ID" || fail "the app's certificate isn't in the Keychain"

# Sends $1 to Apple's notary service and waits; $2 names the results. Stops the release unless Apple accepts it.
notarize() {
  local result="$OUT/notary-$2.json" log="$OUT/notary-$2-log.json" id status
  echo "notarizing $2 (this usually takes a few minutes)"
  xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait --timeout 1h --output-format json > "$result" 2> "$result.err" || true
  # The answer is the last JSON object notarytool printed: its id and status ("Accepted", "Invalid", ...).
  read -r id status < <(python3 -I -c 'import json, sys
last = {}
for line in open(sys.argv[1]):
    line = line.strip()
    if line.startswith("{"):
        try: last = json.loads(line)
        except ValueError: pass
print(last.get("id", "-"), last.get("status", "-").replace(" ", "_"))' "$result")
  if [ "$id" = - ]; then id=""; fi
  if [ -n "$id" ]; then
    xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" "$log" > /dev/null 2>&1 || true
  fi
  if [ -f "$log" ]; then
    python3 -I -c 'import json, sys
issues = json.load(open(sys.argv[1])).get("issues") or []
print(f"  Apple listed {len(issues)} issue(s)")
for i in issues: print("   ", i.get("severity"), i.get("path"), i.get("message"))' "$log"
  fi
  [ "$status" = Accepted ] || fail "notarizing $2 ended with '${status:-no answer}' (see $result and $log)"
  echo "  accepted: $id"
  NOTARY_IDS+="$2 $id"$'\n'
}
NOTARY_IDS=""

# 3. Notarize the app and staple its ticket, so it opens even on a Mac that's offline the first time.
ditto -c -k --keepParent "$APP" "$WORK/FileKey.zip"
notarize "$WORK/FileKey.zip" app
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
codesign --verify --strict --deep "$APP" || fail "the app's signature doesn't verify after stapling"

# 4. The .dmg: the app and a link to Applications to drag it onto.
mkdir "$WORK/dmg"
ditto "$APP" "$WORK/dmg/FileKey.app"
ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -quiet -volname FileKey -srcfolder "$WORK/dmg" -fs HFS+ -format UDZO -ov "$DMG"
codesign --sign "$SIGN_ID" --timestamp "$DMG"
codesign --verify --strict "$DMG" || fail "the .dmg's signature doesn't verify"
notarize "$DMG" dmg
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"

# 5. Gatekeeper's view of the .dmg and of the app inside it, as shipped.
spctl --assess --type open --context context:primary-signature -vv "$DMG" 2>&1 | tee "$WORK/spctl-dmg" || true
grep -q 'source=Notarized Developer ID' "$WORK/spctl-dmg" || fail "Gatekeeper doesn't accept the .dmg"
mkdir "$WORK/mnt"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$WORK/mnt" "$DMG"
SHIPPED_OK=1
codesign --verify --strict --deep "$WORK/mnt/FileKey.app" || SHIPPED_OK=0
xcrun stapler validate "$WORK/mnt/FileKey.app" > /dev/null || SHIPPED_OK=0
spctl --assess --type execute -vv "$WORK/mnt/FileKey.app" 2>&1 | tee "$WORK/spctl-app" || true
grep -q 'source=Notarized Developer ID' "$WORK/spctl-app" || SHIPPED_OK=0
# Checking the app on the mounted .dmg registers it with Launch Services, even on a volume mounted -nobrowse, and the
# record outlives the detach. Left there it would be a second app.filekey.mac next to the development app.
"$LSREGISTER" -u "$WORK/mnt/FileKey.app" 2> /dev/null || true
hdiutil detach -quiet "$WORK/mnt"
[ "$SHIPPED_OK" = 1 ] || fail "the app inside the .dmg doesn't pass Gatekeeper's checks"

# 6. Done: the .dmg is the release, so the loose app goes.
"$LSREGISTER" -u "$APP" 2> /dev/null || true
rm -rf "$APP"
SHA=$(shasum -a 256 "$DMG" | awk '{print $1}')
echo "$SHA  $(basename "$DMG")" > "$DMG.sha256"
{
  echo "FileKey for Mac $VERSION (build $BUILD)"
  echo "made $(date '+%Y-%m-%d %H:%M %Z') from commit $COMMIT"
  echo "signed by $(grep '^Authority=Developer ID Application: ' <<< "$INFO" | sed 's/^Authority=//')"
  echo "notarization:"
  printf '%s' "$NOTARY_IDS" | sed 's/^/  /'
  echo "dmg: $(basename "$DMG"), $(stat -f %z "$DMG") bytes"
  echo "sha256: $SHA"
} > "$OUT/release-info.txt"
cat "$OUT/release-info.txt"
echo "release: ALL CHECKS PASS"
