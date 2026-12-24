#!/bin/bash
# End-to-end check of the test build through Finder's Services and open events: every request asking for
# the key (a fixed public test key here, never a passkey) and freeing it when its work ends, declining, the
# time limit (for the passkey match check too), two requests taking turns, Stop ending requests that wait
# for the key, getting back to a key step left behind (the Dock icon, its bounce and its badge, and leaving the
# Dock without taking the focus), the passkey sheet opening only with FileKey in front (a request from Finder
# bringing FileKey forward, and Continue when macOS keeps another app in front), the Encrypt Files and Decrypt Files
# chooser not holding back Finder's requests,
# each key step's sheet on its own, from a window that shows nothing, on the screen in use, the progress window
# (up only for work that takes more than a second, with how far it has got and Stop, closing by itself when the
# work is done, and for what didn't happen, with OK), the menu (with the items that bring FileKey
# to the front when picked), the Logs window (which locking
# and unlocking never open), Check for Updates (from a local file only: a test build never asks filekey.app)
# and Install (a .dmg of the test build itself with a later build number, also from local files, with the test app moved
# out of the repository first: in the Documents folder, say, Install isn't offered), and Contact Us,
# Recovery (the test key's code shown behind its warning, copied to a clipboard of the
# test build's own and taken off again, and typed in to unlock), Stop and Quit stopping work in progress, a
# screen lock clearing the logs, the launch sweep of temp folders a crash left behind, the welcome window on a
# first launch, Open at Login (on by default; a stand-in plays the Mac's Login Items), and nothing kept on disk:
# no log file, and no file names, recovery words or anything above debug level in the system log. It never touches
# the real app, a real FileKey, the real clipboard or the Mac's real Login Items.
#
#   bash mac/Tests/services.sh
#
# With FK_SNAPSHOT_DIR set to a folder, the window read-backs also save pictures there (the recovery code's
# words replaced by dots), drawn by the app itself.
# With FK_EVENTS_LOG set to a file path, the run's event log is copied there at the end (to look into a
# failure; it's deleted with the rest otherwise).
#
# Stop and Quit mid-work are sent as ordinary distributed notifications, not forced ones, the way the
# system announces a screen lock, right after FileKey is put in the background (and has said it's inactive):
# AppKit holds such notifications for inactive apps unless the observer asks otherwise, so this also checks
# that FileKey does ask. The screen lock and sleep themselves come from the test build's own notices, which
# run the same code as the system's (a test can't send those).
#
# Nothing needs clicking. The test app comes forward for each request, with a window that shows nothing for
# the stand-in sheet, and takes the keyboard when it does: typing meant for another app goes to it then, and
# Return presses the progress window's OK while it shows one. Afterwards the app is quit, unregistered and
# deleted, along with its defaults and Application Support
# folder. (Left on disk, it would be registered again whenever Finder or Spotlight came across it, and its
# "(Test)" items would come back in the Services menu.)
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
MAC="$(dirname "$HERE")"
BID=app.filekey.mac.test
APP="$MAC/build-test/FileKey Test.app"
PS="$MAC/build-test/perform-service"
# A stand-in for an app with no Dock icon (Spotlight, a menu bar app's window), built from Tests/cover.swift.
COVER="$MAC/build-test/Cover.app"
COVER_BID=app.filekey.mac.test.cover
LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
PBS=/System/Library/CoreServices/pbs
SUPPORT="$HOME/Library/Application Support/$BID"
LEDGER="$SUPPORT/Scratch"
LOCK_SVC="Encrypt with FileKey (Test)"
UNLOCK_SVC="Decrypt with FileKey (Test)"
W="$(mktemp -d "${TMPDIR:-/tmp}/fk-services.XXXXXX")"
LOGPID=""
FAILS=0
SKIPS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS + 1)); }
# A part of a check that someone using the Mac meanwhile made impossible to tell: said, and counted, not passed.
skip() { echo "SKIP  $*"; SKIPS=$((SKIPS + 1)); }
# check <condition> <what it shows> [details printed only when it fails]
check() { if eval "$1"; then pass "$2"; else fail "$2"; if [ -n "${3:-}" ]; then echo "      ($3)"; fi; fi; }
running() { pgrep -x FileKeyTest > /dev/null; }
events() { grep -c "event $1" "$W/events.log"; }
# Milliseconds between the last two events matching $1 (from the log's own timestamps).
gap_ms() { grep "event $1" "$W/events.log" | tail -n 2 | awk '{ split($2, t, ":"); s = t[1] * 3600 + t[2] * 60 + t[3]; if (NR == 1) a = s; else printf "%d", (s - a) * 1000 }'; }
wait_for() { # wait_for <condition> <seconds>
  local i
  for ((i = 0; i < $2 * 10; i++)); do if eval "$1"; then return 0; fi; sleep 0.1; done
  eval "$1"
}
# The app records each temp folder in its ledger while it works ("<pid> <start> <device> <inode>\n<path>").
# The folders themselves sit in TemporaryItems, which can't be listed, so the ledger is how this script
# finds them.
# A ledger that isn't there or can't be listed reads as that, never as empty.
ledger_count() {
  local found
  [ -d "$LEDGER" ] || { echo missing; return 1; }
  found=$(find "$LEDGER" -type f) || { echo unreadable; return 1; }
  printf '%s' "$found" | grep -c . || true
}
ledger_paths() { local f; for f in "$LEDGER"/*; do if [ -f "$f" ]; then tail -n +2 "$f"; echo; fi; done; }
all_gone() { local p; while IFS= read -r p; do if [ -n "$p" ] && [ -e "$p" ]; then return 1; fi; done <<< "$1"; return 0; }
# Start a slow job and return once it is writing: its request was logged, and after it the test build said a first
# chunk was through ("writing", said once each file's first chunk is in: on a disk that clones files, what's written
# has no name to look for).
started() {
  [ "$(events "request mode=$1")" -gt "$2" ] || return 1
  local r w
  r=$(grep -n "event request mode=$1" "$W/events.log" | tail -n 1 | cut -d: -f1)
  w=$(grep -n "event writing mode=$1" "$W/events.log" | tail -n 1 | cut -d: -f1)
  [ -n "$w" ] && [ "$w" -gt "$r" ]
}
# only_in <folder> <name>...: the folder holds those and nothing else, hidden items included.
only_in() { local d=$1; shift; [ "$(ls -A "$d" | LC_ALL=C sort | tr '\n' '|')" = "$(printf '%s\n' "$@" | LC_ALL=C sort | tr '\n' '|')" ]; }
# Every key handed out has been freed again.
all_freed() { [ "$(events "key-dropped")" = "$(events "key via=")" ]; }
# Send one of the test build's notices and wait for the event it ends with.
post_and_wait() { # post_and_wait <notice> <event it ends with>
  local ev=$2 n; n=$(events "$ev")
  "$PS" --post-now "$BID.$1" > /dev/null
  wait_for '[ "$(events "$ev")" -gt $n ]' 5
}
# Send one of the test build's notices with text (a button's or menu item's title, files one per line, or what to
# type), and wait for the event it ends with.
post_with() { # post_with <notice> <text> <event it ends with>
  local ev=$3 n; n=$(events "$ev")
  "$PS" --post-with "$BID.$1" "$2" > /dev/null
  wait_for '[ "$(events "$ev")" -gt $n ]' 5
}
# What the last event starting with $1 says after it.
latest() { grep -o "event $1.*" "$W/events.log" | tail -n 1 | cut -c$((${#1} + 7))-; }
# Whether the Logs window has $1 anywhere in it, and whether the progress window's report has.
logs_have() { post_with logs-contain "$1" "logs-contain=" && latest "logs-contain="; }
report_has() { post_with report-contain "$1" "report-contain=" && latest "report-contain="; }
# The menu bar icon as it is now: its symbol and its Accessibility label.
status_icon() { post_and_wait status-icon "status-icon " && latest "status-icon "; }
# Both have every one of the lines given (yes or no).
both_have() { local l; for l in "$@"; do [ "$(report_has "$l")" = yes ] && [ "$(logs_have "$l")" = yes ] || { echo no; return; }; done; echo yes; }
# The events since line $1 of the log.
events_since() { tail -n +$(($1 + 1)) "$W/events.log"; }
# How many lines the progress window's report has.
report_count() { local l; l=$(progress_line); echo "${l##*| report=}"; }
# The test build's fixed key (what its stand-in sheet answers with), and the key it gives instead for a sheet that
# offers just one passkey: the fixed key mixed with that passkey's ID (hex), SHA-256 of the two.
TESTKEY=$(printf '11%.0s' {1..32})
new_key() { printf '%s%s' "$TESTKEY" "$1" | xxd -r -p | shasum -a 256 | cut -c1-64; }
# The menu's items as last read back (menu option=0 or 1), joined by |.
menu_line() { grep -o "event menu option=$1 items=.*" "$W/events.log" | tail -n 1 | sed 's/^event menu option=. items=//'; }
# Why the test app keeps an idle Mac from going to sleep, as macOS lists it (nothing when it doesn't).
awake() { /usr/bin/pmset -g assertions | grep "(FileKeyTest)" | sed -n 's/.*PreventUserIdleSystemSleep named: "\([^"]*\)".*/\1/p' | tr '\n' '|'; }
# The progress window as it is now, read back from its views (test build only, file names left out), such as
# "open=yes | title=Encrypt “*” | parts=request,footer | buttons=Stop | report=0".
progress_line() { post_and_wait progress-window "progress-window open=" && grep -o "event progress-window open=.*" "$W/events.log" | tail -n 1 | sed 's/^event progress-window //'; }
CLOSED="open=no | title=FileKey | parts= | buttons= | report=0"
# Press the progress window's OK (when it shows), then wait for the window to go.
press_ok() { post_and_wait progress-ok "test-progress-ok pressed=" && wait_for '[ "$(progress_line)" = "$CLOSED" ]' 3; }
# Press OK on the progress window's report. If FileKey wasn't in front when the report came (typing or a click in
# another app took the front), the report waits behind a badge on the Dock icon, so FileKey is brought forward
# first, as a click on that icon would, which shows it.
ok_report() {
  if progress_line | grep -q "^open=no" && [ "$(badge)" = "!" ]; then
    open -a "$APP"
    wait_for 'progress_line | grep -q "^open=yes"' 3
  fi
  press_ok
}
# The progress window has put itself away (it does so a moment after the last work ends).
closed_soon() { wait_for '[ "$(progress_line)" = "$CLOSED" ]' 3; }
# How LaunchServices sees FileKey right now: Foreground (in the Dock and Command-Tab) or UIElement (menu bar
# only); and its Dock badge, if it has one.
apptype() { lsappinfo info -only ApplicationType -app "$BID" | sed -n 's/.*="\(.*\)"$/\1/p'; }
badge() { lsappinfo info -only StatusLabel -app "$BID" | sed -n 's/.*"label"="\([^"]*\)".*/\1/p'; }
front_is() { lsappinfo info -only bundleID "$(lsappinfo front)" | grep -qF "\"$1\""; }
in_front() { front_is "$BID"; }
# Whole seconds since the last keyboard or mouse input (none of this script's own steps count as input).
idle_s() { ioreg -c IOHIDSystem | awk '/HIDIdleTime/ { print int($NF / 1000000000); exit }'; }
# Bring the stand-in app with no Dock icon to the front. The first time it starts in the background, so it's
# opened twice.
cover() {
  if ! pgrep -x FileKeyTestCover > /dev/null; then
    open -a "$COVER"; wait_for 'pgrep -x FileKeyTestCover > /dev/null' 5; sleep 0.5
  fi
  open -a "$COVER"
}
# Put FileKey in the background and wait until it says it's inactive.
background() {
  local n; n=$(events "inactive")
  "$PS" --post-now "$BID.background" > /dev/null
  wait_for '[ "$(events "inactive")" -gt $n ]' 6
}
# LaunchServices still lists an app for a moment after its process has ended, and an open in that moment goes to
# the app that's gone (error -600), so nothing launches: before launching it again, wait for that to clear too.
ls_gone() { [ -z "$(lsappinfo find bundleid="$BID" 2> /dev/null)" ]; }
quit_app() {
  if running; then "$PS" --post-now "$BID.quit" > /dev/null; wait_for '! running' 15 || pkill -x FileKeyTest; fi
  wait_for ls_gone 5
}
# Remove temp folders the ledger still lists (only real folders named the way FileKey names them) before its
# Application Support folder is deleted, so a failed run can't leave plaintext behind with no record of it.
clear_ledger() {
  local p
  while IFS= read -r p; do
    case "$(basename "$p")" in
      NSIRD_FileKeyTest_* | .filekey-scratch-* | filekey-scratch-*)
        if [ -d "$p" ] && [ ! -L "$p" ]; then rm -rf "$p" && echo "cleanup: removed a temp folder the test app left recorded"; fi ;;
    esac
  done <<< "$(ledger_paths)"
}
cleanup() {
  quit_app
  pkill -x FileKeyTestCover
  "$LSREG" -u "$COVER" > /dev/null 2>&1
  rm -rf "$COVER"
  defaults delete "$BID" > /dev/null 2>&1
  clear_ledger
  rm -rf "$SUPPORT"
  # Delete the test app, not just unregister it: left on disk, it is registered again whenever Finder or
  # Spotlight comes across it, and its "(Test)" items come back in the Services menu.
  "$LSREG" -u "$APP" > /dev/null 2>&1
  rm -rf "$APP"
  "$PBS" -update > /dev/null 2>&1
  if [ -n "$LOGPID" ]; then kill "$LOGPID" 2> /dev/null; fi
  if [ -n "${FK_EVENTS_LOG:-}" ] && [ -f "$W/events.log" ]; then cp "$W/events.log" "$FK_EVENTS_LOG"; fi
  rm -rf "$W"
}
# Each request asks to bring FileKey to the front, and its passkey step waits until it's there, which can't
# happen while the screen is locked (the login window stays in front), so a run then fails most checks.
# (grep reads all of ioreg's output: with -q it would stop early, ioreg would get SIGPIPE, and pipefail would
# make the whole test fail even while the screen is locked.)
screen_locked() { ioreg -n Root -d1 | grep '"CGSSessionScreenIsLocked"=Yes' > /dev/null; }
if screen_locked; then
  rm -rf "$W"
  echo "services: the screen is locked; unlock it and run again"
  exit 2
fi
# Nor while another account has the screen (fast user switching): nothing of this one's comes to the front then.
if [ "$(stat -f %u /dev/console)" != "$(id -u)" ]; then
  rm -rf "$W"
  echo "services: another account is on the screen; switch to this one and run again"
  exit 2
fi
# Nobody touches the Mac during a run, so the screen saver can come on partway and lock the screen, which fails the
# checks after it. Holding the display awake (as a playing video does) keeps the screen saver off until this script
# ends; caffeinate goes with it.
caffeinate -d -w $$ > /dev/null 2>&1 &
trap cleanup EXIT

echo "== build"
(cd "$MAC" && TEST_HOOKS=1 ./build.sh > "$W/build.txt" 2>&1) || { cat "$W/build.txt"; exit 1; }
swiftc -O "$HERE/perform-service.swift" -o "$PS" || exit 1
rm -rf "$COVER" && mkdir -p "$COVER/Contents/MacOS"
swiftc -O "$HERE/cover.swift" -o "$COVER/Contents/MacOS/FileKeyTestCover" || exit 1
cat > "$COVER/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$COVER_BID</string>
  <key>CFBundleName</key><string>FileKey Test Cover</string>
  <key>CFBundleExecutable</key><string>FileKeyTestCover</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF
codesign --force --sign - "$COVER" > /dev/null 2>&1 || exit 1
quit_app
defaults delete "$BID" > /dev/null 2>&1
clear_ledger
rm -rf "$SUPPORT"
# Anything FileKey might write under ~/Library/Logs from here on is newer than this.
touch "$W/start"
defaults write "$BID" FKTestPRFHex "$TESTKEY"
# As if FileKey had a passkey on this Mac already, so a first lock doesn't open the setup window; the setup has
# its own section below.
defaults write "$BID" FKPasskeyReady -bool true
# ...and as if it had launched here before, so no launch opens the welcome window; that has its own section too.
defaults write "$BID" FKWelcomed -bool true
# The window goes to the screen with the pointer. The run picks the screen instead, so it doesn't depend on
# where the pointer is: the first one, except in the check of that.
defaults write "$BID" FKTestScreen -int 0
if [ -n "${FK_SNAPSHOT_DIR:-}" ]; then mkdir -p "$FK_SNAPSHOT_DIR" && defaults write "$BID" FKTestSnapshotDir "$FK_SNAPSHOT_DIR"; fi
"$LSREG" -f "$APP" && "$PBS" -update
check '/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist" | grep -qx "$BID" && ! codesign -d --entitlements - "$APP" 2>&1 | grep -q associated-domains' \
  "test build: its own bundle ID, no Associated Domains"
# The icon .filekey files get in Finder, named for the document type and for the type itself (a test build only
# imports the type, so the real app stays its owner), and the kind Finder gives them.
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist" 2> /dev/null; }
check '[ "$(plist CFBundleDocumentTypes:0:CFBundleTypeIconFile)" = FileKeyDocument ] && [ "$(plist UTImportedTypeDeclarations:0:UTTypeIconFile)" = FileKeyDocument ] && [ "$(plist UTImportedTypeDeclarations:0:UTTypeDescription)" = "FileKey encrypted file" ] && [ "$(plist CFBundleDocumentTypes:0:CFBundleTypeName)" = "FileKey encrypted file" ] && cmp -s "$APP/Contents/Resources/FileKeyDocument.icns" "$MAC/Resources/FileKeyDocument.icns"' \
  "the build gives .filekey files FileKey's own icon (FileKeyDocument, for the document type and the type) and calls their kind “FileKey encrypted file”"
/usr/bin/log stream --style compact --level debug --predicate "subsystem == \"$BID\"" > "$W/events.log" 2>&1 &
LOGPID=$!
disown "$LOGPID" # no "Terminated" notice when cleanup stops it
sleep 1
open -g "$APP"
wait_for '[ "$(events "launched")" -ge 1 ]' 15

echo "== every request asks for the key, and frees it when its work ends"
NAME="fk-private-name-$$.txt"
printf 'hello from services\n' > "$W/$NAME"
"$PS" "$LOCK_SVC" "$W/$NAME" --expect "$W/$NAME.filekey" > /dev/null; rc=$?
wait_for 'all_freed' 3
check '[ $rc = 0 ] && [ "$(events "key via=test-hook")" = 1 ] && all_freed' \
  "Lock from Finder asks for the key (the test key here), locks, and frees the key when it's done"
check '[ "$(logs_have "Finder: encrypt “$NAME”")" = yes ]' \
  "...and the Logs window keeps the request, naming its file and the way it came (Finder)"
check '[ "$(logs_have "Passkey code ")" = yes ] && [ "$(logs_have ", via the fixed test key.")" = yes ] && [ "$(logs_have "Encrypted $NAME → $NAME.filekey (")" = yes ]' \
  "...the passkey code it used and how it got the key, and what it locked into what, with how long it took"
for d in u1 u2 u3 u4 u5 u6 u7 u8 u9 u10 u11 u12; do mkdir -p "$W/$d" && cp "$W/$NAME.filekey" "$W/$d/"; done
"$PS" "$UNLOCK_SVC" "$W/u1/$NAME.filekey" --expect "$W/u1/$NAME" > /dev/null; rc=$?
wait_for 'all_freed' 3
check '[ $rc = 0 ] && [ "$(events "key via=test-hook")" = 2 ] && all_freed && cmp -s "$W/u1/$NAME" "$W/$NAME"' \
  "Unlock right after asks again (nothing stays unlocked), comes back identical, and frees its key"
# Opened as a double-click opens it. FileKey asks to come forward as the file arrives, since macOS doesn't always
# bring it forward for one (a double-click that started FileKey left it behind, and the sheet waited for
# Continue). Coming forward itself is up to macOS, so only the asking is checked here.
opens=$(events "come-forward active=[a-z]* via=open")
open -a "$APP" "$W/u2/$NAME.filekey"
wait_for '[ -e "$W/u2/$NAME" ]' 10
wait_for 'all_freed' 3
wait_for '[ "$(events "come-forward active=[a-z]* via=open")" -gt $opens ]' 2; asked=$?
check '[ -e "$W/u2/$NAME" ] && [ "$(events "key via=test-hook")" = 3 ] && [ "$(events "key-dropped")" = 3 ] && [ $asked = 0 ]' \
  "open events (a double-click, or any program running open) ask too, ask to bring FileKey to the front as they arrive, and free the key" \
  "asked=$asked $(latest "come-forward active=") after=$(latest "key-front after=")"

echo "== saying no, the time limit, and taking turns"
defaults write "$BID" FKTestKeyDecline -bool true
"$PS" "$UNLOCK_SVC" "$W/u3/$NAME.filekey" --expect-none "$W/u3/$NAME" --wait 3 > /dev/null; rc=$?
check '[ $rc = 0 ] && [ "$(events "key-failed cancelled")" = 1 ]' "declining the key step writes nothing"
defaults delete "$BID" FKTestKeyDecline
# A sheet that fails instead (FKTestKeyError stands in for Apple's): key_error <FKTestKeyError> <its key-failed tag>
# <why> runs a Finder unlock through it, and sets ke_ok when nothing was written and the progress window (until OK)
# and the Logs window both say why.
key_error() {
  local d="$W/ke-$1" failed
  mkdir -p "$d" && cp "$W/$NAME.filekey" "$d/"
  failed=$(events "key-failed $2")
  defaults write "$BID" FKTestKeyError "$1"
  "$PS" "$UNLOCK_SVC" "$d/$NAME.filekey" --expect-none "$d/$NAME" --wait 3 > /dev/null; rc=$?
  defaults delete "$BID" FKTestKeyError
  wait_for '[ "$(progress_line)" = "open=yes | title=FileKey | parts=report,footer | buttons=OK | report=1" ]' 3; told=$?
  said=$(both_have "Didn't decrypt “$NAME.filekey”. $3")
  press_ok
  ke_ok=no
  if [ $rc = 0 ] && [ "$(events "key-failed $2")" = $((failed + 1)) ] && [ ! -e "$d/$NAME" ] && [ $told = 0 ] && [ "$said" = yes ] && all_freed; then ke_ok=yes; fi
}
key_error noprf no_prf "This passkey doesn't work with FileKey. Try one saved in Apple's Passwords app."
check '[ $ke_ok = yes ]' \
  "a passkey that can't give FileKey its key (no PRF) writes nothing, and the progress window and the Logs window say so, and where to keep one that can" "rc=$rc told=$told said=$said"
key_error 1004 '.*AuthorizationError#1004' "The passkey prompt couldn't finish (error 1004). Try again."
check '[ $ke_ok = yes ]' \
  "...an error from Apple's sheet writes nothing, and both say the prompt couldn't finish, with the error's number, and to try again" "rc=$rc told=$told said=$said"
key_error unexpected unexpected_credential "The passkey prompt gave an answer FileKey can't use. Try again."
check '[ $ke_ok = yes ]' \
  "...and so does an answer FileKey can't use" "rc=$rc told=$told said=$said"
defaults write "$BID" FKTestKeyDelayMs -int 4000
defaults write "$BID" FKTestKeyTimeoutMs -int 800
began=$SECONDS; unseen=$(events "unseen count=")
"$PS" "$UNLOCK_SVC" "$W/u4/$NAME.filekey" --expect-none "$W/u4/$NAME" --wait 4 > /dev/null; rc=$?
check '[ $rc = 0 ] && [ "$(events "key-timeout")" = 1 ] && [ "$(events "key-failed timeout")" = 1 ]' \
  "a key step nobody answers ends at the time limit and writes nothing"
# Nobody pressed anything, so the progress window comes up to say so once the sheet has gone, and stays until OK
# closes it. That's with FileKey still in front then. Typing or a click in another app meanwhile takes the front
# (the run is often made while the Mac is in use; WindowServer's log shows it as DoDeferredOrdering), and the
# report then waits behind a badge on the Dock icon until FileKey comes forward (a click on that icon, here
# open -a). That counts only while the Mac was in use.
told=$(progress_line)
used=no; [ "$(idle_s)" -lt $((SECONDS - began)) ] && used=yes
via=window
if [ $used = yes ] && [ "$(events "unseen count=")" -gt $unseen ] && [ "${told#open=no }" != "$told" ]; then
  via=badge
  open -a "$APP"
  wait_for 'progress_line | grep -q "^open=yes"' 3
  told=$(progress_line)
fi
pressed=$(events "test-progress-ok pressed=yes")
press_ok; shut=$?
check '[ "$told" = "open=yes | title=FileKey | parts=report,footer | buttons=OK | report=1" ] && [ "$(events "test-progress-ok pressed=yes")" = $((pressed + 1)) ] && [ $shut = 0 ]' \
  "...and the progress window says so, with OK in place of Stop, until OK closes it" "told=$told shut=$shut via=$via used=$used"
if [ $via = badge ]; then echo "      (the Mac was in use and another app took the front, so the report waited behind the Dock badge until FileKey came forward)"; fi
# The passkey match check takes the same turn, so it gets the same limit: a request behind it isn't stuck.
defaults write "$BID" FKTestKeyTimeoutMs -int 1500
ct=$(events "check-failed timeout"); kt=$(events "key-failed timeout"); waits=$(events "key-wait ahead=1")
"$PS" --post-now "$BID.check" > /dev/null
sleep 0.3
"$PS" "$UNLOCK_SVC" "$W/u5/$NAME.filekey" --expect-none "$W/u5/$NAME" --wait 4 > /dev/null; rc=$?
told=$(progress_line)
ok_report
check '[ $rc = 0 ] && [ "$(events "check-failed timeout")" = $((ct + 1)) ] && [ "$(events "key-wait ahead=1")" = $((waits + 1)) ] && [ "$(events "key-failed timeout")" = $((kt + 1)) ] && [ "${told##*| }" = "report=2" ]' \
  "a passkey match check nobody answers ends at the time limit too, and the request waiting behind it then gets its own turn (the progress window reports both)"
defaults delete "$BID" FKTestKeyTimeoutMs
defaults write "$BID" FKTestKeyDelayMs -int 1500
keys=$(events "key via="); waits=$(events "key-wait ahead=1")
"$PS" "$UNLOCK_SVC" "$W/u6/$NAME.filekey" --expect "$W/u6/$NAME" --wait 10 > /dev/null &
P1=$!
sleep 0.3
"$PS" "$UNLOCK_SVC" "$W/u7/$NAME.filekey" --expect "$W/u7/$NAME" --wait 10 > /dev/null; rc2=$?
wait "$P1"; rc1=$?
wait_for 'all_freed' 3
check '[ $rc1 = 0 ] && [ $rc2 = 0 ] && [ "$(events "key via=")" = $((keys + 2)) ] && [ "$(events "key-wait ahead=1")" = $((waits + 1)) ] && [ "$(gap_ms "key via=test-hook")" -ge 1200 ] && all_freed' \
  "two requests at once each get their own key step, one after the other, and both keys are freed"
# Stop with one request at the sheet and another, plus a match check, in line. The stand-in sheet would
# answer after 6 s and the watch runs 8 s, so a Stop that didn't end them would let the files appear.
defaults write "$BID" FKTestKeyDelayMs -int 6000
before=$(events "request mode=unlock"); waits=$(events "key-wait")
kc=$(events "key-failed cancelled"); cc=$(events "check-failed cancelled"); checks=$(events "check via=")
"$PS" "$UNLOCK_SVC" "$W/u8/$NAME.filekey" --expect-none "$W/u8/$NAME" --wait 8 > /dev/null &
P1=$!
wait_for '[ "$(events "request mode=unlock")" -gt $before ]' 5
"$PS" "$UNLOCK_SVC" "$W/u9/$NAME.filekey" --expect-none "$W/u9/$NAME" --wait 8 > /dev/null &
P2=$!
"$PS" --post-now "$BID.check" > /dev/null
wait_for '[ "$(events "key-wait")" -ge $((waits + 2)) ]' 5
"$PS" --post "$BID.stop" > /dev/null
wait_for '[ "$(events "key-failed cancelled")" -ge $((kc + 2)) ] && [ "$(events "check-failed cancelled")" -ge $((cc + 1)) ]' 2; prompt=$?
wait "$P1"; rc1=$?
wait "$P2"; rc2=$?
check '[ $prompt = 0 ] && [ $rc1 = 0 ] && [ $rc2 = 0 ] && [ "$(events "stop by=test jobs=0 waiting=2")" = 1 ] && [ "$(events "check via=")" = $checks ]' \
  "Stop ends every request waiting for the key at once (the one at the sheet and those in line): nothing is written, and the queued match check never opens"
defaults delete "$BID" FKTestKeyDelayMs
wait_for 'all_freed' 5
check 'all_freed' "...and no key is left over: every one handed out was freed"
# Each request takes its place in line as it arrives, before its files are checked, so an unlock that comes while a
# lock is still checking its files waits for the lock's sheet, though its own checks finish first. (The test build
# holds the lock after its checks, still checking as far as the rest of the app can tell.)
mkdir -p "$W/o1" "$W/o2" && printf 'order\n' > "$W/o1/order.txt" && cp "$W/$NAME.filekey" "$W/o2/"
defaults write "$BID" FKTestCheckHold -bool true
defaults write "$BID" FKTestCheckHoldMode lock
held=$(events "test-check-held"); keys=$(events "key via="); waits=$(events "key-wait ahead=1")
"$PS" "$LOCK_SVC" "$W/o1/order.txt" --expect "$W/o1/order.txt.filekey" --wait 15 > /dev/null &
P1=$!
wait_for '[ "$(events "test-check-held")" -gt $held ]' 5; holding=$?
"$PS" "$UNLOCK_SVC" "$W/o2/$NAME.filekey" --expect "$W/o2/$NAME" --wait 15 > /dev/null &
P2=$!
wait_for '[ "$(events "key-wait ahead=1")" -gt $waits ]' 5; waited=$?
sleep 0.5
early=$(( $(events "key via=") - keys ))
post_and_wait check-release "test-check-released"
defaults delete "$BID" FKTestCheckHold
defaults delete "$BID" FKTestCheckHoldMode
wait "$P1"; rc1=$?
wait "$P2"; rc2=$?
wait_for 'all_freed' 3
order=$(grep -o "event key via=[^ ]* for=[a-z]*" "$W/events.log" | tail -n 2 | sed 's/.*for=//' | tr '\n' ' ')
check '[ $holding = 0 ] && [ $waited = 0 ] && [ $early = 0 ] && [ $rc1 = 0 ] && [ $rc2 = 0 ] && [ "$(events "key via=")" = $((keys + 2)) ] && [ "$order" = "lock unlock " ] && all_freed' \
  "a request that comes while an earlier one is still checking its files waits for that one's sheet, though its own checks finish first" \
  "holding=$holding waited=$waited early=$early rc1=$rc1 rc2=$rc2 order=$order"
# Stop while a request is still checking its files ends it there: the files after it aren't checked, and no sheet
# comes. (The test build pauses 1.5 s after each item it checks, so these four would take six seconds.)
mkdir -p "$W/s1" && for i in 1 2 3 4; do printf 'stop %s\n' $i > "$W/s1/s$i.txt"; done
defaults write "$BID" FKTestCheckSlowMs -int 1500
keys=$(events "key via="); reqs=$(events "request mode=lock"); kc=$(events "key-failed"); sc=$(events "stop by=test jobs=0 waiting=0 checking=1")
"$PS" "$LOCK_SVC" "$W/s1/s1.txt" "$W/s1/s2.txt" "$W/s1/s3.txt" "$W/s1/s4.txt" \
  --expect-none "$W/s1/s1.txt.filekey" --expect-none "$W/s1/s4.txt.filekey" --wait 6 > /dev/null &
P1=$!
wait_for '[ "$(events "request mode=lock")" -gt $reqs ]' 5
sleep 0.3
"$PS" --post "$BID.stop" > /dev/null
stopped=$SECONDS
idle=1
for _ in 1 2 3 4 5 6 7 8; do
  sleep 0.25
  post_and_wait menu "menu option=1"
  case "$(menu_line 0)" in Working…*) ;; *) idle=0; break ;; esac
done
took=$((SECONDS - stopped))
defaults delete "$BID" FKTestCheckSlowMs
wait "$P1"; rc=$?
check '[ $idle = 0 ] && [ $rc = 0 ] && [ "$(events "key via=")" = $keys ] && [ "$(events "key-failed")" = $kc ] && [ "$(events "stop by=test jobs=0 waiting=0 checking=1")" = $((sc + 1)) ] && [ "$(logs_have "Stopped 1 job in progress.")" = yes ]' \
  "Stop while a request is still checking its files ends it there, with the rest unchecked: no sheet, nothing written, the menu soon no longer says Working…, and the stop counts it as in progress" \
  "idle=$idle rc=$rc took=${took}s"
check '[ "$(logs_have "Finder: encrypt “s1.txt”, “s2.txt”, “s3.txt” and 1 more")" = yes ]' \
  "a request of four files is named in the Logs window by its first three, then how many more"

echo "== getting back to a key step left behind"
# Start from the menu bar only.
background
wait_for '[ "$(apptype)" = UIElement ]' 5
# The test key waits 5 s, like a sheet nobody has answered yet. FileKey goes to the background meanwhile,
# comes forward (what a click on the Dock icon does) and goes to the background again: one bounce in all.
defaults write "$BID" FKTestKeyDelayMs -int 5000
shown=$(events "dock shown for=sheet"); hidden=$(events "dock hidden"); bounces=$(events "bounce"); before=$(events "request mode=unlock")
"$PS" "$UNLOCK_SVC" "$W/u10/$NAME.filekey" --expect "$W/u10/$NAME" --wait 12 > /dev/null &
P1=$!
wait_for '[ "$(events "request mode=unlock")" -gt $before ]' 5
background
wait_for '[ "$(events "dock shown for=sheet")" -gt $shown ] && [ "$(apptype)" = Foreground ]' 3; docked=$?
wait_for '[ "$(events "bounce")" -gt $bounces ]' 2; bounced=$?
open -a "$APP"
wait_for 'in_front' 3; front=$?
background
wait "$P1"; rc=$?
wait_for '[ "$(events "dock hidden")" -gt $hidden ] && [ "$(apptype)" = UIElement ]' 6; left=$?
check '[ $docked = 0 ] && [ $bounced = 0 ] && [ $front = 0 ] && [ $rc = 0 ] && [ $left = 0 ] && [ "$(events "bounce")" = $((bounces + 1)) ]' \
  "a key step left behind puts FileKey in the Dock and Command-Tab and bounces it once, even if it goes to the background again; it leaves the Dock once the request is done"
# This time the key step runs out of time in the background.
defaults write "$BID" FKTestKeyDelayMs -int 4000
defaults write "$BID" FKTestKeyTimeoutMs -int 1500
hidden=$(events "dock hidden"); unseen=$(events "unseen count=1"); shownback=$(events "unseen-shown count=1"); before=$(events "request mode=unlock")
"$PS" "$UNLOCK_SVC" "$W/u11/$NAME.filekey" --expect-none "$W/u11/$NAME" --wait 4 > /dev/null &
P1=$!
wait_for '[ "$(events "request mode=unlock")" -gt $before ]' 5
background
wait "$P1"; rc=$?
wait_for '[ "$(events "unseen count=1")" -gt $unseen ]' 3
sleep 2.5 # past the Dock icon's 2 s wait before leaving: it must stay
t1=$(apptype); b1=$(badge)
open -a "$APP" # what a click on the Dock icon does
wait_for '[ "$(events "unseen-shown count=1")" -gt $shownback ]' 5; seen=$?
b2=$(badge)
told=$(progress_line)
background
wait_for '[ "$(events "dock hidden")" -gt $hidden ] && [ "$(apptype)" = UIElement ]' 6; left=$?
check '[ $rc = 0 ] && [ "$t1" = Foreground ] && [ "$b1" = "!" ] && [ $seen = 0 ] && [ -z "$b2" ] && [ "$told" = "open=yes | title=FileKey | parts=report,footer | buttons=OK | report=1" ] && [ $left = 0 ]' \
  "a key step that runs out of time in the background keeps FileKey in the Dock with a badge until it comes forward; then the progress window says so and the badge goes, and the Dock icon goes once FileKey is in the background again"
press_ok
defaults delete "$BID" FKTestKeyTimeoutMs
# Brought forward from the Dock, FileKey owns the menu bar, and keeps it when an app with no Dock icon comes in
# front. Leaving the Dock then would make macOS bring the next app with a Dock icon forward, taking the focus
# from the app in front, so FileKey waits until an ordinary app is in front. The stand-in comes in front while
# the sheet is still open (the test key holds its answer until then), so the request ends with FileKey in the
# background. (A request that ends with FileKey in front hands the keyboard back to the app before it, which
# then owns the menu bar.)
# This check watches which app is in front for about ten seconds, so a click in another app while it runs throws
# it off (that click shows in WindowServer's log as DoDeferredOrdering). A try that fails while the Mac was in
# use runs again, up to three tries; one that fails with nobody at the keyboard or mouse is a failure.
defaults write "$BID" FKTestKeyHold -bool true
DOCK_OK='[ $docked = 0 ] && [ $front = 0 ] && [ $rc = 0 ] && [ $covered = 0 ] && [ $waited = 0 ] && [ "$t1" = Foreground ] && [ $still1 = 0 ] && [ "$t2" = Foreground ] && [ $still2 = 0 ] && [ $left = 0 ] && [ $finder = 0 ]'
for try in 1 2 3; do
  began=$SECONDS
  rm -f "$W/u12/$NAME"
  hidden=$(events "dock hidden"); kept=$(events "dock kept for=menu-bar"); before=$(events "request mode=unlock")
  "$PS" "$UNLOCK_SVC" "$W/u12/$NAME.filekey" --expect "$W/u12/$NAME" --wait 10 > /dev/null &
  P1=$!
  wait_for '[ "$(events "request mode=unlock")" -gt $before ]' 5
  background
  wait_for '[ "$(apptype)" = Foreground ]' 3; docked=$?
  open -a "$APP"
  wait_for 'in_front' 3; front=$?
  cover
  wait_for 'front_is "$COVER_BID"' 5; covered=$?
  post_and_wait key-release "test-key-released"
  wait "$P1"; rc=$?
  # FileKey says it's staying at its first look, 2 s after its sheet closed in the background. It must still be
  # in the Dock with the stand-in in front then, and again after its next look.
  wait_for '[ "$(events "dock kept for=menu-bar")" -gt $kept ]' 4; waited=$?
  t1=$(apptype); front_is "$COVER_BID"; still1=$?
  sleep 2.5
  t2=$(apptype); front_is "$COVER_BID"; still2=$?
  open -a Finder
  wait_for '[ "$(events "dock hidden")" -gt $hidden ] && [ "$(apptype)" = UIElement ]' 6; left=$?
  front_is com.apple.finder; finder=$?
  DOCK_PARTS="docked=$docked front=$front rc=$rc covered=$covered waited=$waited t1=$t1 still1=$still1 t2=$t2 still2=$still2 left=$left finder=$finder"
  if eval "$DOCK_OK" || [ "$(idle_s)" -ge $((SECONDS - began)) ] || [ $try = 3 ]; then break; fi
  echo "      (try $try failed while the Mac was in use: $DOCK_PARTS; trying again)"
  # Start the next try as this one should have ended: the stand-in gone, an ordinary app in front, FileKey out
  # of the Dock.
  pkill -x FileKeyTestCover
  open -a Finder
  wait_for '[ "$(apptype)" = UIElement ]' 6
done
check "$DOCK_OK" \
  "with an app that has no Dock icon in front (like Spotlight), FileKey stays in the Dock instead of bringing another app forward; it leaves once an ordinary app is in front" \
  "$DOCK_PARTS; tries=$try"
pkill -x FileKeyTestCover
defaults delete "$BID" FKTestKeyDelayMs
defaults delete "$BID" FKTestKeyHold

echo "== the passkey sheet opens only with FileKey in front"
# Encrypt or Decrypt with FileKey from Finder asks to bring FileKey to the front as the request arrives (macOS turns
# down a menu bar app's usual request), and the sheet waits for FileKey to be in front: opened while another
# app is active, the window it hangs from goes beneath that app's windows, and the sheet with it.
defaults write "$BID" FKTestKeyDelayMs -int 500
defaults write "$BID" FKTestKeyTimeoutMs -int 4000
for d in f1 f2 f3; do mkdir -p "$W/$d" && cp "$W/$NAME.filekey" "$W/$d/"; done
fronts=$(events "key-front after="); shown=$(events "continue-shown"); asks=$(events "come-forward active=[a-z]* via=finder")
backs=$(events "front handed-back ok=yes")
# The stand-in (this suite's own app, with no Dock icon) is in front as the request arrives, so it's the app
# that should have the keyboard again once FileKey is done.
began=$SECONDS
cover
wait_for 'front_is "$COVER_BID"' 5; covered=$?
"$PS" "$UNLOCK_SVC" "$W/f1/$NAME.filekey" --expect "$W/f1/$NAME" --wait 10 > /dev/null; rc=$?
wait_for '[ "$(events "come-forward active=[a-z]* via=finder")" -gt $asks ]' 2; asked=$?
after=$(latest "key-front after=")
came=$(grep -o "event come-forward active=[a-z]* via=finder" "$W/events.log" | tail -n 1 | sed 's/.*active=\([a-z]*\) .*/\1/')
check '[ $rc = 0 ] && [ $asked = 0 ] && [ "$(events "key-front after=")" = $((fronts + 1)) ] && { [ "$after" = now ] || [ "$after" = wait ]; } && [ "$(events "continue-shown")" = $shown ]' \
  "a request from Finder asks to bring FileKey to the front as it arrives, and its sheet opens once FileKey is in front, with no Continue (in front: $after, active=$came)"
# Its sheet gone and its work done, the app that was in front before (the stand-in) gets the keyboard back:
# FileKey doesn't stay the active app with no window, where typing would go nowhere. A click in another app
# meanwhile takes the keyboard there instead; then FileKey not keeping it is all that can be checked.
front_app() { lsappinfo info -only bundleID "$(lsappinfo front)" | sed -n 's/.*="\(.*\)"$/\1/p'; }
closed_soon; closed=$?
wait_for '[ "$(events "front handed-back ok=yes")" -gt $backs ]' 2; handed=$?
wait_for 'front_is "$COVER_BID"' 3; back=$?
BACK_OK='[ $covered = 0 ] && [ $handed = 0 ] && [ $back = 0 ]'
used=no; [ "$(idle_s)" -lt $((SECONDS - began)) ] && used=yes
check '[ $closed = 0 ] && { eval "$BACK_OK" || { [ $used = yes ] && ! in_front; }; }' \
  "...and once it's done (its sheet gone, the file written), the app that was in front before gets the keyboard back" \
  "covered=$covered closed=$closed handed=$handed back=$back used=$used front=$(front_app)"
if [ $used = yes ] && ! eval "$BACK_OK"; then skip "the Mac was in use, so only FileKey not keeping the keyboard was checked"; fi
# Closed by the person while the work goes on, the progress window (up once the work has taken a second) gives
# the keyboard back right away, before the work is done; the work goes on without it, and the window doesn't
# come back. (The test build pauses after each 64 KB here, so a 4 MB lock takes about 6 seconds.)
mkdir -p "$W/f4" && head -c 4000000 /dev/urandom > "$W/f4/$NAME.bin"
defaults write "$BID" FKTestSlowMs -int 100
began=$SECONDS
cover
wait_for 'front_is "$COVER_BID"' 5; covered=$?
backs=$(events "front handed-back ok=yes"); shown=$(events "progress-window shown")
"$PS" "$LOCK_SVC" "$W/f4/$NAME.bin" --expect "$W/f4/$NAME.bin.filekey" --wait 30 > /dev/null &
P1=$!
wait_for '[ "$(events "progress-window shown")" -gt $shown ]' 8; working=$?
post_and_wait progress-close "test-progress-close pressed="
pressed=$(latest "test-progress-close pressed=")
wait_for '[ "$(events "front handed-back ok=yes")" -gt $backs ]' 2; handed=$?
wait_for 'front_is "$COVER_BID"' 3; back=$?
wait "$P1"; rc=$?
# The hand-back came before the lock was done.
order=$(grep -n "event front handed-back ok=yes\|event progress-hidden mode=lock" "$W/events.log" | tail -n 2 | sed 's/^[0-9]*:.*event \([a-z-]*\).*/\1/' | tr '\n' ' ')
BACK_OK='[ $covered = 0 ] && [ $handed = 0 ] && [ $back = 0 ] && [ "$order" = "front progress-hidden " ]'
used=no; [ "$(idle_s)" -lt $((SECONDS - began)) ] && used=yes
once=$(( $(events "progress-window shown") - shown ))
check '[ $working = 0 ] && [ "$pressed" = yes ] && [ $rc = 0 ] && [ $once = 1 ] && { eval "$BACK_OK" || { [ $used = yes ] && ! in_front; }; }' \
  "...and so does the progress window of slow work, closed while the work goes on: right away; the work finishes without it, and the window doesn't come back" \
  "working=$working pressed=$pressed rc=$rc once=$once covered=$covered handed=$handed back=$back order=$order used=$used front=$(front_app)"
if [ $used = yes ] && ! eval "$BACK_OK"; then skip "the Mac was in use, so only FileKey not keeping the keyboard was checked"; fi
defaults delete "$BID" FKTestSlowMs
pkill -x FileKeyTestCover
# If macOS keeps another app in front anyway, the sheet doesn't open behind it: the progress window goes on top
# with Continue and Stop, and Continue, which brings FileKey forward, opens the sheet. FileKey coming forward
# some other way (a click elsewhere in the window) isn't a go-ahead, so the sheet still waits then. (With
# FKTestKeptBehind the test build goes on as if macOS kept another app in front, until Continue is pressed.) The
# window is in sight, so FileKey doesn't go to the Dock for it.
defaults write "$BID" FKTestKeptBehind -bool true
began=$SECONDS
shown=$(events "continue-shown"); keys=$(events "key via="); docks=$(events "dock shown"); bounces=$(events "bounce")
"$PS" "$UNLOCK_SVC" "$W/f2/$NAME.filekey" --expect "$W/f2/$NAME" --wait 12 > /dev/null &
P1=$!
wait_for '[ "$(events "continue-shown")" -gt $shown ]' 4; waited=$?
WAITING="open=yes | title=Decrypt “*” | parts=request,footer | buttons=Continue,Stop | report=0"
told=$(progress_line)
post_and_wait front-elsewhere "test-front-elsewhere"; elsewhere=$?
sleep 1 # the sheet doesn't open meanwhile, though FileKey is in front now
held=$(( $(events "key via=") - keys ))
post_and_wait progress-continue "test-progress-continue pressed="
pressed=$(latest "test-progress-continue pressed=")
by=$(latest "continue-pressed by=")
wait "$P1"; rc=$?
after=$(latest "key-front after=")
# A click in another app while Continue waits can put that app's windows over the progress window, and FileKey
# then goes to the Dock as a way back to it, as it should. So staying out of the Dock counts only while nobody
# was using the Mac.
used=no; [ "$(idle_s)" -lt $((SECONDS - began)) ] && used=yes
NO_DOCK='[ "$(events "dock shown")" = $docks ] && [ "$(events "bounce")" = $bounces ]'
check '[ $waited = 0 ] && [ "$told" = "$WAITING" ] && [ $elsewhere = 0 ] && [ $held = 0 ] && [ "$pressed" = yes ] && [ "$by" = button ] && [ $rc = 0 ] && [ "$after" = continue ] && { eval "$NO_DOCK" || [ $used = yes ]; }' \
  "if macOS keeps another app in front anyway, the sheet doesn't open behind it: the progress window goes on top with Continue and Stop, FileKey stays out of the Dock, FileKey coming forward some other way doesn't open the sheet, and Continue does" \
  "waited=$waited told=$told elsewhere=$elsewhere held=$held pressed=$pressed by=$by rc=$rc after=$after docks=$(( $(events "dock shown") - docks )) bounces=$(( $(events "bounce") - bounces )) used=$used"
if [ $used = yes ] && ! eval "$NO_DOCK"; then skip "the Mac was in use and FileKey went to the Dock meanwhile, so staying out of it wasn't counted"; fi
# The same with FileKey's own test of being in front (FKTestRealFront: the test's Continue press doesn't count as
# bringing FileKey forward), and FileKey then brought forward for real, as a click on Continue brings it: the sheet
# opens only once macOS has FileKey in front, which the stand-in sheet says as it comes up.
mkdir -p "$W/f2r" && cp "$W/$NAME.filekey" "$W/f2r/"
defaults write "$BID" FKTestRealFront -bool true
cover
wait_for 'front_is "$COVER_BID"' 5; covered=$?
shown=$(events "continue-shown"); sheets=$(events "test-sheet up")
"$PS" "$UNLOCK_SVC" "$W/f2r/$NAME.filekey" --expect "$W/f2r/$NAME" --wait 15 > /dev/null &
P1=$!
wait_for '[ "$(events "continue-shown")" -gt $shown ]' 4; waited=$?
post_and_wait progress-continue "test-progress-continue pressed="
open -a "$APP"
wait "$P1"; rc=$?
up=$(grep -o "event test-sheet up front=[a-z]*" "$W/events.log" | tail -n +$((sheets + 1)) | head -n 1)
defaults delete "$BID" FKTestRealFront
pkill -x FileKeyTestCover
check '[ $covered = 0 ] && [ $waited = 0 ] && [ $rc = 0 ] && [ "$(latest "key-front after=")" = continue ] && [ "$up" = "event test-sheet up front=yes" ] && cmp -s "$W/f2r/$NAME" "$W/$NAME"' \
  "...and with FileKey's own test of being in front: after Continue, the sheet opens once macOS has FileKey in front" \
  "covered=$covered waited=$waited rc=$rc after=$(latest "key-front after=") up=$up"
# Nobody presses Continue: the time limit ends the wait as it ends a sheet. Nothing is written, and the
# progress window says Continue wasn't clicked, until OK.
defaults write "$BID" FKTestKeyTimeoutMs -int 1500
kt=$(events "key-failed timeout"); shown=$(events "continue-shown")
"$PS" "$UNLOCK_SVC" "$W/f3/$NAME.filekey" --expect-none "$W/f3/$NAME" --wait 4 > /dev/null; rc=$?
told=$(progress_line)
post_with logs-contain "because the Continue button wasn't clicked within 1.5 seconds." "logs-contain="
said=$(latest "logs-contain=")
press_ok
check '[ $rc = 0 ] && [ "$(events "continue-shown")" = $((shown + 1)) ] && [ "$(events "key-failed timeout")" = $((kt + 1)) ] && [ "$told" = "open=yes | title=FileKey | parts=report,footer | buttons=OK | report=1" ] && [ "$said" = yes ]' \
  "...and if nobody presses Continue, the time limit ends the wait: nothing is written, and the progress window says Continue wasn't clicked, until OK" \
  "rc=$rc told=$told said=$said"
defaults delete "$BID" FKTestKeptBehind
defaults delete "$BID" FKTestKeyTimeoutMs
defaults delete "$BID" FKTestKeyDelayMs

echo "== the Encrypt Files and Decrypt Files chooser"
# It isn't modal, so one left open doesn't hold back Finder: Encrypt with FileKey gets its key step and writes its
# file while the chooser stays open. (A modal one held every Finder request until it closed.)
mkdir -p "$W/c1" && cp "$W/$NAME" "$W/c1/"
opened=$(events "chooser mode=lock"); acks=$(events "test-close-chooser open=lock"); closed=$(events "chooser-closed mode=lock")
"$PS" --post-now "$BID.choose-lock" > /dev/null
wait_for '[ "$(events "chooser mode=lock")" -gt $opened ]' 5; up=$?
sleep 1
"$PS" "$LOCK_SVC" "$W/c1/$NAME" --expect "$W/c1/$NAME.filekey" --wait 10 > /dev/null; rc=$?
# The app says which chooser was open when the test closes it, so a chooser that had closed early can't pass.
"$PS" --post-now "$BID.choose-close" > /dev/null
wait_for '[ "$(events "test-close-chooser open=lock")" -gt $acks ] && [ "$(events "chooser-closed mode=lock")" -gt $closed ]' 5; shut=$?
wait_for 'all_freed' 3
check '[ $up = 0 ] && [ $rc = 0 ] && [ $shut = 0 ] && all_freed' \
  "Lock from Finder still works while the Encrypt Files chooser is open, and the chooser stays open"
# One at a time: asking for the same chooser again brings it forward, and asking for the other one closes it first.
lock_n=$(events "chooser mode=lock"); unlock_n=$(events "chooser mode=unlock"); lock_closed=$(events "chooser-closed mode=lock")
"$PS" --post-now "$BID.choose-lock" > /dev/null
wait_for '[ "$(events "chooser mode=lock")" -gt $lock_n ]' 5
sleep 1
"$PS" --post-now "$BID.choose-lock" > /dev/null
"$PS" --post-now "$BID.choose-unlock" > /dev/null
wait_for '[ "$(events "chooser mode=unlock")" -gt $unlock_n ] && [ "$(events "chooser-closed mode=lock")" -gt $lock_closed ]' 5; switched=$?
opened=$(( $(events "chooser mode=lock") - lock_n ))
acks=$(events "test-close-chooser open=unlock"); unlock_closed=$(events "chooser-closed mode=unlock")
"$PS" --post-now "$BID.choose-close" > /dev/null
wait_for '[ "$(events "test-close-chooser open=unlock")" -gt $acks ] && [ "$(events "chooser-closed mode=unlock")" -gt $unlock_closed ]' 5; shut=$?
check '[ $switched = 0 ] && [ $opened = 1 ] && [ $shut = 0 ]' \
  "one chooser at a time: asking for it again brings it forward, and asking for the other one closes it first"
# Decrypt Files… from the menu: its chooser says what to pick, its button says Decrypt, and it takes several files
# but no folders. The files it's answered with (the test answers for it, as its button would) unlock next to
# themselves after one key step, as the menu's own request.
mkdir -p "$W/cu" "$W/cu0" && cp "$W/$NAME.filekey" "$W/cu/" && printf 'two\n' > "$W/cu0/two.txt"
"$MAC/build-test/fkcli" lock "$TESTKEY" "$W/cu0/two.txt" > /dev/null 2>&1 && mv "$W/cu0/two.txt.filekey" "$W/cu/"
keys=$(events "key via="); reqs=$(events "request mode=unlock origin=menu count=2")
post_with menu-pick "Decrypt Files…" "chooser mode=unlock"; up=$?
post_and_wait chooser-read "chooser-shows "
shows=$(latest "chooser-shows ")
post_with choose-answer "$W/cu/$NAME.filekey
$W/cu/two.txt.filekey" "test-choose-answer open="
answered=$(latest "test-choose-answer open=")
wait_for '[ -e "$W/cu/two.txt" ] && [ -e "$W/cu/$NAME" ] && all_freed' 10; unlocked=$?
check '[ $up = 0 ] && [ "$shows" = "open=unlock | prompt=Decrypt | message=Choose .filekey files to decrypt. Decrypted copies are saved next to them. | several=yes | folders=no" ] && [ "$answered" = unlock ] && [ $unlocked = 0 ] && [ "$(events "request mode=unlock origin=menu count=2")" = $((reqs + 1)) ] && [ "$(events "key via=")" = $((keys + 1)) ] && cmp -s "$W/cu/$NAME" "$W/$NAME" && cmp -s "$W/cu/two.txt" "$W/cu0/two.txt"' \
  "Decrypt Files… opens a chooser that says what to pick (its button says Decrypt; several files, no folders), and the files it's answered with decrypt next to them after one key step" \
  "up=$up shows=$shows answered=$answered unlocked=$unlocked keys=$(( $(events "key via=") - keys ))"
# Encrypt Files… the same way: its button says Encrypt, and it takes files and folders. A file and a folder it's answered
# with lock next to themselves after one key step.
mkdir -p "$W/cl/F" && printf 'one\n' > "$W/cl/one.txt" && printf 'in\n' > "$W/cl/F/in.txt"
keys=$(events "key via="); reqs=$(events "request mode=lock origin=menu count=2")
post_with menu-pick "Encrypt Files…" "chooser mode=lock"; up=$?
post_and_wait chooser-read "chooser-shows "
shows=$(latest "chooser-shows ")
post_with choose-answer "$W/cl/one.txt
$W/cl/F" "test-choose-answer open="
answered=$(latest "test-choose-answer open=")
wait_for '[ -e "$W/cl/one.txt.filekey" ] && [ -e "$W/cl/F.zip.filekey" ] && all_freed' 10; locked=$?
opened=no; if "$MAC/build-test/fkcli" unlock "$TESTKEY" "$W/cl/one.txt.filekey" > /dev/null 2>&1 && cmp -s "$W/cl/one (2).txt" "$W/cl/one.txt"; then opened=yes; fi
check '[ $up = 0 ] && [ "$shows" = "open=lock | prompt=Encrypt | message=Choose files or folders to encrypt. Encrypted copies are saved next to them. | several=yes | folders=yes" ] && [ "$answered" = lock ] && [ $locked = 0 ] && [ "$opened" = yes ] && [ "$(events "request mode=lock origin=menu count=2")" = $((reqs + 1)) ] && [ "$(events "key via=")" = $((keys + 1)) ]' \
  "Encrypt Files… opens a chooser that says what to pick (its button says Encrypt; several files and folders), and a file and a folder it's answered with encrypt next to them after one key step" \
  "up=$up shows=$shows answered=$answered locked=$locked opened=$opened keys=$(( $(events "key via=") - keys ))"

echo "== each passkey sheet comes down on the screen in use"
# The run says which screen is in use (FKTestScreen) instead of moving the pointer. The sheet's window (which
# shows nothing but the sheet) must go there. Where it is comes from the window list, not from the app, read
# while it's up for the key step (the test key holds its answer until then). With one screen, only that it's on
# it is checked.
SCREENS=$(grep -o "event sheet-anchor up screen=[0-9]* of=[0-9]*" "$W/events.log" | tail -n 1 | sed 's/.*of=//')
# One lock from Finder, in its own folder ($2): waits for one more of the event $1, then notes which screen
# the sheet's window is on while it's up for the key step, then waits for the lock. (The wait's test is run
# inside wait_for, where $1 is the test itself, so the event goes in by name.)
where=none
lock_in() {
  local ev=$1 n pid rc; n=$(events "$ev")
  mkdir -p "$W/$2" && cp "$W/$NAME" "$W/$2/"
  defaults write "$BID" FKTestKeyHold -bool true
  "$PS" "$LOCK_SVC" "$W/$2/$NAME" --expect "$W/$2/$NAME.filekey" > /dev/null &
  pid=$!
  wait_for '[ "$(events "$ev")" -gt $n ]' 3; rc=$?
  where=$("$PS" --window-screen "$BID")
  post_and_wait key-release "test-key-released"
  wait "$pid" || rc=1
  defaults delete "$BID" FKTestKeyHold
  return $rc
}
on_screen() { [ "$where" = "$1" ]; }
# The file chooser of the checks before may still be fading out, and the window list would find it (the
# biggest window) instead of the sheet's: wait until no window of the test app's is on screen.
wait_for '[ "$("$PS" --window-screen "$BID")" = "no window" ]' 3
if [ "${SCREENS:-1}" -ge 2 ]; then
  defaults write "$BID" FKTestScreen -int 1
  lock_in "sheet-anchor up screen=1 of=$SCREENS" s1; went=$?
  on_screen 1; there=$?; w1=$where
  lock_in "sheet-anchor up screen=1 of=$SCREENS" s2; stayed=$?
  on_screen 1; still=$?; w2=$where
  defaults write "$BID" FKTestScreen -int 0
  lock_in "sheet-anchor up screen=0 of=$SCREENS" s3; back=$?
  on_screen 0; home=$?; w3=$where
  check '[ $went = 0 ] && [ $there = 0 ] && [ $stayed = 0 ] && [ $still = 0 ] && [ $back = 0 ] && [ $home = 0 ]' \
    "each request's sheet comes down on the screen in use ($SCREENS screens here): the second one twice, then the first again" \
    "locks=$went,$stayed,$back on screens=$w1,$w2,$w3"
  # Then without the setting: the screen with the pointer. The pointer stays wherever it was left, so the
  # sheet's window is first put on another screen, and this counts only if the pointer stayed on one screen
  # meanwhile.
  p1=$("$PS" --pointer-screen)
  case "$p1" in
    [0-9]*)
      other=$(((p1 + 1) % SCREENS))
      defaults write "$BID" FKTestScreen -int $other
      lock_in "sheet-anchor up screen=$other of=$SCREENS" s4; away=$?
      defaults delete "$BID" FKTestScreen
      lock_in "sheet-anchor up screen=$p1 of=$SCREENS" s5; came=$?
      on_screen "$p1"; pointed=$?
      p2=$("$PS" --pointer-screen)
      defaults write "$BID" FKTestScreen -int 0
      if [ "$p2" = "$p1" ]; then
        check '[ $away = 0 ] && [ $came = 0 ] && [ $pointed = 0 ]' \
          "with no test setting, a request's sheet comes down on the screen with the pointer (screen $p1)" \
          "locks=$away,$came on screen=$where"
      else
        echo "NOTE  the pointer went to another screen during the pointer check, so it wasn't counted"
      fi ;;
    *) echo "NOTE  no screen has the pointer, so the pointer check was skipped" ;;
  esac
else
  lock_in "sheet-anchor up screen=0 of=1" s1; stayed=$?
  on_screen 0; there=$?
  check '[ $stayed = 0 ] && [ $there = 0 ]' \
    "with one screen, the sheet comes down on it (only one screen here, so moving between screens wasn't checked)"
fi
wait_for 'all_freed' 3

echo "== the progress window: how far work has got"
# A key step's sheet comes up on its own, and quick work shows no window at all. Work still going after a second
# brings the progress window up, and it closes by itself a moment after the work is done. Slow work (the test
# build pauses after every chunk) shows which file and how far it has got, rising as it goes, with Stop. What
# the window shows is read back from its views (test build only), up or not, with the file names left out;
# these files carry the private name, so the privacy check below covers these lines too.
shown_lines() { grep -o "event progress rows=.*" "$W/events.log" | sed 's/^event progress //'; }
# What the window showed after its first $1 progress lines, one line per change.
since() { shown_lines | tail -n +$(($1 + 1)); }
# The amounts on the bars in $1, in order.
bars() { printf '%s\n' "$1" | sed -n 's/.* bar=\([0-9]*\)$/\1/p' | tr '\n' ' '; }
# At least two different amounts between none and all, and never going down.
rising() { [ "$(printf '%s\n' $1 | awk '$1 > 0 && $1 < 100' | sort -u | wc -l)" -ge 2 ] && printf '%s\n' $1 | sort -n -c 2> /dev/null; }
# The window shows no progress now.
cleared() { [ "$(shown_lines | tail -n 1)" = "rows=0" ]; }
P="${NAME%.txt}"
closed_soon
shown=$(events "progress-window shown"); ups=$(events "sheet-anchor up"); aways=$(events "sheet-anchor away")
sheets=$(events "test-sheet up")
mkdir -p "$W/p1" && cp "$W/$NAME" "$W/p1/"
"$PS" "$LOCK_SVC" "$W/p1/$NAME" --expect "$W/p1/$NAME.filekey" > /dev/null; rc=$?
wait_for '[ "$(events "sheet-anchor away")" -gt $aways ]' 3; gone=$?
sleep 1.5 # past the second after which work would bring the window up
# The stand-in sheet (a plain sheet on the same window, test build only) came up for this lock, so the window had
# a sheet to wait for, and no key step so far went without it.
check '[ $rc = 0 ] && [ $gone = 0 ] && [ "$(events "sheet-anchor up")" = $((ups + 1)) ] && [ "$(events "test-sheet up")" = $((sheets + 1)) ] && [ "$(events "test-sheet skipped")" = 0 ] && [ "$(events "progress-window shown")" = $shown ] && [ "$(progress_line)" = "$CLOSED" ]' \
  "a quick lock: only its sheet comes up (its window shows nothing, and goes once the sheet has); no other window comes up, before the sheet or after"
# About 2.4 seconds of work (61 chunks of 64 KB, 40 ms each), so the window comes up after the first second.
mkdir -p "$W/p2" && head -c 4000000 /dev/urandom > "$W/p2/$P.bin"
defaults write "$BID" FKTestSlowMs -int 40
n=$(shown_lines | wc -l); shown=$(events "progress-window shown"); held=$(events "progress-window held by=background")
due=$(events "progress-window due after-ms=")
began=$SECONDS
"$PS" "$LOCK_SVC" "$W/p2/$P.bin" --expect "$W/p2/$P.bin.filekey" --wait 20 > /dev/null; rc=$?
wait_for 'cleared' 3; gone=$?
closed_soon; shut=$?
seen=$(since $n); amounts=$(bars "$seen")
printf '%s\n' "$seen" | grep -q "^rows=1 | Encrypting .*: .* of .* bar=[0-9]*$"; text=$?
up=$(( $(events "progress-window shown") - shown )); kept=$(( $(events "progress-window held by=background") - held ))
# How long the work had gone on when the window came up (or, with the Mac in use, was kept down): a second at least.
after=0
if [ $(( $(events "progress-window due after-ms=") - due )) = 1 ]; then
  after=$(latest "progress-window due after-ms=")
elif [ $kept = 1 ]; then
  after=$(latest "progress-window held by=background after-ms=")
fi
used=no; [ "$(idle_s)" -lt $((SECONDS - began)) ] && used=yes
check '[ $rc = 0 ] && [ $gone = 0 ] && [ $shut = 0 ] && [ $text = 0 ] && rising "$amounts" && [ "${after:-0}" -ge 1000 ] && { [ $up = 1 ] || { [ $used = yes ] && [ $kept = 1 ]; }; }' \
  "a slow lock brings the progress window up once it has taken a second (after $after ms), shows how far it has got, rising as it goes (${amounts% }), and the window closes when it's done" \
  "rc=$rc gone=$gone shut=$shut text=$text up=$up kept=$kept used=$used after=$after"
if [ $up != 1 ] && [ $used = yes ]; then echo "      (the Mac was in use and FileKey wasn't in front after the first second, so the window rightly stayed down)"; fi
# Two slow locks at once (4 MB, then 8 MB, told apart by their sizes): a row for each, the one that started first on
# top, and the second's row stays once the first's work has ended.
mkdir -p "$W/p2a" "$W/p2b" && head -c 4000000 /dev/urandom > "$W/p2a/$P.bin" && head -c 8000000 /dev/urandom > "$W/p2b/$P.bin"
n=$(shown_lines | wc -l)
"$PS" "$LOCK_SVC" "$W/p2a/$P.bin" --expect "$W/p2a/$P.bin.filekey" --wait 30 > /dev/null &
PA=$!
wait_for 'since $n | grep -q "^rows=1 | Encrypting “\*”: .* of 4 MB bar="' 10
"$PS" "$LOCK_SVC" "$W/p2b/$P.bin" --expect "$W/p2b/$P.bin.filekey" --wait 30 > /dev/null &
PB=$!
wait "$PA"; ra=$?; wait "$PB"; rb=$?
wait_for 'cleared' 3; gone=$?
closed_soon
seen=$(since $n)
pair=$(printf '%s\n' "$seen" | grep -c "^rows=2 | Encrypting “\*”: [^|]* of 4 MB bar=[0-9]* | Encrypting “\*”: [^|]* of 8 MB bar=[0-9]*$")
swapped=$(printf '%s\n' "$seen" | grep -c "^rows=2 | Encrypting “\*”: [^|]* of 8 MB")
last=$(printf '%s\n' "$seen" | grep -n "^rows=2 " | tail -n 1 | cut -d: -f1)
stayed=$(printf '%s\n' "$seen" | tail -n +$((${last:-0} + 1)) | grep -c "^rows=1 | Encrypting “\*”: .* of 8 MB bar=[0-9]*$")
check '[ $ra = 0 ] && [ $rb = 0 ] && [ $gone = 0 ] && [ "$pair" -ge 1 ] && [ "$swapped" = 0 ] && [ "$stayed" -ge 1 ]' \
  "two slow locks at once: a row and a bar for each, the one that started first on top, and the other's row stays once the first's work has ended" \
  "ra=$ra rb=$rb gone=$gone pair=$pair swapped=$swapped stayed=$stayed"
mkdir -p "$W/p3" && head -c 3000000 /dev/urandom > "$W/p3/$P-1.bin" && head -c 3000000 /dev/urandom > "$W/p3/$P-2.bin"
defaults delete "$BID" FKTestSlowMs
"$PS" "$LOCK_SVC" "$W/p3/$P-1.bin" "$W/p3/$P-2.bin" --expect "$W/p3/$P-1.bin.filekey" --expect "$W/p3/$P-2.bin.filekey" > /dev/null
mkdir -p "$W/p4" && mv "$W/p3/$P-1.bin.filekey" "$W/p3/$P-2.bin.filekey" "$W/p4/"
defaults write "$BID" FKTestSlowMs -int 25
n=$(shown_lines | wc -l)
"$PS" "$UNLOCK_SVC" "$W/p4/$P-1.bin.filekey" "$W/p4/$P-2.bin.filekey" --expect "$W/p4/$P-1.bin" --expect "$W/p4/$P-2.bin" --wait 20 > /dev/null; rc=$?
wait_for 'cleared' 3; gone=$?
files=$(since $n | grep -o "([0-9]* of [0-9]*)" | uniq | tr '\n' ' ')
check '[ $rc = 0 ] && [ $gone = 0 ] && [ "$files" = "(1 of 2) (2 of 2) " ] && cmp -s "$W/p3/$P-1.bin" "$W/p4/$P-1.bin" && cmp -s "$W/p3/$P-2.bin" "$W/p4/$P-2.bin"' \
  "an unlock of two files shows which of them it's on (${files% })"
# A folder is looked through first (a moving bar: no total yet), then zipped (how much of it so far), then locked.
# The test build holds each step for 1.5 s, well past the window's looks (every quarter second). The row may first
# say only that the lock has begun, before the zipping does. This folder zips too fast to show more than its start.
mkdir -p "$W/p5/$P" && head -c 100000 /dev/urandom > "$W/p5/$P/a.bin"
defaults write "$BID" FKTestSlowMs -int 1500
n=$(shown_lines | wc -l)
"$PS" "$LOCK_SVC" "$W/p5/$P" --expect "$W/p5/$P.zip.filekey" --wait 20 > /dev/null; rc=$?
wait_for 'cleared' 3; gone=$?
stages=$(since $n | sed -n 's/^rows=1 | \([A-Z][a-z]*\) .* bar=\([a-z]*\)[0-9]*$/\1:\2/p' | uniq | tr '\n' ' ')
case "$stages" in "Preparing:busy Preparing: Encrypting: "* | "Encrypting:busy Preparing:busy Preparing: Encrypting: "*) order=0 ;; *) order=1 ;; esac
amount=$(since $n | grep -c '^rows=1 | Preparing “\*” to encrypt: Zero KB of 100 KB bar=0$')
check '[ $rc = 0 ] && [ $gone = 0 ] && [ $order = 0 ] && [ "$amount" -ge 1 ]' \
  "a folder shows that it's being looked through (a moving bar), then how much of it is zipped (Zero KB of 100 KB), then how far its lock has got (${stages% })"
defaults delete "$BID" FKTestSlowMs
wait_for 'all_freed' 3
# A locked folder unlocks to the folder: how far the unlock has got, then how much of the folder is unpacked, then
# its saving. Each chunk is held for 0.4 s, so every step shows for a look or more.
mkdir -p "$W/p6/$P" "$W/p7" && for f in a b c; do head -c 100000 /dev/urandom > "$W/p6/$P/$f.bin"; done
"$PS" "$LOCK_SVC" "$W/p6/$P" --expect "$W/p6/$P.zip.filekey" > /dev/null && mv "$W/p6/$P.zip.filekey" "$W/p7/"
defaults write "$BID" FKTestSlowMs -int 400
n=$(shown_lines | wc -l); folders=$(events "done mode=unlock folder=yes")
"$PS" "$UNLOCK_SVC" "$W/p7/$P.zip.filekey" --expect "$W/p7/$P" --wait 30 > /dev/null; rc=$?
wait_for 'cleared' 3; gone=$?
stages=$(since $n | sed -n 's/^rows=1 | \([A-Z][a-z]*\) .*/\1/p' | uniq | tr '\n' ' ')
amounts=$(since $n | grep '^rows=1 | Unpacking ' | sed -n 's/.*: \(.*\) of .*/\1/p' | uniq | tr '\n' ',')
same=yes; for f in a b c; do cmp -s "$W/p6/$P/$f.bin" "$W/p7/$P/$f.bin" || same=no; done
case "$stages" in "Decrypting "*"Unpacking Saving ") order=0 ;; *) order=1 ;; esac
check '[ $rc = 0 ] && [ $gone = 0 ] && [ $same = yes ] && [ -d "$W/p7/$P" ] && [ ! -e "$W/p7/$P.zip" ] && [ "$(events "done mode=unlock folder=yes")" = $((folders + 1)) ] && [ $order = 0 ] && [ "$amounts" = "Zero KB,100 KB,200 KB," ]' \
  "a locked folder unlocks to the folder: the window shows the unlock, how much of the folder is unpacked (${amounts%,}), then its saving (${stages% })"
defaults delete "$BID" FKTestSlowMs
# One whose zip FileKey can't unpack exactly as it is comes back as the zip, and the report says why.
mkdir -p "$W/p8" && python3 -I "$HERE/zipcraft.py" dotdot "$W/p8.zip"
bun "$HERE/ts-helper.ts" wrap "$(printf '11%.0s' {1..32})" "$(printf '11%.0s' {1..32})" "$W/p8.zip" "$P.zip" application/zip app.filekey.bundle=folder "$W/p8/$P.zip.filekey"
zips=$(events "done mode=unlock zip=unsafe_name")
"$PS" "$UNLOCK_SVC" "$W/p8/$P.zip.filekey" --expect "$W/p8/$P.zip" > /dev/null; rc=$?
wait_for '[ "$(events "done mode=unlock zip=unsafe_name")" = $((zips + 1)) ]' 5
# The progress window comes up to say so (or, with another app in front, waits behind the Dock icon's badge).
wait_for 'progress_line | grep -q "| report=1$"' 3; told=$?
said=$(both_have "“$P” came back as a zip because a name in it isn't safe to use.")
ok_report
check '[ $rc = 0 ] && cmp -s "$W/p8/$P.zip" "$W/p8.zip" && [ ! -e "$W/p8/$P" ] && [ "$(events "done mode=unlock zip=unsafe_name")" = $((zips + 1)) ] && [ "$said" = yes ] && [ $told = 0 ]' \
  "a locked folder FileKey can't unpack exactly as it is comes back as its zip, and the progress window and the Logs say why"

echo "== the menu, the Logs window, Check for Updates and Contact Us"
# Read back from the app (test build only): the menu as it would open, each window's parts from top to bottom and
# the buttons that show, Clear, each answer of the update check, and the email Contact Us would start. None of
# these lines has a file name or a line of the log in it.
window_line() { grep -o "event window-shows .*" "$W/events.log" | tail -n 1 | sed 's/^event window-shows //'; }
# The Logs window as it is now, such as "visible=no | title=FileKey Logs | version=FileKey for Mac 1.2 (build
# 20261214.0900) | parts=version,log,footer | … | days=1 lines=4".
logs_line() { post_and_wait window "window-shows" && window_line; }
# This copy's version and build, as its Info.plist has them: the Logs window names them, and so do the update
# check's answers and the email Contact Us starts.
app_version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
app_build=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP/Contents/Info.plist")
LOGS_TOP="visible=no | title=FileKey Logs | version=FileKey for Mac $app_version (build $app_build) | fits=yes | parts=version,log,footer | buttons=Copy All,Clear | note=shown"
RECOVERY="Recovery[Set Up a Backup Key…,Show Recovery Code…,Decrypt with Recovery Code…,Decrypt with Backup Key…]"
IDLE="Encrypt Files…|Decrypt Files…|-|Create Passkey…|Logs|$RECOVERY|-|Open filekey.app|Check for Updates…|Contact Us|-|Open at Login|Quit FileKey"
OPTION="Encrypt Files…|Decrypt Files…|-|Create Passkey…|Logs|Check Passkey Match…|$RECOVERY|-|Open filekey.app|Check for Updates…|Contact Us|-|Open at Login|Quit FileKey"
post_and_wait menu "menu option=1"
check '[ "$(menu_line 0)" = "$IDLE" ] && [ "$(menu_line 1)" = "$OPTION" ]' \
  "the menu: Encrypt Files… and Decrypt Files…, then Create Passkey…, Logs and Recovery (a submenu with Set Up a Backup Key…, Show Recovery Code…, Decrypt with Recovery Code… and Decrypt with Backup Key…), then Open filekey.app, Check for Updates… and Contact Us, then Open at Login and Quit, with no line above them; Option-click adds Check Passkey Match… after Logs"
# The items that open a window or bring one forward bring FileKey to the front when picked, before anything opens:
# macOS turns down a menu bar app's usual request to come forward, a pick from its own menu included.
forward_line() { grep -o "event menu-forward option=$1 items=.*" "$W/events.log" | tail -n 1 | sed 's/^event menu-forward option=. items=//'; }
FORWARD="Encrypt Files…,Decrypt Files…,Create Passkey…,Logs,Set Up a Backup Key…,Show Recovery Code…,Decrypt with Recovery Code…,Decrypt with Backup Key…,Check for Updates…"
check '[ "$(forward_line 0)" = "$FORWARD" ] && [ "$(forward_line 1)" = "Encrypt Files…,Decrypt Files…,Create Passkey…,Logs,Check Passkey Match…,Set Up a Backup Key…,Show Recovery Code…,Decrypt with Recovery Code…,Decrypt with Backup Key…,Check for Updates…" ]' \
  "the items that open a window (Encrypt Files…, Decrypt Files…, Create Passkey…, Logs, Check Passkey Match…, the four Recovery items and Check for Updates…) bring FileKey to the front when picked; Open filekey.app, Contact Us, Open at Login and Quit don't"
# A Show Progress left in a menu that stayed open while the work ended has nothing to show, so it doesn't bring
# FileKey to the front (the answer to a request to come forward is logged half a second after it).
closed_soon; idle=$?
forwards=$(events "come-forward active=")
post_with menu-pick "left over: Show Progress" "test-menu-pick found="
sleep 1.5
check '[ $idle = 0 ] && [ "$(latest "test-menu-pick found=")" = left-over ] && [ "$(events "come-forward active=")" = $forwards ]' \
  "a Show Progress left in a menu that stayed open while the work ended shows nothing and doesn't bring FileKey to the front"
# While a request waits for its key (the test key holds its answer until this is done): only its sheet is up,
# from a window of its own, and Show Passkey Prompt in the menu brings that window, and so the sheet, forward again.
defaults write "$BID" FKTestKeyHold -bool true
mkdir -p "$W/m1" && cp "$W/$NAME.filekey" "$W/m1/"
before=$(events "request mode=unlock"); ups=$(events "sheet-anchor up"); shown=$(events "progress-window shown")
"$PS" "$UNLOCK_SVC" "$W/m1/$NAME.filekey" --expect "$W/m1/$NAME" --wait 10 > /dev/null &
P1=$!
wait_for '[ "$(events "request mode=unlock")" -gt $before ]' 5
wait_for '[ "$(events "sheet-anchor up")" -gt $ups ]' 3; seen=$?
asking=$(progress_line)
busy_logs=$(logs_line)
post_and_wait menu "menu option=1"
busy_menu=$(menu_line 0)
busy_forward=$(forward_line 0)
busy_icon=$(status_icon)
post_with menu-pick "Show Passkey Prompt" "test-menu-pick found="
wait_for '[ "$(events "sheet-anchor up")" -ge $((ups + 2)) ]' 2; again=$?
post_and_wait key-release "test-key-released"
wait "$P1"; rc=$?
defaults delete "$BID" FKTestKeyHold
wait_for 'all_freed' 3
case "$busy_logs" in "visible=no | title=FileKey Logs | "*) bl=0 ;; *) bl=1 ;; esac
case "$asking" in "open=no | "*) quiet=0 ;; *) quiet=1 ;; esac
check '[ $seen = 0 ] && [ $quiet = 0 ] && [ $bl = 0 ] && [ "$(events "progress-window shown")" = $shown ] && [ "$busy_menu" = "Show Passkey Prompt|-|Working…|Stop|-|$IDLE" ] && [ "$busy_forward" = "Show Passkey Prompt,$FORWARD" ] && [ $again = 0 ] && [ $rc = 0 ]' \
  "while a request waits for its key, only its sheet is up (from a window that shows nothing: not the progress window, not the Logs window), and the menu leads with Show Passkey Prompt, which brings FileKey and the sheet forward, and Stop" \
  "seen=$seen asking=$asking bl=$bl again=$again rc=$rc"
# While a request works (the test build pauses after every chunk): Show Progress in the menu, and the window's
# Stop stops the work. Whoever pressed Stop knows, so there's nothing to report and the window closes.
# With another app in front once the work has taken a second (typing or a click there, with the Mac in use), the
# window stays down, and Show Progress brings it up, as it would for the person.
mkdir -p "$W/m2" && head -c 20000000 /dev/urandom > "$W/m2/$P.bin"
defaults write "$BID" FKTestSlowMs -int 15
WORKING="open=yes | title=FileKey | parts=progress,footer | buttons=Stop | report=0"
before=$(events "request mode=lock"); stops=$(events "stop by=stop jobs=1 waiting=0"); stopped=$(events "stopped mode=lock")
held=$(events "progress-window held by=background")
"$PS" "$LOCK_SVC" "$W/m2/$P.bin" --wait 2 > /dev/null &
P1=$!
wait_for 'started lock $before' 10; going=$?
via=itself
wait_for '[ "$(events "progress-window held by=background")" -gt $held ] || [ "$(progress_line)" = "$WORKING" ]' 4
if [ "$(events "progress-window held by=background")" -gt $held ]; then
  via=menu
  post_with menu-pick "Show Progress" "test-menu-pick found="
fi
wait_for '[ "$(progress_line)" = "$WORKING" ]' 2; seen=$?
post_and_wait menu "menu option=1"
work_menu=$(menu_line 0)
work_forward=$(forward_line 0)
work_icon=$(status_icon)
post_and_wait progress-stop "test-progress-stop pressed="
pressed=$(grep -o "event test-progress-stop pressed=.*" "$W/events.log" | tail -n 1 | sed 's/^event test-progress-stop pressed=//')
wait_for '[ "$(ledger_count)" = 0 ]' 10
wait_for 'all_freed' 3
closed_soon; shut=$?
wait "$P1"
defaults delete "$BID" FKTestSlowMs
check '[ $going = 0 ] && [ $seen = 0 ] && [ "$work_menu" = "Working…|Show Progress|Stop|-|$IDLE" ] && [ "$work_forward" = "Show Progress,$FORWARD" ] && [ "$pressed" = yes ] && [ "$(events "stop by=stop jobs=1 waiting=0")" = $((stops + 1)) ] && [ "$(events "stopped mode=lock")" = $((stopped + 1)) ] && [ ! -e "$W/m2/$P.bin.filekey" ] && only_in "$W/m2" "$P.bin" && [ $shut = 0 ] && all_freed' \
  "while a request works, the menu has Show Progress (which brings FileKey to the front) and Stop, the progress window shows how far it has got with Stop, and that Stop stops it: no output, nothing to report, and the window closes" \
  "going=$going seen=$seen via=$via menu=$work_menu forward=$work_forward pressed=$pressed stops=$(( $(events "stop by=stop jobs=1 waiting=0") - stops )) stopped=$(( $(events "stopped mode=lock") - stopped )) output=$([ -e "$W/m2/$P.bin.filekey" ] && echo yes || echo no) shut=$shut freed=$(all_freed && echo yes || echo no)"
if [ $via = menu ]; then echo "      (another app was in front after the first second, so the window rightly stayed down until Show Progress)"; fi
idle_icon=$(status_icon)
check '[ "$busy_icon" = "symbol=touchid label=FileKey, waiting for your passkey" ] && [ "$work_icon" = "symbol=lock.fill label=FileKey, working" ] && [ "$idle_icon" = "symbol=lock.fill label=FileKey" ]' \
  "the menu bar icon is a fingerprint while a request has its turn at the sheet (for Accessibility, “FileKey, waiting for your passkey”), and the lock otherwise: “FileKey, working” while work goes on, “FileKey” once nothing is" \
  "busy=$busy_icon work=$work_icon idle=$idle_icon"
idle_window=$(logs_line)
case "$idle_window" in "$LOGS_TOP | days="[1-9]*" lines="[1-9]*) iw=0 ;; *) iw=1 ;; esac
check '[ $iw = 0 ]' \
  "the Logs window has stayed closed through every lock and unlock, and is a log: titled FileKey Logs, this copy's version and build above the log, the log under a heading for each day, Copy All and Clear below it, and no other buttons (${idle_window#*| parts=})"
post_and_wait clear-logs "logs-cleared"
emptied=$(logs_line)
# Check for Updates in a test build reads only a local file named with FKTestUpdateURL, and with none named it
# has nothing to check (so it never asks filekey.app). Each answer is read back from its window, then closed.
mkdir -p "$W/upd"
echo '{"version":"0.1.0","build":"20991231.2359","url":"https://filekey.app/mac/"}' > "$W/upd/newer.json"
echo '{"version":"0.1.0","build":"20991231.2359","url":"https://filekey.app.example.com/mac/"}' > "$W/upd/elsewhere.json"
echo '{"version":"0.0.1","build":"20200101.0000"}' > "$W/upd/older.json"
printf '{"version":"%s","build":"%s"}\n' "$app_version" "$app_build" > "$W/upd/same.json"
printf '{"version":"0.1.0\xe2\x80\xae","build":"20991231.2359"}' > "$W/upd/odd.json"
echo 'not json' > "$W/upd/broken.json"
update_check() { # update_check <file in $W/upd, or nothing for none named>
  if [ -n "${1:-}" ]; then defaults write "$BID" FKTestUpdateURL "file://$W/upd/$1"; else defaults delete "$BID" FKTestUpdateURL > /dev/null 2>&1; fi
  # Only this check's own answer counts: with none in time, "none", so an earlier answer can't stand in for it.
  # Its window's line comes just before its answer.
  result=none; shown=none
  if post_and_wait check-updates "update-check result="; then
    result=$(grep -o "event update-check result=.*" "$W/events.log" | tail -n 1 | sed 's/^event update-check result=//')
    shown=$(grep -o "event update-window .*" "$W/events.log" | tail -n 1 | sed 's/^event update-window //')
  fi
  post_and_wait close-updates "test-close-updates open=yes"
}
update_check
r0=$result
one_line=$(logs_line)
check '[ "$emptied" = "$LOGS_TOP | days=0 lines=0" ] && [ "${one_line#*| days=}" = "1 lines=1" ]' \
  "Clear empties the log but leaves the version above it, and the next line starts under a new heading for the day" \
  "emptied=$emptied"
update_check newer.json
r1=$result; s1=$shown
update_check elsewhere.json
r2=$result
update_check older.json
r3=$result; s3=$shown
update_check same.json
r7=$result
update_check missing.json
r4=$result; s4=$shown
update_check odd.json
r5=$result
update_check broken.json
r6=$result
# What's new: lines for a newer version than the one offered, for this version, for an older one and for one that
# isn't a version, around the ones it lists, and a line with a direction-changing character.
python3 - "$W/upd/notes.json" "$app_version" <<'PY'
import json, sys
path, here = sys.argv[1], sys.argv[2]
json.dump({"version": "99.2", "build": "20991231.2359", "url": "https://filekey.app/mac/", "whatsNew": [
    {"version": "99.3", "changes": ["Too new"]},
    {"version": "99.2", "changes": ["Two A", "Two B"]},
    {"version": "99.1", "changes": ["One A", "Bad ‮line"]},
    {"version": here, "changes": ["This one"]},
    {"version": "0.0.1", "changes": ["Old"]},
    {"version": "x", "changes": ["Not a version"]}]}, open(path, "w"))
PY
update_check notes.json
r8=$result; s8=$shown
# One that takes its time (FKTestUpdateDelayMs): the window says it's checking, with a spinner and Cancel; choosing
# it again only brings the window forward; and its close button cancels it, so its answer never comes.
defaults write "$BID" FKTestUpdateURL "file://$W/upd/older.json"
defaults write "$BID" FKTestUpdateDelayMs -int 2500
starts=$(events "update-check started"); currents=$(events "update-check result=current"); cancels=$(events "update-check result=cancelled")
post_and_wait check-updates "update-window "
checking=$(latest "update-window ")
"$PS" --post-now "$BID.check-updates" > /dev/null
sleep 0.5
post_and_wait close-updates "test-close-updates open=yes"
wait_for '[ "$(events "update-check result=cancelled")" -gt $cancels ]' 3; cancelled=$?
sleep 2.5
defaults delete "$BID" FKTestUpdateDelayMs
check '[ "${checking% | gap=*}" = "visible=yes | headline=Checking for updates… | buttons=Cancel | spinner=yes" ] && [ "$(events "update-check started")" = $((starts + 1)) ] && [ $cancelled = 0 ] && [ "$(events "update-check result=current")" = $currents ]' \
  "while it checks, the update window says so, with a spinner and Cancel; choosing Check for Updates… again doesn't start another; closing it cancels the check, and its answer never comes" \
  "checking=$checking starts=$(( $(events "update-check started") - starts )) cancelled=$cancelled"
defaults delete "$BID" FKTestUpdateURL
check '[ "$r0" = "failed reason=test-no-url" ]' \
  "Check for Updates in a test build never asks filekey.app: with no local file named, it has nothing to check"
check '[ "$r1" = "newer page=given install=no-sha" ] && [ "${s1% | gap=*}" = "visible=yes | headline=A new version is available | buttons=Not Now,Download | spinner=no" ] && [ "${s1##*| detail=}" = "Version 0.1.0 is ready to download. You have $app_version." ] && [ "$r2" = "newer page=default install=no-sha" ]' \
  "a newer build with no SHA-256 listed for its .dmg: the window offers Download and Not Now, and a download page that isn't on filekey.app is ignored" \
  "r1=$r1 r2=$r2 s1=$s1"
check '[ "$r3" = "current" ] && [ "${s3% | gap=*}" = "visible=yes | headline=FileKey is up to date | buttons=OK | spinner=no" ] && [ "${s3##*| detail=}" = "You have version $app_version (build $app_build)." ] && [ "$r7" = "current" ]' \
  "an older build listed, or this very build: FileKey is up to date" "s3=$s3"
# Measured in the window itself, from the bottom of the buttons as drawn to the bottom of what the window shows
# (the window once came out short and left them on its edge, with no space at all).
gap_of() { local g=${1##*| gap=}; echo "${g%% | *}"; }
check '[ "$(gap_of "$s1")" = 20 ] && [ "$(gap_of "$s3")" = 20 ] && [ "$(gap_of "$s4")" = 20 ]' \
  "the update window leaves its 20-point margin under the buttons for every answer ($(gap_of "$s1") $(gap_of "$s3") $(gap_of "$s4"))"
check '[ "$r4" = "failed reason=no-info" ] && [ "$r5" = "failed reason=unreadable" ] && [ "$r6" = "failed reason=unreadable" ]' \
  "nothing listed says so; a broken file, or one whose version has a direction-changing character, isn't read"
# The What's new lines as the window shows them, with " / " between them, or none.
new_of() { local n=${1##*| new=}; echo "${n%% | detail=*}"; }
check '[ "$r8" = "newer page=given install=no-sha" ] && [ "$(new_of "$s8")" = "Two A / Two B / One A" ] && [ "${s8##*| detail=}" = "Version 99.2 is ready to download. You have $app_version." ] && [ "$(gap_of "$s8")" = 20 ] && [ "$(new_of "$s1")" = none ] && [ "$(new_of "$s3")" = none ]' \
  "with What's new lines listed, the update window shows those of every version newer than this one up to the one offered, newest first, under the line that says which version is ready, and keeps its margin under the buttons (none of this version, an older one, one past the version offered, or a line with a direction-changing character); with none listed, or nothing newer, it shows none" \
  "r8=$r8 s8=$s8"
post_and_wait contact "contact url="
mail=$(grep -o "event contact url=.*" "$W/events.log" | tail -n 1 | sed 's/^event contact url=//')
case "$mail" in "mailto:contact@filekey.app?subject=FileKey%20for%20Mac&body="*"FileKey%20for%20Mac%20${app_version// /%20}%20(build%20"*) mt=0 ;; *) mt=1 ;; esac
check '[ $mt = 0 ] && [ "$(events "contact$")" = 0 ]' \
  "Contact Us starts an email to contact@filekey.app with the version in it (read back here without opening an email app)"
post_and_wait website "website url="
check '[ "$(latest "website url=")" = "https://filekey.app" ] && [ "$(events "website$")" = 0 ]' \
  "Open filekey.app opens https://filekey.app (read back here without opening a browser)"

echo "== late passkey answers"
# Apple's answer for a passkey request can come after FileKey has stopped it (Stop, the time limit). The test build
# checks its passkey client with no sheet: request A is stopped and B starts, A's late answer comes, then B's own,
# then another for B. A got FileKey's stop, B kept waiting through A's answer and got only its own, once.
post_and_wait passkey-late "passkey-late "
check '[ "$(latest "passkey-late ")" = "a=cancelled b-waiting=yes b=canceled after=idle" ]' \
  "a late passkey answer for a stopped request is dropped: the next request keeps waiting for its own and gets it once ($(latest "passkey-late "))"
# A lock's look for a passkey on this Mac, sorted by the passkey client itself (no real request): macOS's
# "canceled" or "not interactive" with no sheet means none there; "canceled" after a sheet came down (still up, or
# gone at once) is someone saying no; a stop is a stop.
post_and_wait passkey-look "passkey-look "
check '[ "$(latest "passkey-look ")" = "none=none ni=none sheet=canceled flash=canceled stop=cancelled after=idle" ]' \
  "a lock's look for a passkey on this Mac tells none there (no sheet came down) from a no on its sheet, even a sheet gone at once, and from a stop ($(latest "passkey-look "))"

echo "== a disk that can't mark files as downloaded"
# FKTestFailQuarantine plays a disk that can't take the quarantine flag, which has macOS check a file before it
# opens: a file and your own folder still unlock, and the progress window and the Logs window say they aren't marked.
mkdir -p "$W/qz/F" "$W/qz/u" && cp "$W/$NAME.filekey" "$W/qz/u/" && printf 'in a folder\n' > "$W/qz/F/a.txt"
"$MAC/build-test/fkcli" lock "$TESTKEY" "$W/qz/F" > /dev/null && mv "$W/qz/F.zip.filekey" "$W/qz/u/"
defaults write "$BID" FKTestFailQuarantine all
dones=$(events "done mode=unlock quarantine=no")
open -a "$APP" "$W/qz/u/$NAME.filekey" "$W/qz/u/F.zip.filekey"
wait_for '[ "$(events "done mode=unlock quarantine=no")" = $((dones + 2)) ] && all_freed' 10; ended=$?
defaults delete "$BID" FKTestFailQuarantine
wait_for '[ "$(report_count)" = 2 ]' 3
# The progress window names each one; the Logs window says it under the line for each unlock.
why=no
[ "$(report_has "Decrypted $NAME.filekey, but its disk can't mark it as downloaded, so macOS won't warn before it's opened.")" = yes ] &&
  [ "$(report_has "Decrypted F.zip.filekey, but its disk can't mark the files in it as downloaded, so macOS won't warn before they're opened.")" = yes ] &&
  [ "$(logs_have "This disk can't mark the file as downloaded, so macOS won't warn before it's opened.")" = yes ] &&
  [ "$(logs_have "This disk can't mark the files in it as downloaded, so macOS won't warn before they're opened.")" = yes ] && why=yes
press_ok
check '[ $ended = 0 ] && cmp -s "$W/qz/u/$NAME" "$W/$NAME" && [ "$(cat "$W/qz/u/F/a.txt")" = "in a folder" ] && [ -z "$(xattr -p com.apple.quarantine "$W/qz/u/$NAME" 2> /dev/null)" ] && [ "$why" = yes ]' \
  "on a disk that can't mark files as downloaded, a file and your own folder still unlock, and the progress window and the Logs window say they aren't marked" \
  "ended=$ended why=$why done=$(( $(events "done mode=unlock quarantine=no") - dones ))"

echo "== refusals come before the key step"
keys=$(events "key via="); skips=$(events "skipped mode=lock already_locked")
"$PS" "$LOCK_SVC" "$W/u1/$NAME.filekey" --wait 3 > /dev/null
wait_for '[ "$(events "skipped mode=lock already_locked")" -gt $skips ]' 5
# The progress window comes up to say so, and stays until OK.
REFUSED="open=yes | title=FileKey | parts=report,footer | buttons=OK | report=1"
wait_for '[ "$(progress_line)" = "$REFUSED" ]' 3; told=$?
said=$(both_have "Not encrypted: $NAME.filekey is already encrypted.")
press_ok; shut=$?
check '[ "$(events "skipped mode=lock already_locked")" = $((skips + 1)) ] && [ "$(events "key via=")" = $keys ] && [ ! -e "$W/u1/$NAME.filekey.filekey" ] && [ $told = 0 ] && [ $shut = 0 ]' \
  "Lock on an already-locked file is refused without asking for the key, and the progress window says so until OK"
check '[ "$said" = yes ]' \
  "...in the progress window and the Logs window both, naming the file: “Not encrypted: <name> is already encrypted.”"
# A file whose resource fork holds data (Tests/forkcraft.py makes one) is turned away the same way, saying why and
# what to do instead.
mkdir -p "$W/rf" && printf 'old notes\n' > "$W/rf/old.txt" && python3 -I "$HERE/forkcraft.py" "$W/rf/old.txt" TEXT:128
keys=$(events "key via="); skips=$(events "skipped mode=lock resource_fork")
"$PS" "$LOCK_SVC" "$W/rf/old.txt" --wait 3 > /dev/null
wait_for '[ "$(events "skipped mode=lock resource_fork")" -gt $skips ]' 5
wait_for '[ "$(progress_line)" = "$REFUSED" ]' 3; told=$?
said=$(both_have "Not encrypted: old.txt keeps some of its data in a hidden resource fork FileKey can't keep, so it would come back incomplete. Compress it in Finder first, then encrypt the zip.")
press_ok; shut=$?
check '[ "$(events "skipped mode=lock resource_fork")" = $((skips + 1)) ] && [ "$(events "key via=")" = $keys ] && [ ! -e "$W/rf/old.txt.filekey" ] && [ $told = 0 ] && [ $shut = 0 ] && [ "$said" = yes ]' \
  "Lock on a file whose resource fork holds data is refused without asking for the key, and both windows say why and what to do: “Not encrypted: <name> keeps some of its data in a hidden resource fork FileKey can't keep, so it would come back incomplete. Compress it in Finder first, then encrypt the zip.”" \
  "told=$told shut=$shut said=$said"
mkdir -p "$W/mix" && printf 'mixed\n' > "$W/mix/plain.txt" && cp "$W/$NAME.filekey" "$W/mix/"
"$PS" "$LOCK_SVC" "$W/mix/plain.txt" "$W/mix/$NAME.filekey" --expect "$W/mix/plain.txt.filekey" > /dev/null; rc=$?
wait_for '[ "$(progress_line)" = "$REFUSED" ]' 3; told=$?
press_ok; shut=$?
check '[ $rc = 0 ] && [ "$(events "skipped mode=lock already_locked")" = $((skips + 2)) ] && [ "$(events "key via=")" = $((keys + 1)) ] && [ ! -e "$W/mix/$NAME.filekey.filekey" ] && [ $told = 0 ] && [ $shut = 0 ]' \
  "...and in a mixed selection the other files still lock, after one key step, and the progress window then says what was refused"
# A request from the right-click menu that brought no files (only text, here): nothing is asked for, and the Logs
# window says what came instead.
keys=$(events "key via="); empties=$(events "service-empty")
"$PS" "$LOCK_SVC" --text "fk-no-files-$$" --wait 1 > /dev/null
wait_for '[ "$(events "service-empty")" -gt $empties ]' 3; empty=$?
check '[ $empty = 0 ] && [ "$(events "key via=")" = $keys ] && [ "$(logs_have "The right-click menu sent no files (")" = yes ]' \
  "a right-click request that brings no files asks for nothing, and the Logs window says the menu sent no files, and what it sent" \
  "empty=$empty keys=$(( $(events "key via=") - keys ))"
# Unlock refuses what it can't unlock before the key step too: a file that isn't locked, a FileKey Vault package, a
# file from the original FileKey, one that needs a newer FileKey (an unknown suite here) and one locked for another
# FileKey site. The progress window and the Logs window give each its reason, and nothing is written or changed.
mkdir -p "$W/ref" && printf 'plain\n' > "$W/ref/plain.txt" && head -c 300 /dev/urandom > "$W/ref/old.filekey"
printf 'FKSP\001\001\000\000rest-of-a-vault-package' > "$W/ref/vault.filekey"
python3 -I - "$W/$NAME.filekey" "$W/ref" <<'PY'
import sys
b = open(sys.argv[1], "rb").read()
for name, at, value in (("other-site", 8, b[8] ^ 0xff), ("newer", 5, 7)):
    c = bytearray(b)
    c[at] = value
    open(f"{sys.argv[2]}/{name}.filekey", "wb").write(c)
PY
sums() { (cd "$1" && find . -type f -exec shasum -a 256 {} + | LC_ALL=C sort); }
was=$(sums "$W/ref"); keys=$(events "key via="); mark=$(wc -l < "$W/events.log" | tr -d ' ')
open -a "$APP" "$W/ref/plain.txt" "$W/ref/vault.filekey" "$W/ref/old.filekey" "$W/ref/newer.filekey" "$W/ref/other-site.filekey"
wait_for '[ "$(progress_line)" = "open=yes | title=FileKey | parts=report,footer | buttons=OK | report=5" ]' 5; told=$?
codes=$(events_since "$mark" | grep -o 'event skipped mode=unlock [a-z0-9_]*' | sed 's/.* //' | LC_ALL=C sort | tr '\n' ' ')
why=$(both_have "Not decrypted: plain.txt isn't a FileKey file." \
  "Not decrypted: vault.filekey is a FileKey Vault package. Open it in FileKey Vault." \
  "Not decrypted: old.filekey was encrypted with the original FileKey. Decrypt it at v1.filekey.app." \
  "Not decrypted: newer.filekey is damaged, or needs a newer version of FileKey." \
  "Not decrypted: other-site.filekey was encrypted for a different FileKey site.")
press_ok; shut=$?
check '[ $told = 0 ] && [ "$codes" = "legacy_v1 not_locked unsupported_file vault_package wrong_namespace " ] && [ "$why" = yes ] && [ "$(events "key via=")" = $keys ] && [ "$(sums "$W/ref")" = "$was" ] && [ $shut = 0 ]' \
  "Unlock refuses, before the key step, a file that isn't locked, a Vault package, an original FileKey file, one that needs a newer FileKey and one for another site, each with its reason, changing nothing" \
  "told=$told codes=$codes why=$why keys=$(( $(events "key via=") - keys ))"
# A file locked with another passkey, and one changed since it was locked, can only be told apart from a good one
# once the key is in: one key step, then both fail, each with its reason, and nothing is written.
mkdir -p "$W/wk" && printf 'other key\n' > "$W/wk/theirs.txt"
"$MAC/build-test/fkcli" lock "$(printf '22%.0s' {1..32})" "$W/wk/theirs.txt" > /dev/null && rm "$W/wk/theirs.txt"
python3 -I - "$W/$NAME.filekey" "$W/wk/changed.filekey" <<'PY'
import sys
b = bytearray(open(sys.argv[1], "rb").read())
b[-1] ^= 1  # the last chunk's tag
open(sys.argv[2], "wb").write(b)
PY
was=$(sums "$W/wk"); keys=$(events "key via="); fails=$(events "failed mode=unlock auth_failed")
open -a "$APP" "$W/wk/theirs.txt.filekey" "$W/wk/changed.filekey"
wait_for '[ "$(events "failed mode=unlock auth_failed")" = $((fails + 2)) ] && all_freed' 10; ended=$?
wait_for '[ "$(report_count)" = 2 ]' 3
lines=$(report_count)
why=$(both_have "Couldn't decrypt theirs.txt.filekey: it was encrypted with a different passkey, or it has been changed." \
  "Couldn't decrypt changed.filekey: it was encrypted with a different passkey, or it has been changed.")
press_ok
check '[ $ended = 0 ] && [ "$(events "key via=")" = $((keys + 1)) ] && [ "$lines" = 2 ] && [ "$why" = yes ] && [ "$(sums "$W/wk")" = "$was" ] && [ "$(ls -A "$W/wk" | wc -l | tr -d " ")" = 2 ]' \
  "a file locked with another passkey and one changed since it was locked: one key step, then each fails with its reason, and nothing is written" \
  "ended=$ended keys=$(( $(events "key via=") - keys )) lines=$lines why=$why"
# A mix in one request: a file that isn't locked, one locked with another passkey, then a good .filekey. The first is
# turned away before the key step; after one key step the second fails with its reason, and the good one after it
# still unlocks.
mkdir -p "$W/mixu" && printf 'plain\n' > "$W/mixu/plain.txt" && cp "$W/$NAME.filekey" "$W/wk/theirs.txt.filekey" "$W/mixu/"
keys=$(events "key via="); fails=$(events "failed mode=unlock auth_failed"); dones=$(events "done mode=unlock")
open -a "$APP" "$W/mixu/plain.txt" "$W/mixu/theirs.txt.filekey" "$W/mixu/$NAME.filekey"
wait_for '[ "$(events "failed mode=unlock auth_failed")" = $((fails + 1)) ] && [ "$(events "done mode=unlock")" = $((dones + 1)) ] && all_freed' 10; ended=$?
order=$(grep -o "event failed mode=unlock auth_failed\|event done mode=unlock" "$W/events.log" | tail -n 2 | cut -d' ' -f2 | tr '\n' ' ')
wait_for '[ "$(report_count)" = 2 ]' 3
lines=$(report_count)
why=$(both_have "Not decrypted: plain.txt isn't a FileKey file." \
  "Couldn't decrypt theirs.txt.filekey: it was encrypted with a different passkey, or it has been changed.")
press_ok
check '[ $ended = 0 ] && [ "$(events "key via=")" = $((keys + 1)) ] && [ "$order" = "failed done " ] && [ "$lines" = 2 ] && [ "$why" = yes ] && cmp -s "$W/mixu/$NAME" "$W/$NAME" && only_in "$W/mixu" plain.txt "$NAME" "$NAME.filekey" theirs.txt.filekey' \
  "a mixed unlock (a file that isn't locked, one locked with another passkey, then a good one): one key step, the one that fails doesn't stop the good one after it, and the progress window gives the other two their reasons" \
  "ended=$ended keys=$(( $(events "key via=") - keys )) order=$order lines=$lines why=$why"
# The same kind of mix (a file that isn't locked, then a good one), cancelled at the key step: the file already
# turned away stays reported, and the cancel adds nothing (whoever cancelled knows).
mkdir -p "$W/mixc" && printf 'plain\n' > "$W/mixc/plain.txt" && cp "$W/$NAME.filekey" "$W/mixc/"
defaults write "$BID" FKTestKeyDecline -bool true
declined=$(events "key-failed cancelled")
open -a "$APP" "$W/mixc/plain.txt" "$W/mixc/$NAME.filekey"
wait_for '[ "$(events "key-failed cancelled")" -gt $declined ] && all_freed' 10; ended=$?
defaults delete "$BID" FKTestKeyDecline
wait_for '[ "$(report_count)" = 1 ]' 3
lines=$(report_count)
why=$(both_have "Not decrypted: plain.txt isn't a FileKey file."); told=$(report_has "cancelled")
press_ok
check '[ $ended = 0 ] && [ "$lines" = 1 ] && [ "$why" = yes ] && [ "$told" = no ] && only_in "$W/mixc" plain.txt "$NAME.filekey"' \
  "a mixed unlock cancelled at the key step: the file already turned away stays reported, the cancel adds nothing, and nothing is written" \
  "ended=$ended lines=$lines why=$why told=$told"
# Eight files turned away at once: the report shows six of them, then how many more and where to see them all, and
# the Logs window has all eight.
mkdir -p "$W/many" && for i in 1 2 3 4 5 6 7 8; do printf 'plain\n' > "$W/many/f$i.txt"; done
open -a "$APP" "$W/many/"f*.txt
wait_for '[ "$(report_count)" = 8 ]' 10; told=$?
more=$(report_has "…and 2 more. See Logs in the FileKey menu for all of them.")
shown=0; for i in 1 2 3 4 5 6 7 8; do [ "$(report_has "Not decrypted: f$i.txt isn't a FileKey file.")" = yes ] && shown=$((shown + 1)); done
all=yes; for i in 1 2 3 4 5 6 7 8; do [ "$(logs_have "Not decrypted: f$i.txt isn't a FileKey file.")" = yes ] || all=no; done
ok_report
check '[ $told = 0 ] && [ "$shown" = 6 ] && [ "$more" = yes ] && [ "$all" = yes ] && only_in "$W/many" f1.txt f2.txt f3.txt f4.txt f5.txt f6.txt f7.txt f8.txt' \
  "eight files turned away at once: the report shows six, then how many more and where to see them all (Logs), and the Logs window has all eight" \
  "told=$told shown=$shown more=$more all=$all"

echo "== Recovery"
# Both are in the Recovery submenu, out of the way. Show Recovery Code… asks for the key like any request
# (the test key here), then shows the code behind a warning. Decrypt with Recovery Code… takes a code typed in
# instead of a key step, and tries it on the chosen files before Decrypt comes on. The words never reach this
# run's output or the system log: the windows are read back with a hash in place of the words, and the test
# build's Copy goes to a clipboard of its own, never the real one.
RJ=$("$MAC/build-test/fkcli" recovery-of "$(printf '11%.0s' {1..32})")
RWORDS=$(plutil -extract bip39 raw -o - - <<< "$RJ")
RCODE=$(plutil -extract bech32m raw -o - - <<< "$RJ")
RDISPLAY=$(plutil -extract display raw -o - - <<< "$RJ")
RSHA=$(printf '%s' "$RWORDS" | shasum -a 256 | cut -c1-16)
# How many of a code's words the recovery windows give Accessibility: none. (With VoiceOver on, which these runs
# don't have, they give its users the words themselves.)
AX0=0
R3=$(printf '%s\n' $RWORDS | head -n 3 | paste -sd ' ' -)
R23="$(printf '%s\n' $RWORDS | head -n 23 | paste -sd ' ' -) "
# Another key's code: whole and valid, but it opens none of these files.
OJ=$("$MAC/build-test/fkcli" recovery-of "$(printf '22%.0s' {1..32})")
OWORDS=$(plutil -extract bip39 raw -o - - <<< "$OJ")
ODISPLAY=$(plutil -extract display raw -o - - <<< "$OJ")
ELSE=$(printf '%s' "something else" | shasum -a 256 | cut -c1-16)
REPORTED="open=yes | title=FileKey | parts=report,footer | buttons=OK | report=1"
# The progress window holds one line of report, open or not: a stop the system makes (a screen lock) brings it
# forward only while FileKey is the front app, and otherwise leaves it for later behind the Dock badge.
holds_report() { case "$(progress_line)" in *"| title=FileKey | parts=report,footer | buttons=OK | report=1") return 0 ;; *) return 1 ;; esac; }
# Show Recovery Code…'s window as it is now, read back from its views with a hash in place of the words, such as
# "visible=yes | title=Recovery Code | state=words | words=24 | sha=1a2b… | code=B29F 9A14 | buttons=Copy,Done |
# fits=yes | gap=20 | ax=0", where ax counts the words Accessibility would give out (none, VoiceOver aside).
rwin() { post_and_wait recovery-window "recovery-window-shows" && latest "recovery-window-shows "; }
# Decrypt with Recovery Code…'s window as it is now (never what's typed in it), such as "visible=yes | title=Decrypt
# with Recovery Code | unlock=off | buttons=Cancel,Decrypt | key=yes | secure=on | system=on | gap=20 | ax=0".
rentry() { post_and_wait recovery-entry "recovery-entry-shows" && latest "recovery-entry-shows "; }
# Whether Decrypt is on, from such a line.
unlock_of() { printf '%s' "$1" | sed -n 's/.*| unlock=\([a-z]*\) |.*/\1/p'; }
ax_of() { local a="${1##*| ax=}"; printf '%s' "${a%% | status=*}"; } # what Accessibility gets, from its read-back
# The test build's clipboard: a hash of what's on it, and whether it's marked as a secret.
rclip() { post_with recovery-clipboard read "recovery-clipboard-test holds=" && latest "recovery-clipboard-test "; }
# Whether macOS has secure typing on (for any app), from such a line.
system_of() { printf '%s' "$1" | sed -n 's/.*| system=\([a-z]*\) |.*/\1/p'; }

shows=$(events "recovery-show via=test-hook")
post_and_wait recovery-show "recovery-window shown"; opened=$?
gate=$(rwin)
GATE="visible=yes | title=Recovery Code | state=gate | words=0 | sha=none | code=$RDISPLAY | buttons=Cancel,Show Recovery Code | fits=yes | gap=20 | ax=0"
check '[ $opened = 0 ] && [ "$(events "recovery-show via=test-hook")" = $((shows + 1)) ] && [ "$gate" = "$GATE" ]' \
  "Show Recovery Code… asks for the key like any request (the test key here), then opens at a warning: no words yet, the passkey code, Cancel and Show Recovery Code (${gate#*| state=})"
"$PS" --post-now "$BID.recovery-show" > /dev/null
sleep 1
again=$(rwin)
check '[ "$(events "recovery-show via=test-hook")" = $((shows + 1)) ] && [ "$again" = "$GATE" ]' \
  "...and asking again while it's open only brings it forward: no second key step"
post_with recovery-press "Show Recovery Code" "test-recovery-press pressed=yes"; pressed=$?
words_line=$(rwin)
WORDS="visible=yes | title=Recovery Code | state=words | words=24 | sha=$RSHA | code=$RDISPLAY | buttons=Copy,Done | fits=yes | gap=20 | ax=$AX0"
check '[ $pressed = 0 ] && [ "$(events "recovery-revealed")" = 1 ] && [ "$words_line" = "$WORDS" ]' \
  "Show Recovery Code shows the 24 words (the test key's, checked by hash) with Copy and Done, each word fitting its cell, and the 20-point margin under the buttons (${words_line#*| buttons=})"
defaults write "$BID" FKTestClipboardSecs -int 2
post_with recovery-press "Copy" "recovery-copied"; copied=$?
held=$(rclip)
wait_for '[ "$(events "recovery-clipboard cleared by=timeout")" = 1 ]' 6; timed=$?
gone=$(rclip)
check '[ $copied = 0 ] && [ "$held" = "holds=$RSHA concealed=yes" ] && [ $timed = 0 ] && [ "$gone" = "holds=none concealed=no" ]' \
  "Copy puts the words on the clipboard marked as a secret, so clipboard managers leave them alone, and FileKey takes them off when their time is up"
post_with recovery-press "Copy" "recovery-copied"
post_with recovery-clipboard other "recovery-clipboard-test wrote=other"
wait_for '[ "$(events "recovery-clipboard left by=timeout")" = 1 ]' 6; left=$?
kept=$(rclip)
check '[ $left = 0 ] && [ "$kept" = "holds=$ELSE concealed=no" ]' \
  "...but leaves the clipboard alone when something else has been copied since"
post_with recovery-press "Done" "recovery-window closed by="
after_done=$(rwin)
case "$after_done" in "visible=no | title=Recovery Code | state=gate | words=0 | sha=none | code= | "*) emptied=0 ;; *) emptied=1 ;; esac
check '[ "$(events "recovery-window closed by=done")" = 1 ] && [ $emptied = 0 ]' \
  "Done closes the window and empties it: no word and no passkey code is left in it"
post_and_wait recovery-show "recovery-window shown"
post_with recovery-press "Cancel" "recovery-window closed by="
check '[ "$(events "recovery-window closed by=cancel")" = 1 ] && [ "$(events "recovery-revealed")" = 1 ]' \
  "Cancel at the warning closes it without showing the words"
# Closed by the person, the window gives the keyboard back to the app before, but not while a lock is still
# checking its files: that lock wants FileKey in front for its sheet next, and gives the keyboard back once it's
# done. (The test build holds the lock after its checks until told to go on.) A click in another app meanwhile
# takes the keyboard there instead; then only FileKey not handing it away during the checks can be checked.
mkdir -p "$W/r7" && cp "$W/$NAME" "$W/r7/"
began=$SECONDS
post_and_wait recovery-show "recovery-window shown"; opened=$?
defaults write "$BID" FKTestCheckHold -bool true
held=$(events "test-check-held")
"$PS" "$LOCK_SVC" "$W/r7/$NAME" --expect "$W/r7/$NAME.filekey" --wait 15 > /dev/null &
P1=$!
wait_for '[ "$(events "test-check-held")" -gt $held ]' 5; holding=$?
keeps=$(events "front kept for=request"); tries=$(events "front handed-back"); backs=$(events "front handed-back ok=yes")
post_with recovery-press "Cancel" "recovery-window closed by="
wait_for '[ "$(events "front kept for=request")" -gt $keeps ]' 2; kept=$?
gave=$(( $(events "front handed-back") - tries ))
post_and_wait check-release "test-check-released"
defaults delete "$BID" FKTestCheckHold
wait "$P1"; rc=$?
wait_for 'all_freed' 3
wait_for '[ "$(events "front handed-back ok=yes")" -gt $backs ]' 3; handed=$?
KEPT_OK='[ $kept = 0 ] && [ $handed = 0 ]'
used=no; [ "$(idle_s)" -lt $((SECONDS - began)) ] && used=yes
check '[ $opened = 0 ] && [ $holding = 0 ] && [ $gave = 0 ] && [ $rc = 0 ] && { eval "$KEPT_OK" || [ $used = yes ]; }' \
  "closing the recovery code's window while a lock still checks its files keeps the keyboard for that lock's sheet, and the lock gives it back once it's done" \
  "opened=$opened holding=$holding kept=$kept gave=$gave rc=$rc handed=$handed used=$used"
if [ $used = yes ] && ! eval "$KEPT_OK"; then skip "the Mac was in use, so only FileKey not handing the keyboard away during the checks was checked"; fi
defaults write "$BID" FKTestKeyDecline -bool true
declines=$(events "recovery-show-failed cancelled"); windows=$(events "recovery-window shown")
post_and_wait recovery-show "recovery-show-failed"; failed=$?
defaults delete "$BID" FKTestKeyDecline
closed_soon; quiet=$?
check '[ $failed = 0 ] && [ "$(events "recovery-show-failed cancelled")" = $((declines + 1)) ] && [ "$(events "recovery-window shown")" = $windows ] && [ $quiet = 0 ]' \
  "saying no at the key step shows nothing: no window comes up, and there's nothing to report (whoever said no knows)"

# Picked from the menu, the way a click picks it: FileKey asks to come to the front first. Whether macOS lets it
# when the pick comes from a test rather than a click is up to macOS, so the answer is shown, not checked.
forwards=$(events "come-forward active=")
post_with menu-pick "Decrypt with Recovery Code…" "chooser mode=recovery"; chose=$?
wait_for '[ "$(events "come-forward active=")" -gt $forwards ]' 3; came=$?
post_and_wait choose-close "test-close-chooser open="
check '[ $chose = 0 ] && [ $came = 0 ] && [ "$(latest "test-close-chooser open=")" = recovery ]' \
  "Decrypt with Recovery Code…, picked from the menu, asks to bring FileKey to the front and opens a chooser for the locked files first (active=$(latest "come-forward active="))"
mkdir -p "$W/r1" && cp "$W/$NAME.filekey" "$W/r1/"
viacode=$(events "key via=recovery-code"); keys=$(events "key via=test-hook")
# Secure typing as macOS has it before the window opens (another app may have it on), to compare with after.
bsys=$(system_of "$(rentry)")
post_with recovery-unlock "$W/r1/$NAME.filekey" "recovery-entry state=empty"; asked=$?
entry=$(rentry)
quiet_progress=$(progress_line)
case "$entry" in
  "visible=yes | title=Decrypt with Recovery Code | unlock=off | buttons=Cancel,Decrypt | key=yes | secure=on | system=on | gap=20 | ax=0 | status=") ew=0 ;;
  "visible=yes | title=Decrypt with Recovery Code | unlock=off | buttons=Cancel,Decrypt | key=no | secure=off | system=$bsys | gap=20 | ax=0 | status=") ew=0 ;;
  *) ew=1 ;;
esac
check '[ -n "$bsys" ] && [ $asked = 0 ] && [ $ew = 0 ] && [ "$quiet_progress" = "$CLOSED" ] && [ "$(events "key via=test-hook")" = $keys ]' \
  "...then a window for the code instead of a key step, Decrypt off until a code opens the files, other apps unable to watch the typing while it has the keyboard (as macOS itself reports), and the progress window out of the way (key=${entry#*| key=})"
post_and_wait menu "menu option=1"
wmenu=$(menu_line 0)
wforward=$(forward_line 0)
check '[ "$wmenu" = "Enter Recovery Code|-|Working…|Stop|-|$IDLE" ] && [ "$wforward" = "Enter Recovery Code,$FORWARD" ]' \
  "while it waits for the code, the menu leads with Enter Recovery Code (which brings FileKey to the front) and Stop"
post_with recovery-type "$R23" "recovery-entry state=words-23"; t1=$?
partial=$(rentry)
post_with recovery-type "$OWORDS" "recovery-entry state=valid code=$ODISPLAY opens=0/1"; t2=$?
wrong=$(rentry)
post_with recovery-type "$RWORDS" "recovery-entry state=valid code=$RDISPLAY opens=1/1"; t3=$?
right=$(rentry)
check '[ $t1 = 0 ] && [ "$(unlock_of "$partial")" = off ] && [ $t2 = 0 ] && [ "$(unlock_of "$wrong")" = off ] && [ $t3 = 0 ] && [ "$(unlock_of "$right")" = on ] && [ "$(ax_of "$right")" = "$AX0" ]' \
  "23 words leave Decrypt off; another passkey's code (whole and valid) is tried on the file and leaves it off; the right code turns it on, and Accessibility gets dots, not the words (ax=$(ax_of "$right"))"
post_with recovery-entry-press "Decrypt" "test-recovery-entry-press pressed=yes"; pressed=$?
wait_for '[ -e "$W/r1/$NAME" ]' 10
wait_for 'all_freed' 3
closed_soon; shut=$?
closed_entry=$(rentry)
check '[ $pressed = 0 ] && [ "$(events "recovery-entry closed by=unlock")" = 1 ] && [ "$(events "key via=recovery-code")" = $((viacode + 1)) ] && cmp -s "$W/r1/$NAME" "$W/$NAME" && all_freed && [ $shut = 0 ] && [[ "$closed_entry" == *"| secure=off | system=$bsys |"* ]]' \
  "Decrypt decrypts with the code (the file comes back identical), the key is freed when the work is done, no window is left up, and secure typing is back as it was"
# The code that starts with fkeyrec1, in capitals and split over two lines, for two files: one it opens, and one
# locked with another key.
mkdir -p "$W/r2" "$W/r3" && cp "$W/$NAME.filekey" "$W/r2/" && printf 'not this key\n' > "$W/r3/other.txt"
OTHERF=$("$MAC/build-test/fkcli" lock "$(printf '22%.0s' {1..32})" "$W/r3/other.txt") && rm "$W/r3/other.txt"
SPLIT="$(printf '%s' "${RCODE:0:37}" | tr a-z A-Z)
${RCODE:37}"
fails=$(events "failed mode=unlock auth_failed")
post_with recovery-unlock "$W/r2/$NAME.filekey
$OTHERF" "recovery-entry state=empty"
post_with recovery-type "$SPLIT" "recovery-entry state=valid code=$RDISPLAY opens=1/2"; typed=$?
# FileKey in front, as a click on Decrypt has it: what didn't happen then comes up in the progress window.
open -a "$APP"; wait_for 'in_front' 3
post_with recovery-entry-press "Decrypt" "test-recovery-entry-press pressed=yes"
wait_for '[ -e "$W/r2/$NAME" ] && [ "$(events "failed mode=unlock auth_failed")" -gt $fails ]' 10
wait_for 'all_freed' 3
wait_for '[ "$(progress_line)" = "$REPORTED" ]' 3; told=$?
why=$(both_have "Couldn't decrypt other.txt.filekey: this recovery code is for a different passkey, or the file has been changed.")
press_ok; shut=$?
check '[ $typed = 0 ] && cmp -s "$W/r2/$NAME" "$W/$NAME" && [ "$(events "failed mode=unlock auth_failed")" = $((fails + 1)) ] && [ ! -e "$W/r3/other.txt" ] && all_freed && [ $told = 0 ] && [ "$why" = yes ] && [ $shut = 0 ]' \
  "the code that starts with fkeyrec1 works too, typed in capitals and split over lines; with a file it doesn't open in the mix, it unlocks the rest, and the progress window says which it couldn't, until OK"
mkdir -p "$W/r4" "$W/r5" && cp "$W/$NAME.filekey" "$W/r4/" && cp "$W/$NAME.filekey" "$W/r5/"
kc=$(events "key-failed cancelled")
post_with recovery-unlock "$W/r4/$NAME.filekey" "recovery-entry state=empty"
post_with recovery-entry-press "Cancel" "recovery-entry closed by="
wait_for '[ "$(events "key-failed cancelled")" -gt $kc ]' 3; failed=$?
quiet_progress=$(progress_line)
check '[ "$(events "recovery-entry closed by=cancel")" = 1 ] && [ $failed = 0 ] && [ ! -e "$W/r4/$NAME" ] && [ "$quiet_progress" = "$CLOSED" ]' \
  "Cancel writes nothing, and nothing is reported (whoever pressed it knows)"
# The menu item picked again while the window waits only brings it forward. A second request for a code that reaches
# its turn then (one chosen while the first still waited behind another request's sheet) is turned away.
stops=$(events "stop by=test jobs=0 waiting=0 recovery=1")
post_with recovery-unlock "$W/r4/$NAME.filekey" "recovery-entry state=empty"
choosers=$(events "chooser mode=recovery"); busies=$(events "key-failed busy")
post_with menu-pick "Decrypt with Recovery Code…" "test-menu-pick found="
sleep 0.5
forward=no; if [ "$(events "chooser mode=recovery")" = $choosers ] && [ "$(events "key-failed busy")" = $busies ] && [ "$(rentry | cut -d' ' -f1)" = visible=yes ]; then forward=yes; fi
post_with recovery-unlock "$W/r5/$NAME.filekey" "key-failed busy"; busy=$?
post_and_wait stop "recovery-entry closed by=test$"; ended=$?
wait_for 'all_freed' 3
wait_for '[ "$(progress_line)" = "$REPORTED" ]' 3; told=$?
said=$(report_has "Didn't decrypt “$NAME.filekey” because the recovery code window is open for other files. Finish or cancel it first.")
press_ok; shut=$?
check '[ "$forward" = yes ] && [ $busy = 0 ] && [ $ended = 0 ] && [ "$(events "stop by=test jobs=0 waiting=0 recovery=1")" = $((stops + 1)) ] && [ ! -e "$W/r4/$NAME" ] && [ ! -e "$W/r5/$NAME" ] && [ $told = 0 ] && [ "$said" = yes ] && [ $shut = 0 ]' \
  "Decrypt with Recovery Code… picked again while its window waits only brings the window forward; a second request for a code that comes then is turned away (the progress window says why, until OK), and Stop closes the window and ends the waiting request: nothing is written" \
  "forward=$forward busy=$busy ended=$ended told=$told said=$said"
has_line=$(logs_have "Recovery code for passkey code $RDISPLAY")
has_words=$(logs_have "$R3")
has_code=$(logs_have "${RCODE:10:30}")
check '[ "$has_line" = yes ] && [ "$has_words" = no ] && [ "$has_code" = no ] && ! grep -qF "$R3" "$W/events.log" && ! grep -qiF "${RCODE:10:30}" "$W/events.log"' \
  "the words and the code never reach the Logs window (it says only which passkey code a recovery code was for) or the system log"
# A code's trial whose result comes in after the code was changed, or after its window closed, changes nothing.
# FKTestTrialHold holds each trial's result until trial-release, and has it say every file opens, so a result that
# got through would turn Decrypt on.
mkdir -p "$W/rt" "$W/rt2" && cp "$W/$NAME.filekey" "$W/rt/" && cp "$W/$NAME.filekey" "$W/rt2/"
defaults write "$BID" FKTestTrialHold -bool true
valids=$(events "recovery-entry state=valid")
post_with recovery-unlock "$W/rt/$NAME.filekey" "recovery-entry state=empty"; asked=$?
post_with recovery-type "$RWORDS" "recovery-entry state=trial-held"; h1=$?
post_with recovery-type "$R23" "recovery-entry state=words-23"; t1=$?
post_and_wait trial-release "recovery-entry state=trial-delivered"; d1=$?
changed=$(rentry); v1=$(events "recovery-entry state=valid")
post_with recovery-type "$RWORDS" "recovery-entry state=trial-held"; h2=$?
post_and_wait trial-release "recovery-entry state=trial-delivered"; d2=$?
current=$(rentry); v2=$(events "recovery-entry state=valid")
check '[ $asked = 0 ] && [ $h1 = 0 ] && [ $t1 = 0 ] && [ $d1 = 0 ] && [ "$(unlock_of "$changed")" = off ] && [ $v1 = $valids ] && [ $h2 = 0 ] && [ $d2 = 0 ] && [ "$(unlock_of "$current")" = on ] && [ $v2 = $((valids + 1)) ]' \
  "a code's trial that finishes after the code was changed is ignored (Decrypt stays off for the 23 words typed since), and one still for the code typed turns Decrypt on"
post_with recovery-type "$RWORDS" "recovery-entry state=trial-held"; h3=$?
post_with recovery-entry-press "Cancel" "recovery-entry closed by="
post_with recovery-unlock "$W/rt2/$NAME.filekey" "recovery-entry state=empty"; again=$?
post_and_wait trial-release "recovery-entry state=trial-delivered"; d3=$?
reopened=$(rentry); v3=$(events "recovery-entry state=valid")
post_with recovery-entry-press "Cancel" "recovery-entry closed by="
defaults delete "$BID" FKTestTrialHold
check '[ $h3 = 0 ] && [ $again = 0 ] && [ $d3 = 0 ] && [ "$(unlock_of "$reopened")" = off ] && [ $v3 = $v2 ] && [ ! -e "$W/rt/$NAME" ] && [ ! -e "$W/rt2/$NAME" ]' \
  "...and one that finishes after its window was closed changes nothing in the window opened next"
# A file moved after it was chosen can't be checked: the window says so, not that the code doesn't open it.
mkdir -p "$W/rg" && cp "$W/$NAME.filekey" "$W/rg/"
post_with recovery-unlock "$W/rg/$NAME.filekey" "recovery-entry state=empty"; asked=$?
mv "$W/rg/$NAME.filekey" "$W/rg/moved.filekey"
post_with recovery-type "$RWORDS" "recovery-entry state=valid code=$RDISPLAY opens=0/1 unread=1"; typed=$?
gone=$(rentry)
post_with recovery-entry-press "Cancel" "recovery-entry closed by="
ONE_UNREAD="This file couldn't be checked. It may have been moved, or be damaged."
check '[ $asked = 0 ] && [ $typed = 0 ] && [ "$(unlock_of "$gone")" = off ] && [ "${gone##*| status=}" = "$ONE_UNREAD" ] && [ ! -e "$W/rg/$NAME" ]' \
  "a file moved after it was chosen can't be checked: the window says so, not that the code doesn't open it, and Decrypt stays off" \
  "gone=$gone"
mkdir -p "$W/rg2/away" && cp "$W/$NAME.filekey" "$W/rg2/a.filekey" && cp "$W/$NAME.filekey" "$W/rg2/b.filekey"
post_with recovery-unlock "$W/rg2/a.filekey"$'\n'"$W/rg2/b.filekey" "recovery-entry state=empty"; asked=$?
mv "$W/rg2/a.filekey" "$W/rg2/b.filekey" "$W/rg2/away/"
post_with recovery-type "$RWORDS" "recovery-entry state=valid code=$RDISPLAY opens=0/2 unread=2"; typed=$?
both=$(rentry)
post_with recovery-entry-press "Cancel" "recovery-entry closed by="
TWO_UNREAD="These files couldn't be checked. They may have been moved, or be damaged."
check '[ $asked = 0 ] && [ $typed = 0 ] && [ "$(unlock_of "$both")" = off ] && [ "${both##*| status=}" = "$TWO_UNREAD" ] && only_in "$W/rg2" away' \
  "...and with several files, none of them readable, it says these files couldn't be checked" \
  "both=$both"
# Stop with the code shown and copied leaves both as they are: whoever pressed Stop is at the Mac. (A screen lock,
# next, takes both away.)
defaults write "$BID" FKTestClipboardSecs -int 60
post_and_wait recovery-show "recovery-window shown"
post_with recovery-press "Show Recovery Code" "test-recovery-press pressed=yes"
post_with recovery-press "Copy" "recovery-copied"
closes=$(events "recovery-window closed by="); clears=$(events "recovery-clipboard cleared by=")
post_and_wait stop "stop by=test jobs=0 waiting=0"
sleep 0.5
kept=$(rclip); still=$(rwin)
check '[ "$kept" = "holds=$RSHA concealed=yes" ] && [ "${still%% | title=*}" = "visible=yes" ] && [[ "$still" == *"| state=words |"* ]] && [ "$(events "recovery-window closed by=")" = $closes ] && [ "$(events "recovery-clipboard cleared by=")" = $clears ]' \
  "Stop leaves a recovery code already shown and copied as it is: the window stays open with the words, and they stay on the clipboard (whoever pressed Stop is at the Mac)" \
  "kept=$kept still=$still"
post_with recovery-press "Done" "recovery-window closed by="
defaults delete "$BID" FKTestClipboardSecs
# A screen lock with both windows open: the code shown and copied, and a request waiting for a code. Showing the
# code takes a key step, whose sheet comes up on its own, with no other window (the waiting request has a window
# of its own).
defaults write "$BID" FKTestClipboardSecs -int 60
mkdir -p "$W/r6" && cp "$W/$NAME.filekey" "$W/r6/"
post_with recovery-unlock "$W/r6/$NAME.filekey" "recovery-entry state=empty"
post_and_wait recovery-show "recovery-window shown"
closed_soon; aside=$?
post_with recovery-press "Show Recovery Code" "test-recovery-press pressed=yes"
post_with recovery-press "Copy" "recovery-copied"
held=$(rclip)
locks=$(events "stop by=test-screen jobs=0 waiting=0 recovery=1")
post_and_wait screen-locked "cleared by=test-screen"
gone=$(rclip); after_lock=$(rwin); entry_after=$(rentry)
wait_for 'all_freed' 3
wait_for 'holds_report' 3; told=$?
press_ok
defaults delete "$BID" FKTestClipboardSecs
check '[ $aside = 0 ] && [ "$held" = "holds=$RSHA concealed=yes" ] && [ "$(events "recovery-window closed by=test-screen")" = 1 ] && [ "$(events "recovery-clipboard cleared by=test-screen")" = 1 ] && [ "$gone" = "holds=none concealed=no" ] && [ "${after_lock%% | title=*}" = "visible=no" ]' \
  "a screen lock closes the recovery code's window and takes the words off the clipboard (and the progress window hadn't come up for the key step, though a request was waiting for a code)"
check '[ "$(events "recovery-entry closed by=test-screen")" = 1 ] && [ "$(events "stop by=test-screen jobs=0 waiting=0 recovery=1")" = $((locks + 1)) ] && [ "${entry_after%% | title=*}" = "visible=no" ] && [ ! -e "$W/r6/$NAME" ] && [ $told = 0 ]' \
  "...and closes the window waiting for a code, ending its request without writing anything, which the progress window then says"

echo "== passkey setup: the first lock on a Mac"
# On a Mac where FileKey has no passkey yet (FKPasskeyReady unset: no passkey has answered a sheet here, and the
# setup window hasn't made one), the first lock opens the setup window before any passkey sheet: Create Passkey
# (the save sheet, then the new passkey's own sheet for the lock, both from that window, then how it went, with
# the recovery code on offer), or Use Existing Passkey (the usual sheet, from that window). Cancel on a sheet comes
# back to the first screen. The stand-in sheets answer here; FKTestCreateResult says what the save sheet answers.
# The window is read back from its views without its text, which names files; a name is looked for in it instead
# (mentions=yes).
swin() { if [ -n "${1:-}" ]; then post_with setup-window "$1" "setup-window-shows"; else post_and_wait setup-window "setup-window-shows"; fi; latest "setup-window-shows "; }
spress() { post_with setup-press "$1" "test-setup-press pressed=" && [ "$(latest "test-setup-press pressed=")" = yes ]; }
shows() { events "setup-window shown state=$1"; }
# The setup window's name box as it stands, or after typing $1 into it: "typed=yes|no value=[...]".
sname() { if [ $# -gt 0 ]; then post_with setup-name "$1" "test-setup-name"; else post_and_wait setup-name "test-setup-name"; fi; latest "test-setup-name "; }
ready_set() { [ "$(defaults read "$BID" FKPasskeyReady 2> /dev/null)" = 1 ]; }
# Keys handed out by a sheet that offered every passkey (not just one the setup window had just made).
plain_keys() { echo $(( $(events "key via=test-hook") - $(events "key via=test-hook only=new") )); }
CHOOSE="visible=yes | title=Set Up FileKey | state=choose | buttons=Use Existing Passkey,Cancel,Create Passkey | default=Create Passkey | enabled=yes | closable=yes | fits=yes | gap=20 | name=editable"
READY="visible=yes | title=Set Up FileKey | state=ready | buttons=Set Up a Backup Key…,Show Recovery Code…,Done | default=Done | enabled=yes | closable=yes | fits=yes | gap=20"
defaults write "$BID" FKPasskeyReady -bool false
mkdir -p "$W/set1" && cp "$W/$NAME" "$W/set1/"
ups=$(events "sheet-anchor up"); sheets=$(events "test-sheet up"); shown=$(events "progress-window shown"); chooses=$(shows choose)
"$PS" "$LOCK_SVC" "$W/set1/$NAME" --expect-none "$W/set1/$NAME.filekey" --wait 5 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5; up=$?
first=$(swin)
post_and_wait menu "menu option=1"; setup_menu=$(menu_line 0)
spress Cancel; pressed=$?
wait "$P1"; rc=$?
wait_for 'all_freed' 3
after=$(swin)
closed_soon; quiet=$?
check '[ $up = 0 ] && [ "$first" = "$CHOOSE" ] && [ "$setup_menu" = "Show Passkey Setup|-|Working…|Stop|-|$IDLE" ] && [ $pressed = 0 ] && [ $rc = 0 ] && [ "${after%% | title=*}" = "visible=no" ] && [ "$(latest "setup-window closed by=")" = cancel ] && [ "$(events "sheet-anchor up")" = $ups ] && [ "$(events "test-sheet up")" = $sheets ] && [ "$(events "progress-window shown")" = $shown ] && [ $quiet = 0 ] && ! ready_set' \
  "the first lock on a Mac opens the setup window before any passkey sheet (the menu leads with Show Passkey Setup); Cancel closes it, writes nothing and reports nothing" \
  "up=$up first=$first menu=$setup_menu pressed=$pressed rc=$rc after=$after quiet=$quiet"
mkdir -p "$W/set1b" && cp "$W/$NAME" "$W/set1b/"
chooses=$(shows choose)
"$PS" "$LOCK_SVC" "$W/set1b/$NAME" --expect-none "$W/set1b/$NAME.filekey" --wait 4 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5; up=$?
post_and_wait setup-close "test-setup-close closed="; closed=$(latest "test-setup-close closed=")
wait "$P1"; rc=$?
wait_for 'all_freed' 3
check '[ $up = 0 ] && [ "$closed" = yes ] && [ $rc = 0 ] && [ "$(latest "setup-window closed by=")" = close ] && ! ready_set' \
  "closing the setup window is Cancel: nothing is written"
# Create Passkey: the save sheet (held a moment, to look at the window while it's up), then the new passkey's own
# sheet for the lock, both from the setup window (no window of their own), then how it went.
mkdir -p "$W/set2" && cp "$W/$NAME" "$W/set2/"
defaults write "$BID" FKTestCreateDelayMs -int 1500
ups=$(events "sheet-anchor up"); sheets=$(events "test-sheet up"); news=$(events "key via=test-hook only=new"); saved=$(events "passkey-saved via=test-hook prf=yes")
chooses=$(shows choose); readies=$(shows ready); n=$(events "setup-window shown state=")
# The stand-in app (no Dock icon) is in front as the request arrives, so it's the app that should have the
# keyboard again once the recovery code's window below is closed.
began=$SECONDS
cover
wait_for 'front_is "$COVER_BID"' 5; covered=$?
"$PS" "$LOCK_SVC" "$W/set2/$NAME" --expect "$W/set2/$NAME.filekey" --wait 20 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5
spress "Create Passkey"; pressed=$?
wait_for '[ "$(events "test-sheet up")" -gt $sheets ]' 3
saving=$(swin)
wait_for '[ "$(shows ready)" -gt $readies ]' 10; done_up=$?
ready=$(swin "$NAME.filekey"); locked_head=$(swin "Encrypted with your new passkey")
wait "$P1"; rc=$?
wait_for 'all_freed' 3
order=$(grep -o "event setup-window shown state=[a-z]*" "$W/events.log" | tail -n +$((n + 1)) | sed 's/.*state=//' | tr '\n' ' ')
anchors=$(events "sheet-anchor up"); stands=$(events "test-sheet up")
defaults delete "$BID" FKTestCreateDelayMs
check '[ $pressed = 0 ] && [ "$saving" = "visible=yes | title=Set Up FileKey | state=saving | buttons=Use Existing Passkey,Cancel,Create Passkey | default=Create Passkey | enabled=no | closable=no | fits=yes | gap=20 | name=locked" ] && [ $done_up = 0 ] && [ "$order" = "choose saving using locking ready " ] && [ "$ready" = "$READY | mentions=yes" ] && [ "$locked_head" = "$READY | mentions=yes" ] && [ $rc = 0 ] && [ $anchors = $ups ] && [ $stands = $((sheets + 2)) ] && [ "$(events "passkey-saved via=test-hook prf=yes")" = $((saved + 1)) ] && [ "$(events "key via=test-hook only=new")" = $((news + 1)) ] && ready_set' \
  "Create Passkey: the save sheet, then the new passkey's own sheet locks the file (${order% }), both from the setup window, which then says it's locked (its headline says so) and where the locked copy is" \
  "pressed=$pressed saving=$saving done_up=$done_up ready=$ready locked_head=$locked_head rc=$rc anchors=$((anchors - ups)) stands=$((stands - sheets))"
# The test build's key for one passkey is the fixed test key mixed with that passkey's ID (see new_key), so the
# file shows whose key locked it.
newid=$(latest "passkey-saved via=test-hook prf=yes id="); newkey=$(new_key "$newid")
mkdir -p "$W/set2/new" "$W/set2/old" && cp "$W/set2/$NAME.filekey" "$W/set2/new/" && cp "$W/set2/$NAME.filekey" "$W/set2/old/"
"$MAC/build-test/fkcli" unlock "$newkey" "$W/set2/new/$NAME.filekey" > /dev/null 2>&1; onew=$?
oold=$("$MAC/build-test/fkcli" unlock "$TESTKEY" "$W/set2/old/$NAME.filekey" 2>&1)
check '[[ "$newid" =~ ^[0-9a-f]{32}$ ]] && [ $onew = 0 ] && cmp -s "$W/set2/new/$NAME" "$W/$NAME" && [ "$(sed -n "s/^error \([a-z_]*\).*/\1/p" <<< "$oold")" = auth_failed ] && [ ! -e "$W/set2/old/$NAME" ]' \
  "...with the new passkey's own key: the locked copy opens with that key and not with the usual one"
# Show Recovery Code… there: the setup window goes, and the code's sheet offers just the new passkey.
shows_r=$(events "recovery-show via=test-hook only=new"); wins=$(events "recovery-window shown")
spress "Show Recovery Code…"; pressed=$?
wait_for '[ "$(events "recovery-window shown")" -gt $wins ]' 5; opened=$?
gate=$(rwin)
backs=$(events "front handed-back ok=yes")
post_with recovery-press "Cancel" "test-recovery-press pressed="
wait_for '[ "$(events "front handed-back ok=yes")" -gt $backs ]' 2; handed=$?
wait_for 'front_is "$COVER_BID"' 3; returned=$?
check '[ $pressed = 0 ] && [ $opened = 0 ] && [ "$(latest "setup-window closed by=")" = recovery ] && [ "$(events "recovery-show via=test-hook only=new")" = $((shows_r + 1)) ] && [ "${gate%% | words=*}" = "visible=yes | title=Recovery Code | state=gate" ]' \
  "...and Show Recovery Code… there closes it and shows the new passkey's recovery code (its sheet offers just that passkey), behind the usual warning"
# Closing that window is the end of it all: the app that was in front when the lock came gets the keyboard back,
# so FileKey doesn't stay the active app with no window. A click in another app meanwhile takes the keyboard
# there instead; then FileKey not keeping it is all that can be checked.
BACK_OK='[ $covered = 0 ] && [ $handed = 0 ] && [ $returned = 0 ]'
used=no; [ "$(idle_s)" -lt $((SECONDS - began)) ] && used=yes
check '[ "$(latest "recovery-window closed by=")" = cancel ] && { eval "$BACK_OK" || { [ $used = yes ] && ! in_front; }; }' \
  "...and closing the recovery code's window gives the keyboard back to the app that was in front when the lock came" \
  "covered=$covered handed=$handed returned=$returned used=$used front=$(front_app)"
if [ $used = yes ] && ! eval "$BACK_OK"; then skip "the Mac was in use, so only FileKey not keeping the keyboard was checked"; fi
mkdir -p "$W/set3" && cp "$W/$NAME" "$W/set3/"
setups=$(events "setup-window shown"); ups=$(events "sheet-anchor up")
"$PS" "$LOCK_SVC" "$W/set3/$NAME" --expect "$W/set3/$NAME.filekey" > /dev/null; rc=$?
wait_for 'all_freed' 3
check '[ $rc = 0 ] && [ "$(events "setup-window shown")" = $setups ] && [ "$(events "sheet-anchor up")" = $((ups + 1)) ]' \
  "once FileKey has a passkey, a lock goes straight to its sheet: no setup window"
# No passkey on this Mac any more (they were all deleted, say). With FKPasskeyReady set, a lock first looks for one
# on this Mac alone; FKTestQuickLook "none" makes that look find none, with no sheet. Then the setup window opens,
# as for a first lock, rather than Apple's sheet with nothing on it to pick.
defaults write "$BID" FKTestQuickLook none
defaults delete "$BID" FKPasskeyElsewhere > /dev/null 2>&1
mkdir -p "$W/ql1" && cp "$W/$NAME" "$W/ql1/"
chooses=$(shows choose); sheets=$(events "test-sheet up"); nones=$(events "quick-look none")
"$PS" "$LOCK_SVC" "$W/ql1/$NAME" --expect-none "$W/ql1/$NAME.filekey" --wait 5 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5; up=$?
first=$(swin)
stands=$(( $(events "test-sheet up") - sheets ))
spress Cancel; pressed=$?
wait "$P1"; rc=$?
wait_for 'all_freed' 3
closed_soon; quiet=$?
check '[ $up = 0 ] && [ "$first" = "$CHOOSE" ] && [ $stands = 0 ] && [ "$(events "quick-look none")" = $((nones + 1)) ] && [ $pressed = 0 ] && [ $rc = 0 ] && [ "$(latest "setup-window closed by=")" = cancel ] && [ $quiet = 0 ] && ready_set' \
  "with no passkey on this Mac, a lock opens the setup window instead of an empty passkey sheet (no sheet comes down before it); Cancel writes nothing and reports nothing" \
  "up=$up first=$first stands=$stands pressed=$pressed rc=$rc quiet=$quiet"
# Create Passkey there: saved, then the new passkey's own sheet locks the file, as on a first lock.
mkdir -p "$W/ql2" && cp "$W/$NAME" "$W/ql2/"
chooses=$(shows choose); readies=$(shows ready); news=$(events "key via=test-hook only=new")
"$PS" "$LOCK_SVC" "$W/ql2/$NAME" --expect "$W/ql2/$NAME.filekey" --wait 15 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5
spress "Create Passkey"; pressed=$?
wait_for '[ "$(shows ready)" -gt $readies ]' 10; done_up=$?
spress Done
wait "$P1"; rc=$?
wait_for 'all_freed' 3
noted=$(defaults read "$BID" FKPasskeyElsewhere 2> /dev/null)
check '[ $pressed = 0 ] && [ $done_up = 0 ] && [ $rc = 0 ] && [ "$(events "key via=test-hook only=new")" = $((news + 1)) ] && [ "$(latest "setup-window closed by=")" = done ] && [ -z "$noted" ]' \
  "...Create Passkey there saves one and locks with it, as on a first lock" \
  "pressed=$pressed done_up=$done_up rc=$rc noted=$noted"
# Use Existing Passkey there: the usual sheet locks the file. FileKey then notes that its passkey answers from
# somewhere the look can't reach, so later locks go straight to the usual sheet, with no look and no setup window.
mkdir -p "$W/ql3" "$W/ql3b" && cp "$W/$NAME" "$W/ql3/" && cp "$W/$NAME" "$W/ql3b/"
chooses=$(shows choose); plain=$(plain_keys)
"$PS" "$LOCK_SVC" "$W/ql3/$NAME" --expect "$W/ql3/$NAME.filekey" --wait 15 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5
spress "Use Existing Passkey"; pressed=$?
wait "$P1"; rc=$?
wait_for 'all_freed' 3
noted=$(defaults read "$BID" FKPasskeyElsewhere 2> /dev/null)
setups=$(events "setup-window shown"); nones=$(events "quick-look none"); ups=$(events "sheet-anchor up")
"$PS" "$LOCK_SVC" "$W/ql3b/$NAME" --expect "$W/ql3b/$NAME.filekey" > /dev/null; rc2=$?
wait_for 'all_freed' 3
check '[ $pressed = 0 ] && [ $rc = 0 ] && [ "$(plain_keys)" = $((plain + 2)) ] && [ "$(latest "setup-window closed by=")" = key ] && [ "$noted" = 1 ] && [ $rc2 = 0 ] && [ "$(events "setup-window shown")" = $setups ] && [ "$(events "quick-look none")" = $nones ] && [ "$(events "sheet-anchor up")" = $((ups + 1)) ]' \
  "...Use Existing Passkey there locks with the usual sheet, and later locks go straight to that sheet: no look first, no setup window" \
  "pressed=$pressed rc=$rc noted=$noted rc2=$rc2"
# An unlock never looks first, nor opens the setup window: only the passkey that locked a file opens it, wherever
# that passkey is.
defaults delete "$BID" FKPasskeyElsewhere
mkdir -p "$W/ql4" && cp "$W/set3/$NAME.filekey" "$W/ql4/"
setups=$(events "setup-window shown"); nones=$(events "quick-look none")
"$PS" "$UNLOCK_SVC" "$W/ql4/$NAME.filekey" --expect "$W/ql4/$NAME" > /dev/null; rc=$?
wait_for 'all_freed' 3
check '[ $rc = 0 ] && cmp -s "$W/ql4/$NAME" "$W/$NAME" && [ "$(events "setup-window shown")" = $setups ] && [ "$(events "quick-look none")" = $nones ]' \
  "...an unlock never looks first nor opens the setup window: it goes to the usual sheet" "rc=$rc"
# A file request answered from a security key (FKTestKeyVia says the test key did) keeps that note too.
defaults write "$BID" FKTestKeyVia -string "security key"
mkdir -p "$W/ql5" "$W/ql5b" && cp "$W/set3/$NAME.filekey" "$W/ql5/" && cp "$W/$NAME" "$W/ql5b/"
"$PS" "$UNLOCK_SVC" "$W/ql5/$NAME.filekey" --expect "$W/ql5/$NAME" > /dev/null; rc=$?
wait_for 'all_freed' 3
defaults delete "$BID" FKTestKeyVia
noted=$(defaults read "$BID" FKPasskeyElsewhere 2> /dev/null)
setups=$(events "setup-window shown"); nones=$(events "quick-look none")
"$PS" "$LOCK_SVC" "$W/ql5b/$NAME" --expect "$W/ql5b/$NAME.filekey" > /dev/null; rc2=$?
wait_for 'all_freed' 3
check '[ $rc = 0 ] && [ "$noted" = 1 ] && [ $rc2 = 0 ] && [ "$(events "setup-window shown")" = $setups ] && [ "$(events "quick-look none")" = $nones ]' \
  "...and once a passkey has answered a file request from a security key, locks go straight to the usual sheet too" \
  "rc=$rc noted=$noted rc2=$rc2"
# A stop that crosses the look's finding none (macOS's answer comes just as the stop does): the stop wins, and the
# setup window doesn't open. FKTestKeyHold holds that answer until key-release, after the stop.
defaults delete "$BID" FKPasskeyElsewhere
defaults write "$BID" FKTestKeyHold -bool true
mkdir -p "$W/ql6" && cp "$W/$NAME" "$W/ql6/"
setups=$(events "setup-window shown"); held=$(events "test-look held"); nones=$(events "quick-look none")
"$PS" "$LOCK_SVC" "$W/ql6/$NAME" --expect-none "$W/ql6/$NAME.filekey" --wait 6 > /dev/null &
P1=$!
wait_for '[ "$(events "test-look held")" -gt $held ]' 5; up=$?
post_and_wait stop "stop by=test"
post_and_wait key-release "test-key-released"
wait "$P1"; rc=$?
wait_for 'all_freed' 3
defaults delete "$BID" FKTestKeyHold
sleep 0.5
after=$(swin)
check '[ $up = 0 ] && [ $rc = 0 ] && [ "$(events "setup-window shown")" = $setups ] && [ "$(events "quick-look none")" = $nones ] && [ "${after%% | title=*}" = "visible=no" ]' \
  "...a stop that crosses the look's finding none wins: the setup window doesn't open" \
  "up=$up rc=$rc after=$after"
# A no on the look's sheet ends that lock as any no does (nothing written, nothing reported), and the next lock gets
# the usual sheet, which offers a phone and a security key too; the one after looks first again.
defaults delete "$BID" FKTestQuickLook
defaults write "$BID" FKTestKeyDecline -bool true
mkdir -p "$W/ql7" "$W/ql7b" "$W/ql7c" && cp "$W/$NAME" "$W/ql7/" && cp "$W/$NAME" "$W/ql7b/" && cp "$W/$NAME" "$W/ql7c/"
looks=$(events "key-look$"); nos=$(events "key-look said-no")
"$PS" "$LOCK_SVC" "$W/ql7/$NAME" --expect-none "$W/ql7/$NAME.filekey" --wait 4 > /dev/null; rc=$?
defaults delete "$BID" FKTestKeyDecline
wait_for 'all_freed' 3
closed_soon; quiet=$?
looked=$(( $(events "key-look$") - looks ))
"$PS" "$LOCK_SVC" "$W/ql7b/$NAME" --expect "$W/ql7b/$NAME.filekey" > /dev/null; rc2=$?
wait_for 'all_freed' 3
looked2=$(( $(events "key-look$") - looks ))
"$PS" "$LOCK_SVC" "$W/ql7c/$NAME" --expect "$W/ql7c/$NAME.filekey" > /dev/null; rc3=$?
wait_for 'all_freed' 3
looked3=$(( $(events "key-look$") - looks ))
noted=$(defaults read "$BID" FKPasskeyElsewhere 2> /dev/null)
check '[ $rc = 0 ] && [ $quiet = 0 ] && [ "$(events "key-look said-no")" = $((nos + 1)) ] && [ $looked = 1 ] && [ $rc2 = 0 ] && [ $looked2 = 1 ] && [ $rc3 = 0 ] && [ $looked3 = 2 ] && [ -z "$noted" ]' \
  "...a no on the look's sheet writes and reports nothing, and the next lock gets the usual sheet (a phone or a security key too); the one after looks first again" \
  "rc=$rc quiet=$quiet looked=$looked rc2=$rc2 looked2=$looked2 rc3=$rc3 looked3=$looked3 noted=$noted"
# Where the person's own passkey answers from is noted whatever it was asked for: Show Recovery Code… answered from
# a phone (FKTestKeyVia) keeps the note too.
defaults write "$BID" FKTestKeyVia -string "phone or tablet (QR)"
post_and_wait recovery-show "recovery-window shown"; opened=$?
post_with recovery-press "Cancel" "test-recovery-press pressed="
defaults delete "$BID" FKTestKeyVia
wait_for 'all_freed' 3
noted=$(defaults read "$BID" FKPasskeyElsewhere 2> /dev/null)
check '[ $opened = 0 ] && [ "$noted" = 1 ]' \
  "...and so does Show Recovery Code… answered from a phone: where the person's own passkey answers from counts whatever it was asked for" \
  "opened=$opened noted=$noted"
defaults delete "$BID" FKPasskeyElsewhere
# Cancel on the save sheet, then a passkey saved where it can't make FileKey's key, then Try Again.
defaults write "$BID" FKPasskeyReady -bool false
defaults delete "$BID" FKPasskeyNumber > /dev/null 2>&1
defaults write "$BID" FKTestCreateResult cancel
mkdir -p "$W/set4" && cp "$W/$NAME" "$W/set4/"
chooses=$(shows choose); faileds=$(shows failed); readies=$(shows ready); fails=$(events "passkey-create-failed no_prf")
began=$SECONDS
cover
wait_for 'front_is "$COVER_BID"' 5; covered=$?
"$PS" "$LOCK_SVC" "$W/set4/$NAME" --expect "$W/set4/$NAME.filekey" --wait 20 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5
spress "Create Passkey"
wait_for '[ "$(shows choose)" -ge $((chooses + 2)) ]' 5; back=$?
defaults write "$BID" FKTestCreateResult no-prf
spress "Create Passkey"
wait_for '[ "$(shows failed)" -gt $faileds ]' 5; failed=$?
failing=$(swin)
retry_name=$(sname)
unready=no; ready_set || unready=yes
defaults delete "$BID" FKTestCreateResult
spress "Try Again"
wait_for '[ "$(shows ready)" -gt $readies ]' 10; done_up=$?
backs=$(events "front handed-back ok=yes")
spress Done; pressed=$?
wait_for '[ "$(events "front handed-back ok=yes")" -gt $backs ]' 2; handed=$?
wait_for 'front_is "$COVER_BID"' 3; returned=$?
wait "$P1"; rc=$?
wait_for 'all_freed' 3
check '[ $back = 0 ] && [ $failed = 0 ] && [ "$failing" = "visible=yes | title=Set Up FileKey | state=failed | buttons=Use Existing Passkey,Cancel,Try Again | default=Try Again | enabled=yes | closable=yes | fits=yes | gap=20 | name=editable" ] && [ "$retry_name" = "typed=no value=[FileKey 2]" ] && [ "$(events "passkey-create-failed no_prf")" = $((fails + 1)) ] && [ $unready = yes ] && [ $done_up = 0 ] && [ $pressed = 0 ] && [ $rc = 0 ] && [ "$(latest "setup-window closed by=")" = done ] && ready_set' \
  "Cancel on the save sheet comes back to the first screen; a passkey saved where it can't make FileKey's key isn't used (the window says why, with Try Again, and the name box moves on to FileKey 2); Try Again saves one and locks with it, and Done closes the window" \
  "back=$back failed=$failed failing=$failing retry_name=$retry_name unready=$unready done_up=$done_up rc=$rc"
BACK_OK='[ $covered = 0 ] && [ $handed = 0 ] && [ $returned = 0 ]'
used=no; [ "$(idle_s)" -lt $((SECONDS - began)) ] && used=yes
check '{ eval "$BACK_OK" || { [ $used = yes ] && ! in_front; }; }' \
  "...and Done gives the keyboard back to the app that was in front when the lock came" \
  "covered=$covered handed=$handed returned=$returned used=$used front=$(front_app)"
if [ $used = yes ] && ! eval "$BACK_OK"; then skip "the Mac was in use, so only FileKey not keeping the keyboard was checked"; fi
# Use Existing Passkey: the usual sheet (every passkey), from the setup window. Cancel on it comes back first.
defaults write "$BID" FKPasskeyReady -bool false
defaults write "$BID" FKTestKeyDecline -bool true
mkdir -p "$W/set5" && cp "$W/$NAME" "$W/set5/"
chooses=$(shows choose); existings=$(shows existing); readies=$(shows ready); ups=$(events "sheet-anchor up"); plain=$(plain_keys)
"$PS" "$LOCK_SVC" "$W/set5/$NAME" --expect "$W/set5/$NAME.filekey" --wait 20 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5
spress "Use Existing Passkey"
wait_for '[ "$(shows choose)" -ge $((chooses + 2)) ]' 5; back=$?
defaults delete "$BID" FKTestKeyDecline
spress "Use Existing Passkey"; pressed=$?
wait "$P1"; rc=$?
wait_for 'all_freed' 3
check '[ $back = 0 ] && [ $pressed = 0 ] && [ $rc = 0 ] && [ "$(shows existing)" = $((existings + 2)) ] && [ "$(plain_keys)" = $((plain + 1)) ] && [ "$(events "sheet-anchor up")" = $ups ] && [ "$(latest "setup-window closed by=")" = key ] && [ "$(shows ready)" = $readies ] && ready_set' \
  "Use Existing Passkey: the usual passkey sheet, from the setup window (Cancel on it comes back to the first screen); its key locks the file and the window goes"
# No time limit while the window waits for a press; each sheet has the usual one.
defaults write "$BID" FKPasskeyReady -bool false
defaults write "$BID" FKTestKeyTimeoutMs -int 800
defaults write "$BID" FKTestCreateDelayMs -int 4000
mkdir -p "$W/set6" && cp "$W/$NAME" "$W/set6/"
chooses=$(shows choose); timeouts=$(events "key-timeout")
"$PS" "$LOCK_SVC" "$W/set6/$NAME" --expect-none "$W/set6/$NAME.filekey" --wait 6 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5
sleep 1.5
waited=$(swin)
early=$(( $(events "key-timeout") - timeouts ))
spress "Create Passkey"
wait_for '[ "$(events "key-timeout")" -gt $timeouts ]' 3; timed=$?
wait "$P1"; rc=$?
wait_for 'all_freed' 3
defaults delete "$BID" FKTestKeyTimeoutMs; defaults delete "$BID" FKTestCreateDelayMs
wait_for 'holds_report' 3; told=$?
ok_report
check '[ "$waited" = "$CHOOSE" ] && [ $early = 0 ] && [ $timed = 0 ] && [ $rc = 0 ] && [ "$(latest "setup-window closed by=")" = failed ] && [ $told = 0 ] && ! ready_set' \
  "no time limit while the setup window waits for a press; the save sheet has the usual one, and running out ends the request: nothing is written, and the progress window says so" \
  "waited=$waited early=$early timed=$timed rc=$rc told=$told"
# A passkey made, then Cancel on its sheet for the lock: the window says the passkey is ready but the file wasn't
# locked.
defaults write "$BID" FKPasskeyReady -bool false
mkdir -p "$W/set7" && cp "$W/$NAME" "$W/set7/"
chooses=$(shows choose); readies=$(shows ready)
"$PS" "$LOCK_SVC" "$W/set7/$NAME" --expect-none "$W/set7/$NAME.filekey" --wait 5 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5
defaults write "$BID" FKTestKeyDecline -bool true
spress "Create Passkey"
wait_for '[ "$(shows ready)" -gt $readies ]' 5; up=$?
told=$(swin "$NAME")
spress Done; pressed=$?
wait "$P1"; rc=$?
defaults delete "$BID" FKTestKeyDecline
wait_for 'all_freed' 3
closed_soon; quiet=$?
check '[ $up = 0 ] && [ "$told" = "$READY | mentions=yes" ] && [ $pressed = 0 ] && [ $rc = 0 ] && ready_set && [ $quiet = 0 ]' \
  "a passkey made, then Cancel on its sheet for the lock: nothing is written, and the setup window says the passkey is ready but the file wasn't encrypted (nothing for the progress window)"
# ...and one whose sheet for the lock goes unanswered: the same screen, saying why.
defaults write "$BID" FKPasskeyReady -bool false
defaults write "$BID" FKTestKeyTimeoutMs -int 1500
defaults write "$BID" FKTestKeyDelayMs -int 4000
mkdir -p "$W/set7t" && cp "$W/$NAME" "$W/set7t/"
chooses=$(shows choose); readies=$(shows ready)
"$PS" "$LOCK_SVC" "$W/set7t/$NAME" --expect-none "$W/set7t/$NAME.filekey" --wait 8 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5
spress "Create Passkey"
wait_for '[ "$(shows ready)" -gt $readies ]' 6; up=$?
told=$(swin "but “$NAME” wasn't encrypted because the passkey prompt closed after 1.5 seconds with no answer.")
spress Done; pressed=$?
wait "$P1"; rc=$?
defaults delete "$BID" FKTestKeyTimeoutMs; defaults delete "$BID" FKTestKeyDelayMs
wait_for 'all_freed' 3
closed_soon; quiet=$?
check '[ $up = 0 ] && [ "$told" = "$READY | mentions=yes" ] && [ $pressed = 0 ] && [ $rc = 0 ] && [ $quiet = 0 ]' \
  "...and one whose sheet for the lock goes unanswered: the same screen, saying the passkey prompt closed with no answer (nothing for the progress window)" \
  "up=$up told=$told rc=$rc quiet=$quiet"
# Only some of a first lock's items locked (one changed while it was being locked): the window says how many and
# says nothing about deleting originals, since one that didn't lock may be the only copy of what's in it.
defaults write "$BID" FKPasskeyReady -bool false
mkdir -p "$W/set10" && head -c 2000000 /dev/urandom > "$W/set10/$NAME.bin" && cp "$W/$NAME" "$W/set10/"
defaults write "$BID" FKTestSlowMs -int 40
chooses=$(shows choose); lockings=$(shows locking); readies=$(shows ready); changed=$(events "failed mode=lock source_changed")
"$PS" "$LOCK_SVC" "$W/set10/$NAME.bin" "$W/set10/$NAME" --expect "$W/set10/$NAME.filekey" --expect-none "$W/set10/$NAME.bin.filekey" --wait 8 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5
spress "Create Passkey"
wait_for '[ "$(shows locking)" -gt $lockings ]' 10; locking=$?
# 2 MB at 64 KiB every 40 ms takes over a second: change it while that's under way.
sleep 0.4
printf 'more\n' >> "$W/set10/$NAME.bin"
wait_for '[ "$(shows ready)" -gt $readies ]' 10; done_up=$?
count=$(swin "1 of 2 items"); advice=$(swin "delete"); all_set=$(swin "Encrypted with your new passkey")
spress Done; pressed=$?
wait "$P1"; rc=$?
wait_for 'all_freed' 3
defaults delete "$BID" FKTestSlowMs
wait_for 'holds_report' 3; told=$?
ok_report
check '[ $locking = 0 ] && [ $done_up = 0 ] && [ "$count" = "$READY | mentions=yes" ] && [ "$advice" = "$READY | mentions=no" ] && [ "$all_set" = "$READY | mentions=no" ] && [ "$(events "failed mode=lock source_changed")" = $((changed + 1)) ] && [ $pressed = 0 ] && [ $rc = 0 ] && [ $told = 0 ] && ready_set' \
  "a first lock where only some items lock (one changed while it was being locked): the setup window says how many and nothing about deleting originals, and the progress window says why the other didn't" \
  "locking=$locking done_up=$done_up count=$count advice=$advice all_set=$all_set pressed=$pressed rc=$rc told=$told"
# A screen lock while the window waits: it names the file, so it closes, and the request ends.
defaults write "$BID" FKPasskeyReady -bool false
mkdir -p "$W/set8" && cp "$W/$NAME" "$W/set8/"
chooses=$(shows choose); locks=$(events "stop by=test-screen jobs=0 waiting=1")
"$PS" "$LOCK_SVC" "$W/set8/$NAME" --expect-none "$W/set8/$NAME.filekey" --wait 4 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5
post_and_wait screen-locked "cleared by=test-screen"
wait "$P1"; rc=$?
wait_for 'all_freed' 3
after=$(swin)
wait_for 'holds_report' 3; told=$?
ok_report
check '[ $rc = 0 ] && [ "$(latest "setup-window closed by=")" = test-screen ] && [ "${after%% | title=*}" = "visible=no" ] && [ "$(events "stop by=test-screen jobs=0 waiting=1")" = $((locks + 1)) ] && [ $told = 0 ] && ! ready_set' \
  "a screen lock closes the setup window and ends its request: nothing is written, and the progress window says what the lock stopped"
# A screen lock once the passkey is made and the lock itself is under way: that goes on, but the window goes all the same,
# so the progress window says what its last screen would have about losing the passkey.
LOSE="If you lose your new passkey, you'll need a backup key or its recovery code to open your files. Both are under Recovery in the FileKey menu."
defaults write "$BID" FKPasskeyReady -bool false
mkdir -p "$W/set11" && head -c 8000000 /dev/urandom > "$W/set11/$NAME.bin"
defaults write "$BID" FKTestSlowMs -int 40
before=$(events "request mode=lock"); chooses=$(shows choose); lockings=$(shows locking); readies=$(shows ready)
goes=$(events "stop by=test-screen jobs=0 waiting=0 going-on=1")
"$PS" "$LOCK_SVC" "$W/set11/$NAME.bin" --expect "$W/set11/$NAME.bin.filekey" --wait 30 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5
spress "Create Passkey"
wait_for 'started lock $before' 10; going=$?
post_and_wait screen-locked "cleared by=test-screen"
wait_for '[[ "$(swin)" == "visible=no"* ]]' 3; gone=$?
wait "$P1"; rc=$?
wait_for 'all_freed' 5; freed=$?
defaults delete "$BID" FKTestSlowMs
wait_for 'holds_report' 3; told=$?
said=$(both_have "$LOSE"); named="$(report_has "$NAME") $(logs_have "$NAME")"
ok_report
check '[ $going = 0 ] && [ "$(shows locking)" = $((lockings + 1)) ] && [ "$(latest "setup-window closed by=")" = test-screen ] && [ $gone = 0 ] && [ "$(events "stop by=test-screen jobs=0 waiting=0 going-on=1")" = $((goes + 1)) ] && [ $rc = 0 ] && [ $freed = 0 ] && [ "$(shows ready)" = $readies ] && [ $told = 0 ] && [ "$said" = yes ] && [ "$named" = "no no" ]' \
  "...and a screen lock during the first lock itself closes the window while the lock goes on, and the progress window says what losing the new passkey means and where the backup key and the recovery code are, naming no file" \
  "going=$going gone=$gone rc=$rc freed=$freed told=$told said=$said named=$named"
# The same for sleep with the last screen up, nothing pressed there yet. FileKey keeps the keyboard, with that to say.
defaults write "$BID" FKPasskeyReady -bool false
mkdir -p "$W/set12" && cp "$W/$NAME" "$W/set12/"
chooses=$(shows choose); readies=$(shows ready); sleeps=$(events "stop by=test-sleep jobs=0 waiting=0")
"$PS" "$LOCK_SVC" "$W/set12/$NAME" --expect "$W/set12/$NAME.filekey" --wait 10 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5
spress "Create Passkey"
wait_for '[ "$(shows ready)" -gt $readies ]' 10; up=$?
wait "$P1"; rc=$?
backs=$(events "front handed-back")
post_and_wait sleep "stop by=test-sleep"
wait_for '[[ "$(swin)" == "visible=no"* ]]' 3; gone=$?
wait_for 'holds_report' 3; told=$?
gave=$(( $(events "front handed-back") - backs ))
said=$(both_have "$LOSE")
ok_report
check '[ $up = 0 ] && [ $rc = 0 ] && [ "$(latest "setup-window closed by=")" = test-sleep ] && [ $gone = 0 ] && [ "$(events "stop by=test-sleep jobs=0 waiting=0")" = $((sleeps + 1)) ] && [ $told = 0 ] && [ $gave = 0 ] && [ "$said" = yes ]' \
  "...and so does sleep with the window's last screen up, FileKey keeping the keyboard until that's been seen" \
  "up=$up rc=$rc gone=$gone told=$told gave=$gave said=$said"
# And a passkey saved just as the screen locks, with the window still on its save (the stand-in answers after the stop,
# as Apple's sheet can while FileKey lets go of a security key): it's made, so that's said then.
defaults write "$BID" FKPasskeyReady -bool false
mkdir -p "$W/set13" && cp "$W/$NAME" "$W/set13/"
defaults write "$BID" FKTestCreateResult late
defaults write "$BID" FKTestKeyHold -bool true
chooses=$(shows choose); savings=$(shows saving); saves=$(events "passkey-saved via=test-hook prf=yes")
"$PS" "$LOCK_SVC" "$W/set13/$NAME" --expect-none "$W/set13/$NAME.filekey" --wait 6 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5
spress "Create Passkey"
wait_for '[ "$(shows saving)" -gt $savings ]' 5; up=$?
post_and_wait screen-locked "cleared by=test-screen"
early=$(report_has "$LOSE")
post_and_wait key-release "test-key-released"
wait_for '[ "$(events "passkey-saved via=test-hook prf=yes")" -gt $saves ]' 5; made=$?
defaults delete "$BID" FKTestKeyHold; defaults delete "$BID" FKTestCreateResult
wait "$P1"; rc=$?
wait_for 'all_freed' 3
wait_for '[ "$(report_count)" = 2 ]' 3; told=$?
said=$(both_have "The screen locked, so FileKey stopped 1 job waiting for your passkey." "$LOSE")
ok_report
check '[ $up = 0 ] && [ "$early" = no ] && [ $made = 0 ] && [ $rc = 0 ] && ready_set && [ $told = 0 ] && [ "$said" = yes ]' \
  "...and a passkey saved just as the screen locks, with the window still on its save: nothing is encrypted, and the progress window says what losing it means then too" \
  "up=$up early=$early made=$made rc=$rc told=$told said=$said"
# The same from Create Passkey… in the menu: there is a new passkey, so nothing says that creating one stopped.
defaults write "$BID" FKPasskeyReady -bool false
defaults write "$BID" FKTestCreateResult late
defaults write "$BID" FKTestKeyHold -bool true
offers=$(shows offer); savings=$(shows saving); saves=$(events "passkey-saved via=test-hook prf=yes"); fails=$(events "setup-failed cancelled")
post_with menu-pick "Create Passkey…" "test-menu-pick found="
wait_for '[ "$(shows offer)" -gt $offers ]' 5
spress "Create Passkey"
wait_for '[ "$(shows saving)" -gt $savings ]' 5; up=$?
post_and_wait screen-locked "cleared by=test-screen"
post_and_wait key-release "test-key-released"
wait_for '[ "$(events "setup-failed cancelled")" -gt $fails ]' 5; ended=$?
made=$(( $(events "passkey-saved via=test-hook prf=yes") - saves ))
defaults delete "$BID" FKTestKeyHold; defaults delete "$BID" FKTestCreateResult
wait_for '[ "$(report_count)" = 1 ]' 3; told=$?
said=$(both_have "$LOSE"); stopped=$(logs_have "creating a passkey stopped")
ok_report
check '[ $up = 0 ] && [ $ended = 0 ] && [ $made = 1 ] && ready_set && [ $told = 0 ] && [ "$said" = yes ] && [ "$stopped" = no ]' \
  "...and one saved from Create Passkey… in the menu just as the screen locks: the progress window says what losing it means, not that creating one stopped" \
  "up=$up ended=$ended made=$made told=$told said=$said stopped=$stopped"
# An unlock on a Mac with no passkey set up yet goes straight to the usual sheet, never the setup window: only the
# passkey that locked a file opens it. That passkey answering counts as one set up, so the first lock after it
# doesn't open the setup window either.
defaults write "$BID" FKPasskeyReady -bool false
mkdir -p "$W/set9/u" && cp "$W/$NAME.filekey" "$W/set9/u/" && cp "$W/$NAME" "$W/set9/"
chooses=$(shows choose); readies=$(events "passkey-ready")
"$PS" "$UNLOCK_SVC" "$W/set9/u/$NAME.filekey" --expect "$W/set9/u/$NAME" > /dev/null; rc=$?
wait_for 'all_freed' 3
unlocked=$(cmp -s "$W/set9/u/$NAME" "$W/$NAME" && echo yes); after_unlock=$(shows choose); ready_set; ready=$?
"$PS" "$LOCK_SVC" "$W/set9/$NAME" --expect "$W/set9/$NAME.filekey" > /dev/null; rc2=$?
wait_for 'all_freed' 3
check '[ $rc = 0 ] && [ "$unlocked" = yes ] && [ "$after_unlock" = $chooses ] && [ $ready = 0 ] && [ "$(events "passkey-ready")" = $((readies + 1)) ] && [ $rc2 = 0 ] && [ "$(shows choose)" = $chooses ]' \
  "an unlock on a Mac with no passkey set up yet goes straight to the usual sheet, with no setup window, and its passkey then counts as set up (the next lock doesn't open the window either)" \
  "rc=$rc unlocked=$unlocked chooses=$chooses after_unlock=$after_unlock ready=$ready rc2=$rc2"
# Create Passkey… in the menu.
defaults write "$BID" FKPasskeyReady -bool true
anothers=$(shows another)
post_with menu-pick "Create Passkey…" "test-menu-pick found="
wait_for '[ "$(shows another)" -gt $anothers ]' 5; up=$?
another=$(swin)
spress Cancel
wait_for '[ "$(latest "setup-window closed by=")" = cancel ]' 3; gone=$?
defaults write "$BID" FKPasskeyReady -bool false
offers=$(shows offer); readies=$(shows ready); keys=$(events "key via="); saved=$(events "passkey-saved via=test-hook prf=yes")
post_with menu-pick "Create Passkey…" "test-menu-pick found="
wait_for '[ "$(shows offer)" -gt $offers ]' 5; offered=$?
offer=$(swin)
spress "Create Passkey"
wait_for '[ "$(shows ready)" -gt $readies ]' 5; made=$?
made_window=$(swin)
spress Done; pressed=$?
wait_for '[ "$(latest "setup-window closed by=")" = done ]' 3; closed=$?
MENU_BUTTONS="buttons=Cancel,Create Passkey | default=Create Passkey | enabled=yes | closable=yes | fits=yes | gap=20 | name=editable"
check '[ $up = 0 ] && [ "$another" = "visible=yes | title=Create Passkey | state=another | $MENU_BUTTONS" ] && [ $gone = 0 ] && [ $offered = 0 ] && [ "$offer" = "visible=yes | title=Create Passkey | state=offer | $MENU_BUTTONS" ] && [ $made = 0 ] && [ "$made_window" = "visible=yes | title=Create Passkey | state=ready | buttons=Show Recovery Code…,Done | default=Done | enabled=yes | closable=yes | fits=yes | gap=20" ] && [ "$(events "key via=")" = $keys ] && [ "$(events "passkey-saved via=test-hook prf=yes")" = $((saved + 1)) ] && [ $pressed = 0 ] && [ $closed = 0 ] && ready_set' \
  "Create Passkey… in the menu: with a passkey already, it asks whether another is wanted (Cancel closes it); without one, it offers one, saves it from the save sheet alone (nothing is locked), says it's ready, and Done closes it" \
  "up=$up another=$another gone=$gone offer=$offer made=$made made_window=$made_window"
# The name box on Create Passkey…'s screens: each new setup starts it with the usual name (plain FileKey for the
# first passkey FileKey has, then FileKey 2, FileKey 3 and so on), without the keyboard, so Return and Escape still go
# to the buttons. What's typed stays on one line of at most 40 characters, and the box keeps the keyboard while it's
# cut short. The new passkey gets what the box says, without spaces at the ends, and an emptied box means the usual
# name.
MADE="visible=yes | title=Create Passkey | state=ready | buttons=Show Recovery Code…,Done | default=Done | enabled=yes | closable=yes | fits=yes | gap=20 | mentions=yes"
defaults write "$BID" FKPasskeyReady -bool false
defaults delete "$BID" FKPasskeyNumber > /dev/null 2>&1
offers=$(shows offer); readies=$(shows ready); saved=$(events "passkey-saved via=test-hook prf=yes")
post_with menu-pick "Create Passkey…" "test-menu-pick found="
wait_for '[ "$(shows offer)" -gt $offers ]' 5; offered=$?
start=$(sname)
long=$(sname $'Line one\nline two is here and it goes on and on past forty')
still=$(swin)
named=$(sname "  Work laptop  ")
spress "Create Passkey"
wait_for '[ "$(shows ready)" -gt $readies ]' 5; made=$?
called=$(swin "It's called “Work laptop”.")
spress Done
wait_for '[ "$(latest "setup-window closed by=")" = done ]' 3; closed=$?
anothers=$(shows another); readies=$(shows ready)
post_with menu-pick "Create Passkey…" "test-menu-pick found="
wait_for '[ "$(shows another)" -gt $anothers ]' 5; up=$?
again=$(sname)
post_and_wait setup-name-clear "test-setup-name"; cleared=$(latest "test-setup-name ")
spress "Create Passkey"
wait_for '[ "$(shows ready)" -gt $readies ]' 5; remade=$?
usual=$(swin "It's called “FileKey 2”.")
spress Done
wait_for '[ "$(latest "setup-window closed by=")" = done ]' 3; reclosed=$?
# The number is kept in FileKey's settings, so the setup after that offers FileKey 3 (Cancel, nothing saved).
number=$(defaults read "$BID" FKPasskeyNumber 2> /dev/null || echo unset)
anothers=$(shows another)
post_with menu-pick "Create Passkey…" "test-menu-pick found="
wait_for '[ "$(shows another)" -gt $anothers ]' 5; third_up=$?
third=$(sname)
spress Cancel
wait_for '[ "$(latest "setup-window closed by=")" = cancel ]' 3; third_gone=$?
check '[ $offered = 0 ] && [ "$start" = "typed=no value=[FileKey]" ] && [ "$long" = "typed=yes value=[Line one line two is here and it goes on]" ] && [ "$still" = "visible=yes | title=Create Passkey | state=offer | $MENU_BUTTONS,typing" ] && [ "$named" = "typed=yes value=[  Work laptop  ]" ] && [ $made = 0 ] && [ "$called" = "$MADE" ] && [ $closed = 0 ] && [ $up = 0 ] && [ "$again" = "typed=no value=[FileKey 2]" ] && [ "$cleared" = "typed=yes value=[]" ] && [ $remade = 0 ] && [ "$usual" = "$MADE" ] && [ $reclosed = 0 ] && [ "$(events "passkey-saved via=test-hook prf=yes")" = $((saved + 2)) ] && [ "$number" = 2 ] && [ $third_up = 0 ] && [ "$third" = "typed=no value=[FileKey 3]" ] && [ $third_gone = 0 ]' \
  "the name box: each setup starts it with the usual name (FileKey for the first passkey, FileKey 2 for the next, then FileKey 3), without the keyboard; typing keeps it on one line of at most 40 characters and keeps the keyboard; the passkey gets the name without spaces at the ends, and an emptied box gives the usual name" \
  "offered=$offered start=$start long=$long still=$still named=$named made=$made called=$called closed=$closed up=$up again=$again cleared=$cleared remade=$remade usual=$usual reclosed=$reclosed number=$number third_up=$third_up third=$third third_gone=$third_gone"
# A name of the person's own stays through a save FileKey can't use (no key from it), and that save still takes its
# number: Try Again saves under the same name, and the number goes on from both saves (FileKey 3, then 4).
faileds=$(shows failed); readies=$(shows ready); anothers=$(shows another)
post_with menu-pick "Create Passkey…" "test-menu-pick found="
wait_for '[ "$(shows another)" -gt $anothers ]' 5; own_up=$?
sname "Spare" > /dev/null
defaults write "$BID" FKTestCreateResult no-prf
spress "Create Passkey"
wait_for '[ "$(shows failed)" -gt $faileds ]' 5; own_failed=$?
own_kept=$(sname)
defaults delete "$BID" FKTestCreateResult
spress "Try Again"
wait_for '[ "$(shows ready)" -gt $readies ]' 5; own_made=$?
own_called=$(swin "It's called “Spare”.")
spress Done
wait_for '[ "$(latest "setup-window closed by=")" = done ]' 3; own_closed=$?
own_number=$(defaults read "$BID" FKPasskeyNumber 2> /dev/null || echo unset)
check '[ $own_up = 0 ] && [ $own_failed = 0 ] && [ "$own_kept" = "typed=no value=[Spare]" ] && [ $own_made = 0 ] && [ "$own_called" = "$MADE" ] && [ $own_closed = 0 ] && [ "$own_number" = 4 ]' \
  "...a name of the person's own stays through a save FileKey can't use, and that save still takes its number, so the next suggestion goes on from both" \
  "own_up=$own_up own_failed=$own_failed own_kept=$own_kept own_made=$own_made own_called=$own_called own_closed=$own_closed own_number=$own_number"
# Show Recovery Code… for a passkey just made, while the recovery code's window is open for another passkey (here,
# from the menu): that window goes first, and the new passkey's own sheet and code follow, so no one keeps one
# passkey's code for another's.
defaults write "$BID" FKPasskeyReady -bool true
post_and_wait recovery-show "recovery-window shown"; first=$?
others=$(events "recovery-window closed by=another"); wins=$(events "recovery-window shown"); news=$(events "recovery-show via=test-hook only=new")
anothers=$(shows another); readies=$(shows ready)
post_with menu-pick "Create Passkey…" "test-menu-pick found="
wait_for '[ "$(shows another)" -gt $anothers ]' 5
spress "Create Passkey"
wait_for '[ "$(shows ready)" -gt $readies ]' 5; made=$?
spress "Show Recovery Code…"; pressed=$?
wait_for '[ "$(events "recovery-window shown")" -gt $wins ]' 5; opened=$?
gate=$(rwin)
NJ=$("$MAC/build-test/fkcli" recovery-of "$(new_key "$(latest "passkey-saved via=test-hook prf=yes id=")")")
nsha=$(printf '%s' "$(plutil -extract bip39 raw -o - - <<< "$NJ")" | shasum -a 256 | cut -c1-16)
ndisplay=$(plutil -extract display raw -o - - <<< "$NJ")
post_with recovery-press "Show Recovery Code" "test-recovery-press pressed=yes"
words=$(rwin)
post_with recovery-press "Done" "recovery-window closed by="
check '[ $first = 0 ] && [ $made = 0 ] && [ $pressed = 0 ] && [ $opened = 0 ] && [ "$(events "recovery-window closed by=another")" = $((others + 1)) ] && [ "$(events "recovery-show via=test-hook only=new")" = $((news + 1)) ] && [ "${gate%% | words=*}" = "visible=yes | title=Recovery Code | state=gate" ] && [ ${#nsha} = 16 ] && [ "$nsha" != "$RSHA" ] && [[ "$words" == *"| sha=$nsha | code=$ndisplay | "* ]]' \
  "Show Recovery Code… for a passkey just made, while the recovery code's window is open for another: that window goes first, then the new passkey's own sheet and its own code (not the usual passkey's)" \
  "first=$first made=$made pressed=$pressed opened=$opened gate=$gate"
# ...and while a Show Recovery Code… from the menu still waits for its passkey (held at its sheet): the new
# passkey's code isn't asked for behind it, since that one may show another passkey's; the progress window says
# to close that window and ask again from the menu.
anothers=$(shows another); readies=$(shows ready); refusals=$(events "recovery-show-refused busy"); wins=$(events "recovery-window shown")
post_with menu-pick "Create Passkey…" "test-menu-pick found="
wait_for '[ "$(shows another)" -gt $anothers ]' 5
spress "Create Passkey"
wait_for '[ "$(shows ready)" -gt $readies ]' 5; made=$?
defaults write "$BID" FKTestKeyHold -bool true
sheets=$(events "test-sheet up")
"$PS" --post-now "$BID.recovery-show" > /dev/null
wait_for '[ "$(events "test-sheet up")" -gt $sheets ]' 5; held=$?
spress "Show Recovery Code…"; pressed=$?
wait_for '[ "$(events "recovery-show-refused busy")" -gt $refusals ]' 3; refused=$?
post_and_wait key-release "test-key-released"
defaults delete "$BID" FKTestKeyHold
wait_for '[ "$(events "recovery-window shown")" -gt $wins ]' 5; shown=$?
post_with recovery-press "Cancel" "recovery-window closed by="
wait_for 'holds_report' 3; told=$?
ok_report
check '[ $made = 0 ] && [ $held = 0 ] && [ $pressed = 0 ] && [ $refused = 0 ] && [ $shown = 0 ] && [ $told = 0 ] && [ "$(latest "setup-window closed by=")" = recovery ]' \
  "...but not while a Show Recovery Code… from the menu still waits for its passkey: the new passkey's code isn't asked for behind it, and the progress window says to close the other's window and ask again" \
  "made=$made held=$held pressed=$pressed refused=$refused shown=$shown told=$told"
defaults write "$BID" FKPasskeyReady -bool true
wait_for 'all_freed' 3
# Create Passkey… picked twice while another request has the passkey (a Show Recovery Code… held at its sheet):
# the first pick waits its turn, the second does nothing more, and one setup window comes once that request is done.
anothers=$(shows another); waits=$(events "setup already-waiting"); wins=$(events "recovery-window shown")
defaults write "$BID" FKTestKeyHold -bool true
sheets=$(events "test-sheet up")
"$PS" --post-now "$BID.recovery-show" > /dev/null
wait_for '[ "$(events "test-sheet up")" -gt $sheets ]' 5; held=$?
post_with menu-pick "Create Passkey…" "test-menu-pick found="
post_with menu-pick "Create Passkey…" "test-menu-pick found="
wait_for '[ "$(events "setup already-waiting")" -gt $waits ]' 3; turned=$?
early=$(shows another)
# Off before the release: the stand-in reads it once at the start of each sheet, and the new passkey's own comes next.
defaults delete "$BID" FKTestKeyHold
post_and_wait key-release "test-key-released"
wait_for '[ "$(events "recovery-window shown")" -gt $wins ]' 5; shown=$?
post_with recovery-press "Cancel" "recovery-window closed by="
wait_for '[ "$(shows another)" -gt $anothers ]' 5; up=$?
spress Cancel
wait_for '[ "$(latest "setup-window closed by=")" = cancel ]' 3; gone=$?
sleep 1.5
check '[ $held = 0 ] && [ $turned = 0 ] && [ "$early" = $anothers ] && [ $shown = 0 ] && [ $up = 0 ] && [ $gone = 0 ] && [ "$(shows another)" = $((anothers + 1)) ] && [ "$(events "setup already-waiting")" = $((waits + 1)) ]' \
  "Create Passkey… picked twice while another request has the passkey: it waits its turn, the second pick adds nothing, and one setup window comes after that request (Cancel closes it, and no other follows)" \
  "held=$held turned=$turned early=$early anothers=$anothers shown=$shown up=$up gone=$gone now=$(shows another) waits=$waits/$(events "setup already-waiting")"
wait_for 'all_freed' 3

echo "== Set Up a Backup Key… and recovery files"
# Recovery > Set Up a Backup Key…: a folder, then the passkey to back up (the test key; with a file given, as after a
# first lock, it must open it: FKTestBackupFile stands in), then a new backup key (FKTestBackupPRFHex, a test key of its
# own), whose fresh answer must open the recovery file, read back, before the file is named. FKTestBackupFolder answers
# the folder chooser. Then the
# recovery file, decrypted with the backup key, shows the main passkey's code in the recovery code window, writes
# nothing, and Decrypt Files with This Code… decrypts with it.
bwin() { post_and_wait backup-window "backup-window-shows" && latest "backup-window-shows "; }
bpress() { post_with backup-press "$1" "test-backup-press pressed=" && [ "$(latest "test-backup-press pressed=")" = yes ]; }
bshows() { events "backup-window shown state=$1"; }
rpress() { post_with recovery-press "$1" "test-recovery-press pressed=" && [ "$(latest "test-recovery-press pressed=")" = yes ]; }
BACKUPKEY=$(printf '33%.0s' {1..32})
RFNAME="FileKey recovery code.txt.filekey"
BKDONE="visible=yes | title=Set Up a Backup Key | state=done | buttons=Show in Finder,Done | default=Done | enabled=yes | closable=yes | fits=yes | gap=20"
defaults write "$BID" FKPasskeyReady -bool true
mkdir -p "$W/bk/out" && cp "$W/$NAME" "$W/bk/"
"$PS" "$LOCK_SVC" "$W/bk/$NAME" --expect "$W/bk/$NAME.filekey" > /dev/null
wait_for 'all_freed' 3
defaults write "$BID" FKTestBackupFolder "$W/bk/out"
defaults write "$BID" FKTestBackupPRFHex "$BACKUPKEY"
# The windows before each sheet answer themselves (FKTestBackupStepsAuto), but in the check of them below.
defaults write "$BID" FKTestBackupStepsAuto -bool true
# Its touches since $1 (a count of them): each one's screen and whether its sheet offered any passkey or just one.
btouches() { grep -o "event backup-touch via=test-hook for=[a-z]* offered=[a-z]*" "$W/events.log" | tail -n +$(($1 + 1)) | sed 's/.*for=//; s/ offered=/:/' | tr '\n' ' '; }
intros=$(bshows intro); dones=$(bshows done); t0=$(events "backup-touch via=")
post_with menu-pick "Set Up a Backup Key…" "test-menu-pick found="
wait_for '[ "$(bshows intro)" -gt $intros ]' 5; up=$?
intro=$(bwin)
post_and_wait menu "menu option=0"; bk_menu=$(menu_line 0)
bpress Continue; pressed=$?
wait_for '[ "$(bshows done)" -gt $dones ]' 10; done_up=$?
done_window=$(bwin)
touches=$(btouches $t0); saved_key=$(latest "backup-saved-key ")
bpress Done
wait_for '[ "$(latest "backup-window closed by=")" = done ]' 3; closed=$?
check '[ $up = 0 ] && [ "$intro" = "visible=yes | title=Set Up a Backup Key | state=intro | buttons=Cancel,Continue | default=Continue | enabled=yes | closable=yes | fits=yes | gap=30 | rows=2 | symbols=2" ] && [ $pressed = 0 ] && [ $done_up = 0 ] && [ "$touches" = "main:any check:one " ] && [ "$saved_key" = "via=test-hook prf=yes key-at-save=yes" ] && [ "$done_window" = "$BKDONE" ] && [ $closed = 0 ] && only_in "$W/bk/out" "$RFNAME" && all_freed' \
  "Set Up a Backup Key… (Recovery) says what it does, asks for the passkey, saves a new backup key (its key from the save) and asks for it once more on a sheet that offers just it, and saves FileKey recovery code.txt.filekey in the folder chosen, and nothing else; Done closes it" \
  "up=$up intro=$intro pressed=$pressed done_up=$done_up touches=$touches saved=$saved_key done=$done_window closed=$closed out=$(ls -A "$W/bk/out" | tr '\n' '|')"
check '[ "$bk_menu" = "Working…|Stop|-|$IDLE" ]' \
  "...while it's underway the menu offers Stop (its windows can wait on a disk with nothing to press)" "menu=$bk_menu"
# Each passkey sheet has a window of its own first, saying what it's for, and the backup key gets its name there: the
# passkey to back up (Continue), the backup key (its name, then Create Backup Key) and its check (Continue).
defaults delete "$BID" FKTestBackupStepsAuto
rm -rf "$W/bk/out9" && mkdir -p "$W/bk/out9"
defaults write "$BID" FKTestBackupFolder "$W/bk/out9"
intros=$(bshows intro); ma=$(bshows main-ask); nm=$(bshows name); ca=$(bshows check-ask); dones=$(bshows done)
post_with menu-pick "Set Up a Backup Key…" "test-menu-pick found="
wait_for '[ "$(bshows intro)" -gt $intros ]' 5
bpress Continue
wait_for '[ "$(bshows main-ask)" -gt $ma ]' 5; s1=$?
main_ask=$(bwin)
bpress Continue
wait_for '[ "$(bshows name)" -gt $nm ]' 5; s2=$?
name_win=$(bwin)
post_with backup-name "Work YubiKey" "test-backup-name typed="; named=$(latest "test-backup-name ")
bpress "Create Backup Key"
wait_for '[ "$(bshows check-ask)" -gt $ca ]' 5; s3=$?
bpress Continue
wait_for '[ "$(bshows done)" -gt $dones ]' 10; s4=$?
bpress Done
wait_for '[ "$(latest "backup-window closed by=")" = done ]' 3; closed=$?
saved_as=$(logs_have "Set Up a Backup Key: saved “Work YubiKey”")
defaults write "$BID" FKTestBackupStepsAuto -bool true
defaults write "$BID" FKTestBackupFolder "$W/bk/out"
check '[ $s1 = 0 ] && [ $s2 = 0 ] && [ $s3 = 0 ] && [ $s4 = 0 ] && [ $closed = 0 ] && [[ "$main_ask" == "visible=yes | title=Set Up a Backup Key | state=main-ask | buttons=Cancel,Continue | default=Continue"* ]] && [[ "$name_win" == "visible=yes | title=Set Up a Backup Key | state=name | buttons=Use Existing Passkey,Cancel,Create Backup Key | default=Create Backup Key"*"name=editable"* ]] && [ "$named" = "typed=yes value=[Work YubiKey]" ] && [ "$saved_as" = yes ] && only_in "$W/bk/out9" "$RFNAME" && all_freed' \
  "each passkey sheet of Set Up a Backup Key… has a window of its own first, saying what it's for: the passkey to back up, then the backup key with a name box (the name it's saved under), then its check" \
  "s=$s1$s2$s3$s4 closed=$closed main_ask=$main_ask name=$name_win named=$named saved=$saved_as"
# A second one never replaces the first: it takes the next free name. This one has a file given, as after a first
# lock, which the passkey opens.
defaults write "$BID" FKTestBackupFile "$W/bk/$NAME.filekey"
# As on a Mac where FileKey hasn't seen a passkey yet: the one backed up is one it has now.
defaults write "$BID" FKPasskeyReady -bool false
dones=$(bshows done); intros=$(bshows intro)
post_with menu-pick "Set Up a Backup Key…" "test-menu-pick found="
wait_for '[ "$(bshows intro)" -gt $intros ]' 5
first_sum=$(shasum -a 256 "$W/bk/out/$RFNAME" | cut -c1-64)
bpress Continue
wait_for '[ "$(bshows done)" -gt $dones ]' 10; second=$?
bpress Done
wait_for '[ "$(latest "backup-window closed by=")" = done ]' 3
defaults delete "$BID" FKTestBackupFile
check '[ $second = 0 ] && only_in "$W/bk/out" "$RFNAME" "FileKey recovery code (2).txt.filekey" && [ "$(shasum -a 256 "$W/bk/out/$RFNAME" | cut -c1-64)" = "$first_sum" ]' \
  "...a second recovery file in the same folder takes the next free name and leaves the first exactly as it was (this one with a file given, as after a first lock)"
check 'ready_set' \
  "...and the passkey backed up counts as set up, so the next lock doesn't open the setup window"
defaults write "$BID" FKPasskeyReady -bool true

# Decrypting the recovery file with the backup key (the test key set to the backup key's for it): the main passkey's
# code, in the recovery code window from the file, and nothing written.
defaults write "$BID" FKTestPRFHex "$BACKUPKEY"
froms=$(events "recovery-window shown from=file")
"$PS" "$UNLOCK_SVC" "$W/bk/out/$RFNAME" --expect-none "$W/bk/out/FileKey recovery code.txt" --wait 4 > /dev/null; rc=$?
wait_for '[ "$(events "recovery-window shown from=file")" -gt $froms ]' 5; shown=$?
defaults write "$BID" FKTestPRFHex "$TESTKEY"
wait_for 'all_freed' 3
gate=$(rwin)
check '[ $rc = 0 ] && [ $shown = 0 ] && [ "$gate" = "visible=yes | title=Recovery Code | state=gate | words=0 | sha=none | code=$RDISPLAY | buttons=Cancel,Show Recovery Code,Decrypt Files with This Code… | fits=yes | gap=20 | ax=0 | from=file" ] && only_in "$W/bk/out" "$RFNAME" "FileKey recovery code (2).txt.filekey"' \
  "decrypting a recovery file with the backup key shows the code it holds (the main passkey's, by its passkey code) behind the usual warning, with Decrypt Files with This Code…, and writes nothing" \
  "rc=$rc shown=$shown gate=$gate"
rpress "Show Recovery Code"
words=$(rwin)
check '[[ "$words" == "visible=yes | title=Recovery Code | state=words | words=24 | sha=$RSHA | code=$RDISPLAY | buttons=Copy,Decrypt Files with This Code…,Done | "* ]]' \
  "...Show Recovery Code shows the main passkey's 24 words" "words=$words"
# Decrypt Files with This Code…: a chooser, then the files, once the code is checked against them.
mkdir -p "$W/bk/u" && cp "$W/bk/$NAME.filekey" "$W/bk/u/"
viafile=$(events "key via=recovery-file")
rpress "Decrypt Files with This Code…"
wait_for '[ "$(latest "chooser mode=")" = with-code ]' 5; chose=$?
post_with choose-answer "$W/bk/u/$NAME.filekey" "test-choose-answer open="
wait_for '[ -f "$W/bk/u/$NAME" ]' 5; decrypted=$?
wait_for 'all_freed' 3
check '[ $chose = 0 ] && [ $decrypted = 0 ] && cmp -s "$W/bk/u/$NAME" "$W/$NAME" && [ "$(events "key via=recovery-file")" = $((viafile + 1)) ] && all_freed' \
  "...Decrypt Files with This Code… decrypts files the main passkey encrypted with that code, once it's checked against them, with no passkey sheet" \
  "chose=$chose decrypted=$decrypted"
# Stopped by a screen lock while its files are still being checked (held there): the code's window goes, nothing is
# written, and the stop counts the request, so the progress window says so.
rm -rf "$W/bk/u2" && mkdir -p "$W/bk/u2" && cp "$W/bk/$NAME.filekey" "$W/bk/u2/"
defaults write "$BID" FKTestCheckHold -bool true
helds=$(events "test-check-held"); drops=$(events "recovered-key-dropped"); stops=$(events "stop by=test-screen jobs=0 waiting=0 checking=1")
choosers=$(events "chooser mode=with-code")
rpress "Decrypt Files with This Code…"
wait_for '[ "$(events "chooser mode=with-code")" -gt $choosers ]' 5; chose=$?
post_with choose-answer "$W/bk/u2/$NAME.filekey" "test-choose-answer open="
wait_for '[ "$(events "test-check-held")" -gt $helds ]' 5; held=$?
post_and_wait screen-locked "cleared by=test-screen"
defaults delete "$BID" FKTestCheckHold
wait_for '[ "$(events "recovered-key-dropped")" -gt $drops ]' 3; dropped=$?
wait_for 'holds_report' 3; told=$?
said=$(both_have "The screen locked, so FileKey stopped 1 job in progress.")
ok_report
check '[ $chose = 0 ] && [ $held = 0 ] && [ "$(latest "recovery-window closed by=")" = test-screen ] && [ "$(events "stop by=test-screen jobs=0 waiting=0 checking=1")" = $((stops + 1)) ] && [ $dropped = 0 ] && [ $told = 0 ] && [ "$said" = yes ] && only_in "$W/bk/u2" "$NAME.filekey"' \
  "...a screen lock while Decrypt Files with This Code… is still checking its files stops it: the code goes with its window, nothing is written, and the progress window and the Logs window say a job was stopped" \
  "chose=$chose held=$held dropped=$dropped told=$told said=$said"
# Opened again, for its window's own Done.
defaults write "$BID" FKTestPRFHex "$BACKUPKEY"
froms=$(events "recovery-window shown from=file")
"$PS" "$UNLOCK_SVC" "$W/bk/out/$RFNAME" --expect-none "$W/bk/out/FileKey recovery code.txt" --wait 4 > /dev/null
wait_for '[ "$(events "recovery-window shown from=file")" -gt $froms ]' 5
defaults write "$BID" FKTestPRFHex "$TESTKEY"
wait_for 'all_freed' 3
rpress "Show Recovery Code"
drops=$(events "recovered-key-dropped")
rpress Done
wait_for '[ "$(events "recovered-key-dropped")" -gt $drops ]' 3; dropped=$?
check '[ $dropped = 0 ] && [ "$(latest "recovery-window closed by=")" = done ]' \
  "...closing the window lets go of the code"

# Recovery > Decrypt with Backup Key…: the files, then the recovery file (the second chooser starts where the last
# one was saved), then the usual sheet for the backup key (its test key, FKTestBackupPRFHex). The code in the recovery
# file decrypts them; nothing else is written. bkdecrypt <folder>: runs it on a copy of the locked file there.
bkdecrypt() {
  local rf; rf=$(events "chooser mode=recovery-file")
  rm -rf "$1" && mkdir -p "$1" && cp "$W/bk/$NAME.filekey" "$1/"
  post_with menu-pick "Decrypt with Backup Key…" "test-menu-pick found=" || return 1
  wait_for '[ "$(latest "chooser mode=")" = backup ]' 5 || return 1
  post_with choose-answer "$1/$NAME.filekey" "test-choose-answer open=" || return 1
  wait_for '[ "$(events "chooser mode=recovery-file")" -gt $rf ]' 5 || return 1
  post_with choose-answer "$W/bk/out/$RFNAME" "test-choose-answer open=" || return 1
}
vias=$(events "key via=backup-key"); kf=$(events "key-failed backup_wrong_key"); itself=$(events "backup-key opens=itself")
bkdecrypt "$W/bk/d1"; asked=$?
wait_for '[ -f "$W/bk/d1/$NAME" ]' 5; decrypted=$?
wait_for 'all_freed' 3
check '[ $asked = 0 ] && [ $decrypted = 0 ] && cmp -s "$W/bk/d1/$NAME" "$W/$NAME" && [ "$(events "key via=backup-key")" = $((vias + 1)) ] && only_in "$W/bk/d1" "$NAME.filekey" "$NAME" && [ "$(defaults read "$BID" FKRecoveryFolder 2> /dev/null)" = "$W/bk/out" ] && all_freed' \
  "Decrypt with Backup Key… (Recovery) asks for the files, then the recovery file (starting where the last was saved), then the backup key, and decrypts them with the code in that file, writing nothing else" \
  "asked=$asked decrypted=$decrypted out=$(ls -A "$W/bk/d1" | tr '\n' '|')"
OTHERKEY=$(printf '55%.0s' {1..32})
defaults write "$BID" FKTestBackupPRFHex "$OTHERKEY"
bkdecrypt "$W/bk/d2"; asked=$?
wait_for '[ "$(events "key-failed backup_wrong_key")" -gt $kf ]' 5; refused=$?
wait_for 'all_freed' 3
said=$(report_has "that passkey doesn't open")
check '[ $asked = 0 ] && [ $refused = 0 ] && [ "$said" = yes ] && only_in "$W/bk/d2" "$NAME.filekey" && all_freed' \
  "...a passkey that opens neither the files nor the recovery file is refused, saying to use the backup key, and nothing is written" \
  "asked=$asked refused=$refused said=$said"
defaults write "$BID" FKTestBackupPRFHex "$TESTKEY"
bkdecrypt "$W/bk/d3"; asked=$?
wait_for '[ -f "$W/bk/d3/$NAME" ]' 5; decrypted=$?
wait_for 'all_freed' 3
check '[ $asked = 0 ] && [ $decrypted = 0 ] && cmp -s "$W/bk/d3/$NAME" "$W/$NAME" && [ "$(events "backup-key opens=itself")" = $((itself + 1)) ] && all_freed' \
  "...and the main passkey, picked there after all, decrypts them itself" "asked=$asked decrypted=$decrypted"
defaults write "$BID" FKTestBackupPRFHex "$BACKUPKEY"
# No recovery file chosen (the chooser answered with nothing, as Cancel gives): no request, no passkey sheet.
rf=$(events "chooser mode=recovery-file"); reqs=$(events "request mode=unlock origin=menu count=1 key=backup")
rm -rf "$W/bk/d4" && mkdir -p "$W/bk/d4" && cp "$W/bk/$NAME.filekey" "$W/bk/d4/"
post_with menu-pick "Decrypt with Backup Key…" "test-menu-pick found="
wait_for '[ "$(latest "chooser mode=")" = backup ]' 5
post_with choose-answer "$W/bk/d4/$NAME.filekey" "test-choose-answer open="
wait_for '[ "$(events "chooser mode=recovery-file")" -gt $rf ]' 5; second=$?
post_with choose-answer "" "test-choose-answer open="
wait_for '[ "$(latest "chooser-closed mode=")" = recovery-file ]' 3; closed=$?
sleep 0.5
check '[ $second = 0 ] && [ $closed = 0 ] && [ "$(events "request mode=unlock origin=menu count=1 key=backup")" = $reqs ] && only_in "$W/bk/d4" "$NAME.filekey" && all_freed' \
  "...and with no recovery file chosen there's no request and no passkey sheet" "second=$second closed=$closed"

# Refusals: each stops at its own screen (Cancel and Try Again, Try Again the default), and Cancel saves nothing.
brefused() { # brefused <state> <defaults key> <value> [<other button>]
  local st=$1 n i w t ok=0
  defaults write "$BID" "$2" "$3"
  rm -rf "$W/bk/out2" && mkdir -p "$W/bk/out2"
  defaults write "$BID" FKTestBackupFolder "$W/bk/out2"
  n=$(bshows "$st"); i=$(bshows intro); t=$(events "backup-touch via=")
  post_with menu-pick "Set Up a Backup Key…" "test-menu-pick found=" || ok=1
  wait_for '[ "$(bshows intro)" -gt $i ]' 5 || ok=1
  bpress Continue || ok=1
  wait_for '[ "$(bshows "$st")" -gt $n ]' 10 || ok=1
  w=$(bwin)
  bpress Cancel || ok=1
  wait_for '[ "$(latest "backup-window closed by=")" = cancel ]' 3 || ok=1
  defaults delete "$BID" "$2" 2> /dev/null
  defaults write "$BID" FKTestBackupFolder "$W/bk/out"
  BKSEEN=$w
  BKTOUCHES=$(( $(events "backup-touch via=") - t ))
  [ $ok = 0 ] && [ "$w" = "visible=yes | title=Set Up a Backup Key | state=$st | buttons=Cancel,${4:-Try Again} | default=${4:-Try Again} | enabled=yes | closable=yes | fits=yes | gap=20" ] && [ -z "$(ls -A "$W/bk/out2")" ] && all_freed
}
# Each runs first and its result is checked after, so the line printed with a failure is that case's own.
BKSEEN=""; BKTOUCHES=""
brefused same FKTestBackupPRFHex "$TESTKEY"; r=$?
check '[ $r = 0 ]' "the same passkey twice is refused as a backup key" "$BKSEEN"
defaults write "$BID" FKTestBackupPRFHex "$BACKUPKEY"
brefused main-wrong FKTestBackupFile "$W/bk/out/$RFNAME"; r=$?
check '[ $r = 0 ]' "a passkey that doesn't open the file given (after a first lock) is refused as the one to back up" "$BKSEEN"
# The passkey to back up is never a backup key FileKey made (FKTestKeyIDHex: the test key answers as that one).
# Answering from a phone, it isn't noted as where the person's own passkey is.
BKID=$(printf '%s' "$BACKUPKEY" | xxd -r -p | shasum -a 256 | cut -c1-32)
defaults write "$BID" FKTestKeyVia -string "phone or tablet (QR)"
brefused main-is-backup FKTestKeyIDHex "$BKID"; r=$?
defaults delete "$BID" FKTestKeyVia
noted=$(defaults read "$BID" FKPasskeyElsewhere 2> /dev/null)
check '[ $r = 0 ] && [ -z "$noted" ] && [[ "$(defaults read "$BID" FKBackupKeyIDs 2> /dev/null)" == *"$BKID"* ]]' \
  "the passkey to back up is never a backup key FileKey made: one answering as such is refused, and where it answered from isn't noted as the person's own passkey" "$BKSEEN noted=$noted"
# A backup key's save that answers with the very passkey being backed up is refused, and its ID isn't remembered as a
# backup key's (it would turn the person's own passkey away next time).
SAMEKEY=$(printf '66%.0s' {1..32}); SAMEID=$(printf '%s' "$SAMEKEY" | xxd -r -p | shasum -a 256 | cut -c1-32)
defaults write "$BID" FKTestBackupPRFHex "$SAMEKEY"
brefused inconsistent FKTestKeyIDHex "$SAMEID"; r=$?
defaults write "$BID" FKTestBackupPRFHex "$BACKUPKEY"
check '[ $r = 0 ] && [[ "$(defaults read "$BID" FKBackupKeyIDs 2> /dev/null)" != *"$SAMEID"* ]]' \
  "a backup key's save that answers as the passkey being backed up is refused, and isn't remembered as a backup key" "$BKSEEN"
# A security key is taken as the backup key (FileKey asks it itself, over USB), and its check asks that security key
# alone. The backup key answering from a security key says nothing about where the person's own passkey is: no
# FKPasskeyElsewhere note from it.
defaults write "$BID" FKTestBackupVia -string "security key"
rm -rf "$W/bk/out7" && mkdir -p "$W/bk/out7"
defaults write "$BID" FKTestBackupFolder "$W/bk/out7"
intros=$(bshows intro); dones=$(bshows done); t0=$(events "backup-touch via=")
post_with menu-pick "Set Up a Backup Key…" "test-menu-pick found="
wait_for '[ "$(bshows intro)" -gt $intros ]' 5
bpress Continue
wait_for '[ "$(bshows done)" -gt $dones ]' 10; done_up=$?
touches=$(btouches $t0)
bpress Done
wait_for '[ "$(latest "backup-window closed by=")" = done ]' 3; closed=$?
defaults write "$BID" FKTestBackupFolder "$W/bk/out"
noted=$(defaults read "$BID" FKPasskeyElsewhere 2> /dev/null)
check '[ $done_up = 0 ] && [ "$touches" = "main:any check:key " ] && [ $closed = 0 ] && only_in "$W/bk/out7" "$RFNAME" && all_freed && [ -z "$noted" ]' \
  "a security key is taken as the backup key, its check asks that security key alone, and it says nothing of where the person's own passkey is" \
  "done_up=$done_up touches=$touches closed=$closed noted=$noted"
# ...and one whose save gives no key (some only give it at a sign-in) gets it from a sheet for that security key alone.
rm -rf "$W/bk/out8" && mkdir -p "$W/bk/out8"
defaults write "$BID" FKTestBackupFolder "$W/bk/out8"
defaults write "$BID" FKTestBackupCreateResult no-key-at-save
intros=$(bshows intro); dones=$(bshows done); t0=$(events "backup-touch via=")
post_with menu-pick "Set Up a Backup Key…" "test-menu-pick found="
wait_for '[ "$(bshows intro)" -gt $intros ]' 5
bpress Continue
wait_for '[ "$(bshows done)" -gt $dones ]' 10; done_up=$?
touches=$(btouches $t0)
bpress Done
wait_for '[ "$(latest "backup-window closed by=")" = done ]' 3; closed=$?
defaults delete "$BID" FKTestBackupCreateResult; defaults delete "$BID" FKTestBackupVia
defaults write "$BID" FKTestBackupFolder "$W/bk/out"
check '[ $done_up = 0 ] && [ "$touches" = "main:any spare:key check:key " ] && [ $closed = 0 ] && only_in "$W/bk/out8" "$RFNAME" && all_freed' \
  "...and a security key whose save gives no key gets it from a sheet for that security key alone, then the check" \
  "done_up=$done_up touches=$touches closed=$closed"
CHECKKEY=$(printf '44%.0s' {1..32})
brefused answered-differently FKTestBackupCheckPRFHex "$CHECKKEY"; r=$?
check '[ $r = 0 ]' "a backup key that answers differently the second time is refused, and the recovery file isn't saved" "$BKSEEN"
# A passkey already there (Use Existing Passkey) that's then refused, and the setup cancelled, isn't remembered as a
# backup key: it may be one someone encrypts with.
EXISTKEY=$(printf '77%.0s' {1..32}); EXISTID=$(printf '%s' "$EXISTKEY" | xxd -r -p | shasum -a 256 | cut -c1-32)
defaults write "$BID" FKTestBackupUseExisting -bool true
defaults write "$BID" FKTestBackupPRFHex "$EXISTKEY"
brefused answered-differently FKTestBackupCheckPRFHex "$CHECKKEY"; r=$?
defaults delete "$BID" FKTestBackupUseExisting
defaults write "$BID" FKTestBackupPRFHex "$BACKUPKEY"
check '[ $r = 0 ] && [[ "$(defaults read "$BID" FKBackupKeyIDs 2> /dev/null)" != *"$EXISTID"* ]]' \
  "...and a passkey already there, taken with Use Existing Passkey and then refused, isn't remembered as a backup key once the setup is cancelled" "$BKSEEN"
brefused other-passkey FKTestBackupCheckID other; r=$?
check '[ $r = 0 ]' "...as is a second answer from a different passkey" "$BKSEEN"
# Use Existing Passkey on the backup key's window: no save, just a sign-in with a passkey already there (the usual
# sheet), then its check; nothing is left behind.
rm -rf "$W/bk/out10" && mkdir -p "$W/bk/out10"
defaults write "$BID" FKTestBackupFolder "$W/bk/out10"
defaults write "$BID" FKTestBackupUseExisting -bool true
intros=$(bshows intro); dones=$(bshows done); t0=$(events "backup-touch via="); sv=$(events "backup-saved-key "); lf=$(events "backup-left")
post_with menu-pick "Set Up a Backup Key…" "test-menu-pick found="
wait_for '[ "$(bshows intro)" -gt $intros ]' 5
bpress Continue
wait_for '[ "$(bshows done)" -gt $dones ]' 10; done_up=$?
touches=$(btouches $t0)
bpress Done
wait_for '[ "$(latest "backup-window closed by=")" = done ]' 3; closed=$?
defaults delete "$BID" FKTestBackupUseExisting
defaults write "$BID" FKTestBackupFolder "$W/bk/out"
check '[ $done_up = 0 ] && [ "$touches" = "main:any existing:any check:one " ] && [ "$(events "backup-saved-key ")" = $sv ] && [ "$(events "backup-left")" = $lf ] && [ $closed = 0 ] && only_in "$W/bk/out10" "$RFNAME" && all_freed' \
  "Use Existing Passkey on the backup key's window takes a passkey already there (the usual sheet), saves none, then checks it as any backup key" \
  "done_up=$done_up touches=$touches closed=$closed"
# The backup key's save: a no on its sheet asks to try again, and one saved where FileKey gets no key is refused.
brefused said-no FKTestBackupCreateResult cancel; r=$?
check '[ $r = 0 ]' "a no on the backup key's save sheet asks whether to try again, and nothing is saved" "$BKSEEN"
brefused no-key FKTestBackupCreateResult no-prf; r=$?
check '[ $r = 0 ]' "a backup key saved where FileKey gets no key from it is refused, and nothing is saved" "$BKSEEN"
# A save that gives no key (a phone may not): a sign-in that offers just the backup key gets it, then the check.
rm -rf "$W/bk/out4" && mkdir -p "$W/bk/out4"
defaults write "$BID" FKTestBackupFolder "$W/bk/out4"
defaults write "$BID" FKTestBackupCreateResult no-key-at-save
intros=$(bshows intro); dones=$(bshows done); t0=$(events "backup-touch via=")
post_with menu-pick "Set Up a Backup Key…" "test-menu-pick found="
wait_for '[ "$(bshows intro)" -gt $intros ]' 5
bpress Continue
wait_for '[ "$(bshows done)" -gt $dones ]' 10; done_up=$?
touches=$(btouches $t0); saved_key=$(latest "backup-saved-key ")
bpress Done
wait_for '[ "$(latest "backup-window closed by=")" = done ]' 3; closed=$?
defaults delete "$BID" FKTestBackupCreateResult
defaults write "$BID" FKTestBackupFolder "$W/bk/out"
check '[ $done_up = 0 ] && [ "$touches" = "main:any spare:one check:one " ] && [ "$saved_key" = "via=test-hook prf=yes key-at-save=no" ] && [ $closed = 0 ] && only_in "$W/bk/out4" "$RFNAME" && all_freed' \
  "...one whose save gives no key (a phone may not) gets it from a sheet that offers just it, then the check, and the recovery file is saved" \
  "done_up=$done_up touches=$touches saved=$saved_key closed=$closed out=$(ls -A "$W/bk/out4" | tr '\n' '|')"
defaults write "$BID" FKTestBackupCreateResult no-key-at-save
brefused other-passkey FKTestBackupUseID other; r=$?
defaults delete "$BID" FKTestBackupCreateResult
check '[ $r = 0 ]' "...and so is the backup key's own sign-in answering as another passkey, when its save gave no key" "$BKSEEN"
# Try Again after a refusal: once the backup key is saved it's used again, unless it turned out to be the main
# passkey. bretry <state> <defaults key> <value> <what puts it right before Try Again>
bretry() {
  local st=$1 n i d sv t lf ok=0
  defaults write "$BID" "$2" "$3"
  rm -rf "$W/bk/out5" && mkdir -p "$W/bk/out5"
  defaults write "$BID" FKTestBackupFolder "$W/bk/out5"
  n=$(bshows "$st"); i=$(bshows intro); d=$(bshows done); sv=$(events "backup-saved-key "); t=$(events "backup-touch via="); lf=$(events "backup-left")
  post_with menu-pick "Set Up a Backup Key…" "test-menu-pick found=" || ok=1
  wait_for '[ "$(bshows intro)" -gt $i ]' 5 || ok=1
  bpress Continue || ok=1
  wait_for '[ "$(bshows "$st")" -gt $n ]' 10 || ok=1
  eval "$4"
  bpress "Try Again" || ok=1
  wait_for '[ "$(bshows done)" -gt $d ]' 10 || ok=1
  BKRETRY="saves=$(( $(events "backup-saved-key ") - sv )) left=$(( $(events "backup-left") - lf )) touches=$(btouches $t)"
  bpress Done || ok=1
  wait_for '[ "$(latest "backup-window closed by=")" = done ]' 3 || ok=1
  defaults write "$BID" FKTestBackupFolder "$W/bk/out"
  [ $ok = 0 ] && only_in "$W/bk/out5" "$RFNAME" && all_freed
}
BKRETRY=""
bretry answered-differently FKTestBackupCheckPRFHex "$CHECKKEY" 'defaults delete "$BID" FKTestBackupCheckPRFHex'; r=$?
check '[ $r = 0 ] && [ "$BKRETRY" = "saves=1 left=0 touches=main:any check:one spare:one check:one " ]' \
  "Try Again once the backup key is saved uses it again, on a sheet that offers just it, rather than saving another" "$BKRETRY"
bretry same FKTestBackupPRFHex "$TESTKEY" 'defaults write "$BID" FKTestBackupPRFHex "$BACKUPKEY"'; r=$?
check '[ $r = 0 ] && [ "$BKRETRY" = "saves=2 left=1 touches=main:any check:one " ]' \
  "...but Try Again after one that turned out to be the main passkey saves a new one, and the Logs say the first may be left" "$BKRETRY"
# Stop while the backup key's save sheet waits: nothing is saved, and the Logs say a backup key may be left behind.
rm -rf "$W/bk/out6" && mkdir -p "$W/bk/out6"
defaults write "$BID" FKTestBackupFolder "$W/bk/out6"
defaults write "$BID" FKTestKeyHold -bool true
i=$(bshows intro); m=$(bshows main); sv=$(bshows save); lf=$(events "backup-left")
post_with menu-pick "Set Up a Backup Key…" "test-menu-pick found="
wait_for '[ "$(bshows intro)" -gt $i ]' 5
bpress Continue
wait_for '[ "$(bshows main)" -gt $m ]' 5
post_and_wait key-release "test-key-released"
wait_for '[ "$(bshows save)" -gt $sv ]' 5; held=$?
post_with menu-pick "Stop" "test-menu-pick found="
wait_for '[ "$(latest "backup-window closed by=")" = stop ]' 3; stopped=$?
defaults delete "$BID" FKTestKeyHold
defaults write "$BID" FKTestBackupFolder "$W/bk/out"
wait_for 'all_freed' 3
left=$(logs_have "Set Up a Backup Key didn't use “FileKey Backup · ")
check '[ $held = 0 ] && [ $stopped = 0 ] && [ -z "$(ls -A "$W/bk/out6")" ] && [ "$(events "backup-left")" = $((lf + 1)) ] && [ "$left" = yes ] && all_freed' \
  "Stop while the backup key's save sheet waits closes the window and saves nothing, and the Logs say a backup key may be left in the password manager" \
  "held=$held stopped=$stopped left=$left"
# Stopped just as it's saved (the stand-in answers after the stop, as a security key can): it's there, and it's a backup
# key, whatever became of its setup.
LATEKEY=$(printf '88%.0s' {1..32}); LATEID=$(printf '%s' "$LATEKEY" | xxd -r -p | shasum -a 256 | cut -c1-32)
defaults write "$BID" FKTestBackupPRFHex "$LATEKEY"
defaults write "$BID" FKTestBackupCreateResult late
defaults write "$BID" FKTestBackupFolder "$W/bk/out6"
defaults write "$BID" FKTestKeyHold -bool true
i=$(bshows intro); m=$(bshows main); sv=$(bshows save); made=$(events "backup-saved-key via=test-hook")
post_with menu-pick "Set Up a Backup Key…" "test-menu-pick found="
wait_for '[ "$(bshows intro)" -gt $i ]' 5
bpress Continue
wait_for '[ "$(bshows main)" -gt $m ]' 5
post_and_wait key-release "test-key-released"
wait_for '[ "$(bshows save)" -gt $sv ]' 5; held=$?
post_with menu-pick "Stop" "test-menu-pick found="
wait_for '[ "$(latest "backup-window closed by=")" = stop ]' 3; stopped=$?
post_and_wait key-release "test-key-released"
wait_for '[ "$(events "backup-saved-key via=test-hook")" -gt $made ]' 5; saved=$?
defaults delete "$BID" FKTestKeyHold; defaults delete "$BID" FKTestBackupCreateResult
defaults write "$BID" FKTestBackupPRFHex "$BACKUPKEY"
defaults write "$BID" FKTestBackupFolder "$W/bk/out"
wait_for 'all_freed' 3
check '[ $held = 0 ] && [ $stopped = 0 ] && [ $saved = 0 ] && [ -z "$(ls -A "$W/bk/out6")" ] && [[ "$(defaults read "$BID" FKBackupKeyIDs 2> /dev/null)" == *"$LATEID"* ]] && all_freed' \
  "...and one saved just as it's stopped is remembered as a backup key, so it's never taken as the passkey to back up" \
  "held=$held stopped=$stopped saved=$saved"
brefused folder-refused FKTestNoClone 1 "Choose Another Folder…"; r=$?
check '[ $r = 0 ] && [ "$BKTOUCHES" = 0 ]' \
  "a folder on a disk where FileKey can't write with no name and name it without risk of replacing a file is refused before any passkey is asked for" "$BKSEEN touches=$BKTOUCHES"

# Stop in the menu while it waits for a touch closes its window and saves nothing.
rm -rf "$W/bk/out3" && mkdir -p "$W/bk/out3"
defaults write "$BID" FKTestBackupFolder "$W/bk/out3"
defaults write "$BID" FKTestKeyHold -bool true
i=$(bshows intro); m=$(bshows main)
post_with menu-pick "Set Up a Backup Key…" "test-menu-pick found="
wait_for '[ "$(bshows intro)" -gt $i ]' 5
bpress Continue
wait_for '[ "$(bshows main)" -gt $m ]' 5; held=$?
post_with menu-pick "Stop" "test-menu-pick found="
wait_for '[ "$(latest "backup-window closed by=")" = stop ]' 3; stopped=$?
defaults delete "$BID" FKTestKeyHold
wait_for 'all_freed' 3
check '[ $held = 0 ] && [ $stopped = 0 ] && [ -z "$(ls -A "$W/bk/out3")" ] && all_freed' \
  "Stop in the menu while Set Up a Backup Key… waits for a touch closes its window and saves nothing" "held=$held stopped=$stopped"
# A screen lock there too, and as nobody pressed anything, the progress window says what stopped.
defaults write "$BID" FKTestKeyHold -bool true
i=$(bshows intro); m=$(bshows main)
post_with menu-pick "Set Up a Backup Key…" "test-menu-pick found="
wait_for '[ "$(bshows intro)" -gt $i ]' 5
bpress Continue
wait_for '[ "$(bshows main)" -gt $m ]' 5; held=$?
post_and_wait screen-locked "cleared by=test-screen"
wait_for '[ "$(latest "backup-window closed by=")" = test-screen ]' 3; stopped=$?
defaults delete "$BID" FKTestKeyHold
wait_for 'all_freed' 3
wait_for 'holds_report' 3; told=$?
said=$(both_have "The screen locked, so setting up a backup key stopped.")
ok_report
check '[ $held = 0 ] && [ $stopped = 0 ] && [ -z "$(ls -A "$W/bk/out3")" ] && all_freed && [ $told = 0 ] && [ "$said" = yes ]' \
  "...and so does a screen lock there, saying so in the progress window and the Logs window" "held=$held stopped=$stopped told=$told said=$said"

# The first screen is up before its steps ask for it (here they start 1.5 s late): an answer then is kept for them.
# bearly <button or -> <1 to close the window after>: what was kept and used meanwhile, how many folder choosers came
# (answered with Cancel here: "-"), how it closed, how often the first screen came up, and whether the window is up.
bearly() {
  local i f k u
  i=$(bshows intro); f=$(bshows choose-folder); k=$(events "backup-window early kept="); u=$(events "backup-window early used=")
  post_with menu-pick "Set Up a Backup Key…" "test-menu-pick found="
  wait_for '[ "$(bshows intro)" -gt $i ]' 5
  [ "$1" = - ] || bpress "$1"
  [ "$2" = 1 ] && post_and_wait backup-close "test-backup-close closed="
  wait_for '[ "$(events "backup-window early used=")" -gt $u ]' 5
  sleep 0.5
  echo "kept=$(grep -o "event backup-window early kept=[a-z]*" "$W/events.log" | tail -n +$((k + 1)) | sed 's/.*=//' | tr '\n' ',')" \
    "used=$(grep -o "event backup-window early used=[a-z]*" "$W/events.log" | tail -n +$((u + 1)) | sed 's/.*=//' | tr '\n' ',')" \
    "folders=$(( $(bshows choose-folder) - f )) closed=$(latest "backup-window closed by=") intros=$(( $(bshows intro) - i ))" \
    "$(bwin | sed 's/ |.*//')"
}
defaults write "$BID" FKTestBackupAskDelayMs -int 1500
defaults write "$BID" FKTestBackupFolder -string -
go_on=$(bearly Continue 0); called_off=$(bearly Cancel 0); shut=$(bearly - 1); go_then_shut=$(bearly Continue 1)
defaults delete "$BID" FKTestBackupAskDelayMs
check '[ "$go_on" = "kept=ok, used=ok, folders=1 closed=cancel intros=1 visible=no" ] && [ "$called_off" = "kept=cancel, used=cancel, folders=0 closed=cancel intros=1 visible=no" ] && [ -z "$(ls -A "$W/bk/out3")" ]' \
  "a press on Set Up a Backup Key…'s first screen before its steps ask for it still counts: Continue goes on to choosing a folder, Cancel ends it" \
  "continue: $go_on / cancel: $called_off"
check '[ "$shut" = "kept=cancel, used=cancel, folders=0 closed=close intros=1 visible=no" ] && [ "$go_then_shut" = "kept=ok,cancel, used=cancel, folders=0 closed=close intros=1 visible=no" ]' \
  "...and the close button then ends it, Continue pressed before or not, and nothing puts the window up again" \
  "close: $shut / continue, close: $go_then_shut"
for k in FKTestBackupFile FKTestBackupFolder FKTestBackupPRFHex FKTestBackupStepsAuto; do defaults delete "$BID" "$k" 2> /dev/null; done

echo "== security keys: the line under the passkey sheet, and the setup window's words"
# With one security key plugged in (FKTestKeyPlugged stands in for it), FileKey watches the key alongside Apple's sheet,
# which says nothing of keys: a line of FileKey's own under the sheet says the key can be touched instead. It's there
# while the sheet is, just under it, and gone with it. The sheet is held (FKTestKeyHold) to look at it.
mkdir -p "$W/sk1" "$W/sk2" "$W/sk3" && cp "$W/$NAME" "$W/sk1/" && cp "$W/$NAME" "$W/sk2/" && cp "$W/$NAME" "$W/sk3/"
defaults write "$BID" FKPasskeyReady -bool true
defaults write "$BID" FKPasskeyElsewhere -bool true
defaults write "$BID" FKTestKeyPlugged -bool true
defaults write "$BID" FKTestKeyHold -bool true
hints=$(events "security-key-hint shown"); gones=$(events "security-key-hint gone")
"$PS" "$LOCK_SVC" "$W/sk1/$NAME" --expect "$W/sk1/$NAME.filekey" --wait 20 > /dev/null &
P1=$!
wait_for '[ "$(events "security-key-hint shown")" -gt $hints ]' 5; shown=$?
sleep 0.3
post_and_wait security-key-hint "security-key-hint where="; where=$(latest "security-key-hint where=")
post_and_wait key-release "test-key-released"
wait "$P1"; rc=$?
wait_for '[ "$(events "security-key-hint gone")" -gt $gones ]' 3; gone=$?
wait_for 'all_freed' 3
check '[ $shown = 0 ] && [ "$where" = below ] && [ $rc = 0 ] && [ $gone = 0 ] && [ -e "$W/sk1/$NAME.filekey" ]' \
  "with a security key plugged in, \"Or touch your security key.\" shows just under the passkey sheet, and goes with it" \
  "shown=$shown where=$where rc=$rc gone=$gone"
# No key plugged in: no line.
defaults delete "$BID" FKTestKeyPlugged
hints=$(events "security-key-hint shown"); sheets=$(events "test-sheet up")
"$PS" "$LOCK_SVC" "$W/sk2/$NAME" --expect "$W/sk2/$NAME.filekey" --wait 20 > /dev/null &
P1=$!
wait_for '[ "$(events "test-sheet up")" -gt $sheets ]' 5
sleep 0.5
post_and_wait key-release "test-key-released"
wait "$P1"; rc=$?
wait_for 'all_freed' 3
check '[ $rc = 0 ] && [ "$(events "security-key-hint shown")" = $hints ] && [ -e "$W/sk2/$NAME.filekey" ]' \
  "...and with none plugged in, no line" "rc=$rc hints=$(( $(events "security-key-hint shown") - hints ))"
# The setup window, with a key plugged in: Use Existing Passkey says the key can be touched, and the line shows under
# the sheet that comes down from the window too.
defaults write "$BID" FKTestKeyPlugged -bool true
defaults write "$BID" FKPasskeyReady -bool false
defaults delete "$BID" FKPasskeyElsewhere
hints=$(events "security-key-hint shown"); chooses=$(shows choose); existings=$(shows existing)
"$PS" "$LOCK_SVC" "$W/sk3/$NAME" --expect "$W/sk3/$NAME.filekey" --wait 20 > /dev/null &
P1=$!
wait_for '[ "$(shows choose)" -gt $chooses ]' 5
spress "Use Existing Passkey"; pressed=$?
wait_for '[ "$(shows existing)" -gt $existings ]' 5
wait_for '[ "$(events "security-key-hint shown")" -gt $hints ]' 5; shown=$?
said=$(swin "or touch your security key")
sleep 0.3
post_and_wait security-key-hint "security-key-hint where="; where=$(latest "security-key-hint where=")
post_and_wait key-release "test-key-released"
wait "$P1"; rc=$?
wait_for 'all_freed' 3
defaults delete "$BID" FKTestKeyPlugged; defaults delete "$BID" FKTestKeyHold
check '[ $pressed = 0 ] && [ "${said##*| mentions=}" = yes ] && [ $shown = 0 ] && [ "$where" = below ] && [ $rc = 0 ] && [ -e "$W/sk3/$NAME.filekey" ]' \
  "...and the setup window's Use Existing Passkey says \"or touch your security key\", with the line under its sheet too" \
  "pressed=$pressed said=$said shown=$shown where=$where rc=$rc"
defaults write "$BID" FKPasskeyReady -bool true

echo "== stopping work in progress"
mkdir -p "$W/big" && head -c 20000000 /dev/urandom > "$W/big/big.bin"
defaults write "$BID" FKTestSlowMs -int 15
stops=$(events "stop by=test jobs=1"); stopped=$(events "stopped mode=lock"); before=$(events "request mode=lock")
"$PS" "$LOCK_SVC" "$W/big/big.bin" --wait 2 > /dev/null &
PSPID=$!
if wait_for 'started lock $before' 10; then
  paths="$(ledger_paths)"
  background; inactive=$?
  told="$(awake)"
  "$PS" --post "$BID.stop" > /dev/null
  wait_for '[ "$(ledger_count)" = 0 ]' 10
  wait_for 'all_freed' 3
  wait_for '[ -z "$(awake)" ]' 3; untold=$?
  check '[ $inactive = 0 ] && [ "$(events "stop by=test jobs=1")" = $((stops + 1)) ] && [ "$(events "stopped mode=lock")" = $((stopped + 1)) ] && [ ! -e "$W/big/big.bin.filekey" ] && all_gone "$paths" && only_in "$W/big" big.bin && all_freed' \
    "Stop in the background during a lock stops it at the next chunk: no output, nothing left beside the file, key freed"
  check '[ "$told" = "Encrypting files|" ] && [ $untold = 0 ]' \
    "...and until then macOS was told not to put the Mac to sleep when it's left alone, in words that name no file" "told=$told untold=$untold"
else
  fail "Stop during a lock: the lock never started"
fi
wait "$PSPID"

# Stop while a locked folder is being unpacked: no folder appears, its temp folder goes, the key is freed.
mkdir -p "$W/sf/Many" "$W/sf/u" && for i in $(seq 1 40); do printf "file $i" > "$W/sf/Many/f$i.txt"; done
"$PS" "$LOCK_SVC" "$W/sf/Many" --expect "$W/sf/Many.zip.filekey" > /dev/null && mv "$W/sf/Many.zip.filekey" "$W/sf/u/"
defaults write "$BID" FKTestSlowMs -int 100
stops=$(events "stop by=test jobs=1"); stopped=$(events "stopped mode=unlock"); n=$(shown_lines | wc -l)
"$PS" "$UNLOCK_SVC" "$W/sf/u/Many.zip.filekey" --expect-none "$W/sf/u/Many" --wait 8 > /dev/null &
PSPID=$!
if wait_for 'since $n | grep -q "^rows=1 | Unpacking .*: [1-9]"' 15; then
  paths="$(ledger_paths)"
  "$PS" --post "$BID.stop" > /dev/null
  wait_for '[ "$(ledger_count)" = 0 ]' 10
  wait_for 'all_freed' 3
  wait "$PSPID"; rc=$?
  check '[ $rc = 0 ] && [ "$(events "stop by=test jobs=1")" = $((stops + 1)) ] && [ "$(events "stopped mode=unlock")" = $((stopped + 1)) ] && [ ! -e "$W/sf/u/Many" ] && all_gone "$paths" && all_freed' \
    "Stop while a folder is unpacked stops it after the file it's on: no folder appears, temp folder removed, key freed"
else
  wait "$PSPID"
  fail "Stop during a folder's unpacking: the unpacking never started"
fi
defaults delete "$BID" FKTestSlowMs

echo "== a screen lock clears the logs"
# The Logs window and the progress window's report name files, so a screen lock clears both. They keep only
# the notes about what the lock (or sleep just before it) stopped, which name no file. The lock and sleep here
# are the test build's stand-ins, which run the same code as the system's notices.
# First with something to report that nobody has seen: a key step that ran out of time with FileKey in the
# background, so its line (which names the file) waits behind the Dock icon and its badge.
defaults write "$BID" FKTestKeyDelayMs -int 4000
defaults write "$BID" FKTestKeyTimeoutMs -int 1500
mkdir -p "$W/sl0" && cp "$W/$NAME.filekey" "$W/sl0/"
unseen=$(events "unseen count=1"); cleared=$(events "cleared by=test-screen kept=0"); before=$(events "request mode=unlock")
"$PS" "$UNLOCK_SVC" "$W/sl0/$NAME.filekey" --expect-none "$W/sl0/$NAME" --wait 4 > /dev/null &
P1=$!
wait_for '[ "$(events "request mode=unlock")" -gt $before ]' 5
background
wait "$P1"; rc=$?
wait_for '[ "$(events "unseen count=1")" -gt $unseen ]' 3; noted=$?
b1=$(badge)
defaults delete "$BID" FKTestKeyDelayMs; defaults delete "$BID" FKTestKeyTimeoutMs
post_and_wait screen-locked "cleared by=test-screen"
wait_for '[ -z "$(badge)" ]' 3; unbadged=$?
closed_soon; shut=$?
logs=$(logs_line)
wait_for '[ "$(apptype)" = UIElement ]' 6; left=$?
check '[ $rc = 0 ] && [ $noted = 0 ] && [ "$b1" = "!" ] && [ "$(events "cleared by=test-screen kept=0")" = $((cleared + 1)) ] && [ $unbadged = 0 ] && [ $shut = 0 ] && [ "${logs#*| days=}" = "0 lines=0" ] && [ $left = 0 ]' \
  "a screen lock clears what nobody has seen yet: the report naming the file goes, and its badge and Dock icon with it, and the Logs window is empty"
# Work that has its key goes on after a screen lock, naming nothing from then on. A request that still needs the person
# (here at its sheet, which FKTestKeyHold holds) stops, and that's what the window reports.
mkdir -p "$W/sl" "$W/slo" "$W/slk" && head -c 20000000 /dev/urandom > "$W/sl/$P.bin" && cp "$W/$NAME.filekey" "$W/slk/"
defaults write "$BID" FKTestSlowMs -int 15
NOTED="open=yes | title=FileKey | parts=report,footer | buttons=OK | report=1"
cleared=$(events "cleared by=test-screen kept=0"); stops=$(events "stop by=test-screen jobs=0 waiting=1 going-on=1")
before=$(events "request mode=lock"); dones=$(events "done mode=lock")
"$PS" "$LOCK_SVC" "$W/sl/$P.bin" --expect "$W/sl/$P.bin.filekey" --wait 30 > /dev/null &
PSPID=$!
if wait_for 'started lock $before' 10; then
  sheets=$(events "test-sheet up") # the lock's own sheet has been and gone
  defaults write "$BID" FKTestKeyHold -bool true
  "$PS" "$UNLOCK_SVC" "$W/slk/$NAME.filekey" --expect-none "$W/slk/$NAME" --wait 4 > /dev/null &
  P2=$!
  wait_for '[ "$(events "test-sheet up")" -gt $sheets ]' 5; up=$?
  post_and_wait screen-locked "cleared by=test-screen"
  wait_for 'shown_lines | tail -n 1 | grep -q "^rows=1 | Encrypting a file: "' 3; nameless=$?
  defaults delete "$BID" FKTestKeyHold
  wait "$PSPID"; rc=$?
  wait "$P2"; rc2=$?
  wait_for 'all_freed' 5; freed=$?
  wait_for '[ "$(progress_line)" = "$NOTED" ]' 3; told=$?
  logs=$(logs_line)
  said=$(both_have "The screen locked, so FileKey stopped 1 job waiting for your passkey."); logged=$(logs_have "Encrypted a file (")
  named="$(report_has "$P") $(logs_have "$P")"
  mv "$W/sl/$P.bin.filekey" "$W/slo/" && "$MAC/build-test/fkcli" unlock "$TESTKEY" "$W/slo/$P.bin.filekey" > /dev/null 2>&1
  cmp -s "$W/slo/$P.bin" "$W/sl/$P.bin"; whole=$?
  check '[ $rc = 0 ] && [ "$(events "cleared by=test-screen kept=0")" = $((cleared + 1)) ] && [ "$(events "done mode=lock")" = $((dones + 1)) ] && [ $whole = 0 ] && [ $freed = 0 ]' \
    "a screen lock during a lock leaves it going: the locked copy appears, whole, and the key is freed" "rc=$rc whole=$whole freed=$freed"
  check '[ $nameless = 0 ] && [ "$logged" = yes ] && [ "${logs#*| days=}" = "1 lines=2" ] && [ "$named" = "no no" ]' \
    "...and names nothing from then on: its row says only that a file is being encrypted, and the Logs window, cleared, that one was" \
    "nameless=$nameless logged=$logged logs=$logs named=$named"
  check '[ $up = 0 ] && [ $rc2 = 0 ] && [ "$(events "stop by=test-screen jobs=0 waiting=1 going-on=1")" = $((stops + 1)) ] && [ $told = 0 ] && [ "$said" = yes ]' \
    "...while a request at its passkey sheet then is stopped, and the progress window and the Logs window say so" "up=$up rc=$rc2 told=$told said=$said"
  press_ok
else
  fail "a screen lock during a lock: the lock never started"
  wait "$PSPID"
fi
# A request stopped at its passkey while FileKey is still letting go of it (held there, as a slow security key can): the
# progress window, up for a lock that goes on, stops naming its file at once.
rm -f "$W/sl/$P.bin.filekey" && mkdir -p "$W/slr" && cp "$W/$NAME" "$W/slr/"
before=$(events "request mode=lock"); looks=$(events "test-look held")
"$PS" "$LOCK_SVC" "$W/sl/$P.bin" --expect "$W/sl/$P.bin.filekey" --wait 30 > /dev/null &
PSPID=$!
if wait_for 'started lock $before' 10; then
  wait_for 'progress_line | grep -q "^open=yes"' 5
  defaults write "$BID" FKTestQuickLook none
  defaults write "$BID" FKTestKeyHold -bool true
  "$PS" "$LOCK_SVC" "$W/slr/$NAME" --expect-none "$W/slr/$NAME.filekey" --wait 6 > /dev/null &
  P2=$!
  wait_for '[ "$(events "test-look held")" -gt $looks ]' 5; at=$?
  asking=$(progress_line)
  post_and_wait screen-locked "cleared by=test-screen"
  after=$(progress_line)
  post_and_wait key-release "test-key-released"
  defaults delete "$BID" FKTestKeyHold; defaults delete "$BID" FKTestQuickLook
  wait "$PSPID"; rc=$?
  wait "$P2"; rc2=$?
  wait_for 'all_freed' 5; freed=$?
  wait_for '[ "$(progress_line)" = "$NOTED" ]' 3; told=$?
  press_ok
  check '[ $at = 0 ] && [[ "$asking" == "open=yes | title=Encrypt “*” | parts="*request* ]] && [[ "$after" == "open=yes | title=FileKey | parts="* ]] && [[ "$after" != *request* ]] && [ $rc = 0 ] && [ $rc2 = 0 ] && [ $freed = 0 ] && [ $told = 0 ]' \
    "a screen lock while a stopped request is still letting go of its passkey: the progress window's title and its line about the request go at once, and the lock it's up for goes on" \
    "at=$at asking=$asking after=$after rc=$rc rc2=$rc2 freed=$freed told=$told"
else
  fail "a screen lock while a stopped request lets go of its passkey: the lock never started"
  wait "$PSPID"
fi
rm -f "$W/sl/$P.bin.filekey"
# A lid closed in the middle of a job: sleep stops it first, then the screen locks.
sleeps=$(events "stop by=test-sleep jobs=1 waiting=0"); kept=$(events "cleared by=test-screen kept=1"); before=$(events "request mode=lock")
"$PS" "$LOCK_SVC" "$W/sl/$P.bin" --wait 2 > /dev/null &
PSPID=$!
if wait_for 'started lock $before' 10; then
  paths="$(ledger_paths)"
  post_and_wait sleep "stop by=test-sleep"
  wait_for '[ "$(ledger_count)" = 0 ]' 10
  post_and_wait screen-locked "cleared by=test-screen"
  wait_for 'all_freed' 3
  wait_for '[ "$(progress_line)" = "$NOTED" ]' 3; told=$?
  logs=$(logs_line)
  said=$(both_have "The Mac went to sleep, so FileKey stopped 1 job in progress."); named="$(report_has "$P.bin") $(logs_have "$P.bin")"
  check '[ "$(events "stop by=test-sleep jobs=1 waiting=0")" = $((sleeps + 1)) ] && [ "$(events "cleared by=test-screen kept=1")" = $((kept + 1)) ] && [ ! -e "$W/sl/$P.bin.filekey" ] && all_gone "$paths" && only_in "$W/sl" "$P.bin" && all_freed && [ $told = 0 ] && [ "${logs#*| days=}" = "1 lines=1" ] && [ "$said" = yes ] && [ "$named" = "no no" ]' \
    "sleep and then a screen lock (a lid closed mid-job): the lock clears the logs but keeps the note about what sleep stopped" \
    "said=$said named=$named"
  press_ok
else
  fail "sleep, then a screen lock: the lock never started"
fi
wait "$PSPID"
# A file that fails before the lock, in a request whose next file goes on past it and works: the line that names it goes,
# but not the news, or nothing would say that it wasn't decrypted.
mkdir -p "$W/slf" && cp "$W/$NAME" "$W/slf/bad.txt" && printf 'two\n' > "$W/slf/good.txt"
"$MAC/build-test/fkcli" lock "$(printf '77%.0s' {1..32})" "$W/slf/bad.txt" > /dev/null 2>&1 && "$MAC/build-test/fkcli" lock "$TESTKEY" "$W/slf/good.txt" > /dev/null 2>&1
rm -f "$W/slf/bad.txt" "$W/slf/good.txt"
holds=$(events "test-hold held at=publish"); kept=$(events "cleared by=test-screen kept=1"); goes=$(events "stop by=test-screen jobs=0 waiting=0 going-on=1")
defaults write "$BID" FKTestHoldAt publish
"$PS" "$UNLOCK_SVC" "$W/slf/bad.txt.filekey" "$W/slf/good.txt.filekey" --expect "$W/slf/good.txt" --wait 20 > /dev/null &
PSPID=$!
wait_for '[ "$(events "test-hold held at=publish")" -gt $holds ]' 10; held=$?
defaults delete "$BID" FKTestHoldAt
before=$(report_has "Couldn't decrypt bad.txt.filekey: ")
post_and_wait screen-locked "cleared by=test-screen"
post_and_wait hold-release "test-hold-released"
wait "$PSPID"; rc=$?
wait_for 'all_freed' 5; freed=$?
wait_for '[ "$(progress_line)" = "$NOTED" ]' 3; told=$?
said=$(both_have "Couldn't decrypt a file (auth_failed)."); named="$(report_has "bad.txt") $(logs_have "bad.txt")"
press_ok
check '[ $held = 0 ] && [ "$before" = yes ] && [ "$(events "cleared by=test-screen kept=1")" = $((kept + 1)) ] && [ "$(events "stop by=test-screen jobs=0 waiting=0 going-on=1")" = $((goes + 1)) ] && [ $rc = 0 ] && [ $freed = 0 ] && [ $told = 0 ] && [ "$said" = yes ] && [ "$named" = "no no" ]' \
  "a file that failed before a screen lock, in a request that goes on past it: the progress window and the Logs window still say one wasn't decrypted, without its name" \
  "held=$held before=$before rc=$rc freed=$freed told=$told said=$said named=$named"
# The same for a file's unlock: Stop and sleep each stop it at its next chunk, and nothing is written, and a screen lock
# leaves it going.
mkdir -p "$W/su0" && cp "$W/sl/$P.bin" "$W/su0/" && "$MAC/build-test/fkcli" lock "$TESTKEY" "$W/su0/$P.bin" > /dev/null 2>&1
ustop() { # ustop <dir> <notice> <event it ends with> <stop's by=>: a slowed Finder unlock there, stopped once it's writing
  local d="$W/$1" before stops stopped pid paths=""
  mkdir -p "$d" && cp "$W/su0/$P.bin.filekey" "$d/"
  before=$(events "request mode=unlock"); stops=$(events "stop by=$4 jobs=1 waiting=0"); stopped=$(events "stopped mode=unlock")
  "$PS" "$UNLOCK_SVC" "$d/$P.bin.filekey" --wait 2 > /dev/null &
  pid=$!
  ustarted=1
  if wait_for 'started unlock $before' 10; then
    ustarted=0
    paths="$(ledger_paths)"
    post_and_wait "$2" "$3"
    wait_for '[ "$(ledger_count)" = 0 ]' 10
    wait_for 'all_freed' 3
  fi
  wait "$pid"
  ustops=$(( $(events "stop by=$4 jobs=1 waiting=0") - stops )); ustopped=$(( $(events "stopped mode=unlock") - stopped ))
  only_in "$d" "$P.bin.filekey" && all_gone "$paths" && all_freed; uleft=$?
}
ustop su1 stop "stop by=test " test
check '[ $ustarted = 0 ] && [ $ustops = 1 ] && [ $ustopped = 1 ] && [ $uleft = 0 ]' \
  "Stop during a file's unlock stops it at the next chunk: no output, nothing left beside the .filekey, key freed" \
  "started=$ustarted stops=$ustops stopped=$ustopped left=$uleft"
ustop su3 sleep "stop by=test-sleep" test-sleep
wait_for '[ "$(progress_line)" = "$NOTED" ]' 3; told=$?
said=$(both_have "The Mac went to sleep, so FileKey stopped 1 job in progress.")
press_ok
check '[ $ustarted = 0 ] && [ $ustops = 1 ] && [ $ustopped = 1 ] && [ $uleft = 0 ] && [ $told = 0 ] && [ "$said" = yes ]' \
  "...and sleep during a file's unlock: the same, saying the Mac went to sleep" \
  "started=$ustarted stops=$ustops stopped=$ustopped left=$uleft told=$told said=$said"
mkdir -p "$W/su2" && cp "$W/su0/$P.bin.filekey" "$W/su2/"
before=$(events "request mode=unlock"); stops=$(events "stop by=test-screen jobs=0 waiting=0 going-on=1"); dones=$(events "done mode=unlock")
"$PS" "$UNLOCK_SVC" "$W/su2/$P.bin.filekey" --expect "$W/su2/$P.bin" --wait 30 > /dev/null &
PSPID=$!
wait_for 'started unlock $before' 10; going=$?
post_and_wait screen-locked "cleared by=test-screen"
wait_for 'shown_lines | tail -n 1 | grep -q "^rows=1 | Decrypting a file: "' 3; nameless=$?
wait "$PSPID"; rc=$?
wait_for 'all_freed' 5; freed=$?
closed_soon; quiet=$?
logged=$(logs_have "Decrypted a file ("); named=$(logs_have "$P")
check '[ $going = 0 ] && [ $rc = 0 ] && [ "$(events "stop by=test-screen jobs=0 waiting=0 going-on=1")" = $((stops + 1)) ] && [ "$(events "done mode=unlock")" = $((dones + 1)) ] && cmp -s "$W/su2/$P.bin" "$W/su0/$P.bin" && only_in "$W/su2" "$P.bin" "$P.bin.filekey" && [ $freed = 0 ] && [ $nameless = 0 ] && [ $quiet = 0 ] && [ "$logged" = yes ] && [ "$named" = no ]' \
  "...while a screen lock during a file's unlock leaves it going: it comes out whole, nothing names it from then on, and there's nothing to report" \
  "going=$going rc=$rc freed=$freed nameless=$nameless quiet=$quiet logged=$logged named=$named"
rm -rf "$W/su0"
# A screen lock or sleep while the passkey sheet is up: sheet_stop <notice> <event it ends with> <stop's by=> runs a
# Finder unlock held at the stand-in sheet (FKTestKeyHold), then the notice, and notes what came of it.
sheet_stop() {
  local d="$W/sk-$1" sheets stops pid
  mkdir -p "$d" && cp "$W/$NAME.filekey" "$d/"
  sheets=$(events "test-sheet up"); stops=$(events "stop by=$3 jobs=0 waiting=1")
  defaults write "$BID" FKTestKeyHold -bool true
  "$PS" "$UNLOCK_SVC" "$d/$NAME.filekey" --expect-none "$d/$NAME" --wait 4 > /dev/null &
  pid=$!
  wait_for '[ "$(events "test-sheet up")" -gt $sheets ]' 5; up=$?
  post_and_wait "$1" "$2"
  wait "$pid"; rc=$?
  defaults delete "$BID" FKTestKeyHold
  wait_for 'all_freed' 3
  wait_for '[ "$(progress_line)" = "$NOTED" ]' 3; told=$?
  stopped=$(( $(events "stop by=$3 jobs=0 waiting=1") - stops ))
  [ ! -e "$d/$NAME" ]; wrote=$?
}
sheet_stop screen-locked "cleared by=test-screen" test-screen
said=$(both_have "The screen locked, so FileKey stopped 1 job waiting for your passkey.")
press_ok
check '[ $up = 0 ] && [ $rc = 0 ] && [ $stopped = 1 ] && [ $wrote = 0 ] && [ $told = 0 ] && [ "$said" = yes ]' \
  "a screen lock while the passkey sheet is up closes it and writes nothing, and the progress window and the Logs window say it stopped a job waiting for the passkey" \
  "up=$up rc=$rc stopped=$stopped wrote=$wrote told=$told said=$said"
sheet_stop sleep "stop by=test-sleep" test-sleep
said=$(both_have "The Mac went to sleep, so FileKey stopped 1 job waiting for your passkey.")
press_ok
check '[ $up = 0 ] && [ $rc = 0 ] && [ $stopped = 1 ] && [ $wrote = 0 ] && [ $told = 0 ] && [ "$said" = yes ]' \
  "...and so does sleep, saying the Mac went to sleep" \
  "up=$up rc=$rc stopped=$stopped wrote=$wrote told=$told said=$said"
# A passkey match check at its sheet with nothing else going on isn't a job either: the menu leads with Show Passkey
# Prompt, with no Working… or Stop, and a screen lock ends it, saying so.
defaults write "$BID" FKTestKeyHold -bool true
sheets=$(events "test-sheet up"); fails=$(events "check-failed cancelled")
"$PS" --post-now "$BID.check" > /dev/null
wait_for '[ "$(events "test-sheet up")" -gt $sheets ]' 5; up=$?
post_and_wait menu "menu option=1"
check_menu=$(menu_line 0)
post_and_wait screen-locked "cleared by=test-screen"
wait_for '[ "$(events "check-failed cancelled")" -gt $fails ]' 3; ended=$?
defaults delete "$BID" FKTestKeyHold
wait_for 'all_freed' 3
wait_for '[ "$(progress_line)" = "$NOTED" ]' 3; told=$?
said=$(both_have "The screen locked, so the passkey match check stopped.")
press_ok
check '[ $up = 0 ] && [ "$check_menu" = "Show Passkey Prompt|-|$IDLE" ] && [ $ended = 0 ] && [ $told = 0 ] && [ "$said" = yes ]' \
  "a passkey match check at its sheet with nothing else going on: the menu leads with Show Passkey Prompt, with no Working… or Stop, and a screen lock ends it, saying so in the progress window and the Logs window" \
  "up=$up menu=$check_menu ended=$ended told=$told said=$said"
# A passkey match check answered (the stand-in answers the control input too, with a key of its own): the Logs window
# comes forward with the passkey's code and six words on the raw line, the control's own code below it, and what to
# compare them with. Nothing is locked or unlocked.
jval() { python3 -I -c 'import json, sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"; }
FP=$("$MAC/build-test/fkcli" fingerprint "$TESTKEY")
CTL=$("$MAC/build-test/fkcli" fingerprint "$(python3 -I -c '
import hashlib, sys
raw = hashlib.sha256(b"FILEKEY-v1/prf-input/identity").digest()
print(hashlib.sha256(bytes.fromhex(sys.argv[1]) + hashlib.sha256(b"WebAuthn PRF\x00" + raw).digest()).hexdigest())' "$TESTKEY")")
raw_line="raw salt (browsers): $(jval display <<< "$FP")   $(jval words <<< "$FP")"
ctl_line="pre-hashed control:  $(jval display <<< "$CTL")"
checks=$(events "check via=test-hook"); shown=$(events "logs-window shown"); finished=$(events "done mode=")
"$PS" --post-now "$BID.check" > /dev/null
wait_for '[ "$(events "logs-window shown")" -gt $shown ]' 8; up=$?
check '[ $up = 0 ] && [ "$(events "check via=test-hook")" = $((checks + 1)) ] && [ "$(logs_have "$raw_line")" = yes ] && [ "$(logs_have "$ctl_line")" = yes ] && [ "$(jval display <<< "$FP")" != "$(jval display <<< "$CTL")" ] && [ "$(logs_have "Compare with filekey.app > Your FileKey. The raw line should match; the control must not.")" = yes ] && [ "$(events "done mode=")" = $finished ]' \
  "a passkey match check answered: the Logs window comes forward with the passkey's code and six words on the raw line, the control's own, different code below it, and what to compare them with; nothing is locked or unlocked" \
  "up=$up raw=[$raw_line] ctl=[$ctl_line]"
# The one time the Logs window is meant to open by itself.
LOGS_ASKED=$(events "logs-window shown")
# Show Recovery Code… at its sheet: it isn't a job, so the stop's own line doesn't count it, and its own says why.
defaults write "$BID" FKTestKeyHold -bool true
sheets=$(events "test-sheet up"); wins=$(events "recovery-window shown"); fails=$(events "recovery-show-failed cancelled")
"$PS" --post-now "$BID.recovery-show" > /dev/null
wait_for '[ "$(events "test-sheet up")" -gt $sheets ]' 5; up=$?
post_and_wait screen-locked "cleared by=test-screen"
wait_for '[ "$(events "recovery-show-failed cancelled")" -gt $fails ]' 3; ended=$?
defaults delete "$BID" FKTestKeyHold
wait_for 'all_freed' 3
wait_for '[ "$(progress_line)" = "$NOTED" ]' 3; told=$?
said=$(both_have "The screen locked, so the recovery code wasn't shown.")
press_ok
check '[ $up = 0 ] && [ $ended = 0 ] && [ "$(events "recovery-window shown")" = $wins ] && [ $told = 0 ] && [ "$said" = yes ]' \
  "a screen lock while Show Recovery Code…'s sheet is up ends it with nothing shown, and the progress window and the Logs window say the recovery code wasn't shown" \
  "up=$up ended=$ended told=$told said=$said"

echo "== a stop just after a file is in place"
# FileKey checks for a stop right up to the rename that puts a finished file in place; one that comes the moment
# after can't undo it. FKTestHoldAt=published holds the work just after the rename, so a Stop comes then: the file
# stays, whole, the next one never starts, and the progress window says the first finished anyway (with no name, once
# the screen has locked, which clears every name FileKey has shown).
for d in late late2; do mkdir -p "$W/$d/o" && printf 'one\n' > "$W/$d/a.txt" && printf 'two\n' > "$W/$d/b.txt"; done
late_lock() { # late_lock <dir> [locked]: lock a.txt and b.txt there, with a Stop just after a.txt's rename (locked: a screen lock first)
  holds=$(events "test-hold held at=published"); dones=$(events "done mode=lock")
  defaults write "$BID" FKTestHoldAt published
  "$PS" "$LOCK_SVC" "$W/$1/a.txt" "$W/$1/b.txt" --expect "$W/$1/a.txt.filekey" --wait 20 > /dev/null &
  local p=$!
  wait_for '[ "$(events "test-hold held at=published")" -gt $holds ]' 10; held=$?
  defaults delete "$BID" FKTestHoldAt
  if [ "${2:-}" = locked ]; then post_and_wait screen-locked "cleared by=test-screen"; fi
  post_and_wait stop "stop by=test "
  post_and_wait hold-release "test-hold-released"
  wait "$p"; rc=$?
  wait_for 'all_freed' 5; freed=$?
  cp "$W/$1/a.txt.filekey" "$W/$1/o/" && "$MAC/build-test/fkcli" unlock "$TESTKEY" "$W/$1/o/a.txt.filekey" > /dev/null 2>&1; orc=$?
  # 0: held once, then a.txt.filekey whole (it opens to a.txt), and b.txt never locked.
  whole=1
  if [ $held = 0 ] && [ $rc = 0 ] && [ $freed = 0 ] && [ "$(events "test-hold held at=published")" = $((holds + 1)) ] \
     && [ "$(events "done mode=lock")" = $((dones + 1)) ] && [ $orc = 0 ] && cmp -s "$W/$1/o/a.txt" "$W/$1/a.txt" \
     && [ ! -e "$W/$1/b.txt.filekey" ]; then whole=0; fi
}
late_lock late
said=$(report_has "Encrypted a.txt anyway, since it was almost done.")
logged=$(logs_have "(finished anyway, since it was almost done)")
lines=$(report_count)
press_ok
check '[ $whole = 0 ] && [ "$said" = yes ] && [ "$logged" = yes ] && [ "$lines" = 1 ]' \
  "a Stop just after a file is renamed into place: it stays, whole, the next file never starts, and the progress window says it finished anyway"
late_lock late2 locked
said=$(report_has "Encrypted a file anyway, since it was almost done.")
named=$(report_has "a.txt"); lnamed=$(logs_have "a.txt")
logged=$(logs_have "Encrypted a file anyway, since it was almost done.")
lines=$(report_count)
press_ok
check '[ $whole = 0 ] && [ "$said" = yes ] && [ "$named" = no ] && [ "$lnamed" = no ] && [ "$logged" = yes ] && [ "$lines" = 1 ]' \
  "...and once the screen has locked: the same, said without the file's name in the progress window and the Logs window"
# The same for an unlock of a.txt.filekey and b.txt.filekey, stopped just after a.txt is renamed into place.
for d in ulate ulate2; do
  mkdir -p "$W/$d/u" && printf 'one\n' > "$W/$d/a.txt" && printf 'two\n' > "$W/$d/b.txt"
  "$MAC/build-test/fkcli" lock "$TESTKEY" "$W/$d/a.txt" > /dev/null 2>&1 && "$MAC/build-test/fkcli" lock "$TESTKEY" "$W/$d/b.txt" > /dev/null 2>&1
  mv "$W/$d/a.txt.filekey" "$W/$d/b.txt.filekey" "$W/$d/u/"
done
late_unlock() { # late_unlock <dir> [locked]: unlock both there, with a Stop just after a.txt's rename (locked: a screen lock first)
  holds=$(events "test-hold held at=published"); dones=$(events "done mode=unlock")
  defaults write "$BID" FKTestHoldAt published
  "$PS" "$UNLOCK_SVC" "$W/$1/u/a.txt.filekey" "$W/$1/u/b.txt.filekey" --expect "$W/$1/u/a.txt" --wait 20 > /dev/null &
  local p=$!
  wait_for '[ "$(events "test-hold held at=published")" -gt $holds ]' 10; held=$?
  defaults delete "$BID" FKTestHoldAt
  if [ "${2:-}" = locked ]; then post_and_wait screen-locked "cleared by=test-screen"; fi
  post_and_wait stop "stop by=test "
  post_and_wait hold-release "test-hold-released"
  wait "$p"; rc=$?
  wait_for 'all_freed' 5; freed=$?
  # 0: held once, then a.txt whole, and b.txt.filekey never unlocked.
  whole=1
  if [ $held = 0 ] && [ $rc = 0 ] && [ $freed = 0 ] && [ "$(events "test-hold held at=published")" = $((holds + 1)) ] \
     && [ "$(events "done mode=unlock")" = $((dones + 1)) ] && cmp -s "$W/$1/u/a.txt" "$W/$1/a.txt" \
     && [ ! -e "$W/$1/u/b.txt" ] && [ "$(ls "$W/$1/u" | tr '\n' '|')" = "a.txt|a.txt.filekey|b.txt.filekey|" ]; then whole=0; fi
}
late_unlock ulate
said=$(report_has "Decrypted a.txt.filekey anyway, since it was almost done.")
logged=$(logs_have "(finished anyway, since it was almost done)")
lines=$(report_count)
press_ok
check '[ $whole = 0 ] && [ "$said" = yes ] && [ "$logged" = yes ] && [ "$lines" = 1 ]' \
  "a Stop just after an unlocked file is renamed into place: it stays, whole, the next file never starts, and the progress window says it finished anyway"
late_unlock ulate2 locked
said=$(report_has "Decrypted a file anyway, since it was almost done.")
named=$(report_has "a.txt"); lnamed=$(logs_have "a.txt")
logged=$(logs_have "Decrypted a file anyway, since it was almost done.")
lines=$(report_count)
press_ok
check '[ $whole = 0 ] && [ "$said" = yes ] && [ "$named" = no ] && [ "$lnamed" = no ] && [ "$logged" = yes ] && [ "$lines" = 1 ]' \
  "...and an unlock the same, once the screen has locked too (then said without the file's name)"

# A lid closed on the last of an unlock: sleep comes just after the file is in place, its line says so by name, and then
# the screen locks. What stays says both that the job was stopped and that a file was decrypted anyway.
mkdir -p "$W/ulate3" && printf 'one\n' > "$W/ulate3/a.txt" && "$MAC/build-test/fkcli" lock "$TESTKEY" "$W/ulate3/a.txt" > /dev/null 2>&1 && rm "$W/ulate3/a.txt"
holds=$(events "test-hold held at=published"); dones=$(events "done mode=unlock"); kept=$(events "cleared by=test-screen kept=2")
defaults write "$BID" FKTestHoldAt published
"$PS" "$UNLOCK_SVC" "$W/ulate3/a.txt.filekey" --expect "$W/ulate3/a.txt" --wait 20 > /dev/null &
PSPID=$!
wait_for '[ "$(events "test-hold held at=published")" -gt $holds ]' 10; held=$?
defaults delete "$BID" FKTestHoldAt
post_and_wait sleep "stop by=test-sleep"
post_and_wait hold-release "test-hold-released"
wait "$PSPID"; rc=$?
wait_for '[ "$(events "done mode=unlock")" -gt $dones ]' 5; finished=$?
wait_for 'all_freed' 5; freed=$?
before=$(report_has "Decrypted a.txt.filekey anyway, since it was almost done.")
post_and_wait screen-locked "cleared by=test-screen"
said=$(both_have "The Mac went to sleep, so FileKey stopped 1 job in progress." "Decrypted a file anyway, since it was almost done.")
named="$(report_has "a.txt") $(logs_have "a.txt")"; lines=$(report_count)
press_ok
check '[ $held = 0 ] && [ $rc = 0 ] && [ $finished = 0 ] && [ $freed = 0 ] && [ "$before" = yes ] && [ "$(events "cleared by=test-screen kept=2")" = $((kept + 1)) ] && [ "$said" = yes ] && [ "$named" = "no no" ] && [ "$lines" = 2 ]' \
  "sleep just after an unlocked file is renamed into place, then a screen lock: both windows still say that a file was decrypted anyway, without its name" \
  "held=$held rc=$rc finished=$finished freed=$freed before=$before said=$said named=$named lines=$lines"

echo "== a screen lock while stopped work is still finishing"
# A stop takes hold at the work's next chunk, but a slow disk can keep a read or write going for a while first. A
# screen lock clears every name FileKey has shown, so a row still up while stopped work finishes says only that it's
# stopping. FKTestHoldAt=publish holds the work just before its rename, as such a disk would.
mkdir -p "$W/held" && printf 'one\n' > "$W/held/a.txt"
holds=$(events "test-hold held at=publish")
defaults write "$BID" FKTestHoldAt publish
"$PS" "$LOCK_SVC" "$W/held/a.txt" --wait 2 > /dev/null &
PSPID=$!
wait_for '[ "$(events "test-hold held at=publish")" -gt $holds ]' 10; held=$?
defaults delete "$BID" FKTestHoldAt
wait_for 'shown_lines | tail -n 1 | grep -qF "“*”"' 5; named=$?
post_and_wait stop "stop by=test "
post_and_wait screen-locked "cleared by=test-screen"
wait_for '[ "$(shown_lines | tail -n 1)" = "rows=1 | Stopping… bar=busy" ]' 3; nameless=$?
post_and_wait hold-release "test-hold-released"
wait "$PSPID"
wait_for 'all_freed' 5; freed=$?
wait_for 'cleared' 5; gone=$?
press_ok
check '[ $held = 0 ] && [ $named = 0 ] && [ $nameless = 0 ] && [ $freed = 0 ] && [ $gone = 0 ] && [ ! -e "$W/held/a.txt.filekey" ] && only_in "$W/held" a.txt' \
  "a screen lock while stopped work is still finishing (held just before its rename): its row names nothing from then on, it goes once the work ends, and nothing is written"

echo "== crash cleanup"
defaults delete "$BID" FKTestSlowMs
"$PS" "$LOCK_SVC" "$W/big/big.bin" --expect "$W/big/big.bin.filekey" > /dev/null
mkdir -p "$W/crash" && mv "$W/big/big.bin.filekey" "$W/crash/"
defaults write "$BID" FKTestSlowMs -int 20
# On a disk that clones files (this one), what an unlock writes has no name until it's done, so a crash leaves nothing.
before=$(events "request mode=unlock")
open -g -a "$APP" "$W/crash/big.bin.filekey"
if wait_for 'started unlock $before' 10; then
  paths="$(ledger_paths)"
  pkill -9 -x FileKeyTest
  wait_for '! running' 5
  wait_for ls_gone 5
  check '! running && [ -z "$paths" ] && [ "$(ledger_count)" = 0 ] && only_in "$W/crash" big.bin.filekey' \
    "a crash in the middle of an unlock on a disk that clones files leaves nothing: what it wrote had no name yet, and the ledger is empty"
  sweeps=$(events "sweep ")
  open -g "$APP"
  wait_for '[ "$(events "sweep ")" -gt $sweeps ]' 15
  check '[ "$(latest "sweep ")" = "removed=0" ] && [ "$(ledger_count)" = 0 ] && only_in "$W/crash" big.bin.filekey' \
    "...and the next launch's sweep has nothing to remove ($(latest "sweep "))"
else
  fail "crash cleanup: the unlock never started"
fi
# On other disks (FKTestNoClone stands in for one), it writes in a temp folder recorded in the ledger.
defaults write "$BID" FKTestNoClone -bool true
before=$(events "request mode=unlock")
open -g -a "$APP" "$W/crash/big.bin.filekey"
if wait_for 'started unlock $before' 10; then
  paths="$(ledger_paths)"
  pkill -9 -x FileKeyTest
  wait_for '! running' 5
  wait_for ls_gone 5
  check '! running && [ -n "$paths" ] && ! all_gone "$paths" && [ ! -e "$W/crash/big.bin" ]' \
    "a crash in the middle of an unlock on a disk that doesn't clone files leaves half-written plaintext in a temp folder, recorded in the ledger"
  sweeps=$(events "sweep ")
  open -g "$APP"
  wait_for '[ "$(events "sweep ")" -gt $sweeps ]' 15
  check '[ "$(latest "sweep ")" = "removed=1" ] && all_gone "$paths" && [ "$(ledger_count)" = 0 ] && only_in "$W/crash" big.bin.filekey' \
    "the next launch removes it (in the background), and nothing was published"
  check '[ "$(logs_have "Removed 1 leftover temporary folder.")" = yes ]' \
    "...and the Logs window says it removed a leftover temporary folder"
else
  fail "crash cleanup on a disk that doesn't clone files: the unlock never started"
fi
defaults delete "$BID" FKTestNoClone

echo "== quitting"
defaults write "$BID" FKTestSlowMs -int 15
# Quit during a file's unlock, then FileKey is opened again for the lock after it.
mkdir -p "$W/qu0" "$W/qu" && cp "$W/big/big.bin" "$W/qu0/" && "$MAC/build-test/fkcli" lock "$TESTKEY" "$W/qu0/big.bin" > /dev/null 2>&1 \
  && mv "$W/qu0/big.bin.filekey" "$W/qu/" && rm -rf "$W/qu0"
stops=$(events "stop by=quit jobs=1"); before=$(events "request mode=unlock"); cleans=$(events "quit cleaned=yes")
"$PS" "$UNLOCK_SVC" "$W/qu/big.bin.filekey" --wait 2 > /dev/null &
PSPID=$!
if wait_for 'started unlock $before' 10; then
  paths="$(ledger_paths)"
  "$PS" --post "$BID.quit" > /dev/null
  wait_for '! running' 15
  check '! running && [ "$(events "stop by=quit jobs=1")" = $((stops + 1)) ] && [ "$(events "quit cleaned=yes")" = $((cleans + 1)) ] && all_gone "$paths" && only_in "$W/qu" big.bin.filekey && [ "$(ledger_count)" = 0 ]' \
    "Quit during a file's unlock stops it, waits for what it wrote to be removed, then quits"
else
  fail "Quit during an unlock: the unlock never started"
fi
wait "$PSPID"
n=$(events "launched"); open -g "$APP"; wait_for '[ "$(events "launched")" -gt $n ]' 15
stops=$(events "stop by=quit jobs=1"); before=$(events "request mode=lock"); cleans=$(events "quit cleaned=yes")
"$PS" "$LOCK_SVC" "$W/big/big.bin" --wait 2 > /dev/null &
PSPID=$!
if wait_for 'started lock $before' 10; then
  paths="$(ledger_paths)"
  background; inactive=$?
  "$PS" --post "$BID.quit" > /dev/null
  wait_for '! running' 15
  check '[ $inactive = 0 ] && ! running && [ "$(events "stop by=quit jobs=1")" = $((stops + 1)) ] && [ "$(events "quit cleaned=yes")" = $((cleans + 1)) ] && [ ! -e "$W/big/big.bin.filekey" ] && all_gone "$paths" && only_in "$W/big" big.bin && [ "$(ledger_count)" = 0 ]' \
    "Quit in the background during a lock stops it, waits for what it wrote to be removed, then quits"
else
  fail "Quit during a lock: the lock never started"
fi
wait "$PSPID"
# Quit while stopped work can't finish in time (each chunk held 7 s, and work stops only between chunks; a named temp
# file, as on a disk that doesn't clone files): FileKey waits 5 seconds, then quits anyway. What it wrote is left in
# its recorded temp folder, nothing is published, and the next launch removes it.
defaults write "$BID" FKTestNoClone -bool true
defaults write "$BID" FKTestSlowMs -int 7000
mkdir -p "$W/qt" && cp "$W/qu/big.bin.filekey" "$W/qt/"
n=$(events "launched"); open -g "$APP"; wait_for '[ "$(events "launched")" -gt $n ]' 15
before=$(events "request mode=unlock"); timeouts=$(events "quit cleaned=timeout")
"$PS" "$UNLOCK_SVC" "$W/qt/big.bin.filekey" --wait 2 > /dev/null &
PSPID=$!
if wait_for 'started unlock $before' 10; then
  paths="$(ledger_paths)"
  t0=$SECONDS
  "$PS" --post "$BID.quit" > /dev/null
  wait_for '! running' 15; took=$((SECONDS - t0))
  left=$(ledger_count); kept=no; [ -n "$paths" ] && ! all_gone "$paths" && kept=yes
  defaults delete "$BID" FKTestSlowMs; defaults delete "$BID" FKTestNoClone
  check '! running && [ "$(events "quit cleaned=timeout")" = $((timeouts + 1)) ] && [ $took -ge 4 ] && [ $took -le 10 ] && [ "$left" -ge 1 ] && [ $kept = yes ] && only_in "$W/qt" big.bin.filekey' \
    "Quit while stopped work can't finish in time waits 5 seconds, then quits anyway: what it wrote is left in its recorded temp folder, and nothing is published" \
    "took=${took}s left=$left kept=$kept"
  n=$(events "launched"); sweeps=$(events "sweep removed=")
  open -g "$APP"; wait_for '[ "$(events "launched")" -gt $n ]' 15
  wait_for '[ "$(events "sweep removed=")" -gt $sweeps ]' 10
  check '[ "$(latest "sweep ")" = "removed=1" ] && all_gone "$paths" && [ "$(ledger_count)" = 0 ] && only_in "$W/qt" big.bin.filekey' \
    "...and the next launch removes it"
  quit_app
else
  defaults delete "$BID" FKTestSlowMs; defaults delete "$BID" FKTestNoClone
  fail "Quit with work that can't stop in time: the unlock never started"
fi
wait "$PSPID"

echo "== the welcome window on the first launch"
# FileKey's first launch on a Mac (FKWelcomed unset) shows a window a moment after launch, saying where FileKey is
# and how to lock and unlock, unless the launch came with something to do. The run so far had the note set, as
# after a first launch. Opened from this script, a launching FileKey isn't made the active app (a double-click on it
# would be), so the window comes up on top without taking the keyboard; opening FileKey again brings it forward,
# as a click on the window would.
defaults delete "$BID" FKTestSlowMs > /dev/null 2>&1
welcomed_set() { [ "$(defaults read "$BID" FKWelcomed 2> /dev/null)" = 1 ]; }
wwin() { if [ -n "${1:-}" ]; then post_with welcome-window "$1" "welcome-window-shows"; else post_and_wait welcome-window "welcome-window-shows"; fi; latest "welcome-window-shows "; }
WELCOME="visible=yes | title=Welcome to FileKey | state=welcome | buttons=Let's Go | default=Let's Go | enabled=yes | closable=yes | fits=yes | gap=30 | rows=3 | symbols=3"
# Quit FileKey and launch it again, in the background, as on a first launch (the note cleared first, unless $1 is
# "again"); with a file in $2, open that as it launches, as a double-click on the file does. Waits for the launch.
first_launch() {
  local n; n=$(events "launched")
  quit_app
  if [ "${1:-}" != again ]; then defaults delete "$BID" FKWelcomed > /dev/null 2>&1; fi
  if [ -n "${2:-}" ]; then open -a "$APP" "$2"; else open -g "$APP"; fi
  wait_for '[ "$(events "launched")" -gt $n ]' 15
}
welcome_up() { local n=$1; wait_for '[ "$(events "welcome-window shown state=welcome")" -gt $n ]' 5; }
shown=$(events "welcome-window shown state=welcome")
began=$SECONDS
cover
wait_for 'front_is "$COVER_BID"' 5; covered=$?
first_launch
welcome_up $shown; up=$?
first=$(wwin "Encrypt with FileKey")
active=$(latest "welcome active=")
used=no; [ "$(idle_s)" -lt $((SECONDS - began)) ] && used=yes
check '[ $up = 0 ] && [ "$first" = "$WELCOME | mentions=yes" ] && [ "$active" = no ] && welcomed_set && { { [ $covered = 0 ] && front_is "$COVER_BID"; } || [ $used = yes ]; }' \
  "the first launch shows the welcome window a moment later (where FileKey is, how to lock and unlock), without taking the keyboard from the app in front when FileKey wasn't made the active app" \
  "up=$up first=$first active=$active covered=$covered used=$used front=$(front_app)"
# Opening FileKey again (a double-click, or Spotlight) brings the window forward, with the keyboard, rather than
# the Logs window it would show otherwise.
logs=$(events "logs-window shown")
open -a "$APP"
wait_for 'in_front' 3; front=$?
now=$(wwin)
used=no; [ "$(idle_s)" -lt $((SECONDS - began)) ] && used=yes
check '[ "${now%% | title=*}" = "visible=yes" ] && [ "$(events "logs-window shown")" = $logs ] && { [ $front = 0 ] || [ $used = yes ]; }' \
  "...opening FileKey again while it's up brings it forward with the keyboard, not the Logs window" \
  "now=$now front=$front used=$used front_app=$(front_app)"
# Let's Go closes it, and the app that was in front before FileKey came forward gets the keyboard back. A click in
# another app meanwhile takes the keyboard there instead; then FileKey not keeping it is all that can be checked.
backs=$(events "front handed-back ok=yes")
post_with welcome-press "Let's Go" "test-welcome-press pressed="; pressed=$(latest "test-welcome-press pressed=")
wait_for '[ "$(latest "welcome-window closed by=")" = ok ]' 3; closed=$?
wait_for '[ "$(events "front handed-back ok=yes")" -gt $backs ]' 2; handed=$?
wait_for 'front_is "$COVER_BID"' 3; returned=$?
after=$(wwin)
BACK_OK='[ $covered = 0 ] && [ $handed = 0 ] && [ $returned = 0 ]'
used=no; [ "$(idle_s)" -lt $((SECONDS - began)) ] && used=yes
check '[ "$pressed" = yes ] && [ $closed = 0 ] && [ "${after%% | title=*}" = "visible=no" ] && { eval "$BACK_OK" || { [ $used = yes ] && ! in_front; }; }' \
  "...and pressing Let's Go closes it and gives the keyboard back to the app that was in front before" \
  "pressed=$pressed closed=$closed after=$after covered=$covered handed=$handed returned=$returned used=$used front=$(front_app)"
if [ $used = yes ] && ! eval "$BACK_OK"; then skip "the Mac was in use, so only FileKey not keeping the keyboard was checked"; fi
pkill -x FileKeyTestCover
# Once only.
n=$(events "welcome")
first_launch again; launched=$?
sleep 2
check '[ $launched = 0 ] && [ "$(events "welcome")" = $n ] && welcomed_set' \
  "...once only: the next launch shows no welcome window" \
  "launched=$launched"
# A first launch that comes to open a locked file (a double-click on it) is about that file: no welcome window,
# then or later.
mkdir -p "$W/wl" && cp "$W/$NAME.filekey" "$W/wl/"
n=$(events "welcome"); skips=$(events "welcome skipped for=")
# (all_freed can't be used from here on: the crash and the quit above each ended a request whose key was never
# marked as freed, as they're meant to. These count only this section's keys.)
vias=$(events "key via="); drops=$(events "key-dropped")
first_launch "" "$W/wl/$NAME.filekey"
wait_for '[ -e "$W/wl/$NAME" ]' 10; opened=$?
wait_for '[ "$(events "key-dropped")" -gt $drops ]' 3
sleep 1.5
check '[ $opened = 0 ] && cmp -s "$W/wl/$NAME" "$W/$NAME" && [ "$(events "key via=")" = $((vias + 1)) ] && [ "$(events "key-dropped")" = $((drops + 1)) ] && [ "$(events "welcome skipped for=")" = $((skips + 1)) ] && [ "$(events "welcome")" = $((n + 1)) ] && welcomed_set' \
  "a first launch that opens a locked file shows no welcome window: the file just opens ($(latest "welcome skipped "))"
# So is a first launch for a lock from Finder: with FileKey not running, the request starts it, and arrives just
# after launch, within the moment the window waits for one.
quit_app
defaults delete "$BID" FKWelcomed > /dev/null 2>&1
mkdir -p "$W/ws" && cp "$W/$NAME" "$W/ws/"
n=$(events "welcome"); skips=$(events "welcome skipped for="); launches=$(events "launched")
vias=$(events "key via="); drops=$(events "key-dropped")
"$PS" "$LOCK_SVC" "$W/ws/$NAME" --expect "$W/ws/$NAME.filekey" > /dev/null; rc=$?
wait_for '[ "$(events "key-dropped")" -gt $drops ]' 3
sleep 1.5
check '[ $rc = 0 ] && [ "$(events "launched")" = $((launches + 1)) ] && [ "$(events "key via=")" = $((vias + 1)) ] && [ "$(events "key-dropped")" = $((drops + 1)) ] && [ "$(events "welcome skipped for=")" = $((skips + 1)) ] && [ "$(events "welcome")" = $((n + 1)) ] && welcomed_set' \
  "a first launch for a lock from Finder (the request starts FileKey) shows no welcome window: the lock just goes on ($(latest "welcome skipped "))" \
  "rc=$rc launched=$(( $(events "launched") - launches )) keys=$(( $(events "key via=") - vias )) freed=$(( $(events "key-dropped") - drops )) welcome=$(grep -o "event welcome.*" "$W/events.log" | tail -n +$((n + 1)) | cut -c1-60 | tr '\n' ';')"
# A lock from Finder while it's up closes it (that person has found their way), and the lock goes on as usual.
mkdir -p "$W/wr" && cp "$W/$NAME" "$W/wr/"
shown=$(events "welcome-window shown state=welcome"); setups=$(events "setup-window shown")
first_launch
welcome_up $shown; up=$?
vias=$(events "key via="); drops=$(events "key-dropped")
"$PS" "$LOCK_SVC" "$W/wr/$NAME" --expect "$W/wr/$NAME.filekey" > /dev/null; rc=$?
wait_for '[ "$(events "key-dropped")" -gt $drops ]' 3
check '[ $up = 0 ] && [ $rc = 0 ] && [ "$(latest "welcome-window closed by=")" = request ] && [ "$(events "setup-window shown")" = $setups ] && [ "$(events "key via=")" = $((vias + 1)) ] && [ "$(events "key-dropped")" = $((drops + 1)) ]' \
  "Encrypt with FileKey from Finder while the welcome window is up closes it, and the lock goes on as usual" \
  "up=$up rc=$rc by=$(latest "welcome-window closed by=") keys=$(( $(events "key via=") - vias )) freed=$(( $(events "key-dropped") - drops ))"

# Something of FileKey's begun in the moment before the window would open (Encrypt Files… picked at once): no welcome
# window, then or later.
shown=$(events "welcome-window shown state=welcome"); skips=$(events "welcome skipped for=busy"); choosers=$(events "chooser mode=lock")
first_launch
"$PS" --post-now "$BID.choose-lock" > /dev/null
wait_for '[ "$(events "chooser mode=lock")" -gt $choosers ]' 3; opened=$?
wait_for '[ "$(events "welcome skipped for=busy")" -gt $skips ]' 3; skipped=$?
post_and_wait choose-close "test-close-chooser open="
sleep 1
check '[ $opened = 0 ] && [ $skipped = 0 ] && [ "$(events "welcome-window shown state=welcome")" = $shown ] && welcomed_set' \
  "a first launch where something of FileKey's began first (Encrypt Files… picked at once) shows no welcome window, then or later" \
  "opened=$opened skipped=$skipped"

echo "== Open at Login"
# On by default: the first launch turns it on, once (FKOpenAtLoginSet), and from then on the person's choice stands.
# A test build never touches the Mac's real Login Items: it has a stand-in, kept in its own preferences
# (FKTestLoginItem: on, off or needs-approval), and FKTestLoginItemAnswer plays macOS's other answers: fail, and
# for turning it on, needs-approval, or denied (an error, but left waiting for approval, as macOS does once the
# person has turned FileKey off in Login Items).
login_item() { defaults read "$BID" FKTestLoginItem 2> /dev/null || echo unset; }
login_set() { [ "$(defaults read "$BID" FKOpenAtLoginSet 2> /dev/null)" = 1 ]; }
# The items the menu shows checked, as it would open now.
checked() { post_and_wait menu "menu option=1" && latest "menu-on option=0 items="; }
pick_login() { post_with menu-pick "Open at Login" "login-item picked " && latest "login-item picked "; }
quit_app
defaults delete "$BID" FKOpenAtLoginSet > /dev/null 2>&1
defaults delete "$BID" FKTestLoginItem > /dev/null 2>&1
first_launch again
first=$(latest "login-item default ")
check '[ "$first" = "state=on" ] && [ "$(login_item)" = on ] && login_set && [ "$(checked)" = "Open at Login" ]' \
  "the first launch turns on Open at Login, and the menu shows it checked" \
  "first=$first item=$(login_item) checked=$(checked)"
forwards=$(events "come-forward active=")
off=$(pick_login); off_item=$(login_item); off_checked=$(checked)
on=$(pick_login); on_item=$(login_item); on_checked=$(checked)
sleep 1.5
check '[ "$off" = "from=on state=off" ] && [ "$off_item" = off ] && [ -z "$off_checked" ] && [ "$on" = "from=off state=on" ] && [ "$on_item" = on ] && [ "$on_checked" = "Open at Login" ] && [ "$(events "come-forward active=")" = $forwards ]' \
  "Open at Login in the menu turns it off and on again, with the checkmark following, and doesn't bring FileKey to the front" \
  "off=$off/$off_item/[$off_checked] on=$on/$on_item/[$on_checked] forwards=$(( $(events "come-forward active=") - forwards ))"
off=$(pick_login)
first_launch again
again=$(latest "login-item default ")
check '[ "$off" = "from=on state=off" ] && [ "$again" = "skipped for=set state=off" ] && [ "$(login_item)" = off ] && [ -z "$(checked)" ]' \
  "...once only: turned off, it stays off when FileKey opens again" \
  "off=$off again=$again item=$(login_item)"
defaults write "$BID" FKTestLoginItemAnswer needs-approval
waits=$(pick_login); still=$(pick_login); waiting_checked=$(checked)
defaults write "$BID" FKTestLoginItem off
defaults write "$BID" FKTestLoginItemAnswer denied
shown=$(events "logs-window shown")
denied=$(pick_login)
defaults delete "$BID" FKTestLoginItemAnswer
check '[ "$waits" = "from=off state=needs-approval opened=settings" ] && [ "$still" = "from=needs-approval state=needs-approval opened=settings" ] && [ -z "$waiting_checked" ] && [ "$denied" = "from=off state=needs-approval failed=test#2 opened=settings" ] && [ "$(events "logs-window shown")" = $shown ]' \
  "Open at Login waiting for the person to allow it: picking it opens Login Items in System Settings (not in a test build), again while it waits, and it isn't checked meanwhile; so does one macOS turns down but leaves waiting, with no message" \
  "waits=$waits still=$still checked=$waiting_checked denied=$denied shown=$(( $(events "logs-window shown") - shown ))"
defaults write "$BID" FKTestLoginItem off
defaults write "$BID" FKTestLoginItemAnswer fail
shown=$(events "logs-window shown")
failed=$(pick_login)
defaults delete "$BID" FKTestLoginItemAnswer
said=$(logs_have "Couldn't turn on Open at Login. You can add FileKey in System Settings under Login Items.")
check '[ "$failed" = "from=off state=off failed=test#1" ] && [ "$(login_item)" = off ] && [ "$(events "logs-window shown")" = $((shown + 1)) ] && [ "$said" = yes ]' \
  "Open at Login that macOS won't turn on stays off, and the Logs window opens to say so and where to add FileKey instead" \
  "failed=$failed item=$(login_item) shown=$(( $(events "logs-window shown") - shown )) said=$said"
# That Logs window was asked for, by the pick.
LOGS_ASKED=$(( ${LOGS_ASKED:-0} + $(events "logs-window shown") - shown ))

echo "== Install"
# Install, which Check for Updates offers when latest.json gives the SHA-256 of the .dmg beside it and this copy can
# replace itself. A test build reads only local files (FKTestUpdateURL, and the FileKey.dmg beside it) and installs
# only test builds (signed ad hoc as app.filekey.mac.test), so the new version here is this test build with a later
# build number, in a .dmg made the way release.sh makes one.
I="$W/inst"
mkdir -p "$I"
OLD_BUILD=$(plist CFBundleVersion)
NEW_BUILD=20991231.2359
# The version the last install brings, so the window after it has What's new lines to list.
NEXT_VERSION=99.1
# make_dmg <name> <build> [other-id | changed | new-macos | next]: a copy of the test build with that build number,
# signed ad hoc, in $I/<name>/FileKey.dmg; or signed under another identifier, changed after signing, needing macOS 99,
# or as version $NEXT_VERSION.
make_dmg() {
  local d="$I/$1" s="$I/$1-stage" a
  rm -rf "$d" "$s" && mkdir -p "$d" "$s"
  a="$s/FileKey Test.app"
  ditto "$APP" "$a"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $2" "$a/Contents/Info.plist"
  if [ "${3:-}" = new-macos ]; then /usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion 99.0" "$a/Contents/Info.plist"; fi
  if [ "${3:-}" = next ]; then /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $NEXT_VERSION" "$a/Contents/Info.plist"; fi
  if [ "${3:-}" = other-id ]; then
    codesign --force --sign - --identifier app.filekey.mac.other "$a" 2> /dev/null
  else
    codesign --force --sign - "$a" 2> /dev/null
  fi
  if [ "${3:-}" = changed ]; then printf '\n' >> "$a/Contents/Info.plist"; fi
  ln -s /Applications "$s/Applications"
  hdiutil create -quiet -fs HFS+ -format UDZO -volname FileKey -srcfolder "$s" "$d/FileKey.dmg"
  rm -rf "$s"
}
# feed <name> <build> [sha256 | none] [version]: latest.json beside $I/<name>/FileKey.dmg, listing this version (or
# the one given) at that build with the .dmg's SHA-256 (or the one given, or none), named for Check for Updates.
feed() {
  local sum=${3:-} version=${4:-$app_version}
  mkdir -p "$I/$1"
  if [ -z "$sum" ]; then sum=$(shasum -a 256 "$I/$1/FileKey.dmg" | cut -c1-64); fi
  if [ "$sum" = none ]; then
    printf '{"version":"%s","build":"%s","url":"https://filekey.app/mac/"}\n' "$version" "$2" > "$I/$1/latest.json"
  else
    printf '{"version":"%s","build":"%s","url":"https://filekey.app/mac/","sha256":"%s"}\n' "$version" "$2" "$sum" > "$I/$1/latest.json"
  fi
  defaults write "$BID" FKTestUpdateURL "file://$I/$1/latest.json"
}
# feed_next: feed for the "next" .dmg, version $NEXT_VERSION, with What's new lines for it and for this version (which
# both windows leave out: the new version is told which one it came from).
feed_next() {
  feed next "$NEW_BUILD" "" "$NEXT_VERSION"
  python3 - "$I/next/latest.json" "$app_version" "$NEXT_VERSION" <<'PY'
import json, sys
path, here, nxt = sys.argv[1:4]
d = json.load(open(path))
d["whatsNew"] = [{"version": nxt, "changes": ["Next A", "Next B"]}, {"version": here, "changes": ["This one"]}]
json.dump(d, open(path, "w"))
PY
}
# Check for Updates, leaving its window up: offered is its answer, offer_shown the window.
offer() {
  offered=none; offer_shown=none
  if post_and_wait check-updates "update-check result="; then
    offered=$(latest "update-check result="); offer_shown=$(latest "update-window ")
  fi
}
# press_update <button> <seconds> <event>: press the update window's button, and wait that long for the event after it:
# ended is what that event says, ended_shown the window then.
press_update() {
  local ev=$3 n; n=$(events "$ev")
  "$PS" --post-with "$BID.update-press" "$1" > /dev/null
  ended=none; ended_shown=none
  if wait_for '[ "$(events "$ev")" -gt $n ]' "$2"; then ended=$(latest "$ev"); ended_shown=$(latest "update-window "); fi
}
# try_install <name> <build> [sha256] [version]: offer what feed lists, press Install, and see how it ends.
try_install() {
  feed "$@"
  offer
  press_update Install 30 "update-install result="
  post_and_wait close-updates "test-close-updates open="
}
make_dmg good "$NEW_BUILD"
make_dmg next "$NEW_BUILD" next
feed good "$NEW_BUILD"
# First where the build put it, in the repository: inside a folder macOS asks about before an app changes anything
# there (the Documents folder, say) or on any disk but the Mac's own, Install isn't offered, since the swap would wait
# for that question and FileKey with it; Download is, and the Logs window says what to do instead. Anywhere else,
# Install is.
guarded=no
for g in "$HOME/Desktop" "$HOME/Documents" "$HOME/Downloads" "$HOME/Library/Mobile Documents" "$HOME/Library/CloudStorage"; do
  r=$(cd "$g" 2> /dev/null && pwd -P) || continue
  case "$(cd "$(dirname "$APP")" && pwd -P)/" in "$r/"*) guarded=yes ;; esac
done
# The Mac's own disk is the one with Applications and the home folder.
disk=$(stat -f %d "$(dirname "$APP")")
[ "$disk" = "$(stat -f %d /Applications)" ] || [ "$disk" = "$(stat -f %d "$HOME")" ] || guarded=yes
want=yes; [ $guarded = yes ] && want=protected
offer
post_and_wait close-updates "test-close-updates open=yes"
said=$(logs_have "To install updates from FileKey, move FileKey to your Applications folder and open it from there.")
check '[ "$offered" = "newer page=given install=$want" ] && { [ $guarded = no ] || { [ "${offer_shown% | gap=*}" = "visible=yes | headline=A new version is available | buttons=Not Now,Download | spinner=no" ] && [ "$said" = yes ]; }; }' \
  "from a folder macOS asks about before an app changes anything there (Desktop, Documents, Downloads, cloud storage), the update window offers Download, not Install, and the Logs window says to move FileKey to Applications; elsewhere, Install (the build here: guarded=$guarded)" \
  "offered=$offered shown=$offer_shown said=$said"
# The rest runs with FileKey moved into a folder of this run's own, which macOS doesn't ask about.
quit_app
mkdir -p "$W/apps"
"$LSREG" -u "$APP" > /dev/null 2>&1
mv "$APP" "$W/apps/" || exit 1
APP="$W/apps/$(basename "$APP")"
"$LSREG" -f "$APP" && "$PBS" -update
n=$(events "launched"); open -g "$APP"; wait_for '[ "$(events "launched")" -gt $n ]' 15
offer
post_and_wait close-updates "test-close-updates open=yes"
check '[ "$offered" = "newer page=given install=yes" ] && [ "${offer_shown% | gap=*}" = "visible=yes | headline=A new version is available | buttons=Not Now,Install | spinner=no" ] && [ "${offer_shown##*| detail=}" = "Build $NEW_BUILD is ready to install. You have build $OLD_BUILD." ]' \
  "with the .dmg's SHA-256 listed, the update window offers Install and Not Now" "offered=$offered shown=$offer_shown"
FAILED="visible=yes | headline=Couldn't install the update | buttons=Not Now,Download | spinner=no"
MISMATCH="The download didn't match the version filekey.app lists. Try again in a few minutes."
UNSIGNED="The download isn't signed by FileKey, so it wasn't installed."
ledger_before=$(ledger_count); results=$(events "update-install result=")
try_install good "$NEW_BUILD" "$(printf '0%.0s' {1..64})"
f_sum=$ended; s_sum=$ended_shown
try_install good 20991231.2358
f_build=$ended
try_install good "$NEW_BUILD" "" 9.9
f_version=$ended
make_dmg other "$NEW_BUILD" other-id
try_install other "$NEW_BUILD"
f_other=$ended; s_other=$ended_shown
make_dmg changed "$NEW_BUILD" changed
try_install changed "$NEW_BUILD"
f_changed=$ended
make_dmg macos "$NEW_BUILD" new-macos
try_install macos "$NEW_BUILD"
f_macos=$ended; s_macos=$ended_shown
mkdir -p "$I/junk" && echo 'not a disk image' > "$I/junk/FileKey.dmg"
try_install junk "$NEW_BUILD"
f_junk=$ended
try_install nodmg "$NEW_BUILD" "$(printf 'a%.0s' {1..64})"
f_nodmg=$ended
feed good "$NEW_BUILD" none
offer
post_and_wait close-updates "test-close-updates open=yes"
check '[ "$f_sum" = "failed reason=checksum" ] && [ "${s_sum% | gap=*}" = "$FAILED" ] && [ "${s_sum##*| detail=}" = "$MISMATCH" ] && [ "$f_build" = "failed reason=version" ] && [ "$f_version" = "failed reason=version" ]' \
  "a download whose SHA-256 isn't the one listed, or whose app isn't the very version and build listed, isn't installed: the window says it didn't match, and offers Download" \
  "sum=$f_sum build=$f_build version=$f_version shown=$s_sum"
check '[ "$f_other" = "failed reason=signature" ] && [ "${s_other% | gap=*}" = "$FAILED" ] && [ "${s_other##*| detail=}" = "$UNSIGNED" ] && [ "$f_changed" = "failed reason=signature" ]' \
  "an app signed under another name, or changed after it was signed, isn't installed: the window says it isn't signed by FileKey" \
  "other=$f_other changed=$f_changed shown=$s_other"
check '[ "$f_macos" = "failed reason=system" ] && [ "${s_macos% | gap=*}" = "visible=yes | headline=Couldn'"'"'t install the update | buttons=OK | spinner=no" ] && [ "${s_macos##*| detail=}" = "FileKey $app_version needs macOS 99.0 or later." ]' \
  "one that needs a newer macOS than this Mac's isn't installed, and the window says which, with OK" "macos=$f_macos shown=$s_macos"
check '[ "$f_junk" = "failed reason=unreadable" ] && [ "$f_nodmg" = "failed reason=download" ] && [ "$(events "update-install result=")" = $((results + 8)) ] && [ "$(events "update-install result=installed")" = 0 ] && [ "$(plist CFBundleVersion)" = "$OLD_BUILD" ] && [ "$(ledger_count)" = "$ledger_before" ] && running' \
  "a download that isn't a disk image with the app in it, or that isn't there, isn't installed either; and none of these changes the app or leaves a temp folder" \
  "junk=$f_junk nodmg=$f_nodmg results=$(( $(events "update-install result=") - results )) build=$(plist CFBundleVersion) ledger=$ledger_before/$(ledger_count)"
check '[ "$offered" = "newer page=given install=no-sha" ] && [ "${offer_shown% | gap=*}" = "visible=yes | headline=A new version is available | buttons=Not Now,Download | spinner=no" ] && [ "${offer_shown##*| detail=}" = "Build $NEW_BUILD is ready to download. You have build $OLD_BUILD." ]' \
  "with no SHA-256 listed, the window offers Download instead of Install" "offered=$offered shown=$offer_shown"
# One that takes its time (FKTestInstallDelayMs): the window says it's installing, with a spinner and Cancel, and
# Cancel stops it, with nothing changed and nothing after.
feed good "$NEW_BUILD"
defaults write "$BID" FKTestInstallDelayMs -int 3000
results=$(events "update-install result=")
offer
press_update Install 5 "update-install started"
working=$ended_shown
press_update Cancel 5 "update-install result="
cancelled=$ended
sleep 3.5
defaults delete "$BID" FKTestInstallDelayMs
check '[ "${working% | gap=*}" = "visible=yes | headline=Installing FileKey $app_version… | buttons=Cancel | spinner=yes" ] && [ "${working##*| detail=}" = "FileKey will reopen when it'"'"'s done." ] && [ "$cancelled" = cancelled ] && [ "$(events "update-install result=")" = $((results + 1)) ] && [ "$(plist CFBundleVersion)" = "$OLD_BUILD" ]' \
  "while it installs, the window says so, with a spinner and Cancel, and Cancel stops it with nothing changed" \
  "working=$working cancelled=$cancelled results=$(( $(events "update-install result=") - results ))"
echo "== Install: waiting for work in progress, then reopening as the new version"
# A lock held just before its rename (FKTestHoldAt=publish) is the work in progress.
mkdir -p "$W/inst-held" && printf 'one\n' > "$W/inst-held/a.txt"
holds=$(events "test-hold held at=publish")
defaults write "$BID" FKTestHoldAt publish
"$PS" "$LOCK_SVC" "$W/inst-held/a.txt" --wait 2 > /dev/null &
PSPID=$!
wait_for '[ "$(events "test-hold held at=publish")" -gt $holds ]' 10; held=$?
defaults delete "$BID" FKTestHoldAt
held_ledger=$(ledger_count)
offer
press_update Install 30 "update-install waiting"
waiting=$ended_shown
staged_ledger=$(ledger_count)
press_update Cancel 5 "update-install result="
cancelled=$ended
check '[ $held = 0 ] && [ "${waiting% | gap=*}" = "visible=yes | headline=Installing FileKey $app_version… | buttons=Cancel | spinner=yes" ] && [ "${waiting##*| detail=}" = "FileKey will reopen once it'"'"'s done with what it'"'"'s doing." ] && [ "$staged_ledger" = $((held_ledger + 1)) ] && [ "$cancelled" = cancelled ] && [ "$(ledger_count)" = "$held_ledger" ] && [ "$(plist CFBundleVersion)" = "$OLD_BUILD" ]' \
  "with work in progress, the checked new version waits (the window says FileKey will reopen once it's done), and Cancel then removes it with nothing changed" \
  "held=$held waiting=$waiting ledger=$held_ledger/$staged_ledger/$(ledger_count) cancelled=$cancelled"
# The last install brings version $NEXT_VERSION, with What's new lines.
feed_next
offer
next_offer=$offer_shown
launches=$(events "launched")
press_update Install 30 "update-install waiting"
sleep 1
still=$(plist CFBundleVersion)
# The temp folders there are now: the held lock's, and the new version's, where the swap leaves the old copy.
waiting_paths=$(ledger_paths)
post_and_wait hold-release "test-hold-released"
wait "$PSPID"
wait_for '[ "$(events "launched")" -gt $launches ]' 30; relaunched=$?
wait_for '[ "$(events "update-installed build=$NEW_BUILD")" = 1 ]' 5; noted=$?
# Its window waits for the What's new lines (asked for once more, 5 seconds at most).
wait_for '[ "$(events "update-notes count=")" = 1 ]' 10; notes=$?
wait_for '[ "$(ledger_count)" = 0 ]' 10; swept=$?
installed=$(events "update-install result=installed$")
up=$(latest "update-window ")
check '[ "$still" = "$OLD_BUILD" ] && [ $relaunched = 0 ] && [ $noted = 0 ] && [ "$installed" = 1 ] && [ -e "$W/inst-held/a.txt.filekey" ] && [ "$(plist CFBundleVersion)" = "$NEW_BUILD" ] && running' \
  "once the work is done, and not before, the new version takes FileKey's place, and FileKey quits and reopens as it" \
  "still=$still relaunched=$relaunched noted=$noted installed=$installed now=$(plist CFBundleVersion)"
check '[ "${up% | gap=*}" = "visible=yes | headline=FileKey is up to date | buttons=OK | spinner=no" ] && [ "${up##*| detail=}" = "You now have version $NEXT_VERSION (build $NEW_BUILD)." ] && [ $swept = 0 ] && [ -n "$waiting_paths" ] && all_gone "$waiting_paths"' \
  "...says it's up to date, with the version and build it is now, and the old copy is gone, with the temp folder the swap left it in" \
  "up=$up swept=$swept ledger=$(ledger_count) waiting=$(grep -c . <<< "$waiting_paths") gone=$(all_gone "$waiting_paths" && echo yes || echo no)"
check '[ "$(new_of "$next_offer")" = "Next A / Next B" ] && [ "${next_offer##*| detail=}" = "Version $NEXT_VERSION is ready to install. You have $app_version." ] && [ $notes = 0 ] && [ "$(latest "update-notes count=")" = 2 ] && [ "$(new_of "$up")" = "Next A / Next B" ]' \
  "the new version's What's new lines show before Install, and again in the window after FileKey reopens, which leaves out the version it came from" \
  "offer=$next_offer notes=$notes up=$up"
post_and_wait close-updates "test-close-updates open=yes"
# A check chosen while the window after an update still waits for its What's new lines (here they take 2 seconds, and
# so does the check): the lines, once in, never replace the check's window.
defaults write "$BID" FKUpdatedTo "$NEW_BUILD"
defaults write "$BID" FKUpdatedFrom "$app_version"
defaults write "$BID" FKTestUpdateDelayMs -int 2000
skips=$(events "update-notes skipped=busy"); answers=$(events "update-check result=")
post_and_wait note-update "test-note-update"
post_and_wait check-updates "update-check started"
wait_for '[ "$(events "update-check result=")" -gt $answers ]' 8
wait_for '[ "$(events "update-notes skipped=busy")" -gt $skips ]' 8; skipped=$?
sleep 0.5
raced=$(latest "update-window ")
defaults delete "$BID" FKTestUpdateDelayMs
check '[ $skipped = 0 ] && [ "${raced% | gap=*}" = "visible=yes | headline=FileKey is up to date | buttons=OK | spinner=no" ] && [ "${raced##*| detail=}" = "You have version $NEXT_VERSION (build $NEW_BUILD)." ]' \
  "a check chosen while the window after an update waits for its What's new lines keeps the window: the lines, once in, don't replace it" \
  "skipped=$skipped raced=$raced"
post_and_wait close-updates "test-close-updates open=yes"
defaults delete "$BID" FKTestUpdateURL

echo "== privacy"
sleep 1
# Only the event codes go there: the Logs window's lines, which name files, don't go at all.
said=$(grep "FileKeyTest\[" "$W/events.log" | grep -vc '\] event ')
check '! grep -q "fk-private-name" "$W/events.log" && grep -q "event done" "$W/events.log" && [ "$said" = 0 ]' \
  "the system log has the event codes and nothing else: no file names, and none of the Logs window's lines ($said other)"
# Debug level is shown live (as this run does) and not kept on disk unless an administrator sets macOS to. Every
# line FileKey wrote is at that level.
types=$(grep "FileKeyTest\[" "$W/events.log" | awk '{ print $3 }' | sort -u | tr '\n' ' ')
check '[ "$types" = "Db " ]' \
  "everything FileKey writes to the system log is at debug level, which macOS doesn't keep on disk unless an administrator sets it to (${types% })"
# No log file of its own either, nor a crash report: nothing with FileKey in its path written under ~/Library/Logs.
written=$(find "$HOME/Library/Logs" -newer "$W/start" -type f -ipath '*filekey*' 2> /dev/null)
check '[ -z "$written" ]' \
  "no log file: nothing written under ~/Library/Logs" "$written"
check '[ "$(events "logs-window shown")" = "${LOGS_ASKED:-0}" ]' \
  "locking and unlocking never opened the Logs window (only the passkey match check did, as it should)"

echo
if grep -q "by=screen\|by=sleep" "$W/events.log" || screen_locked; then
  echo "NOTE  the screen locked or the Mac slept during the run, which stops FileKey's work; rerun if anything failed"
fi
if [ "$FAILS" = 0 ]; then echo "services: ALL PASS$([ $SKIPS -gt 0 ] && echo ", $SKIPS part(s) skipped while the Mac was in use")"; else echo "services: $FAILS FAILURE(S)"; grep "event " "$W/events.log" | cut -c1-160 | tail -60; exit 1; fi
