#!/bin/bash
# Build FileKey.app (Phase 0) with the Command Line Tools: no Xcode project needed.
#
#   ./build.sh                                   ad-hoc signed. Everything works except passkeys,
#                                                which need the Associated Domains entitlement.
#   PROFILE=FileKey_Dev.provisionprofile ./build.sh
#                                                development-signed with webcredentials:filekey.app,
#                                                authorized by that provisioning profile.
#   AASA_MODE=developer PROFILE=... ./build.sh   adds ?mode=developer: macOS fetches the AASA file
#                                                straight from filekey.app instead of Apple's CDN (needs
#                                                `swcutil developer-mode -e true` on this Mac).
#   TEST_HOOKS=1 ./build.sh                      test-only build, kept apart from the real app: its own
#                                                bundle ID (app.filekey.mac.test), name ("FileKey Test"),
#                                                Services titles ("... (Test)") and folder (build-test/).
#                                                It reads a fixed PRF from defaults (FKTestPRFHex) instead
#                                                of asking for a passkey, so it is never signed with a
#                                                real identity and never opens .filekey files by default.
#   RELEASE=1 PROFILE=<Developer ID profile> ./build.sh
#                                                Developer ID signed with a secure timestamp, in
#                                                build-release.noindex/. Run by release.sh, which then
#                                                notarizes it and makes the .dmg; don't run it alone.
#
# Output: build/FileKey.app (or build-test/FileKey Test.app, or build-release.noindex/FileKey.app) and fkcli
# (test CLI) next to it.
set -euo pipefail
cd "$(dirname "$0")"

if [ "${TEST_HOOKS:-0}" = 1 ]; then
  if [ -n "${PROFILE:-}" ]; then
    echo "refusing: TEST_HOOKS builds unlock with a public test key, so they are never signed with a real identity" >&2
    exit 1
  fi
  if [ -n "${BUNDLE_ID:-}" ] && [ "$BUNDLE_ID" != app.filekey.mac.test ]; then
    echo "refusing: TEST_HOOKS builds always use the bundle ID app.filekey.mac.test" >&2
    exit 1
  fi
  BUNDLE_ID=app.filekey.mac.test
  EXE=FileKeyTest
  DISPLAY_NAME="FileKey Test"
  SERVICE_SUFFIX=" (Test)"
  HANDLER_RANK=None
  UTI_DECLARATION=UTImportedTypeDeclarations
  OUT=build-test
  DEFINES=(-D FILEKEY_TEST_HOOKS)
else
  BUNDLE_ID=${BUNDLE_ID:-app.filekey.mac}
  case "$BUNDLE_ID" in
    *.test) echo "refusing: $BUNDLE_ID is reserved for TEST_HOOKS builds" >&2; exit 1 ;;
  esac
  EXE=FileKey
  DISPLAY_NAME=FileKey
  SERVICE_SUFFIX=""
  HANDLER_RANK=Owner
  UTI_DECLARATION=UTExportedTypeDeclarations
  OUT=build
  DEFINES=()
fi
if [ "${RELEASE:-0}" = 1 ]; then
  if [ "${TEST_HOOKS:-0}" = 1 ]; then echo "refusing: a release never has the test hooks" >&2; exit 1; fi
  if [ -z "${PROFILE:-}" ]; then echo "refusing: a release needs PROFILE=<the Developer ID profile>" >&2; exit 1; fi
  if [ -n "${AASA_MODE:-}" ]; then echo "refusing: AASA_MODE is for testing on this Mac, never a release" >&2; exit 1; fi
  if [ "$BUNDLE_ID" != app.filekey.mac ]; then echo "refusing: a release is always app.filekey.mac" >&2; exit 1; fi
  # Apart from build/, where the development app may be running, and in a folder Spotlight skips (.noindex), so
  # this Mac doesn't register the release app with Launch Services next to the development one.
  OUT=build-release.noindex
fi
# A Developer ID profile covers every Mac (ProvisionsAllDevices). Only a release uses one, and a release uses nothing
# else. Checked before anything is built or deleted, so a wrong pairing never touches build/.
if [ -n "${PROFILE:-}" ]; then
  ALL_DEVICES=$(security cms -D -i "$PROFILE" 2> /dev/null | plutil -extract ProvisionsAllDevices raw - 2> /dev/null || echo false)
  if [ "$ALL_DEVICES" = true ] && [ "${RELEASE:-0}" != 1 ]; then
    echo "refusing: $PROFILE is a Developer ID profile; make a release with release.sh" >&2
    exit 1
  fi
  if [ "$ALL_DEVICES" != true ] && [ "${RELEASE:-0}" = 1 ]; then
    echo "refusing: $PROFILE isn't a Developer ID profile" >&2
    exit 1
  fi
fi
APP="$OUT/$DISPLAY_NAME.app"
SDK=$(xcrun --sdk macosx --show-sdk-path)
FLAGS=(-O -swift-version 5 -sdk "$SDK" -module-name FileKey)

mkdir -p "$OUT"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# The icon shows in the Dock while a passkey sheet waits with FileKey in the background. It matches the web app
# added to the Dock from Safari (Add to Dock): the glyph from icon.svg filling a white rounded tile, made from
# that app's own icon images with iconutil.
cp Resources/FileKey.icns "$APP/Contents/Resources/"
# The icon .filekey files get in Finder: the logo's own lock centred on a white page. Info.plist names it for the
# exported type and for the document type.
cp Resources/FileKeyDocument.icns "$APP/Contents/Resources/"

for arch in arm64 x86_64; do
  swiftc "${FLAGS[@]}" ${DEFINES[@]+"${DEFINES[@]}"} -target "$arch-apple-macos15.0" \
    Sources/Core/*.swift Sources/SecurityKey/*.swift Sources/App/*.swift -o "$OUT/FileKey-$arch"
done
lipo -create "$OUT/FileKey-arm64" "$OUT/FileKey-x86_64" -output "$APP/Contents/MacOS/$EXE"
rm -f "$OUT/FileKey-arm64" "$OUT/FileKey-x86_64"
# The test hooks register for notifications named app.filekey.mac.test.*, so that string in the binary
# means they were compiled in. A normal build must never have them.
if [ "${TEST_HOOKS:-0}" != 1 ] && grep -q -a "app.filekey.mac.test" "$APP/Contents/MacOS/$EXE"; then
  echo "refusing: this build has the test hooks compiled in" >&2
  rm -rf "$APP"
  exit 1
fi

swiftc -O -swift-version 5 -sdk "$SDK" -module-name fkcli Sources/Core/*.swift Sources/SecurityKey/*.swift Sources/CLI/main.swift -o "$OUT/fkcli"

sed -e "s/__BUNDLE_ID__/$BUNDLE_ID/g" -e "s/__BUILD__/$(date +%Y%m%d.%H%M)/g" \
  -e "s/__EXECUTABLE__/$EXE/g" -e "s/__DISPLAY_NAME__/$DISPLAY_NAME/g" -e "s/__SERVICE_SUFFIX__/$SERVICE_SUFFIX/g" \
  -e "s/__HANDLER_RANK__/$HANDLER_RANK/g" -e "s/__UTI_DECLARATION__/$UTI_DECLARATION/g" \
  Resources/Info.plist > "$APP/Contents/Info.plist"
plutil -lint -s "$APP/Contents/Info.plist"
if grep -q '__[A-Z_]*__' "$APP/Contents/Info.plist"; then echo "Info.plist has an unfilled placeholder" >&2; exit 1; fi
printf 'APPL????' > "$APP/Contents/PkgInfo"

if [ -n "${PROFILE:-}" ]; then
  DECODED=$(mktemp)
  trap 'rm -f "$DECODED"' EXIT
  security cms -D -i "$PROFILE" > "$DECODED"
  TEAM=$(/usr/libexec/PlistBuddy -c "Print :TeamIdentifier:0" "$DECODED")
  APPID=$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.application-identifier" "$DECODED")
  if [ "$APPID" != "$TEAM.$BUNDLE_ID" ]; then
    echo "profile is for $APPID, expected $TEAM.$BUNDLE_ID" >&2
    exit 1
  fi
  # A signature that verifies doesn't prove the profile is usable: it must also grant Associated Domains
  # (or every passkey request fails as "not associated"), be in date, and list this Mac.
  if ! /usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.developer.associated-domains" "$DECODED" > /dev/null 2>&1; then
    echo "profile doesn't grant Associated Domains (com.apple.developer.associated-domains)" >&2
    exit 1
  fi
  EXPIRES=$(plutil -extract ExpirationDate raw "$DECODED")
  if [[ "$EXPIRES" < "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ]]; then
    echo "profile expired on $EXPIRES; download a new one" >&2
    exit 1
  fi
  if plutil -extract ProvisionedDevices raw "$DECODED" > /dev/null 2>&1; then
    UDID=$(system_profiler SPHardwareDataType 2> /dev/null | awk -F': ' '/Provisioning UDID/ {print $2}')
    if [ -z "$UDID" ] || ! plutil -extract ProvisionedDevices json -o - "$DECODED" | grep -qF "\"$UDID\""; then
      echo "profile doesn't list this Mac; add it to the profile in the developer portal and download it again" >&2
      exit 1
    fi
  fi
  # Sign only with a certificate the profile lists: macOS rejects the entitlements at launch otherwise,
  # and a passing `codesign --verify` wouldn't show it.
  PROFILE_CERTS=" "
  COUNT=$(plutil -extract DeveloperCertificates raw "$DECODED")
  for ((i = 0; i < COUNT; i++)); do
    PROFILE_CERTS+="$(plutil -extract "DeveloperCertificates.$i" raw "$DECODED" | base64 -D | shasum -a 1 | awk '{print toupper($1)}') "
  done
  if [ -n "${SIGN_ID:-}" ]; then
    SIGN_ID=$(echo "$SIGN_ID" | tr '[:lower:]' '[:upper:]')
    case "$PROFILE_CERTS" in
      *" $SIGN_ID "*) ;;
      *) echo "SIGN_ID $SIGN_ID isn't one of the profile's certificates" >&2; exit 1 ;;
    esac
  else
    SIGN_ID=""
    for sha in $(security find-identity -v -p codesigning | awk '{print $2}' | grep -E '^[0-9A-F]{40}$' || true); do
      case "$PROFILE_CERTS" in *" $sha "*) SIGN_ID=$sha; break ;; esac
    done
    if [ -z "$SIGN_ID" ]; then
      echo "no signing identity in the keychain matches a certificate in $PROFILE" >&2
      exit 1
    fi
  fi
  # A release is signed with a Developer ID Application certificate and a secure timestamp from Apple.
  if [ "${RELEASE:-0}" = 1 ]; then
    SIGN_NAME=$(security find-identity -v -p codesigning | awk -v id="$SIGN_ID" '$2 == id { sub(/^[^"]*"/, ""); sub(/"$/, ""); print; exit }')
    case "$SIGN_NAME" in
      "Developer ID Application: "*) ;;
      *) echo "refusing: a release is signed with a Developer ID Application certificate, not '$SIGN_NAME'" >&2; exit 1 ;;
    esac
    TIMESTAMP=(--timestamp)
  else
    TIMESTAMP=(--timestamp=none)
  fi
  MODE=""
  if [ "${AASA_MODE:-}" = developer ]; then MODE="?mode=developer"; fi
  sed -e "s/__TEAM__/$TEAM/g" -e "s/__BUNDLE_ID__/$BUNDLE_ID/g" -e "s/__AASA_MODE__/$MODE/g" \
    Resources/FileKey.entitlements > "$OUT/FileKey.entitlements"
  cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
  codesign --force --options runtime "${TIMESTAMP[@]}" --entitlements "$OUT/FileKey.entitlements" --sign "$SIGN_ID" "$APP"
  echo "signed for team $TEAM with certificate $SIGN_ID and Associated Domains (webcredentials:filekey.app$MODE)"
  if [ "${RELEASE:-0}" = 1 ]; then
    echo "Developer ID signed with a secure timestamp: release.sh notarizes it next"
  else
    echo "development signature only: not a Developer ID, notarized release"
  fi
else
  codesign --force --sign - "$APP"
  if [ "${TEST_HOOKS:-0}" = 1 ]; then
    echo "TEST BUILD: unlocks with FKTestPRFHex (a public test key). Never use it for real files."
  else
    echo "ad-hoc signed: passkeys will fail with 'not associated' until built with PROFILE=..."
  fi
fi
codesign --verify --strict "$APP"
echo "built $APP and $OUT/fkcli"
