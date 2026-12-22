#!/bin/bash
# Interop check: the Swift core (fkcli) and the TypeScript reference core open each other's files,
# byte for byte where the format is deterministic, both refuse the same broken files with the same
# codes, and the Swift side never leaves partial output or temp folders behind. Also recovery codes:
# both cores make the same ones, read each other's and refuse the same broken ones, and (Swift only) the
# app's recovery code window reads typed text as it should and checks a code against a file.
# Locked folders come back as folders, built out of sight and checked against what was locked, or as their zip
# when that can't be done exactly (Tests/zipcraft.py makes the zips for each case). Also another disk (an APFS
# disk image), an exFAT one, an HFS+ one and a FAT one, and a WebDAV share, served by macOS's own web server to this Mac
# alone.
# Needs bun, hdiutil, httpd and the reference/ checkout next to mac/. Run: bash mac/Tests/interop.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
MAC="$(dirname "$HERE")"
REF="$(cd "$MAC/../reference" && pwd)"
W="$(mktemp -d "${TMPDIR:-/tmp}/fk-interop.XXXXXX")"
MNT=""
XMNT=""
HMNT=""
FMNT=""
DMNT=""
DPID=""
cleanup() {
  local m
  if [ -n "$DMNT" ]; then umount -f "$DMNT" > /dev/null 2>&1; fi
  if [ -n "$DPID" ]; then kill "$DPID" 2> /dev/null; fi
  for m in "$MNT" "$XMNT" "$HMNT" "$FMNT"; do if [ -n "$m" ]; then hdiutil detach -quiet -force "$m" > /dev/null 2>&1; fi; done
  for m in "$W/omnt" "$W/omnt2"; do if [ -d "$m" ]; then hdiutil detach -quiet -force "$m" > /dev/null 2>&1; fi; done
  rm -rf "$W"
}
trap cleanup EXIT

ALICE=$(printf '11%.0s' {1..32})
BOB=$(printf '22%.0s' {1..32})
EVE=$(printf '33%.0s' {1..32})
FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS + 1)); }
check() { if eval "$1"; then pass "$2"; else fail "$2"; fi; }
jget() { python3 -c 'import json,sys; print(json.loads(sys.argv[1])[sys.argv[2]])' "$1" "$2" 2>/dev/null; }
# hasheq <a> <b>: both are SHA-256 hashes (64 hex digits) and the same, so two that failed (empty) never match
hasheq() { [[ "$1" =~ ^[0-9a-f]{64}$ ]] && [ "$1" = "$2" ]; }
jeq() { python3 -c 'import json,sys; sys.exit(0 if json.loads(sys.argv[1]).get(sys.argv[2]) == json.loads(sys.argv[3]) else 1)' "$1" "$2" "$3" 2>/dev/null; }
expect() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]][sys.argv[3]])' "$W/ts/expected.json" "$1" "$2"; }
TS() { bun "$HERE/ts-helper.ts" "$@"; }
now() { python3 -c 'import time; print(time.time())'; }
secs() { python3 -c 'import sys; print(f"{float(sys.argv[2]) - float(sys.argv[1]):.2f}s")' "$1" "$2"; }
# peak <file>: the peak memory footprint, in bytes, that `/usr/bin/time -l -o <file>` wrote (empty if none)
peak() { awk '/peak memory footprint/ { print $1 }' "$1" 2> /dev/null; }
mb() { python3 -c 'import sys; print(f"{int(sys.argv[1] or 0) / 1048576:.1f} MB")' "$1"; }
swcode() { sed -n 's/^error \([a-z0-9_]*\).*/\1/p' | head -1; } # the code from fkcli's "error <code>: ..." line
# Run a byte-level edit: patch <file> <python expression using b (bytearray)>
patch() { python3 - "$1" "$2" <<'PY'
import sys
p, expr = sys.argv[1], sys.argv[2]
b = bytearray(open(p, "rb").read())
exec(expr)
open(p, "wb").write(bytes(b))
PY
}

# Temp folders: every fkcli run records its scratch folders here, the way the app does, and removes
# them when done. `clean [dir...]` checks that none are left: no ledger entries, nothing in the temp
# folders fkcli uses, and no hidden staging folder in the given destination folders.
export FK_SCRATCH_LEDGER="$W/ledger"
mkdir -p "$FK_SCRATCH_LEDGER"
TD="${TMPDIR:-/tmp}"
# Temp folders left anywhere: the TMPDIR fallback, hidden staging folders in the given directories, and
# ledger entries. TemporaryItems itself can't be listed (macOS refuses, even outside any sandbox), so the
# ledger stands in for it: a folder that can't be recorded is never used, and an entry is removed only
# once its folder is gone.
# Fails, rather than count nothing, when a folder isn't there or can't be listed.
scratch_count() {
  local n d found
  found=$(find "${TD%/}" -maxdepth 1 -name 'filekey-scratch-*') || return 1
  n=$(printf '%s' "$found" | grep -c .)
  found=$(find "$FK_SCRATCH_LEDGER" -type f) || return 1
  n=$(( n + $(printf '%s' "$found" | grep -c .) ))
  for d in "$@"; do
    [ -d "$d" ] || return 1
    found=$(find "$d" -maxdepth 1 -name '.filekey-scratch-*') || return 1
    n=$(( n + $(printf '%s' "$found" | grep -c .) ))
  done
  echo $n
}
SBASE=$(scratch_count) || { echo "can't count the temp folders"; exit 1; }
clean() { local n; n=$(scratch_count "$@") || return 1; [ "$n" = "$SBASE" ]; }
only() { [ "$(ls -A "$1" | tr '\n' '|')" = "$2|" ]; } # only <dir> <name>: the folder holds exactly that
# allmatch <file> <regex>: the file has lines and every one matches (for FK_PROBE output)
allmatch() { [ -s "$1" ] && ! grep -Eqv -- "$2" "$1"; }

echo "== build"
swiftc -O -swift-version 5 -sdk "$(xcrun --sdk macosx --show-sdk-path)" -module-name fkcli \
  "$MAC"/Sources/Core/*.swift "$MAC"/Sources/SecurityKey/*.swift "$MAC/Sources/CLI/main.swift" -o "$W/fkcli" || exit 1
FK="$W/fkcli"

echo "== self test"
if "$FK" selftest > "$W/selftest.txt"; then pass "Swift helpers ($(grep -c '^PASS' "$W/selftest.txt") checks)"; else cat "$W/selftest.txt"; fail "selftest"; fi

echo "== test/vectors.json"
if "$FK" vectors "$REF/test/vectors.json" > "$W/vectors.txt"; then pass "Swift core matches vectors.json ($(grep -c '^PASS' "$W/vectors.txt") checks)"; else cat "$W/vectors.txt"; fail "vectors.json"; fi

echo "== TS-made files open in Swift"
mkdir -p "$W/ts" && TS make "$W/ts" > /dev/null || { fail "TS fixtures"; exit 1; }
for n in 0 1 100 65535 65536 65537 200000 196608; do
  out=$("$FK" unlock "$ALICE" "$W/ts/ts-self-$n.bin.filekey" 2>&1)
  check 'hasheq "$(jget "$out" sha256)" "$(expect ts-self-$n sha256)" && [ "$(jget "$out" name)" = "ts-$n.bin" ] && [ "$(jget "$out" suite)" = 2 ]' \
    "suite 0x02, $n bytes"
done
out=$("$FK" unlock "$BOB" "$W/ts/ts-shared.bin.shared.filekey" 2>&1)
check 'hasheq "$(jget "$out" sha256)" "$(expect ts-shared sha256)" && [ "$(jget "$out" suite)" = 1 ] && [ "$(jget "$out" sender)" = b29f9a14 ]' \
  "suite 0x01 shared file from Alice opens for Bob, sender verified as Alice (b29f9a14)"
check '! "$FK" unlock "$ALICE" "$W/ts/ts-shared.bin.shared.filekey" 2>&1 | grep -q output' "the sender can't open a file shared to someone else"
WANT_EXTRAS='[["x-one","010203"],["x-two",""]]'
out=$("$FK" unlock "$ALICE" "$W/ts/ts-extras.filekey" 2>&1)
check 'jeq "$out" extras "$WANT_EXTRAS" && jeq "$(TS open "$ALICE" "$W/ts/ts-extras.filekey")" extras "$WANT_EXTRAS"' \
  "metadata extras decode with the same keys, values and order in both"

echo "== byte-identical output"
"$FK" lock-fixed "$ALICE" "$W/ts/fixed-plain.bin" "$W/swift-fixed.filekey" "$(printf 'ab%.0s' {1..32})" 1700000000000 spike.bin application/octet-stream
check 'cmp -s "$W/swift-fixed.filekey" "$W/ts/ts-fixed.filekey"' "Swift encryption == TS encryption (fixed salt, 200,000 bytes)"

echo "== Swift-made files open in TS"
mkdir -p "$W/sw"
for n in 0 1 65536 65537 200000; do
  cp "$W/ts/plain-$n.bin" "$W/sw/"
  f=$("$FK" lock "$ALICE" "$W/sw/plain-$n.bin" 2>&1)
  out=$(TS open "$ALICE" "$f" 2>&1)
  check 'hasheq "$(jget "$out" sha256)" "$(TS sha "$W/sw/plain-$n.bin")" && [ "$(jget "$out" name)" = "plain-$n.bin" ]' "Swift-locked $n bytes opens in TS"
done
dd if=/dev/urandom of="$W/sw/big.bin" bs=1m count=128 2> /dev/null
t0=$(now); f=$(/usr/bin/time -l -o "$W/big-lock.time" "$FK" lock "$ALICE" "$W/sw/big.bin" 2>&1); t1=$(now)
out=$(TS open "$ALICE" "$f" 2>&1)
check 'hasheq "$(jget "$out" sha256)" "$(TS sha "$W/sw/big.bin")"' "Swift-locked 128 MiB file opens in TS (lock took $(secs "$t0" "$t1"))"
# A chunk's memory is let go once it's written, so the whole run stays far below the file's size.
p=$(peak "$W/big-lock.time")
check '[ -n "$p" ] && [ "$p" -lt 33554432 ]' "...and the lock's memory stayed small, not the file's size (peak $(mb "$p"), limit 32 MB)"
mkdir -p "$W/big2" && mv "$f" "$W/big2/"
t0=$(now); out=$(/usr/bin/time -l -o "$W/big-unlock.time" "$FK" unlock "$ALICE" "$W/big2/big.bin.filekey" 2>&1); t1=$(now)
check 'hasheq "$(jget "$out" sha256)" "$(TS sha "$W/sw/big.bin")" && clean "$W/big2"' "Swift unlocks it again, no temp folders left (took $(secs "$t0" "$t1"))"
p=$(peak "$W/big-unlock.time")
check '[ -n "$p" ] && [ "$p" -lt 33554432 ]' "...and the unlock's memory stayed small too (peak $(mb "$p"), limit 32 MB)"
mkdir -p "$W/perm" && printf secret > "$W/perm/p.txt" && chmod 600 "$W/perm/p.txt"
f=$("$FK" lock "$ALICE" "$W/perm/p.txt" 2>&1)
check '[ "$(stat -f %Lp "$f")" = 600 ]' "a private (0600) file locks to a private .filekey"
mkdir -p "$W/perm/u" && mv "$f" "$W/perm/u/"
out=$("$FK" unlock "$ALICE" "$W/perm/u/p.txt.filekey" 2>&1)
check '[ "$(stat -f %Lp "$(jget "$out" output)")" = 600 ]' "...and unlocks to a private file"
mkdir -p "$W/perm/w" && cp "$W/perm/u/p.txt.filekey" "$W/perm/w/" && chmod 644 "$W/perm/w/p.txt.filekey"
out=$("$FK" unlock "$ALICE" "$W/perm/w/p.txt.filekey" 2>&1)
check '[ "$(stat -f %Lp "$(jget "$out" output)")" = 600 ]' "a .filekey anyone can read still unlocks to a file only you can read (0600)"
mkdir -p "$W/long" && long="$(printf 'L%.0s' {1..245}).txt" && printf hi > "$W/long/$long"
f=$("$FK" lock "$ALICE" "$W/long/$long" 2>&1)
check '[ -f "$f" ] && [ "$(basename "$f" | wc -c)" -le 256 ] && [[ "$f" == *.txt.filekey ]] && [ "$(jget "$(TS open "$ALICE" "$f")" name)" = "$long" ]' \
  "a 249-byte name locks (shortened on disk to fit, extension kept, full name stored inside)"
out=$("$FK" unlock "$ALICE" "$f" 2>&1); got=$(basename "$(jget "$out" output)")
check '[ "$(printf %s "$got" | wc -c | tr -d " ")" -le 230 ] && [[ "$got" == LLLLLLLLLL*.txt ]] && [ "$(jget "$out" name)" = "$long" ] && cmp -s "$(jget "$out" output)" "$W/long/$long"' \
  "...and unlocks here under a name of at most 230 bytes, extension kept, though the full name is what's stored"

echo "== folders"
mkdir -p "$W/fold/My Folder/sub" "$W/fold/My Folder/empty"
echo hi > "$W/fold/My Folder/a.txt"
head -c 70000 /dev/urandom > "$W/fold/My Folder/sub/b.bin"
f=$("$FK" lock "$ALICE" "$W/fold/My Folder" 2>&1)
check '[ "$(basename "$f")" = "My Folder.zip.filekey" ] && clean "$W/fold"' "folder locks to 'My Folder.zip.filekey' (web bundle naming), no temp folders left"
out=$(TS open "$ALICE" "$f" "$W/fold/from-ts.zip" 2>&1)
list=$(unzip -Z1 "$W/fold/from-ts.zip" 2> /dev/null | sort | tr '\n' ' ')
check '[ "$(jget "$out" name)" = "My Folder.zip" ] && [ "$(jget "$out" mime)" = application/zip ] && [[ "$list" == *"My Folder/a.txt"* ]] && [[ "$list" == *"My Folder/sub/b.bin"* ]] && [[ "$list" == *"My Folder/empty/"* ]] && [[ "$list" != *__MACOSX* ]]' \
  "TS opens it to a zip with My Folder/a.txt, sub/b.bin, empty/ (no __MACOSX)"
mkdir -p "$W/fold/x" && (cd "$W/fold/x" && unzip -q "$W/fold/from-ts.zip")
check 'diff -r "$W/fold/My Folder" "$W/fold/x/My Folder" > /dev/null' "...and every file in it matches the original byte for byte"
mkdir -p "$W/pkg/Thing.app/Contents" && echo x > "$W/pkg/Thing.app/Contents/Info.plist"
err=$("$FK" lock "$ALICE" "$W/pkg/Thing.app" 2>&1)
check '[ "$(swcode <<< "$err")" = package ] && only "$W/pkg" Thing.app' "packages (apps, Photos libraries) are refused, nothing written"
mkdir -p "$W/pkg2/Project/Thing.app/Contents" && echo x > "$W/pkg2/Project/Thing.app/Contents/Info.plist" && echo hi > "$W/pkg2/Project/notes.txt"
err=$("$FK" lock "$ALICE" "$W/pkg2/Project" 2>&1)
check '[ "$(swcode <<< "$err")" = package ] && only "$W/pkg2" Project && clean "$W/pkg2"' "...and so is a folder with a package somewhere inside, nothing written"
lf="$(printf 'F%.0s' {1..252})"
mkdir -p "$W/longf/$lf" && echo hi > "$W/longf/$lf/a.txt"
f=$("$FK" lock "$ALICE" "$W/longf/$lf" 2>&1)
check '[ -f "$f" ] && [ "$(basename "$f" | wc -c)" -le 256 ] && [ "$(jget "$(TS open "$ALICE" "$f" "$W/longf/out.zip")" name)" = "$lf.zip" ] && clean "$W/longf"' \
  "a folder with a 252-byte name locks (stored as '<name>.zip', the .filekey's own name shortened to fit)"
# Each entry of a zip as "<method> <file|dir|link> <size> <name>" (method 0 is stored, uncompressed).
zinfo() { python3 -I - "$1" <<'PY'
import stat, sys, zipfile
for i in zipfile.ZipFile(sys.argv[1]).infolist():
    kind = "link" if stat.S_ISLNK(i.external_attr >> 16) else "dir" if i.is_dir() else "file"
    print(i.compress_type, kind, i.file_size, i.filename)
PY
}
# tree <dir>: every item below <dir>, one per line: "<path> dir", "<path> link <target>", or "<path> file <x|-> <sha256>"
# (x: its owner can run it). A folder that isn't there or can't be read through gives a line saying so, with its path.
tree() { python3 -I - "$1" <<'PY2'
import hashlib, os, stat, sys
root = sys.argv[1]
if os.path.islink(root) or not os.path.isdir(root):
    print(f"MISSING {root}")
    sys.exit(1)
def unreadable(e):
    print(f"UNREADABLE {root}: {e}")
    sys.exit(1)
rows = []
for d, dirs, files in os.walk(root, onerror=unreadable):
    for n in dirs + files:
        p = os.path.join(d, n)
        rel, st = os.path.relpath(p, root), os.lstat(p)
        if stat.S_ISLNK(st.st_mode):
            rows.append(f"{rel} link {os.readlink(p)}")
        elif stat.S_ISDIR(st.st_mode):
            rows.append(f"{rel} dir")
        else:
            rows.append(f"{rel} file {'x' if st.st_mode & 0o100 else '-'} {hashlib.sha256(open(p, 'rb').read()).hexdigest()}")
print("\n".join(sorted(rows)))
PY2
}
odd='-Odd [1] *x?'
mkdir -p "$W/fold2/$odd/sub" && printf yo > "$W/fold2/$odd/sub/f[1].txt" && printf hidden > "$W/fold2/$odd/.dot" && ln -s 'sub/f[1].txt' "$W/fold2/$odd/link"
f=$("$FK" lock "$ALICE" "$W/fold2/$odd" 2>&1)
info=$(zinfo "$(jget "$(FK_KEEP_ZIPPED=1 "$FK" unlock "$ALICE" "$f" 2>&1)" output)")
check '[ "$(basename "$f")" = "$odd.zip.filekey" ] && ! grep -qv "^0 " <<< "$info" && grep -qxF "0 link 12 $odd/link" <<< "$info" && grep -qxF "0 file 2 $odd/sub/f[1].txt" <<< "$info" && grep -qxF "0 file 6 $odd/.dot" <<< "$info" && clean "$W/fold2"' \
  "a folder named '$odd' zips under that very name, every entry stored as it is (like the web's bundles), its link kept as a link and its hidden file kept"
mkdir -p "$W/fold2/u" && cp "$f" "$W/fold2/u/"
out=$("$FK" unlock "$ALICE" "$W/fold2/u/$odd.zip.filekey" 2>&1)
check '[ "$(jget "$out" folder)" = True ] && [ "$(jget "$out" output)" = "$W/fold2/u/$odd" ] && [ "$(tree "$W/fold2/u/$odd")" = "$(tree "$W/fold2/$odd")" ] && [ "$(readlink "$W/fold2/u/$odd/link")" = "sub/f[1].txt" ] && clean "$W/fold2/u"' \
  "...and unlocks to the folder '$odd' again, its link and hidden file and all"
# What a zip can't hold, or FileKey can't read, is refused before zipping starts, by name.
codes=""
for kind in fifo socket file folder; do
  d="$W/refuse-$kind" && mkdir -p "$d/F" && printf a > "$d/F/ok.txt"
  case $kind in
    fifo) mkfifo "$d/F/p" ;;
    socket) (cd "$d/F" && python3 -I -c 'import socket; socket.socket(socket.AF_UNIX).bind("s")') ;;
    file) printf b > "$d/F/no.txt" && chmod 000 "$d/F/no.txt" ;;
    folder) mkdir "$d/F/no" && chmod 000 "$d/F/no" ;;
  esac
  err=$(perl -e 'alarm 30; exec @ARGV' "$FK" lock "$ALICE" "$d/F" 2>&1)
  only "$d" F && clean "$d" && left=none || left=some
  codes="$codes$kind=$(swcode <<< "$err"),$left "
done
chmod 644 "$W/refuse-file/F/no.txt" && chmod 755 "$W/refuse-folder/F/no"
check '[ "$codes" = "fifo=not_a_file,none socket=not_a_file,none file=open_failed,none folder=open_failed,none " ]' \
  "a folder holding a named pipe or a socket, or a file or folder FileKey can't open, is refused, nothing written (${codes% })"
# A file FileKey can't read, or one that's gone, is refused with the reason, for a lock and an unlock, nothing written.
d="$W/unread" && mkdir -p "$d" && printf a > "$d/no.txt" && cp "$W/ts/ts-self-200000.bin.filekey" "$d/no.bin.filekey"
chmod 000 "$d/no.txt" "$d/no.bin.filekey"
e1=$("$FK" lock "$ALICE" "$d/no.txt" 2>&1); e2=$("$FK" unlock "$ALICE" "$d/no.bin.filekey" 2>&1)
e3=$("$FK" lock "$ALICE" "$d/gone.txt" 2>&1); e4=$("$FK" unlock "$ALICE" "$d/gone.bin.filekey" 2>&1)
chmod 644 "$d/no.txt" "$d/no.bin.filekey"
check '[ "$(swcode <<< "$e1")" = open_failed ] && [[ "$e1" == *"Permission denied"* ]] && [ "$(swcode <<< "$e2")" = open_failed ] && [[ "$e2" == *"Permission denied"* ]] && [ "$(swcode <<< "$e3")" = not_found ] && [[ "$e3" == *"No such file or directory"* ]] && [ "$(swcode <<< "$e4")" = not_found ] && [[ "$e4" == *"No such file or directory"* ]] && [ "$(ls -A "$d" | LC_ALL=C sort | tr "\n" "|")" = "no.bin.filekey|no.txt|" ] && clean "$d"' \
  "a file FileKey isn't allowed to read is refused (open_failed: Permission denied), and one that's gone too (not_found: No such file or directory), for a lock and an unlock, nothing written"
# Resource forks (Tests/forkcraft.py makes them): a file whose fork holds more than a custom icon (some older Mac files
# keep their content there) is refused before anything is written, alone or anywhere in a folder, saying why and what
# to do. A fork with only an icon (the one sips adds, as Finder's Get Info paste does) or with no resources in it holds
# nothing a lock would lose but the icon, so it locks, and the file comes back with its data whole.
FORK="$HERE/forkcraft.py"
pngfile() { python3 -I - "$1" <<'PY'
import struct, sys, zlib
raw = b"".join(b"\0" + b"\x30\x80\xf0\xff" * 32 for _ in range(32))
def chunk(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
open(sys.argv[1], "wb").write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 32, 32, 8, 6, 0, 0, 0))
                              + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
PY
}
rfmsg="notes.txt keeps some of its data in a hidden resource fork FileKey can't keep, so it would come back incomplete. Compress it in Finder first, then encrypt the zip"
d="$W/rf" && codes="" && said=0
for kind in text mixed junk; do
  mkdir -p "$d/$kind" && printf 'notes\n' > "$d/$kind/notes.txt"
  case $kind in text) spec=TEXT:128 ;; mixed) spec=icns:-16455,styl:128 ;; junk) spec=junk ;; esac
  python3 -I "$FORK" "$d/$kind/notes.txt" "$spec"
  err=$("$FK" lock "$ALICE" "$d/$kind/notes.txt" 2>&1)
  left=none; only "$d/$kind" notes.txt || left=some
  [[ "$err" == *"$rfmsg"* ]] && said=$((said + 1))
  codes="$codes$kind=$(swcode <<< "$err"),$left "
done
check '[ "$codes" = "text=resource_fork,none mixed=resource_fork,none junk=resource_fork,none " ] && [ $said = 3 ] && clean "$d"' \
  "a file whose resource fork holds data is refused before anything is written, saying why and to compress it in Finder first: text, an icon with other data, bytes that aren't a fork (${codes% }, said=$said)"
mkdir -p "$d/icon/out" && pngfile "$d/icon/pic.png" && sips -i "$d/icon/pic.png" > /dev/null 2>&1
mkdir -p "$d/empty" && printf 'notes\n' > "$d/empty/notes.txt" && python3 -I "$FORK" "$d/empty/notes.txt" empty
f1=$("$FK" lock "$ALICE" "$d/icon/pic.png" 2>&1); f2=$("$FK" lock "$ALICE" "$d/empty/notes.txt" 2>&1)
mv "$f1" "$d/icon/out/" 2> /dev/null; o1=$("$FK" unlock "$ALICE" "$d/icon/out/pic.png.filekey" 2>&1)
check '[ -s "$d/icon/pic.png/..namedfork/rsrc" ] && [ -s "$d/empty/notes.txt/..namedfork/rsrc" ] && [ "$f2" = "$d/empty/notes.txt.filekey" ] && [ "$(jget "$o1" output)" = "$d/icon/out/pic.png" ] && cmp -s "$d/icon/out/pic.png" "$d/icon/pic.png" && [ ! -s "$d/icon/out/pic.png/..namedfork/rsrc" ] && clean "$d"' \
  "a file whose fork holds only a custom icon (sips adds one, as Finder's Get Info paste does) locks, and unlocks with its data whole and no icon; one whose fork has no resources locks too"
mkdir -p "$d/F1/Old/sub" && printf a > "$d/F1/Old/a.txt" && printf 'old\n' > "$d/F1/Old/sub/old.txt" && python3 -I "$FORK" "$d/F1/Old/sub/old.txt" TEXT:128
err=$("$FK" lock "$ALICE" "$d/F1/Old" 2>&1)
rfmsg2="Old contains old.txt, which keeps some of its data in a hidden resource fork FileKey can't keep, so it would come back incomplete. Compress the folder in Finder first, then encrypt the zip"
check '[ "$(swcode <<< "$err")" = resource_fork ] && [[ "$err" == *"$rfmsg2"* ]] && only "$d/F1" Old && clean "$d"' \
  "...and so is a folder with such a file anywhere inside, naming it and saying to compress the folder first, nothing written"
icon="$(printf 'Icon\r')"
mkdir -p "$d/F2/Pics" "$d/F2/out" && : > "$d/F2/Pics/$icon" && python3 -I "$FORK" "$d/F2/Pics/$icon" icns:-16455 && pngfile "$d/F2/Pics/pic.png" && sips -i "$d/F2/Pics/pic.png" > /dev/null 2>&1
f=$("$FK" lock "$ALICE" "$d/F2/Pics" 2>&1); mv "$f" "$d/F2/out/" 2> /dev/null; o=$("$FK" unlock "$ALICE" "$d/F2/out/Pics.zip.filekey" 2>&1)
check '[ "$(jget "$o" folder)" = True ] && [ "$(tree "$d/F2/out/Pics")" = "$(tree "$d/F2/Pics")" ] && [ -e "$d/F2/out/Pics/$icon" ] && clean "$d"' \
  "a folder with a custom icon of its own (its Icon file's fork holds only the icon) and a picture with one locks, and unlocks to the same files"
# A fork added once a lock has looked still stops it, checked again on the very file read: one added to a file while its
# lock waits on its way to writing (held as it opens the folder it writes into), and one added to a later file in a
# folder while an earlier one is zipped (each report slowed down and printed).
mkdir -p "$d/late/h" && printf 'late\n' > "$d/late/late.txt"
FK_HOLD_AT=destination FK_HOLD_DIR="$d/late/h" "$FK" lock "$ALICE" "$d/late/late.txt" > "$W/late1.txt" 2>&1 &
pid=$!
for _ in $(seq 1 1500); do [ -n "$(ls "$d/late/h")" ] && break; sleep 0.02; done
held=$(ls "$d/late/h" | wc -l | tr -d ' ')
python3 -I "$FORK" "$d/late/late.txt" TEXT:128; touch "$d/late/h/go"; wait "$pid"
e1=$(cat "$W/late1.txt")
mkdir -p "$d/late2/Race" && head -c 8388608 /dev/zero > "$d/late2/Race/a.bin" && printf 'b\n' > "$d/late2/Race/b.txt"
FK_SLOW_MS=300 FK_PROGRESS=1 "$FK" lock "$ALICE" "$d/late2/Race" > /dev/null 2> "$W/late2.txt" &
pid=$!
for _ in $(seq 1 1500); do grep -q '^progress zipping [1-9]' "$W/late2.txt" 2> /dev/null && break; sleep 0.02; done
python3 -I "$FORK" "$d/late2/Race/b.txt" TEXT:128; wait "$pid"
e2=$(grep '^error' "$W/late2.txt")
check '[ "$held" = 1 ] && [ "$(swcode <<< "$e1")" = resource_fork ] && [[ "$e1" == *"late.txt keeps some of its data in a hidden resource fork"* ]] && [ "$(ls -A "$d/late" | LC_ALL=C sort | tr "\n" "|")" = "h|late.txt|" ] && [ "$(swcode <<< "$e2")" = resource_fork ] && [[ "$e2" == *"Race contains b.txt, which keeps some of its data"* ]] && [ "$(ls -A "$d/late2" | LC_ALL=C sort | tr "\n" "|")" = "Race|" ] && clean "$d"' \
  "a fork with data added after a lock first looked still stops it, checked again on the very file read: a file's while its lock waits to write, a later file's in a folder while an earlier one is zipped, nothing written (held=$held, $(swcode <<< "$e1"), $(swcode <<< "$e2"))"
mkdir -p "$d/cz/src" "$d/cz/out" && python3 -c 'print("a line that compresses well\n" * 60000, end="")' > "$d/cz/src/big.txt" \
  && ditto --hfsCompression "$d/cz/src" "$d/cz/c" && ditto --hfsCompression "$d/cz/src" "$d/cz/Comp"
comp=$(ls -lO "$d/cz/c/big.txt" "$d/cz/Comp/big.txt" | grep -c compressed)
f1=$("$FK" lock "$ALICE" "$d/cz/c/big.txt" 2>&1); f2=$("$FK" lock "$ALICE" "$d/cz/Comp" 2>&1)
mv "$f1" "$f2" "$d/cz/out/" 2> /dev/null; "$FK" unlock "$ALICE" "$d/cz/out/big.txt.filekey" > /dev/null 2>&1; "$FK" unlock "$ALICE" "$d/cz/out/Comp.zip.filekey" > /dev/null 2>&1
check '[ "$comp" = 2 ] && cmp -s "$d/cz/out/big.txt" "$d/cz/src/big.txt" && cmp -s "$d/cz/out/Comp/big.txt" "$d/cz/src/big.txt" && clean "$d/cz"' \
  "a file macOS compresses itself, which keeps its data in a hidden fork of its own, isn't taken for one with a resource fork: alone and in a folder, it locks and unlocks whole (comp=$comp)"
rm -rf "$d/cz"
# A folder FileKey can go into but not list would seem empty.
d="$W/refuse-root" && mkdir -p "$d/F" && printf a > "$d/F/secret.txt" && chmod 311 "$d/F"
err=$(perl -e 'alarm 30; exec @ARGV' "$FK" lock "$ALICE" "$d/F" 2>&1)
chmod 755 "$d/F"
check '[ "$(swcode <<< "$err")" = open_failed ] && only "$d" F && clean "$d"' \
  "a folder FileKey can go into but not list is refused, not locked empty, nothing written"
# A drop folder (one you can put things in and go into, but not list) is still a place to lock and unlock things:
# everything FileKey does in the folder a result goes into is by name.
d="$W/drop/In" && mkdir -p "$d/F/sub" && head -c 300000 /dev/urandom > "$d/x.bin" && printf a > "$d/F/sub/a.txt"
cp "$d/x.bin" "$W/drop/x.orig" && cp -R "$d/F" "$W/drop/F.orig" && chmod 300 "$d"
lf=$("$FK" lock "$ALICE" "$d/x.bin" 2>&1); lF=$("$FK" lock "$ALICE" "$d/F" 2>&1)
rm -f "$d/x.bin" && rm -rf "$d/F"
uf=$("$FK" unlock "$ALICE" "$d/x.bin.filekey" 2>&1); uF=$("$FK" unlock "$ALICE" "$d/F.zip.filekey" 2>&1)
chmod 700 "$d" && why=$(swcode <<< "$lf$lF$uf$uF")
check '[ "$lf" = "$d/x.bin.filekey" ] && [ "$lF" = "$d/F.zip.filekey" ] && [ "$(jget "$uf" quarantined)" = True ] && [ "$(jget "$uF" folder)" = True ] && cmp -s "$d/x.bin" "$W/drop/x.orig" && [ "$(tree "$d/F")" = "$(tree "$W/drop/F.orig")" ] && [ "$(ls -A "$d" | LC_ALL=C sort | tr "\n" "|")" = "F|F.zip.filekey|x.bin|x.bin.filekey|" ] && clean "$d"' \
  "in a drop folder (one you can put things in but not list), a file and a folder lock and unlock as anywhere, nothing else left${why:+ ($why)}"
# A folder whose access rules let it take new files but not new folders: a file still locks and unlocks there (made
# in a temp folder, as on other disks, as there's no private folder to make it in), a folder locks, and a locked
# folder comes back as its zip (no_folders).
d="$W/nosub/In" && mkdir -p "$d/F/sub" && head -c 300000 /dev/urandom > "$d/x.bin" && printf a > "$d/F/sub/a.txt"
cp "$d/x.bin" "$W/nosub/x.orig" && chmod +a "everyone deny add_subdirectory" "$d"
lf=$("$FK" lock "$ALICE" "$d/x.bin" 2>&1); lF=$("$FK" lock "$ALICE" "$d/F" 2>&1)
rm -f "$d/x.bin" && rm -rf "$d/F"
uf=$("$FK" unlock "$ALICE" "$d/x.bin.filekey" 2>&1); uF=$("$FK" unlock "$ALICE" "$d/F.zip.filekey" 2>&1)
chmod -N "$d" && why=$(swcode <<< "$lf$lF$uf$uF")
check '[ "$lf" = "$d/x.bin.filekey" ] && [ "$lF" = "$d/F.zip.filekey" ] && cmp -s "$d/x.bin" "$W/nosub/x.orig" && [ "$(jget "$uF" zip_reason)" = no_folders ] && [ "$(jget "$uF" quarantined)" = True ] && unzip -tq "$d/F.zip" > /dev/null && [ "$(ls -A "$d" | LC_ALL=C sort | tr "\n" "|")" = "F.zip|F.zip.filekey|x.bin|x.bin.filekey|" ] && clean "$d"' \
  "where an access rule allows new files but not new folders, a file locks and unlocks, a folder locks, and comes back as its zip (no_folders)${why:+ ($why)}"
# A folder nothing can be saved in is refused before any work is done (this lock, slowed, would take 1.6 s).
d="$W/ro/In" && mkdir -p "$d" && head -c 1000000 /dev/urandom > "$d/x.bin" && chmod 555 "$d"
t0=$(now); err=$(FK_SLOW_MS=100 "$FK" lock "$ALICE" "$d/x.bin" 2>&1); t1=$(now)
chmod 755 "$d"
check '[ "$(swcode <<< "$err")" = write_failed ] && [[ "$err" == *"can'"'"'t save in"* ]] && python3 -c "import sys; sys.exit(float(sys.argv[2]) - float(sys.argv[1]) >= 0.8)" "$t0" "$t1" && only "$d" x.bin && clean "$d"' \
  "a folder nothing can be saved in is refused at once (write_failed, can't save in, $(secs "$t0" "$t1")), nothing written"
# What FileKey's unlock couldn't give back as a folder is refused too: more items than a folder's zip may have,
# folders nested too deep, a path too long.
mkdir -p "$W/limits/many/F" && for i in $(seq 1 10); do : > "$W/limits/many/F/f$i"; done
err=$(FK_MAX_ZIP_ENTRIES=10 "$FK" lock "$ALICE" "$W/limits/many/F" 2>&1)
ok=$(FK_MAX_ZIP_ENTRIES=11 "$FK" lock "$ALICE" "$W/limits/many/F" 2>&1)
check '[ "$(swcode <<< "$err")" = too_many_items ] && [ -f "$ok" ] && rm -f "$ok" && only "$W/limits/many" F && clean "$W/limits/many"' \
  "a folder with more items than a folder's zip may hold is refused (10 files and the folder, with the most set to 10), nothing written; with the most at 11 it locks"
python3 -I - "$W/limits" <<'PY'
import os, sys
def nest(top, names, leaf="x.txt"):
    os.mkdir(top)
    fd = os.open(top, os.O_RDONLY)
    for n in names:
        os.mkdir(n, dir_fd=fd)
        nfd = os.open(n, os.O_RDONLY, dir_fd=fd)
        os.close(fd)
        fd = nfd
    os.close(os.open(leaf, os.O_CREAT | os.O_WRONLY, 0o644, dir_fd=fd))
    os.close(fd)
os.chdir(sys.argv[1])
os.mkdir("deep"); nest("deep/F", ["d"] * 98)       # F, 98 folders and x.txt: 100 parts, the most
os.mkdir("deeper"); nest("deeper/F", ["d"] * 99)   # 101
os.mkdir("longpath"); nest("longpath/F", ["p" * 250] * 17)  # over 4096 bytes
PY
ok=$("$FK" lock "$ALICE" "$W/limits/deep/F" 2>&1)
err=$("$FK" lock "$ALICE" "$W/limits/deeper/F" 2>&1)
err2=$("$FK" lock "$ALICE" "$W/limits/longpath/F" 2>&1)
check '[ -f "$ok" ] && [ "$(swcode <<< "$err")" = too_deep ] && [ "$(swcode <<< "$err2")" = name_too_long ] && only "$W/limits/deeper" F && only "$W/limits/longpath" F' \
  "a folder 100 deep locks; one 101 deep is refused (too_deep), and so is one with a path over 4096 bytes (name_too_long), nothing written"
mkdir -p "$W/limits/du" && mv "$ok" "$W/limits/du/" && out=$("$FK" unlock "$ALICE" "$W/limits/du/F.zip.filekey" 2>&1)
check '[ "$(jget "$out" folder)" = True ] && [ -f "$W/limits/du/F/$(printf 'd/%.0s' {1..98})x.txt" ]' "...and the one 100 deep unlocks to the folder"
rm -rf "$W/limits"
# Your own names keep what your Mac allows in them: a backslash, a bidi control, a line break. Hard links come back
# as files of their own.
mkdir -p "$W/own/F" "$W/own/u" && printf a > "$W/own/F/a\\b.txt" && printf b > "$W/own/F/invoice$(printf '\xe2\x80\xae')txt.exe" && printf c > "$W/own/F/"$'two\nlines' && printf h > "$W/own/F/h1" && ln "$W/own/F/h1" "$W/own/F/h2"
f=$("$FK" lock "$ALICE" "$W/own/F" 2>&1) && mv "$f" "$W/own/u/"
out=$("$FK" unlock "$ALICE" "$W/own/u/F.zip.filekey" 2>&1)
check '[ "$(jget "$out" folder)" = True ] && [ "$(tree "$W/own/u/F")" = "$(tree "$W/own/F")" ] && [ "$(stat -f %l "$W/own/u/F/h1")" = 1 ] && clean "$W/own/u"' \
  "your own folder with a backslash, a bidi control and a line break in names unlocks to the folder with those names, and its hard links as separate files"
rm -rf "$W/own"
# A link to a folder locks the folder it leads to, not just the link.
mkdir -p "$W/flink/Project/sub" && printf a > "$W/flink/Project/a.txt" && printf b > "$W/flink/Project/sub/b.txt" && ln -s Project "$W/flink/Shortcut"
f=$("$FK" lock "$ALICE" "$W/flink/Shortcut" 2>&1)
info=$(zinfo "$(jget "$(FK_KEEP_ZIPPED=1 "$FK" unlock "$ALICE" "$f" 2>&1)" output)")
check '[ "$(basename "$f")" = Shortcut.zip.filekey ] && grep -qxF "0 file 1 Project/a.txt" <<< "$info" && grep -qxF "0 file 1 Project/sub/b.txt" <<< "$info" && ! grep -q " link " <<< "$info" && clean "$W/flink"' \
  "a link to a folder locks the folder it leads to, not just the link"
out=$("$FK" unlock "$ALICE" "$f" 2>&1)
check '[ "$(jget "$out" output)" = "$W/flink/Shortcut (2)" ] && [ "$(tree "$W/flink/Shortcut (2)")" = "$(tree "$W/flink/Project")" ] && [ "$(readlink "$W/flink/Shortcut")" = Project ] && [ "$(tree "$W/flink/Project" | wc -l | tr -d " ")" = 3 ] && clean "$W/flink"' \
  "...and unlocks beside the link, never through it: 'Shortcut (2)', with the folder's files"
# A link inside the folder it leads to, or inside a folder in it: the locked file goes in the folder being locked,
# and what FileKey makes there to write it in must not count as the folder changing.
mkdir -p "$W/selfl/Example/sub" "$W/selfl/u" && printf a > "$W/selfl/Example/a.txt" && ln -s . "$W/selfl/Example/Alias" && ln -s .. "$W/selfl/Example/sub/Up"
fa=$("$FK" lock "$ALICE" "$W/selfl/Example/Alias" 2>&1); fu=$("$FK" lock "$ALICE" "$W/selfl/Example/sub/Up" 2>&1)
why=$(swcode <<< "$fa$fu"); cp "$fa" "$W/selfl/u/" 2> /dev/null
out=$("$FK" unlock "$ALICE" "$W/selfl/u/Alias.zip.filekey" 2>&1)
check '[ "$fa" = "$W/selfl/Example/Alias.zip.filekey" ] && [ "$fu" = "$W/selfl/Example/sub/Up.zip.filekey" ] && [ "$(jget "$out" folder)" = True ] && cmp -s "$W/selfl/u/Alias/a.txt" "$W/selfl/Example/a.txt" && [ "$(readlink "$W/selfl/u/Alias/Alias")" = . ] && clean "$W/selfl/Example" "$W/selfl/Example/sub" "$W/selfl/u"' \
  "a link to the folder it's in (or to the one above that) locks that folder, the locked file landing in it${why:+ ($why)}"
# Names that aren't plain ASCII get the zip's UTF-8 flag, as the web's bundles do, so unzip tools that go by the
# format read them right. testzip opens every entry, which also checks that each local
# header's name and flag agree with the central directory's.
mkdir -p "$W/uni/Names/日本" "$W/uni/Names/sub" && printf é > "$W/uni/Names/Café.txt" && printf a > "$W/uni/Names/plain.txt" && printf b > "$W/uni/Names/日本/ü.txt"
f=$("$FK" lock "$ALICE" "$W/uni/Names" 2>&1)
z=$(jget "$(FK_KEEP_ZIPPED=1 "$FK" unlock "$ALICE" "$f" 2>&1)" output)
names=$(python3 -I - "$z" <<'PY'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
whole = z.testzip() is None
print(" ".join(f"{i.filename}={'utf8' if i.flag_bits & 0x800 else 'plain'}" for i in sorted(z.infolist(), key=lambda i: i.filename)), "whole" if whole else "broken")
PY
)
check '[ "$names" = "Names/=plain Names/Café.txt=utf8 Names/plain.txt=plain Names/sub/=plain Names/日本/=utf8 Names/日本/ü.txt=utf8 whole" ] && unzip -tq "$z" > /dev/null && clean "$W/uni"' \
  "names that aren't plain ASCII are marked as UTF-8 in the zip (as the web's bundles are), plain ones aren't, and every entry reads back whole"
mkdir -p "$W/uni/u" && cp "$f" "$W/uni/u/"
out=$("$FK" unlock "$ALICE" "$W/uni/u/Names.zip.filekey" 2>&1)
check '[ "$(jget "$out" folder)" = True ] && [ "$(tree "$W/uni/u/Names")" = "$(tree "$W/uni/Names")" ] && clean "$W/uni/u"' \
  "...and the folder comes back with those names, byte for byte"
# The last name in the zip's directory ends where its end record starts, so a name ending in bytes shaped like a
# ZIP64 locator (a file name may hold them) sits right where a real locator would. Python's zip reader takes it
# for one, so unzip and ditto read this zip back.
fake="x PK"$'\x06\x07'"abcdefghijklmnop"
mkdir -p "$W/fakeloc/F" && printf a > "$W/fakeloc/F/$fake"
f=$("$FK" lock "$ALICE" "$W/fakeloc/F" 2>&1)
z=$(jget "$(FK_KEEP_ZIPPED=1 "$FK" unlock "$ALICE" "$f" 2>&1)" output)
mkdir -p "$W/fakeloc/x" && ditto -x -k "$z" "$W/fakeloc/x" 2> /dev/null
check '[ "$(basename "$f")" = F.zip.filekey ] && unzip -tq "$z" > /dev/null && [ "$(cat "$W/fakeloc/x/F/$fake" 2> /dev/null)" = a ] && clean "$W/fakeloc"' \
  "a folder whose last name ends in bytes shaped like a ZIP64 locator still locks, and the zip opens with that name intact"
mkdir -p "$W/fakeloc/u" && cp "$f" "$W/fakeloc/u/"
out=$("$FK" unlock "$ALICE" "$W/fakeloc/u/F.zip.filekey" 2>&1)
check '[ "$(jget "$out" folder)" = True ] && [ "$(cat "$W/fakeloc/u/F/$fake" 2> /dev/null)" = a ] && clean "$W/fakeloc/u"' \
  "...and unlocks to the folder with that name intact (the zip's end records are read only where they must be)"
echo "== a folder over 4 GiB"
# mark <file>: 64 KiB of random bytes at its start, at its end and, in one bigger than 4 GiB, across that line, the rest
# left sparse: in a file of nothing but zeros, a piece put in the wrong place wouldn't show.
mark() { python3 -I - "$1" <<'PY2'
import os, sys
size = os.path.getsize(sys.argv[1])
with open(sys.argv[1], "r+b") as f:
    for at in [0, size - 65536] + ([(1 << 32) - 32768] if size > 1 << 32 else []):
        f.seek(at)
        f.write(os.urandom(65536))
PY2
}
# A sparse 4.4 GB file (it takes no disk space) makes the zip need ZIP64, and zipping it takes long enough to watch.
mkdir -p "$W/huge/Model" && dd if=/dev/zero of="$W/huge/Model/shard.bin" bs=1 count=0 seek=4400000000 2> /dev/null && printf small > "$W/huge/Model/config.json"
# A file of exactly 4 GiB less a byte: its sizes read all ones, so they're in a ZIP64 field too, as the format has
# it, for every zip tool to read. FileKey zips a folder's items sorted by name, so edge-54.bin comes right after
# config.json, and everything after it is past 4 GiB.
dd if=/dev/zero of="$W/huge/Model/edge-54.bin" bs=1 count=0 seek=4294967295 2> /dev/null
mark "$W/huge/Model/shard.bin" && mark "$W/huge/Model/edge-54.bin"
# Names to mark as UTF-8, after edge-54.bin by name, so past 4 GiB, where the zip keeps their places in ZIP64 fields.
for n in 1 2 3 4; do printf "$n" > "$W/huge/Model/réglage-$n.json"; done
t0=$(now); f=$(FK_PROGRESS=1 "$FK" lock "$ALICE" "$W/huge/Model" 2> "$W/huge/progress.txt"); t1=$(now)
total=8694967304
mids=$(awk -v t=$total '$2 == "zipping" && $3 > 0 && $3 < t { print $3 }' "$W/huge/progress.txt" | uniq | wc -l | tr -d ' ')
rising=$(awk '$2 == "zipping" { if ($3 < last) bad = 1; last = $3 } END { print bad ? "no" : "yes" }' "$W/huge/progress.txt")
check '[ "$(sed -n 1p "$W/huge/progress.txt")" = "progress zipping 0 0" ] && [ "$(sed -n 2p "$W/huge/progress.txt")" = "progress zipping 0 $total" ] && [ "$mids" -ge 2 ] && [ $rising = yes ] && grep -q "^progress working" "$W/huge/progress.txt" && clean "$W/huge"' \
  "zipping a folder says how far it has got: no total while the folder is looked through, then amounts rising toward its files' $total bytes ($mids on the way), then the lock (took $(secs "$t0" "$t1"))"
mkdir -p "$W/huge/u" && mv "$f" "$W/huge/u/" && out=$(FK_KEEP_ZIPPED=1 "$FK" unlock "$ALICE" "$W/huge/u/Model.zip.filekey" 2>&1)
sizes=$(python3 -I - "$(jget "$out" output)" <<'PY'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
far = sum(1 for i in z.infolist() if i.flag_bits & 0x800 and i.header_offset >= 1 << 32)
print(" ".join(f"{i.filename}={i.file_size}{'u' if i.flag_bits & 0x800 else ''}" for i in z.infolist()), f"far={far}")
sys.exit(1 if z.testzip() else 0)
PY
); whole=$?
check '[ $whole = 0 ] && [[ " $sizes " == *" Model/shard.bin=4400000000 "* ]] && [[ " $sizes " == *" Model/edge-54.bin=4294967295 "* ]] && [[ " $sizes " == *" Model/config.json=5 "* ]]' \
  "...and its 4.4 GB file comes back from the zip at its full size (ZIP64), and the one of 4 GiB less a byte at its, every entry reading back whole in Python's zipfile"
check '[ "$(grep -o "réglage-[1-4].json=1u" <<< "$sizes" | wc -l | tr -d " ")" = 4 ] && [[ " $sizes " != *" far=0 "* ]]' \
  "...and its names that aren't plain ASCII are marked as UTF-8, also those past 4 GiB, whose places are in ZIP64 fields (${sizes##* })"
rm -f "$(jget "$out" output)"
t0=$(now); out=$(FK_PROGRESS=1 "$FK" unlock "$ALICE" "$W/huge/u/Model.zip.filekey" 2> "$W/huge/unpack.txt"); t1=$(now)
M="$W/huge/u/Model"
mids=$(awk -v t=$total '$2 == "unpacking" && $3 > 0 && $3 < t { print $3 }' "$W/huge/unpack.txt" | uniq | wc -l | tr -d ' ')
rising=$(awk '$2 == "unpacking" { if ($3 < last || $4 != '$total') bad = 1; last = $3 } END { print bad ? "no" : "yes" }' "$W/huge/unpack.txt")
check '[ "$(jget "$out" folder)" = True ] && [ "$(jget "$out" output)" = "$M" ] && [ "$(stat -f %z "$M/shard.bin")" = 4400000000 ] && [ "$(stat -f %z "$M/edge-54.bin")" = 4294967295 ] && [ "$(cat "$M/config.json")" = small ] && [ "$(cat "$M"/réglage-*.json)" = 1234 ] && cmp -s "$W/huge/Model/shard.bin" "$M/shard.bin" && cmp -s "$W/huge/Model/edge-54.bin" "$M/edge-54.bin" && clean "$W/huge/u"' \
  "...and unlocks to the folder again, its big files the same byte for byte, read through the zip's ZIP64 records and fields (took $(secs "$t0" "$t1"))"
check '[ "$mids" -ge 2 ] && [ $rising = yes ] && tail -1 "$W/huge/unpack.txt" | grep -qx "progress unpacking $total $total"' \
  "...saying how far the unpacking has got on the way ($mids amounts, rising to $total bytes)"
# Past 4 GiB, a file of exactly 4 GiB less a byte has its sizes and its place in its ZIP64 field (28 bytes: both
# sizes, then the place), which Python's zipfile reads too. tail-edge.bin comes after shard.bin by name.
rm -rf "$M" && mkdir -p "$W/huge/Far" "$W/huge/fu" && mv "$W/huge/Model/shard.bin" "$W/huge/Far/"
dd if=/dev/zero of="$W/huge/Far/tail-edge.bin" bs=1 count=0 seek=4294967295 2> /dev/null && mark "$W/huge/Far/tail-edge.bin"
f=$("$FK" lock "$ALICE" "$W/huge/Far" 2>&1) && mv "$f" "$W/huge/fu/"
FK_KEEP_ZIPPED=1 "$FK" unlock "$ALICE" "$W/huge/fu/Far.zip.filekey" > /dev/null 2>&1
layout=$(python3 -I - "$W/huge/fu/Far.zip" <<'PY'
import struct, sys, zipfile
f = open(sys.argv[1], "rb")
f.seek(-42, 2)
locator = f.read(20)
f.seek(struct.unpack("<Q", locator[8:16])[0] + 40)
size, start = struct.unpack("<QQ", f.read(16))
f.seek(start)
cd, p = f.read(size), 0
while p < len(cd):
    c, u, n, m, k = struct.unpack("<IIHHH", cd[p + 20:p + 34])
    offset = struct.unpack("<I", cd[p + 42:p + 46])[0]
    name, extra = cd[p + 46:p + 46 + n], cd[p + 46 + n:p + 46 + n + m]
    if name == b"Far/tail-edge.bin":
        fields = struct.unpack("<HHQQQ", extra) if len(extra) == 28 else (0, 0, 0, 0, 0)
        wide = c == u == offset == 0xFFFFFFFF and fields[:4] == (1, 24, 4294967295, 4294967295) and fields[4] >= 1 << 32
        i = zipfile.ZipFile(sys.argv[1]).getinfo("Far/tail-edge.bin")
        print("zip64" if wide else "other", "python-reads" if i.file_size == 4294967295 and i.header_offset == fields[4] else "python-misreads")
    p += 46 + n + m + k
PY
)
rm -f "$W/huge/fu/Far.zip"
out=$("$FK" unlock "$ALICE" "$W/huge/fu/Far.zip.filekey" 2>&1)
check '[ "$layout" = "zip64 python-reads" ] && [ "$(jget "$out" folder)" = True ] && [ "$(stat -f %z "$W/huge/fu/Far/tail-edge.bin")" = 4294967295 ] && [ "$(stat -f %z "$W/huge/fu/Far/shard.bin")" = 4400000000 ] && cmp -s "$W/huge/Far/tail-edge.bin" "$W/huge/fu/Far/tail-edge.bin" && cmp -s "$W/huge/Far/shard.bin" "$W/huge/fu/Far/shard.bin" && clean "$W/huge/fu"' \
  "a file of 4 GiB less a byte past 4 GiB, its sizes and place in a ZIP64 field ($layout), locks and unlocks the same byte for byte"
rm -rf "$W/huge"

echo "== unlocking a locked folder gives the folder back"
CRAFT="$HERE/zipcraft.py"
MARK=app.filekey.bundle=folder
# names <dir>: the names in it, sorted, each followed by "|"
names() { ls -A "$1" | LC_ALL=C sort | tr '\n' '|'; }
# sametimes <a> <b>: every item in <b> (itself included) has its twin's time in <a>, to the 2 seconds a zip keeps
sametimes() { python3 -I - "$1" "$2" <<'PY2'
import os, sys
a, b = sys.argv[1:3]
paths = [""]
for d, dirs, files in os.walk(b):
    paths += [os.path.relpath(os.path.join(d, n), b) for n in dirs + files]
bad = [p or "." for p in paths if abs(os.lstat(os.path.join(a, p)).st_mtime - os.lstat(os.path.join(b, p)).st_mtime) > 2]
print(" ".join(bad))
sys.exit(1 if bad else 0)
PY2
}
# unmarked <dir>: how many items in it (itself included, links and the "._" files that hold xattrs on exFAT aside)
# lack the quarantine flag
unmarked() { [ -d "$1" ] || { echo missing; return 1; }; find "$1" ! -type l ! -name '._*' -exec sh -c 'for f; do xattr -p com.apple.quarantine "$f" > /dev/null 2>&1 || echo "$f"; done' _ {} + | wc -l | tr -d ' '; }
# badmodes <dir>: folders that aren't 0700 and files that aren't 0600 or 0700
badmodes() { [ -d "$1" ] || { echo missing; return 1; }; find "$1" \( -type d ! -perm 700 \) -o \( -type f ! -perm 600 ! -perm 700 \) | wc -l | tr -d ' '; }
T="$W/unf/Tree"
mkdir -p "$T/sub/deeper" "$T/empty" "$T/日本"
printf 'hello\n' > "$T/a.txt" && printf dot > "$T/.hidden" && printf é > "$T/日本/Café.txt"
printf '#!/bin/sh\necho hi\n' > "$T/sub/go.sh" && chmod 755 "$T/sub/go.sh"
head -c 3000000 /dev/urandom > "$T/sub/deeper/big.bin" && : > "$T/sub/zero.txt"
ln -s a.txt "$T/in" && ln -s /etc/hosts "$T/out" && ln -s nowhere "$T/dangle" && ln -s ../a.txt "$T/sub/up"
find "$T" -exec touch -h -t 202301020304.05 {} + && touch -t 202206070809.10 "$T/a.txt" "$T/sub"
f=$("$FK" lock "$ALICE" "$T" 2>&1) && mkdir -p "$W/unf/u" && cp "$f" "$W/unf/u/"
want_mark="[['app.filekey.bundle', '$(printf folder | xxd -p)']]"
check '[ "$(jget "$(TS open "$ALICE" "$f")" extras)" = "$want_mark" ]' \
  "a folder's lock marks it as a folder (the extra app.filekey.bundle = folder), which TS reads like any extra"
out=$("$FK" unlock "$ALICE" "$W/unf/u/Tree.zip.filekey" 2>&1)
U="$W/unf/u/Tree"
check '[ "$(jget "$out" folder)" = True ] && [ "$(jget "$out" output)" = "$U" ] && [ -z "$(jget "$out" zip_reason)" ] && [ "$(tree "$U")" = "$(tree "$T")" ] && [ "$(names "$W/unf/u")" = "Tree|Tree.zip.filekey|" ] && clean "$W/unf/u"' \
  "a locked folder unlocks to the folder: every file, folder, hidden file, empty folder and empty file as it was, links kept as links (in, out, dangling)"
check '[ "$(badmodes "$U")" = 0 ] && [ "$(stat -f %Lp "$U")" = 700 ] && [ "$(stat -f %Lp "$U/sub/go.sh")" = 700 ] && [ "$(stat -f %Lp "$U/a.txt")" = 600 ]' \
  "...private: folders 0700, files 0600, or 0700 when their owner could run them"
off=$(sametimes "$T" "$U"); trc=$?
check '[ $trc = 0 ] && [ -z "$off" ]' "...every item with its time, to the 2 seconds a zip keeps${off:+ (not: $off)}"
check '[ "$(jget "$out" quarantined)" = True ] && [ "$(unmarked "$U")" = 0 ]' "...and every file and folder in it marked as downloaded"
printf sentinel > "$U/sentinel.txt" && printf changed > "$U/a.txt"
was=$(tree "$U"); ino=$(stat -f %i "$U")
out=$("$FK" unlock "$ALICE" "$W/unf/u/Tree.zip.filekey" 2>&1)
check '[ "$(jget "$out" output)" = "$W/unf/u/Tree (2)" ] && [ "$(tree "$W/unf/u/Tree (2)")" = "$(tree "$T")" ] && [ "$(tree "$U")" = "$was" ] && [ "$(stat -f %i "$U")" = "$ino" ] && clean "$W/unf/u"' \
  "a folder already there is never touched (what was put in it since is still there), and the second copy is 'Tree (2)'"
mkdir -p "$W/unf/c1" "$W/unf/c2" "$W/unf/p" "$W/unf/cut" && for d in c1 c2 p cut; do cp "$f" "$W/unf/$d/"; done
err=$(FK_CANCEL_AT=unpack "$FK" unlock "$ALICE" "$W/unf/c1/Tree.zip.filekey" 2>&1)
check '[ "$(swcode <<< "$err")" = cancelled ] && [ "$(names "$W/unf/c1")" = "Tree.zip.filekey|" ] && clean "$W/unf/c1"' \
  "locking FileKey while a folder is unpacked stops it after the file it's on: nothing appears"
err=$(FK_CANCEL_AT=publish "$FK" unlock "$ALICE" "$W/unf/c2/Tree.zip.filekey" 2>&1)
check '[ "$(swcode <<< "$err")" = cancelled ] && [ "$(names "$W/unf/c2")" = "Tree.zip.filekey|" ] && clean "$W/unf/c2"' \
  "...and just before the finished folder would appear: still nothing"
out=$(FK_PROBE=1 "$FK" unlock "$ALICE" "$W/unf/p/Tree.zip.filekey" 2> "$W/probe-unf.txt")
check '[ "$(jget "$out" folder)" = True ] && allmatch "$W/probe-unf.txt" "^probe (unpack|publish) quarantine=yes new-visible=0$" && grep -q "^probe unpack" "$W/probe-unf.txt" && tail -1 "$W/probe-unf.txt" | grep -q "^probe publish"' \
  "...the folder is built out of sight, marked as downloaded from the start, and appears whole in one rename"
patch "$W/unf/cut/Tree.zip.filekey" 'del b[-100:]'
err=$("$FK" unlock "$ALICE" "$W/unf/cut/Tree.zip.filekey" 2>&1)
check '[ "$(swcode <<< "$err")" = auth_failed ] && [ "$(names "$W/unf/cut")" = "Tree.zip.filekey|" ] && clean "$W/unf/cut"' \
  "a locked folder cut short fails to unlock (auth_failed), and no part of it appears"
mkdir -p "$W/crash2/Many" && for i in $(seq 1 150); do printf "file $i" > "$W/crash2/Many/f$i.txt"; done
f=$("$FK" lock "$ALICE" "$W/crash2/Many" 2>&1) && mkdir -p "$W/crash2/u" && mv "$f" "$W/crash2/u/"
FK_SLOW_MS=20 FK_PROGRESS=1 "$FK" unlock "$ALICE" "$W/crash2/u/Many.zip.filekey" > /dev/null 2> "$W/crash2/progress.txt" &
pid=$!
for _ in $(seq 1 200); do grep -q "^progress unpacking" "$W/crash2/progress.txt" 2> /dev/null && break; sleep 0.05; done
sleep 0.3
kill -9 "$pid"; wait "$pid" 2> /dev/null
entry=$(ls "$FK_SCRATCH_LEDGER" | head -1); entries=$(ls "$FK_SCRATCH_LEDGER" | wc -l | tr -d ' ')
left=""; if [ -n "$entry" ]; then left=$(tail -n +2 "$FK_SCRATCH_LEDGER/$entry"); fi
check '[ "$entries" = 1 ] && [[ "$left" == "$W/crash2/u/.filekey-scratch-"* ]] && [ -n "$(ls "$left/folder" 2> /dev/null)" ] && [ "$(ls "$W/crash2/u" | tr "\n" "|")" = "Many.zip.filekey|" ]' \
  "a force-quit while a folder is unpacked leaves the part built in a hidden temp folder beside it, recorded in the ledger, and nothing in place"
n=$("$FK" sweep)
check '[ "$n" = "removed=1" ] && [ ! -e "$left" ] && [ "$(names "$W/crash2/u")" = "Many.zip.filekey|" ] && clean "$W/crash2/u"' "...which the next launch's sweep removes"
# The same with the folder it's unpacked in moved first (held after its first file, FK_HOLD_AT): the hidden temp folder
# goes with it, and the sweep finds it where it is now.
mkdir -p "$W/crash4/In" "$W/crash4/hold" && cp "$W/crash2/u/Many.zip.filekey" "$W/crash4/In/"
FK_HOLD_AT=unpack FK_HOLD_DIR="$W/crash4/hold" "$FK" unlock "$ALICE" "$W/crash4/In/Many.zip.filekey" > /dev/null 2>&1 &
pid=$!
for _ in $(seq 1 1500); do [ -n "$(ls "$W/crash4/hold")" ] && break; sleep 0.02; done
mv "$W/crash4/In" "$W/crash4/Moved" && kill -9 "$pid"; wait "$pid" 2> /dev/null
left=$(ls -d "$W/crash4/Moved/.filekey-scratch-"* 2> /dev/null); entries=$(ls "$FK_SCRATCH_LEDGER" | wc -l | tr -d ' ')
had=""; if [ -n "$left" ]; then had=$(ls "$left/folder" 2> /dev/null | head -1); fi
n=$("$FK" sweep)
check '[ -n "$left" ] && [ -n "$had" ] && [ "$entries" = 1 ] && [ "$n" = "removed=1" ] && [ ! -e "$left" ] && [ "$(names "$W/crash4/Moved")" = "Many.zip.filekey|" ] && clean "$W/crash4/Moved"' \
  "...and when the folder it was unpacked in was moved before the force-quit, the sweep finds the hidden temp folder where it went ($n)"
# ...and with a copy of the folder it was in put back where that was, the copy of the temp folder in it taking the
# recorded path: the sweep still finds the moved one by its inode, and leaves the copy alone.
mkdir -p "$W/crash5/In" "$W/crash5/hold" && cp "$W/crash2/u/Many.zip.filekey" "$W/crash5/In/"
FK_HOLD_AT=unpack FK_HOLD_DIR="$W/crash5/hold" "$FK" unlock "$ALICE" "$W/crash5/In/Many.zip.filekey" > /dev/null 2>&1 &
pid=$!
for _ in $(seq 1 1500); do [ -n "$(ls "$W/crash5/hold")" ] && break; sleep 0.02; done
mv "$W/crash5/In" "$W/crash5/Moved" && kill -9 "$pid"; wait "$pid" 2> /dev/null
left=$(ls -d "$W/crash5/Moved/.filekey-scratch-"* 2> /dev/null); copy=""
if [ -n "$left" ]; then cp -R "$W/crash5/Moved" "$W/crash5/In" && copy="$W/crash5/In/${left##*/}"; fi
n=$("$FK" sweep)
check '[ -n "$left" ] && [ -n "$copy" ] && [ "$n" = "removed=1" ] && [ ! -e "$left" ] && [ -d "$copy/folder" ] && [ "$(names "$W/crash5/Moved")" = "Many.zip.filekey|" ] && [ -z "$(ls "$FK_SCRATCH_LEDGER")" ]' \
  "...and when a copy of that folder has been put back where it was, the sweep still finds the moved temp folder and removes it, and leaves the copy alone ($n)"

# Files that hold a zip but not a folder to unpack stay as they are.
mkdir -p "$W/stay" && python3 -I "$CRAFT" ok "$W/stay/ok.zip"
stay() { # stay <case> <name> <mime> <extras> <label> [VAR=value for fkcli]
  local d="$W/stay/$1" want="$2" out
  mkdir -p "$d" && TS wrap "$ALICE" "$ALICE" "$W/stay/ok.zip" "$2" "$3" "$4" "$d/x.filekey"
  out=$(env ${6-} "$FK" unlock "$ALICE" "$d/x.filekey" 2>&1)
  check '[ "$(jget "$out" folder)" = False ] && [ -z "$(jget "$out" zip_reason)" ] && [ "$(jget "$out" output)" = "$d/$want" ] && cmp -s "$d/$want" "$W/stay/ok.zip" && clean "$d"' "$5"
}
stay unmarked Top.zip application/zip - "a zip locked without the folder mark (as filekey.app's bundles are today) unlocks to the zip"
stay other-mark Top.zip application/zip app.filekey.bundle=files "...and so does one with a mark FileKey doesn't know"
stay not-zip-type Top.zip application/octet-stream "$MARK" "...or a marked one whose type isn't a zip"
stay not-zip-name Top.bin application/zip "$MARK" "...or whose name doesn't end in .zip (it stays Top.bin)"
stay kept Top.zip application/zip "$MARK" "...and FK_KEEP_ZIPPED (for these tests) gives the zip of a marked one" FK_KEEP_ZIPPED=1
mkdir -p "$W/stay/own/u" && cp "$W/stay/ok.zip" "$W/stay/own/Photos.zip"
f=$("$FK" lock "$ALICE" "$W/stay/own/Photos.zip" 2>&1) && mv "$f" "$W/stay/own/u/"
out=$("$FK" unlock "$ALICE" "$W/stay/own/u/Photos.zip.filekey" 2>&1)
check '[ "$(jget "$out" folder)" = False ] && [ "$(jget "$out" extras)" = "[]" ] && cmp -s "$W/stay/own/u/Photos.zip" "$W/stay/own/Photos.zip" && clean "$W/stay/own/u"' \
  "a .zip of your own, locked as a file, unlocks to the same .zip"

# Zips made the way filekey.app makes its bundles: no Unix modes, sizes after the data, folders only where empty.
mkdir -p "$W/web/Web/sub" "$W/web/Web/empty" "$W/web/m" "$W/web/n" "$W/web/two"
printf hello > "$W/web/Web/a.txt" && printf yo > "$W/web/Web/sub/b.txt" && printf é > "$W/web/Web/Café.txt"
TS fflate "$W/web/web.zip" "Web/a.txt=hello" "Web/sub/b.txt=yo" "Web/Café.txt=é" "Web/empty/="
TS wrap "$ALICE" "$ALICE" "$W/web/web.zip" Web.zip application/zip "$MARK" "$W/web/m/Web.zip.filekey"
out=$("$FK" unlock "$ALICE" "$W/web/m/Web.zip.filekey" 2>&1)
check '[ "$(jget "$out" folder)" = True ] && [ "$(tree "$W/web/m/Web")" = "$(tree "$W/web/Web")" ] && [ "$(badmodes "$W/web/m/Web")" = 0 ] && clean "$W/web/m"' \
  "a zip made the way filekey.app makes bundles, marked, unpacks to its folder (empty folder, UTF-8 name and all)"
TS wrap "$ALICE" "$ALICE" "$W/web/web.zip" Web.zip application/zip - "$W/web/n/Web.zip.filekey"
out=$("$FK" unlock "$ALICE" "$W/web/n/Web.zip.filekey" 2>&1)
check '[ "$(jget "$out" folder)" = False ] && cmp -s "$W/web/n/Web.zip" "$W/web/web.zip"' "...unmarked, as filekey.app makes them today, it stays the zip"
TS fflate "$W/web/two.zip" "A/x.txt=1" "B/y.txt=2"
TS wrap "$ALICE" "$ALICE" "$W/web/two.zip" Two.zip application/zip "$MARK" "$W/web/two/Two.zip.filekey"
out=$("$FK" unlock "$ALICE" "$W/web/two/Two.zip.filekey" 2>&1)
check '[ "$(jget "$out" zip_reason)" = not_unpackable ] && cmp -s "$W/web/two/Two.zip" "$W/web/two.zip" && [ "$(names "$W/web/two")" = "Two.zip|Two.zip.filekey|" ] && clean "$W/web/two"' \
  "...and one with files under two top folders comes back as the zip (not_unpackable)"

# Zips made by hand (Tests/zipcraft.py), each right or wrong in one way, locked by you and marked as a folder: each
# unpacks, or comes back as the very zip that was locked, with its reason, and nothing else left.
mkdir -p "$W/craft" && : > "$W/craft/caseprobe"
if [ -e "$W/craft/CASEPROBE" ]; then caseless=1; else caseless=0; fi
crafted() { # crafted <case> <want> <sender prf> <label> [VAR=value]
  local zip="$W/craft/$1.zip" d="$W/craft/$1-$3" want="$2" out got note="" listing lrc
  mkdir -p "$d" && TS wrap "$3" "$ALICE" "$zip" Top.zip application/zip "$MARK" "$d/Top.zip.filekey"
  out=$(env ${5-} "$FK" unlock "$ALICE" "$d/Top.zip.filekey" 2>&1)
  if [ "$(jget "$out" folder)" = True ]; then got=folder; else got=$(jget "$out" zip_reason); fi
  if [ "$got" != "$want" ]; then note=" (got ${got:-an error: $out}${got:+: $(jget "$out" zip_detail)})"; fi
  if [ "$want" = folder ]; then
    listing=$(python3 -I "$CRAFT" tree "$1"); lrc=$? # what the zip holds, by zipcraft's own account of it
    check '[ "$got" = folder ] && [ "$(names "$d")" = "Top|Top.zip.filekey|" ] && [ $lrc = 0 ] && [ "$(tree "$d/Top")" = "$listing" ] && clean "$d"' \
      "$4 -> folder, with all its zip has$note"
  else
    check '[ "$got" = "$want" ] && cmp -s "$d/Top.zip" "$zip" && [ "$(names "$d")" = "Top.zip|Top.zip.filekey|" ] && clean "$d"' \
      "$4 -> $want, the zip comes back whole$note"
  fi
}
while read -r name want; do
  python3 -I "$CRAFT" "$name" "$W/craft/$name.zip"
  if [ "$name" = case ] && [ $caseless = 0 ]; then want=folder; fi
  case "$name" in
    many) crafted "$name" "$want" "$ALICE" "$name (more entries than allowed)" FK_MAX_ZIP_ENTRIES=10 ;;
    implied-many) crafted "$name" "$want" "$ALICE" "$name (more items than allowed, from folders the zip doesn't list)" FK_MAX_ZIP_ENTRIES=10 ;;
    *) crafted "$name" "$want" "$ALICE" "$name" ;;
  esac
done < <(python3 -I "$CRAFT" list)
d="$W/craft/ok-links-$ALICE"
check '[ "$(readlink "$d/Top/in")" = a.txt ] && [ "$(readlink "$d/Top/out")" = /etc/hosts ] && [ "$(cat "$d/Top/a.txt")" = hi ]' "...your own links come back as they were, even one leading out of the folder"
check '[ "$(tree "$W/craft/ok-$ALICE/Top")" = "$(printf "a.txt file - %s\nempty dir\nsub dir\nsub/b.sh file x %s" "$(printf hi | shasum -a 256 | cut -c1-64)" "$(printf run | shasum -a 256 | cut -c1-64)")" ]' \
  "...and a plain one has exactly what its zip lists"
d="$W/craft/ok-dates-$ALICE/Top"
leap=$(stat -f %Sm -t %Y-%m-%dT%H:%M:%S "$d/leap.txt" 2> /dev/null)
fresh=$(python3 -I -c 'import os, sys, time; print(sum(abs(time.time() - os.lstat(os.path.join(sys.argv[1], n)).st_mtime) < 3600 for n in sys.argv[2:]))' "$d" feb31.txt feb29.txt month13.txt day0.txt hour24.txt 2> /dev/null)
check '[ "$leap" = 2024-02-29T03:04:06 ] && [ "$fresh" = 5 ]' \
  "...a leap day keeps its date, and times that aren't real (a 31st of February, a 13th month, hour 24) aren't made into others ($fresh of 5 keep the time they were made at)"
crafted ok folder "$BOB" "a folder from someone else (shared to you)"
check '[ "$(unmarked "$W/craft/ok-$BOB/Top")" = 0 ] && [ "$(badmodes "$W/craft/ok-$BOB/Top")" = 0 ]' "...is marked as downloaded throughout, and private"
crafted ok-links links "$BOB" "...but one with links in it"
crafted ok-control unsafe_name "$BOB" "...or a control character in a name"
crafted dotdot unsafe_name "$BOB" "...or a name that climbs out of its folder (every check applies to every file)"
crafted backslash unsafe_name "$BOB" "...or a backslash in a name (yours keep theirs: see backslash above)"
crafted bidi unsafe_name "$BOB" "...or a bidi control in a name (yours keep theirs: see bidi above)"

# 65,535 entries get ZIP64 end records too: the count reads all ones in the end record, which could mean more.
mkdir -p "$W/lim/F" "$W/lim/u"
python3 -I -c 'import os, sys; [os.close(os.open(os.path.join(sys.argv[1], f"f{i}"), os.O_CREAT | os.O_WRONLY, 0o644)) for i in range(65534)]' "$W/lim/F"
t0=$(now); f=$("$FK" lock "$ALICE" "$W/lim/F" 2>&1); t1=$(now)
mv "$f" "$W/lim/u/" && FK_KEEP_ZIPPED=1 "$FK" unlock "$ALICE" "$W/lim/u/F.zip.filekey" > /dev/null 2>&1
end=$(python3 -I -c 'import struct, sys; b = open(sys.argv[1], "rb").read(); print(struct.unpack("<H", b[-12:-10])[0], "locator" if b[-42:-38] == b"PK\x06\x07" else "no-locator")' "$W/lim/u/F.zip" 2>&1)
rm -f "$W/lim/u/F.zip"
t2=$(now); out=$("$FK" unlock "$ALICE" "$W/lim/u/F.zip.filekey" 2>&1); t3=$(now)
check '[ "$end" = "65535 locator" ] && [ "$(jget "$out" folder)" = True ] && [ "$(ls "$W/lim/u/F" | wc -l | tr -d " ")" = 65534 ] && diff -q <(ls "$W/lim/F") <(ls "$W/lim/u/F") > /dev/null && clean "$W/lim/u"' \
  "a folder of 65,535 items, whose zip has ZIP64 end records for its count ($end), locks (took $(secs "$t0" "$t1")) and unlocks to the folder (took $(secs "$t2" "$t3"))"
rm -rf "$W/lim/u/F" "$W/lim/u/F.zip.filekey" && : > "$W/lim/F/one-more"
f=$("$FK" lock "$ALICE" "$W/lim/F" 2>&1) && mv "$f" "$W/lim/u/"
out=$("$FK" unlock "$ALICE" "$W/lim/u/F.zip.filekey" 2>&1)
check '[ "$(jget "$out" folder)" = True ] && [ "$(ls "$W/lim/u/F" | wc -l | tr -d " ")" = 65535 ] && clean "$W/lim/u"' \
  "...and with one more, too"
rm -rf "$W/lim"

echo "== suite 0x02 refusals: the same code as TS, except where noted (and no output or temp folders left behind)"
mkdir -p "$W/neg"
# The Mac app sorts a file by its first bytes before opening it (like the web drop zone), so a header it
# doesn't support is "unsupported_file" there, where the TS core, opening it anyway, names the field.
neg() { # neg <name> <expected Swift code> <prf> <python edit or ''> [TS code, when it differs]
  local label="$1" code="$2" tscode="${5:-$2}" d="$W/neg/$1"   # check() evals in its own scope: use locals
  mkdir -p "$d"; cp "$W/ts/ts-self-200000.bin.filekey" "$d/x.filekey"
  if [ -n "$4" ]; then patch "$d/x.filekey" "$4"; fi
  local err ts; err=$("$FK" unlock "$3" "$d/x.filekey" 2>&1)
  ts=$(jget "$(TS open "$3" "$d/x.filekey" 2> /dev/null)" error)
  check '[ "$(swcode <<< "$err")" = "$code" ] && [ "$ts" = "$tscode" ] && only "$d" x.filekey && clean "$d"' "$label -> $code (TS: ${ts:-none}), nothing written"
}
neg "flipped payload byte" auth_failed "$ALICE" 'b[100000] ^= 1'
neg "flipped metadata byte" auth_failed "$ALICE" 'b[60] ^= 1'
neg "last chunk cut short" auth_failed "$ALICE" 'del b[-100:]'
neg "whole last chunk removed" auth_failed "$ALICE" 'del b[len(b) - (200000 - 3 * 65536 + 16):]'
neg "byte appended" auth_failed "$ALICE" 'b.append(0)'
neg "wrong passkey" auth_failed "$EVE" ''
neg "unknown flags byte" unsupported_file "$ALICE" 'b[6] = 1' flags_nonzero
neg "other site's namespace" wrong_namespace "$ALICE" 'b[8] ^= 0xff'
neg "unknown suite" unsupported_file "$ALICE" 'b[5] = 7' suite_id
neg "cut after the header" truncated "$ALICE" 'del b[30:]'
# A suite 0x02 file: its 12-byte header, a 32-byte salt, then the metadata's length (4 bytes) and the metadata.
neg "cut where the payload starts" no_chunks "$ALICE" 'm = int.from_bytes(b[44:48], "big"); del b[48 + m:]'
neg "cut 10 bytes into the first chunk" incomplete_chunk "$ALICE" 'm = int.from_bytes(b[44:48], "big"); del b[48 + m + 10:]'
err=$("$FK" lock "$ALICE" "$W/ts/ts-self-1.bin.filekey" 2>&1)
check '[ "$(swcode <<< "$err")" = already_locked ]' "won't lock a file that's already locked"

echo "== suite 0x01 refusals: Swift and TS give the same code"
# Layout: header 0..12, sender_pk 12..77, hpke_enc 77..142, u32 metadata length 142..146, metadata 146..
EVE_PK=$(jget "$("$FK" fingerprint "$EVE")" static_pk)
mkdir -p "$W/neg1"
neg1() { # neg1 <name> <python edit> [prf, default Bob's]
  local label="$1" d="$W/neg1/$1" prf="${3:-$BOB}"
  mkdir -p "$d"; cp "$W/ts/ts-shared.bin.shared.filekey" "$d/x.filekey"
  if [ -n "$2" ]; then patch "$d/x.filekey" "$2"; fi
  local sw ts
  sw=$("$FK" unlock "$prf" "$d/x.filekey" 2>&1 | swcode)
  ts=$(jget "$(TS open "$prf" "$d/x.filekey" 2> /dev/null)" error)
  check '[ -n "$sw" ] && [ "$sw" = "$ts" ] && only "$d" x.filekey && clean "$d"' "$label -> $sw (TS: ${ts:-none}), nothing written"
}
neg1 "sender key swapped for another real key" "b[12:77] = bytes.fromhex('$EVE_PK')"
neg1 "sender key off the curve" 'b[40] ^= 1'
neg1 "sender key with a bad prefix" 'b[12] = 2'
neg1 "ephemeral key off the curve" 'b[100] ^= 1'
neg1 "metadata length out of bounds" 'b[142:146] = (0).to_bytes(4, "big")'
neg1 "flipped metadata byte" 'b[150] ^= 1'
neg1 "flipped payload byte" 'b[100000] ^= 1'
neg1 "last chunk cut short" 'del b[-50:]'
neg1 "cut inside the keys" 'del b[100:]'
neg1 "opened by the sender, not the recipient" '' "$ALICE"

echo "== metadata that authenticates but breaks a rule: Swift and TS give the rule's code"
mkdir -p "$W/bad"
# Each case and the code for the rule it breaks: a decryption failure (auth_failed) would mean the case
# never reached the metadata checks at all.
BADMETA="version=metadata_version separator=filename_separator backslash=filename_separator control=filename_control
  space=filename_space dotdot=filename_dotdot name-utf8=filename_utf8 mime-utf8=mime_utf8 dup-extras=extras_duplicate
  empty-extras-key=extras_key_length trailing=metadata_trailing size-too-large=size_too_large
  created-too-large=created_too_large overrun=size_overrun short=size_mismatch name-length=filename_length
  mime-length=mime_length extras-count=extras_count extras-value-length=extras_value_length extras-key-utf8=extras_key_utf8"
made=$("$FK" make-badmeta "$ALICE" "$W/bad" 2>&1)
want=$(for p in $BADMETA; do printf '%s ' "${p%%=*}"; done)
check '[ "$made " = "$want" ]' "make-badmeta made all $(wc -w <<< "$want" | tr -d ' ') cases"
for p in $BADMETA; do
  label=${p%%=*} rule=${p#*=}
  d="$W/bad/$label"; mkdir -p "$d"; mv "$W/bad/bad-$label.filekey" "$d/x.filekey" 2> /dev/null
  sw=$("$FK" unlock "$ALICE" "$d/x.filekey" 2>&1 | swcode)
  ts=$(jget "$(TS open "$ALICE" "$d/x.filekey" 2> /dev/null)" error)
  check '[ "$sw" = "$rule" ] && [ "$ts" = "$rule" ] && only "$d" x.filekey && clean "$d"' "$label -> $rule (Swift: ${sw:-none}, TS: ${ts:-none}), nothing written"
done

echo "== names"
nm() { # nm <fixture> <expected output name>
  local want="$2" d="$W/names/$1"
  mkdir -p "$d"; cp "$W/ts/ts-name-$1.filekey" "$d/"
  "$FK" unlock "$ALICE" "$d/ts-name-$1.filekey" > /dev/null 2>&1
  check 'ls "$d" | grep -Fxq -- "$want"' "$3"   # the name as stored on disk, byte for byte
}
nm bidi "invoicetxt.exe" "bidi override stripped (invoice<RLO>txt.exe)"
nm dotfile "_zshrc" "no dotfiles: .zshrc -> _zshrc"
nm dots "filekey-output" "'...' -> filekey-output"
nm unicode "Résumé 2026 📄.pdf" "unicode name kept"
R1="$W/names/unicode/Résumé 2026 📄.pdf"
first=$(shasum -a 256 < "$R1" | cut -c1-64) && printf sentinel > "$R1" && ino=$(stat -f %i "$R1")
out=$(FK_PROBE=1 "$FK" unlock "$ALICE" "$W/names/unicode/ts-name-unicode.filekey" 2> "$W/probe-names.txt")
check '[ "$(cat "$R1")" = sentinel ] && [ "$(stat -f %i "$R1")" = "$ino" ] && hasheq "$(shasum -a 256 < "$W/names/unicode/Résumé 2026 📄 (2).pdf" | cut -c1-64)" "$first"' \
  "existing file never replaced (what was put in it since is still there): the second copy is 'Résumé 2026 📄 (2).pdf', whole"
mkdir -p "$W/nfc" && printf x > "$W/nfc/$(printf 'Re\xcc\x81sume\xcc\x81.txt')"   # an NFD name on disk
f=$("$FK" lock "$ALICE" "$W/nfc/$(printf 'Re\xcc\x81sume\xcc\x81.txt')" 2>&1)
check '[ "$(jget "$(TS open "$ALICE" "$f")" name)" = "Résumé.txt" ]' "names are stored composed (NFC), like browsers send them"
# A name can be longer than 255 bytes: APFS, HFS+, exFAT and FAT allow 255 UTF-16 units (HFS+ once decomposed).
mkdir -p "$W/longn/u" && python3 -I - "$W/longn" <<'PY'
import os, sys
d = os.path.join(sys.argv[1], "Long")
os.makedirs(os.path.join(d, "\u65e5\u672c\u8a9e" * 30))
open(os.path.join(d, "\u00e9" * 130 + ".txt"), "wb").write(b"accents\n")
open(os.path.join(d, "\u65e5\u672c\u8a9e" * 30, "\u6587" * 200 + ".txt"), "wb").write(b"cjk\n")
PY
f=$("$FK" lock "$ALICE" "$W/longn/Long" 2>&1) && mv "$f" "$W/longn/u/"
out=$("$FK" unlock "$ALICE" "$W/longn/u/Long.zip.filekey" 2>&1)
check '[ "$(jget "$out" folder)" = True ] && [ "$(tree "$W/longn/u/Long")" = "$(tree "$W/longn/Long")" ] && clean "$W/longn/u"' \
  "a folder with names of 264, 270 and 604 bytes (each within 255 UTF-16 units) locks and unlocks to the folder, every name as it was"
check '[ "$(jget "$out" quarantined)" = True ] && [ -n "$(xattr -p com.apple.quarantine "$(jget "$out" output)" 2> /dev/null)" ] && allmatch "$W/probe-names.txt" "^probe publish quarantine=yes new-visible=0$"' \
  "unlocked file carries the quarantine flag, already set the moment before it appears"

echo "== unlocking when something goes wrong"
# A disk that can't take the quarantine flag (FK_FAIL_QUARANTINE plays one): your own folder still comes back as the
# folder, saying it isn't marked; one from someone else comes back as the very zip that was locked, never as a folder
# without the flag; and a file comes back whole, saying it isn't marked.
python3 -I "$CRAFT" ok "$W/qz.zip" && mkdir -p "$W/qf/own" "$W/qf/bob" "$W/qf/file/u"
TS wrap "$ALICE" "$ALICE" "$W/qz.zip" Top.zip application/zip "$MARK" "$W/qf/own/Top.zip.filekey"
TS wrap "$BOB" "$ALICE" "$W/qz.zip" Top.zip application/zip "$MARK" "$W/qf/bob/Top.zip.filekey"
out=$(FK_FAIL_QUARANTINE=items "$FK" unlock "$ALICE" "$W/qf/own/Top.zip.filekey" 2>&1)
check '[ "$(jget "$out" folder)" = True ] && [ "$(jget "$out" quarantined)" = False ] && [ "$(tree "$W/qf/own/Top")" = "$(python3 -I "$CRAFT" tree ok)" ] && clean "$W/qf/own"' \
  "a folder of yours on a disk that can't take the quarantine flag unlocks to the folder, saying it isn't marked"
out=$(FK_FAIL_QUARANTINE=items "$FK" unlock "$ALICE" "$W/qf/bob/Top.zip.filekey" 2>&1)
check '[ "$(jget "$out" zip_reason)" = quarantine ] && cmp -s "$W/qf/bob/Top.zip" "$W/qz.zip" && [ "$(jget "$out" quarantined)" = True ] && [ "$(names "$W/qf/bob")" = "Top.zip|Top.zip.filekey|" ] && clean "$W/qf/bob"' \
  "...one from someone else comes back as the zip that was locked (quarantine), itself marked, and no folder"
head -c 100000 /dev/urandom > "$W/qf/file/x.bin" && f=$("$FK" lock "$ALICE" "$W/qf/file/x.bin" 2>&1) && mv "$f" "$W/qf/file/u/"
out=$(FK_FAIL_QUARANTINE=all "$FK" unlock "$ALICE" "$W/qf/file/u/x.bin.filekey" 2>&1)
check 'hasheq "$(jget "$out" sha256)" "$(TS sha "$W/qf/file/x.bin")" && [ "$(jget "$out" quarantined)" = False ] && clean "$W/qf/file/u"' \
  "...and a file there comes back whole, saying it isn't marked"
# Something from someone else never comes back without that flag: where nothing can take it (FK_FAIL_QUARANTINE=all),
# a file or folder of theirs is refused (no_quarantine), on either kind of disk, and nothing appears.
mkdir -p "$W/nq/f" "$W/nq/n" "$W/nq/d" && head -c 100000 /dev/urandom > "$W/nq/x.bin"
TS wrap "$BOB" "$ALICE" "$W/nq/x.bin" x.bin application/octet-stream - "$W/nq/f/x.bin.filekey" && cp "$W/nq/f/x.bin.filekey" "$W/nq/n/"
cp "$W/qf/bob/Top.zip.filekey" "$W/nq/d/"
e1=$(FK_FAIL_QUARANTINE=all "$FK" unlock "$ALICE" "$W/nq/f/x.bin.filekey" 2>&1)
e2=$(FK_FAIL_QUARANTINE=all FK_NO_CLONE=1 "$FK" unlock "$ALICE" "$W/nq/n/x.bin.filekey" 2>&1)
e3=$(FK_FAIL_QUARANTINE=all "$FK" unlock "$ALICE" "$W/nq/d/Top.zip.filekey" 2>&1)
check '[ "$(swcode <<< "$e1")" = no_quarantine ] && [ "$(swcode <<< "$e2")" = no_quarantine ] && [ "$(swcode <<< "$e3")" = no_quarantine ] && only "$W/nq/f" x.bin.filekey && only "$W/nq/n" x.bin.filekey && only "$W/nq/d" Top.zip.filekey && clean "$W/nq/f" "$W/nq/n" "$W/nq/d"' \
  "a file or folder from someone else, where nothing can be marked as downloaded, is refused (no_quarantine) on either kind of disk, and nothing appears"
# A disk that fills up while a folder is unpacked (FK_FAIL_WRITE plays it: ENOSPC, 28): the zip comes back instead
# (no_space), whole, and no part of the folder is left. Any other trouble writing (EIO, 5) fails the unlock.
mkdir -p "$W/wf/F" "$W/wf/full" "$W/wf/eio" "$W/wf/z" && head -c 3000000 /dev/urandom > "$W/wf/F/big.bin" && printf hi > "$W/wf/F/a.txt"
f=$("$FK" lock "$ALICE" "$W/wf/F" 2>&1) && for d in full eio z; do cp "$f" "$W/wf/$d/"; done
FK_KEEP_ZIPPED=1 "$FK" unlock "$ALICE" "$W/wf/z/F.zip.filekey" > /dev/null 2>&1
out=$(FK_FAIL_WRITE=28:1048576 "$FK" unlock "$ALICE" "$W/wf/full/F.zip.filekey" 2>&1)
check '[ "$(jget "$out" zip_reason)" = no_space ] && [ -s "$W/wf/z/F.zip" ] && cmp -s "$W/wf/full/F.zip" "$W/wf/z/F.zip" && [ "$(names "$W/wf/full")" = "F.zip|F.zip.filekey|" ] && clean "$W/wf/full"' \
  "a disk that fills up while a folder is unpacked gives the zip back instead (no_space), whole, and no part of the folder"
err=$(FK_FAIL_WRITE=5:1048576 "$FK" unlock "$ALICE" "$W/wf/eio/F.zip.filekey" 2>&1)
check '[ "$(swcode <<< "$err")" = write_failed ] && [ "$(names "$W/wf/eio")" = "F.zip.filekey|" ] && clean "$W/wf/eio"' \
  "...and any other trouble writing it fails the unlock (write_failed), leaving nothing"
# Locking FileKey partway through a file (FK_CANCEL_AFTER: once 1 MiB of it is done) stops it at its next chunk, for
# a file being decrypted and for a folder's one big file being unpacked: nothing appears, and nothing is left.
mkdir -p "$W/cm/u1" "$W/cm/u2" "$W/cm/One" && head -c 8000000 /dev/urandom > "$W/cm/x.bin" && head -c 8000000 /dev/urandom > "$W/cm/One/big.bin"
f=$("$FK" lock "$ALICE" "$W/cm/x.bin" 2>&1) && mv "$f" "$W/cm/u1/"
f=$("$FK" lock "$ALICE" "$W/cm/One" 2>&1) && mv "$f" "$W/cm/u2/"
err=$(FK_CANCEL_AFTER=working:1048576 FK_PROGRESS=1 "$FK" unlock "$ALICE" "$W/cm/u1/x.bin.filekey" 2>&1)
last=$(grep '^progress working' <<< "$err" | tail -1 | cut -d' ' -f3)
check '[ "$(swcode <<< "$err")" = cancelled ] && [ -n "$last" ] && [ "$last" -ge 1048576 ] && [ "$last" -lt 1200000 ] && only "$W/cm/u1" x.bin.filekey && clean "$W/cm/u1"' \
  "locking FileKey partway through decrypting a file stops it at its next chunk ($last bytes in): nothing appears"
err=$(FK_CANCEL_AFTER=unpacking:1048576 FK_PROGRESS=1 "$FK" unlock "$ALICE" "$W/cm/u2/One.zip.filekey" 2>&1)
last=$(grep '^progress unpacking' <<< "$err" | tail -1 | cut -d' ' -f3)
check '[ "$(swcode <<< "$err")" = cancelled ] && [ "$last" = 1048576 ] && only "$W/cm/u2" One.zip.filekey && clean "$W/cm/u2"' \
  "...and partway through unpacking a folder's one big file, at its next MiB ($last bytes in): nothing appears"
# With every name an unlock could take already there (x.bin, "x (2).bin" up to "x (999).bin"), it fails
# (write_failed) and changes none of them; the same for a folder, which it builds out of sight first.
mkdir -p "$W/full/f" "$W/full/d" "$W/full/T" && printf x > "$W/full/x.bin" && printf t > "$W/full/T/t.txt"
f=$("$FK" lock "$ALICE" "$W/full/x.bin" 2>&1) && mv "$f" "$W/full/f/"
f=$("$FK" lock "$ALICE" "$W/full/T" 2>&1) && mv "$f" "$W/full/d/"
printf 'sentinel 1' > "$W/full/f/x.bin" && mkdir "$W/full/d/T" && printf 'sentinel 1' > "$W/full/d/T/s"
for i in $(seq 2 999); do printf "sentinel $i" > "$W/full/f/x ($i).bin"; mkdir "$W/full/d/T ($i)" && printf "sentinel $i" > "$W/full/d/T ($i)/s"; done
sums() { (cd "$1" && find . -type f -exec shasum -a 256 {} + | LC_ALL=C sort | shasum -a 256); }
before_f=$(sums "$W/full/f"); before_d=$(sums "$W/full/d")
err=$("$FK" unlock "$ALICE" "$W/full/f/x.bin.filekey" 2>&1)
check '[ "$(swcode <<< "$err")" = write_failed ] && [ "$(sums "$W/full/f")" = "$before_f" ] && [ "$(ls -A "$W/full/f" | wc -l | tr -d " ")" = 1000 ] && clean "$W/full/f"' \
  "with all 999 names a file could take already there, the unlock fails (write_failed), every one of them as it was"
err=$("$FK" unlock "$ALICE" "$W/full/d/T.zip.filekey" 2>&1)
check '[ "$(swcode <<< "$err")" = write_failed ] && [ "$(sums "$W/full/d")" = "$before_d" ] && [ "$(ls -A "$W/full/d" | wc -l | tr -d " ")" = 1000 ] && clean "$W/full/d"' \
  "...and so does a folder's, the folder it built removed again"
rm -rf "$W/full" "$W/qf" "$W/wf" "$W/cm"

echo "== stopping, changing, crashing"
mkdir -p "$W/cancel" && head -c 8000000 /dev/urandom > "$W/cancel/x.bin"
err=$(FK_SLOW_MS=10 "$FK" lock-cancel "$ALICE" "$W/cancel/x.bin" 200 2>&1)
check '[ "$(swcode <<< "$err")" = cancelled ] && only "$W/cancel" x.bin && clean "$W/cancel"' "locking FileKey mid-file stops at the next chunk and leaves nothing"
err=$(FK_CANCEL_AFTER=working:1048576 FK_PROGRESS=1 "$FK" lock "$ALICE" "$W/cancel/x.bin" 2>&1)
last=$(grep '^progress working' <<< "$err" | tail -1 | cut -d' ' -f3)
check '[ "$(swcode <<< "$err")" = cancelled ] && [ -n "$last" ] && [ "$last" -ge 1048576 ] && [ "$last" -lt 1200000 ] && only "$W/cancel" x.bin && clean "$W/cancel"' \
  "...at its next chunk indeed: stopped once 1 MiB was done, it went no further than the chunk it was on ($last bytes in)"
mkdir -p "$W/cancelpub" && head -c 300000 /dev/urandom > "$W/cancelpub/x.bin"
err=$(FK_CANCEL_AT=publish "$FK" lock "$ALICE" "$W/cancelpub/x.bin" 2>&1)
check '[ "$(swcode <<< "$err")" = cancelled ] && only "$W/cancelpub" x.bin && clean "$W/cancelpub"' \
  "locking FileKey after the last chunk, just before the file would appear, still stops it: nothing saved"
f=$("$FK" lock "$ALICE" "$W/cancelpub/x.bin" 2>&1) && mkdir -p "$W/cancelpub/u" && mv "$f" "$W/cancelpub/u/"
err=$(FK_CANCEL_AT=publish "$FK" unlock "$ALICE" "$W/cancelpub/u/x.bin.filekey" 2>&1)
check '[ "$(swcode <<< "$err")" = cancelled ] && only "$W/cancelpub/u" x.bin.filekey && clean "$W/cancelpub/u"' "...the same for an unlock: no plaintext appears"
mkdir -p "$W/noledger" "$W/roledger" && printf x > "$W/noledger/a.txt" && chmod 500 "$W/roledger"
err=$(FK_SCRATCH_LEDGER="$W/roledger" FK_FORCE_TEMP_SCRATCH=1 "$FK" lock "$ALICE" "$W/noledger/a.txt" 2>&1)
chmod 700 "$W/roledger"
check '[ "$(swcode <<< "$err")" = ledger_failed ] && only "$W/noledger" a.txt && clean "$W/noledger"' \
  "a temp folder that can't be recorded in the ledger isn't used: refused, nothing written, no temp folder left"
# Sparse files (they take no disk space), 4 GB in all, zipped with a pause after each MiB (FK_SLOW_MS), which makes
# zipping take seconds, so the stop lands partway through.
mkdir -p "$W/cancel2/Big" && for i in 1 2 3 4; do dd if=/dev/zero of="$W/cancel2/Big/f$i.bin" bs=1 count=0 seek=1000000000 2> /dev/null; done
err=$(FK_SLOW_MS=1 FK_PROGRESS=1 "$FK" lock-cancel "$ALICE" "$W/cancel2/Big" 700 2>&1)
check '[ "$(swcode <<< "$err")" = cancelled ] && grep -q "^progress zipping [1-9]" <<< "$err" && ! grep -q "^progress working" <<< "$err" && only "$W/cancel2" Big && clean "$W/cancel2"' \
  "locking FileKey while a folder is zipped stops the zip partway and leaves nothing"
# Listing a big folder on a slow disk can take a while (FK_SLOW_LIST_MS pauses at each name: 3 s for these 300).
mkdir -p "$W/listc/Wide" && for i in $(seq 1 300); do : > "$W/listc/Wide/f$i"; done
t0=$(now); err=$(FK_SLOW_LIST_MS=10 "$FK" lock-cancel "$ALICE" "$W/listc/Wide" 300 2>&1); t1=$(now)
check '[ "$(swcode <<< "$err")" = cancelled ] && python3 -c "import sys; sys.exit(float(sys.argv[2]) - float(sys.argv[1]) >= 1.5)" "$t0" "$t1" && only "$W/listc" Wide && clean "$W/listc"' \
  "locking FileKey while a big folder is still being listed stops the listing ($(secs "$t0" "$t1") in all), nothing written"
mkdir -p "$W/mut" && head -c 3000000 /dev/urandom > "$W/mut/x.bin"
err=$("$FK" lock-mutating "$ALICE" "$W/mut/x.bin" 2>&1)
check '[ "$(swcode <<< "$err")" = source_changed ] && only "$W/mut" x.bin && clean "$W/mut"' "a file written to while it's being locked is refused, nothing saved"
mkdir -p "$W/mut2/F" && for i in 1 2 3; do head -c 20000000 /dev/urandom > "$W/mut2/F/f$i.bin"; done
err=$("$FK" lock-mutating "$ALICE" "$W/mut2/F" 2>&1)
check '[ "$(swcode <<< "$err")" = source_changed ] && only "$W/mut2" F && clean "$W/mut2"' "a folder that changes while it's zipped is refused, nothing saved"
# rewrite_during <folder> <file in it> <bytes>: lock the folder, and once more than <bytes> of its files are zipped
# (FK_SLOW_MS leaves time), write over that file in place, the same size, and put its times back: only its
# status-change time moves.
rewrite_during() {
  python3 -I - "$FK" "$ALICE" "$@" <<'PY'
import os, subprocess, sys
fk, key, folder, name, after = sys.argv[1:6]
victim = os.path.join(folder, name)
p = subprocess.Popen([fk, "lock", key, folder], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
                     env=dict(os.environ, FK_SLOW_MS="300", FK_PROGRESS="1"))
done = False
for line in p.stderr:
    f = line.split()
    if not done and len(f) == 4 and f[0] == "progress" and f[1] == "zipping" and int(f[2]) > int(after):
        st = os.stat(victim)
        with open(victim, "r+b") as h:
            h.write(os.urandom(st.st_size))
        os.utime(victim, ns=(st.st_atime_ns, st.st_mtime_ns))
        after_st = os.stat(victim)
        if after_st.st_size == st.st_size and after_st.st_mtime_ns == st.st_mtime_ns:
            print("rewritten")
        done = True
    elif f and f[0] != "progress":
        print(line, end="")
p.wait()
PY
}
mkdir -p "$W/mut3/F" "$W/mut4/F" && head -c 3000000 /dev/urandom > "$W/mut3/F/x.bin"
head -c 1500000 /dev/urandom > "$W/mut4/F/x.bin" && head -c 3000000 /dev/urandom > "$W/mut4/F/z.bin"
e3=$(rewrite_during "$W/mut3/F" x.bin 0); e4=$(rewrite_during "$W/mut4/F" x.bin 1500000)
check 'grep -q "^rewritten" <<< "$e3" && [ "$(swcode <<< "$e3")" = source_changed ] && only "$W/mut3" F && clean "$W/mut3"' \
  "a file in a folder written over in place while it's read, the same size and its times put back, is caught (source_changed), nothing saved"
check 'grep -q "^rewritten" <<< "$e4" && [ "$(swcode <<< "$e4")" = source_changed ] && only "$W/mut4" F && clean "$W/mut4"' \
  "...and so is one written over that way once it's read, while the rest is zipped"
# Cut short once its first chunk is read (FK_SLOW_MS leaves time to): the next read comes up short.
mkdir -p "$W/short" && head -c 300000 /dev/urandom > "$W/short/x.bin"
err=$(python3 -I - "$FK" "$ALICE" "$W/short/x.bin" <<'PY'
import os, subprocess, sys
fk, key, victim = sys.argv[1:4]
p = subprocess.Popen([fk, "lock", key, victim], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
                     env=dict(os.environ, FK_SLOW_MS="300", FK_PROGRESS="1"))
cut = False
for line in p.stderr:
    f = line.split()
    if not cut and len(f) == 4 and f[0] == "progress" and f[1] == "working" and int(f[2]) > 0:
        os.truncate(victim, 1000)
        cut = True
    elif f and f[0] != "progress":
        print(line, end="")
p.wait()
PY
)
check '[ "$(swcode <<< "$err")" = source_changed ] && only "$W/short" x.bin && clean "$W/short"' "a file cut short while it's being locked is refused as changed, nothing saved"
mkdir -p "$W/crash/u" && head -c 8000000 /dev/urandom > "$W/crash/x.bin"
f=$("$FK" lock "$ALICE" "$W/crash/x.bin" 2>&1) && mv "$f" "$W/crash/u/"
FK_NO_CLONE=1 FK_SLOW_MS=20 "$FK" unlock "$ALICE" "$W/crash/u/x.bin.filekey" > /dev/null 2>&1 &
pid=$!
for _ in $(seq 1 100); do [ -n "$(ls "$FK_SCRATCH_LEDGER")" ] && break; sleep 0.05; done
sleep 0.3
kill -9 "$pid"; wait "$pid" 2> /dev/null
entry=$(ls "$FK_SCRATCH_LEDGER" | head -1)
left=""; if [ -n "$entry" ]; then left=$(tail -n +2 "$FK_SCRATCH_LEDGER/$entry"); fi
check '[ -n "$left" ] && [ -s "$left/pending" ]' "on a disk that doesn't clone files, a force-quit unlock leaves partial plaintext in its temp folder, recorded in the ledger"
n=$("$FK" sweep)
check '[ "$n" = "removed=1" ] && [ ! -e "$left" ] && only "$W/crash/u" x.bin.filekey && clean "$W/crash/u"' "the next launch's sweep removes it (and nothing was published)"
# On a disk that clones files (APFS), an unlock writes into a file with no name: nothing to see or record while it
# runs, and a force-quit leaves nothing at all.
mkdir -p "$W/crash3/u" && cp "$W/crash/u/x.bin.filekey" "$W/crash3/u/"
FK_SLOW_MS=20 FK_PROGRESS=1 "$FK" unlock "$ALICE" "$W/crash3/u/x.bin.filekey" > /dev/null 2> "$W/crash3/progress.txt" &
pid=$!
for _ in $(seq 1 200); do grep -q "^progress working [1-9]" "$W/crash3/progress.txt" 2> /dev/null && break; sleep 0.05; done
sleep 0.3
during=$(names "$W/crash3/u"); entries=$(ls "$FK_SCRATCH_LEDGER" | wc -l | tr -d ' '); alive=$(kill -0 "$pid" 2> /dev/null && echo yes)
kill -9 "$pid"; wait "$pid" 2> /dev/null
check '[ "$alive" = yes ] && grep -q "^progress working [1-9]" "$W/crash3/progress.txt" && [ "$during" = "x.bin.filekey|" ] && [ "$entries" = 0 ] && only "$W/crash3/u" x.bin.filekey && clean "$W/crash3/u"' \
  "on a disk that clones files, an unlock partway through shows nothing and records nothing, and a force-quit then leaves nothing"
# A lock the same: on a disk that clones files, a file's lock and a folder's partway through show nothing and record
# nothing, and a force-quit leaves nothing; on one that doesn't, what a force-quit leaves (a folder's zip, the start of
# its locked copy) is in private temp folders recorded in the ledger, which the next launch's sweep removes.
lcrash() { # lcrash <what to lock> <progress file> [noclone]: start a slowed lock of it, wait till it's encrypting
  local nc=0; [ "${3:-}" = noclone ] && nc=1
  FK_NO_CLONE=$nc FK_SLOW_MS=20 FK_PROGRESS=1 "$FK" lock "$ALICE" "$1" > /dev/null 2> "$2" &
  pid=$!
  for _ in $(seq 1 600); do grep -q "^progress working [1-9]" "$2" 2> /dev/null && break; sleep 0.05; done
  sleep 0.3
}
mkdir -p "$W/lcrash/F/sub" && head -c 8000000 /dev/urandom > "$W/lcrash/x.bin"
for i in 1 2 3; do head -c 3000000 /dev/urandom > "$W/lcrash/F/sub/f$i.bin"; done
lcrash "$W/lcrash/x.bin" "$W/lcrash-p1.txt"
during=$(names "$W/lcrash"); entries=$(ls "$FK_SCRATCH_LEDGER" | wc -l | tr -d ' '); alive=$(kill -0 "$pid" 2> /dev/null && echo yes)
kill -9 "$pid"; wait "$pid" 2> /dev/null
lcrash "$W/lcrash/F" "$W/lcrash-p2.txt"
during2=$(names "$W/lcrash"); entries2=$(ls "$FK_SCRATCH_LEDGER" | wc -l | tr -d ' '); alive2=$(kill -0 "$pid" 2> /dev/null && echo yes)
kill -9 "$pid"; wait "$pid" 2> /dev/null
check '[ "$alive" = yes ] && [ "$alive2" = yes ] && grep -q "^progress working [1-9]" "$W/lcrash-p1.txt" && grep -q "^progress working [1-9]" "$W/lcrash-p2.txt" && [ "$during" = "F|x.bin|" ] && [ "$during2" = "F|x.bin|" ] && [ "$entries" = 0 ] && [ "$entries2" = 0 ] && [ "$(names "$W/lcrash")" = "F|x.bin|" ] && clean "$W/lcrash"' \
  "on a disk that clones files, a file's lock and a folder's partway through show nothing and record nothing, and a force-quit then leaves nothing"
lcrash "$W/lcrash/F" "$W/lcrash-p3.txt" noclone
# Encrypting has begun, so the zip is done; the locked copy's own temp folder is recorded just before, so wait for both.
for _ in $(seq 1 100); do [ "$(ls "$FK_SCRATCH_LEDGER" | wc -l | tr -d ' ')" -ge 2 ] && break; sleep 0.05; done
alive3=$(kill -0 "$pid" 2> /dev/null && echo yes)
kill -9 "$pid"; wait "$pid" 2> /dev/null
zips=0; private=0; recorded=0
for e in "$FK_SCRATCH_LEDGER"/*; do
  [ -f "$e" ] || continue
  recorded=$((recorded + 1)); d=$(tail -n +2 "$e")
  [ "$(stat -f %Lp "$d" 2> /dev/null)" = 700 ] && private=$((private + 1))
  # The listing is read whole (no pipe into grep -q, which under pipefail can fail on a listing still being written).
  [ -f "$d/folder.zip" ] && listing=$(unzip -l "$d/folder.zip" 2> /dev/null) && [[ "$listing" == *F/sub/f1.bin* ]] && zips=$((zips + 1))
done
check '[ "$alive3" = yes ] && grep -q "^progress working [1-9]" "$W/lcrash-p3.txt" && [ "$recorded" -ge 1 ] && [ "$private" = "$recorded" ] && [ "$zips" = 1 ] && [ "$(names "$W/lcrash")" = "F|x.bin|" ]' \
  "on a disk that doesn't clone files, a force-quit folder lock leaves its zip in a private (0700) temp folder recorded in the ledger, and nothing beside the folder (alive=${alive3:-no} recorded=$recorded private=$private zips=$zips)"
n=$("$FK" sweep)
check '[ "$n" = "removed=$recorded" ] && [ "$(ls "$FK_SCRATCH_LEDGER" | wc -l | tr -d " ")" = 0 ] && [ "$(names "$W/lcrash")" = "F|x.bin|" ] && clean "$W/lcrash"' \
  "...which the next launch's sweep removes, every temp folder it left (and nothing was published)"
rm -rf "$W/lcrash"
# A temp folder the sweep can't empty yet keeps its entry for a later sweep; a link in one goes with it, and what it
# leads to stays; and one a running FileKey still uses is left alone.
left=$("$FK" scratch-leave "$W/crash") && mkdir -p "$left/stuck" && printf x > "$left/stuck/f" && chmod 500 "$left/stuck"
n1=$("$FK" sweep); entries=$(ls "$FK_SCRATCH_LEDGER" | wc -l | tr -d ' '); chmod 700 "$left/stuck"
n2=$("$FK" sweep)
check '[[ "$n1" == "removed=0 kept=1"* ]] && [ "$entries" = 1 ] && [ "$n2" = "removed=1" ] && [ ! -e "$left" ] && clean "$W/crash"' \
  "a temp folder the sweep can't empty yet stays in the ledger ($n1), and a later sweep removes it ($n2)"
mkdir -p "$W/outside" && printf keep > "$W/outside/sentinel"
left=$("$FK" scratch-leave "$W/crash") && ln -s "$W/outside" "$left/link"
n=$("$FK" sweep)
check '[ "$n" = "removed=1" ] && [ ! -e "$left" ] && [ "$(cat "$W/outside/sentinel")" = keep ] && [ "$(ls -A "$W/outside")" = sentinel ] && clean "$W/crash"' \
  "a link in a temp folder is removed with it, and the folder it leads to is left as it was"
mkdir -p "$W/live/h" && head -c 300000 /dev/urandom > "$W/live/x.bin"
FK_HOLD_AT=publish FK_HOLD_DIR="$W/live/h" "$FK" lock "$ALICE" "$W/live/x.bin" > /dev/null 2>&1 &
lp=$!
for _ in $(seq 1 1500); do [ -n "$(ls "$W/live/h")" ] && break; sleep 0.02; done
n=$("$FK" sweep); entries=$(ls "$FK_SCRATCH_LEDGER" | wc -l | tr -d ' ')
touch "$W/live/h/go"; wait "$lp"; lrc=$?
check '[ "$n" = "removed=0 live=1" ] && [ "$entries" = 1 ] && [ $lrc = 0 ] && hasheq "$(jget "$(TS open "$ALICE" "$W/live/x.bin.filekey")" sha256)" "$(TS sha "$W/live/x.bin")" && clean "$W/live"' \
  "a temp folder a running FileKey still uses is left alone by another one's sweep ($n), and that lock then finishes whole"
# A force-quit just after a finished lock is cloned into its private folder (on a disk that clones files), before it's
# renamed into place from there: only that folder is left, recorded, with the whole locked copy in it, and the sweep
# removes it.
mkdir -p "$W/lclone/h" && head -c 300000 /dev/urandom > "$W/lclone/x.bin"
FK_HOLD_AT=cloned FK_HOLD_DIR="$W/lclone/h" "$FK" lock "$ALICE" "$W/lclone/x.bin" > /dev/null 2>&1 &
lp=$!
for _ in $(seq 1 1500); do [ -n "$(ls "$W/lclone/h")" ] && break; sleep 0.02; done
kill -9 "$lp"; wait "$lp" 2> /dev/null
entries=$(ls "$FK_SCRATCH_LEDGER" | wc -l | tr -d ' '); d=""; whole=""
e=$(ls "$FK_SCRATCH_LEDGER" | head -1); if [ -n "$e" ]; then d=$(tail -n +2 "$FK_SCRATCH_LEDGER/$e"); fi
if [ -n "$d" ] && [ -f "$d/done" ] && hasheq "$(jget "$(TS open "$ALICE" "$d/done")" sha256)" "$(TS sha "$W/lclone/x.bin")"; then whole=yes; fi
n=$("$FK" sweep)
check '[ "$entries" = 1 ] && [ "$whole" = yes ] && [ "$n" = "removed=1" ] && [ ! -e "$d" ] && [ -z "$(ls "$FK_SCRATCH_LEDGER")" ] && [ "$(names "$W/lclone")" = "h|x.bin|" ] && clean "$W/lclone"' \
  "a force-quit just after a lock's finished copy is cloned into its private folder leaves only that folder, recorded, with the whole copy in it, and the sweep removes it ($n)"
# Both are held just before they publish (FK_HOLD_AT), then let go together, so both renames race for the name.
mkdir -p "$W/conc" "$W/conc-hold" && head -c 5000000 /dev/urandom > "$W/conc/x.bin"
FK_HOLD_AT=publish FK_HOLD_DIR="$W/conc-hold" "$FK" lock "$ALICE" "$W/conc/x.bin" > /dev/null 2>&1 &
p1=$!
FK_HOLD_AT=publish FK_HOLD_DIR="$W/conc-hold" "$FK" lock "$ALICE" "$W/conc/x.bin" > /dev/null 2>&1 &
p2=$!
for _ in $(seq 1 1500); do [ "$(ls "$W/conc-hold" | grep -c '^ready-')" = 2 ] && break; sleep 0.02; done
ready=$(ls "$W/conc-hold" | grep -c '^ready-')
touch "$W/conc-hold/go"
wait "$p1"; r1=$?; wait "$p2"; r2=$?
names=$(ls "$W/conc" | LC_ALL=C sort | tr '\n' '|')
check '[ "$ready" = 2 ] && [ $r1 = 0 ] && [ $r2 = 0 ] && [ "$names" = "x (2).bin.filekey|x.bin|x.bin.filekey|" ] && hasheq "$(jget "$(TS open "$ALICE" "$W/conc/x (2).bin.filekey")" sha256)" "$(TS sha "$W/conc/x.bin")" && hasheq "$(jget "$(TS open "$ALICE" "$W/conc/x.bin.filekey")" sha256)" "$(TS sha "$W/conc/x.bin")" && clean "$W/conc"' \
  "two locks of the same file at once, both held just before the rename and let go together: both kept whole (x.bin.filekey, x (2).bin.filekey)"

# The folder a result goes into is held open from the start. Renamed while the work runs, with a link to another folder
# put at its path, the result still lands in it and nothing reaches the other folder (fkcli's own report afterwards
# reads by the old path, so only what's on disk is checked). Moved, with a new folder put at its path, just before
# it's opened, the work is refused (moved) and nothing is written anywhere.
mkdir -p "$W/swap/src/Tree/sub" && head -c 300000 /dev/urandom > "$W/swap/src/x.bin" && printf hi > "$W/swap/src/Tree/a.txt" \
  && head -c 100000 /dev/urandom > "$W/swap/src/Tree/sub/b.bin"
sf=$("$FK" lock "$ALICE" "$W/swap/src/x.bin" 2>&1); st=$("$FK" lock "$ALICE" "$W/swap/src/Tree" 2>&1)
swapped() { # swapped <case> <item> lock|unlock [VAR=value for fkcli]: held just before it publishes, then its folder swapped
  local d="$W/swap/$1" item="$2" cmd="$3" p; shift 3
  mkdir -p "$d/In" "$d/Else" "$d/hold" && cp -R "$item" "$d/In/"
  env "$@" FK_HOLD_AT=publish FK_HOLD_DIR="$d/hold" "$FK" "$cmd" "$ALICE" "$d/In/$(basename "$item")" > /dev/null 2>&1 &
  p=$!
  for _ in $(seq 1 1500); do [ -n "$(ls "$d/hold")" ] && break; sleep 0.02; done
  mv "$d/In" "$d/Moved" && ln -s "$d/Else" "$d/In" && touch "$d/hold/go"
  wait "$p"
}
swapped uf "$sf" unlock
check 'cmp -s "$W/swap/uf/Moved/x.bin" "$W/swap/src/x.bin" && [ "$(names "$W/swap/uf/Moved")" = "x.bin|x.bin.filekey|" ] && [ -z "$(ls -A "$W/swap/uf/Else")" ] && clean "$W/swap/uf/Moved"' \
  "the folder an unlock writes into, renamed while it runs and a link to another folder put in its place: the file still lands in it, none in the other"
swapped ud "$st" unlock
check '[ "$(tree "$W/swap/ud/Moved/Tree")" = "$(tree "$W/swap/src/Tree")" ] && [ -z "$(ls -A "$W/swap/ud/Else")" ] && clean "$W/swap/ud/Moved"' "...a folder too"
swapped un "$sf" unlock FK_NO_CLONE=1
check 'cmp -s "$W/swap/un/Moved/x.bin" "$W/swap/src/x.bin" && [ -z "$(ls -A "$W/swap/un/Else")" ] && clean "$W/swap/un/Moved"' "...and on a disk that doesn't clone files"
swapped lf "$W/swap/src/x.bin" lock
check 'hasheq "$(jget "$(TS open "$ALICE" "$W/swap/lf/Moved/x.bin.filekey")" sha256)" "$(TS sha "$W/swap/src/x.bin")" && [ -z "$(ls -A "$W/swap/lf/Else")" ] && clean "$W/swap/lf/Moved"' \
  "...and a lock"
swapped ld "$W/swap/src/Tree" lock FK_NO_CLONE=1
check '[ "$(names "$W/swap/ld/Moved")" = "Tree|Tree.zip.filekey|" ] && [ -z "$(ls -A "$W/swap/ld/Else")" ] && clean "$W/swap/ld/Moved"' \
  "...of a folder, on a disk that doesn't clone files"
moved() { # moved <case> <item> lock|unlock: its folder moved, and a new one put at its path, just before it's opened
  local d="$W/moved/$1" item="$2" cmd="$3" p
  mkdir -p "$d/In" "$d/hold" && cp -R "$item" "$d/In/"
  FK_HOLD_AT=destination FK_HOLD_DIR="$d/hold" "$FK" "$cmd" "$ALICE" "$d/In/$(basename "$item")" > "$d/out.txt" 2>&1 &
  p=$!
  for _ in $(seq 1 1500); do [ -n "$(ls "$d/hold")" ] && break; sleep 0.02; done
  mv "$d/In" "$d/Moved" && mkdir "$d/In" && touch "$d/hold/go"
  wait "$p"
}
moved uf "$sf" unlock; moved ld "$W/swap/src/Tree" lock
check '[ "$(swcode < "$W/moved/uf/out.txt")" = moved ] && [ "$(names "$W/moved/uf/Moved")" = "x.bin.filekey|" ] && [ -z "$(ls -A "$W/moved/uf/In")" ] && [ "$(swcode < "$W/moved/ld/out.txt")" = moved ] && [ "$(names "$W/moved/ld/Moved")" = "Tree|" ] && [ -z "$(ls -A "$W/moved/ld/In")" ] && clean "$W/moved/uf/Moved" "$W/moved/ld/Moved"' \
  "a file's folder moved, and a new one put in its place, just before it's opened: the unlock or lock is refused (moved), and nothing is written anywhere"
# The folder a file or folder being locked is in, renamed while it's read: the lock goes on and lands there (what was
# picked is looked up through that folder, held open, not by its old path). The file or folder itself renamed is
# refused: what was picked isn't there any more.
midlock() { # midlock <target> <stage> <from> <to>: lock <target>, renaming <from> to <to> at its first progress past 0 bytes in <stage>
  python3 -I - "$FK" "$ALICE" "$@" <<'PY'
import os, subprocess, sys
fk, key, target, stage, a, b = sys.argv[1:7]
env = dict(os.environ, FK_SLOW_MS="40", FK_PROGRESS="1")
p = subprocess.Popen([fk, "lock", key, target], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=env, text=True)
code, done = "", False
for line in p.stderr:
    f = line.split()
    if f and f[0] == "error":
        code = f[1].rstrip(":")
    if not done and len(f) == 4 and f[0] == "progress" and f[1] == stage and int(f[2]) > 0:
        os.rename(a, b)
        done = True
p.wait()
print((code if p.returncode else "ok") + ("" if done else " (never renamed)"))
PY
}
mkdir -p "$W/pren/f/In" "$W/pren/d/In/Fo/sub" "$W/pren/fi/In" "$W/pren/di/In/Fo" "$W/pren/o"
head -c 3000000 /dev/urandom > "$W/pren/f/In/x.bin" && cp "$W/pren/f/In/x.bin" "$W/pren/fi/In/x.bin"
head -c 3000000 /dev/urandom > "$W/pren/d/In/Fo/big.bin" && printf a > "$W/pren/d/In/Fo/sub/a.txt"
cp -R "$W/pren/d/In/Fo/." "$W/pren/di/In/Fo/" && cp -R "$W/pren/d/In/Fo" "$W/pren/Fo.orig"
r1=$(midlock "$W/pren/f/In/x.bin" working "$W/pren/f/In" "$W/pren/f/Out")
r2=$(midlock "$W/pren/d/In/Fo" zipping "$W/pren/d/In" "$W/pren/d/Out")
r3=$(midlock "$W/pren/fi/In/x.bin" working "$W/pren/fi/In/x.bin" "$W/pren/fi/In/y.bin")
r4=$(midlock "$W/pren/di/In/Fo" zipping "$W/pren/di/In/Fo" "$W/pren/di/In/Fo2")
cp "$W/pren/d/Out/Fo.zip.filekey" "$W/pren/o/" 2> /dev/null && "$FK" unlock "$ALICE" "$W/pren/o/Fo.zip.filekey" > /dev/null 2>&1
check '[ "$r1" = ok ] && hasheq "$(jget "$(TS open "$ALICE" "$W/pren/f/Out/x.bin.filekey")" sha256)" "$(TS sha "$W/pren/f/Out/x.bin")" && [ "$r2" = ok ] && [ "$(tree "$W/pren/o/Fo")" = "$(tree "$W/pren/Fo.orig")" ] && [ "$r3" = source_changed ] && [ "$(names "$W/pren/fi/In")" = "y.bin|" ] && [ "$r4" = source_changed ] && [ "$(names "$W/pren/di/In")" = "Fo2|" ] && clean "$W/pren/f/Out" "$W/pren/d/Out" "$W/pren/fi/In" "$W/pren/di/In"' \
  "the folder a file or a folder is in, renamed while it's locked: the lock goes on and lands there, whole; the file or folder itself renamed then is refused (source_changed), nothing written ($r1, $r2, $r3, $r4)"
# Moved, with the folder it's in, just after the unlock puts it in place (held there, FK_HOLD_AT=published): it's
# still reported as marked as downloaded, looked at through the folder it went into, not by its old path.
qmoved() { # qmoved <case> <locked item>
  local d="$W/qmove/$1" p
  mkdir -p "$d/In" "$d/hold" && cp -R "$2" "$d/In/"
  FK_HOLD_AT=published FK_HOLD_DIR="$d/hold" "$FK" unlock "$ALICE" "$d/In/$(basename "$2")" > "$d/out.txt" 2>&1 &
  p=$!
  for _ in $(seq 1 1500); do [ -n "$(ls "$d/hold")" ] && break; sleep 0.02; done
  mv "$d/In" "$d/Moved" && touch "$d/hold/go"
  wait "$p"
}
qmoved f "$sf"; qmoved d "$st"
check '[ "$(jget "$(cat "$W/qmove/f/out.txt")" quarantined)" = True ] && cmp -s "$W/qmove/f/Moved/x.bin" "$W/swap/src/x.bin" && [ "$(jget "$(cat "$W/qmove/d/out.txt")" quarantined)" = True ] && [ "$(tree "$W/qmove/d/Moved/Tree")" = "$(tree "$W/swap/src/Tree")" ] && clean "$W/qmove/f/Moved" "$W/qmove/d/Moved"' \
  "a file or folder moved, with the folder it's in, just after its unlock puts it in place is still reported as marked as downloaded"
# What an unlock makes never takes on access rules its folder gives new items, which could let other people in: on a
# disk that clones files, it's made and cloned in private folders, and only renamed into place.
mkdir -p "$W/acl" && cp "$sf" "$st" "$W/acl/" && chmod +a "everyone allow read,write,file_inherit,directory_inherit" "$W/acl"
"$FK" unlock "$ALICE" "$W/acl/x.bin.filekey" > /dev/null 2>&1; "$FK" unlock "$ALICE" "$W/acl/Tree.zip.filekey" > /dev/null 2>&1
acls=$(find "$W/acl/x.bin" "$W/acl/Tree" -exec ls -lde {} + 2> /dev/null | grep -c '^ [0-9]*: ')
check 'cmp -s "$W/acl/x.bin" "$W/swap/src/x.bin" && [ -f "$W/acl/Tree/sub/b.bin" ] && [ "$acls" = 0 ] && [ -n "$(ls -lde "$W/acl" | grep "^ 0: ")" ] && clean "$W/acl"' \
  "in a folder whose access rules pass to new items, nothing an unlock makes on a disk that clones files takes them on"

echo "== another disk (APFS disk image)"
if hdiutil create -quiet -size 64m -fs APFS -volname FKTest "$W/vol.dmg" && mkdir -p "$W/mnt" \
  && hdiutil attach -quiet -nobrowse -mountpoint "$W/mnt" "$W/vol.dmg"; then
  MNT="$W/mnt"
  nsird() { find "$MNT" -name 'NSIRD_fkcli_*' 2> /dev/null | wc -l | tr -d ' '; }
  V="$MNT/work" && mkdir -p "$V" && head -c 3000000 /dev/urandom > "$V/x.bin"
  f=$(FK_FORCE_TEMP_SCRATCH=1 FK_PROBE=1 "$FK" lock "$ALICE" "$V/x.bin" 2> "$W/probe-xlock.txt")
  check 'hasheq "$(jget "$(TS open "$ALICE" "$f")" sha256)" "$(TS sha "$V/x.bin")" && clean "$V"' \
    "staged on the boot disk, published on another: lands whole, no temp folder left on either"
  check 'allmatch "$W/probe-xlock.txt" "^probe (publish|copy) quarantine=no new-visible=0$" && grep -q "^probe copy" "$W/probe-xlock.txt" && tail -1 "$W/probe-xlock.txt" | grep -q "^probe publish"' \
    "...copied into a hidden folder there first, chunk by chunk, and nothing visible until the final rename"
  mkdir -p "$V/u" "$V/c" && mv "$f" "$V/u/" && cp "$V/u/x.bin.filekey" "$V/c/"
  out=$(FK_FORCE_TEMP_SCRATCH=1 FK_PROBE=1 "$FK" unlock "$ALICE" "$V/u/x.bin.filekey" 2> "$W/probe-xunlock.txt")
  check 'hasheq "$(jget "$out" sha256)" "$(TS sha "$V/x.bin")" && [ "$(jget "$out" quarantined)" = True ] && [ -n "$(xattr -p com.apple.quarantine "$(jget "$out" output)" 2> /dev/null)" ] && clean "$V/u"' \
    "...and unlocks the same way, quarantined"
  check 'allmatch "$W/probe-xunlock.txt" "^probe (publish quarantine=yes|copy quarantine=no) new-visible=0$" && grep -q "^probe copy" "$W/probe-xunlock.txt" && tail -1 "$W/probe-xunlock.txt" | grep -q "^probe publish"' \
    "...with the quarantine flag set on the copy before it is renamed into place"
  err=$(FK_FORCE_TEMP_SCRATCH=1 FK_CANCEL_AT=copy "$FK" unlock "$ALICE" "$V/c/x.bin.filekey" 2>&1)
  check '[ "$(swcode <<< "$err")" = cancelled ] && only "$V/c" x.bin.filekey && clean "$V/c"' \
    "locking FileKey during that copy stops it: no plaintext appears, both temp folders removed"
  mkdir -p "$V/lc" && cp "$V/x.bin" "$V/lc/x.bin"
  err=$(FK_FORCE_TEMP_SCRATCH=1 FK_CANCEL_AT=copy "$FK" lock "$ALICE" "$V/lc/x.bin" 2>&1)
  check '[ "$(swcode <<< "$err")" = cancelled ] && only "$V/lc" x.bin && clean "$V/lc"' \
    "...and so does a stop during a lock's copy there: no locked copy appears, both temp folders removed"
  # The copy there can't take the quarantine flag (FK_FAIL_QUARANTINE=copy plays such a disk), though the temp folder
  # on the boot disk could: something from someone else is still refused, and your own file comes back unmarked.
  mkdir -p "$V/qx" "$V/qo" && cp "$V/c/x.bin.filekey" "$V/qo/"
  TS wrap "$BOB" "$ALICE" "$V/x.bin" x.bin application/octet-stream - "$V/qx/x.bin.filekey"
  err=$(FK_FORCE_TEMP_SCRATCH=1 FK_FAIL_QUARANTINE=copy "$FK" unlock "$ALICE" "$V/qx/x.bin.filekey" 2>&1)
  out=$(FK_FORCE_TEMP_SCRATCH=1 FK_FAIL_QUARANTINE=copy "$FK" unlock "$ALICE" "$V/qo/x.bin.filekey" 2>&1)
  check '[ "$(swcode <<< "$err")" = no_quarantine ] && only "$V/qx" x.bin.filekey && clean "$V/qx" && hasheq "$(jget "$out" sha256)" "$(TS sha "$V/x.bin")" && [ "$(jget "$out" quarantined)" = False ] && clean "$V/qo"' \
    "...where the copy there can't be marked as downloaded, a file from someone else is refused (no_quarantine) with nothing left on either disk, and one of yours comes back saying it isn't marked"
  # The top of a disk isn't locked, wherever it's mounted (its zip would be all of the disk).
  err=$("$FK" lock "$ALICE" "$MNT" 2>&1)
  check '[ "$(swcode <<< "$err")" = not_a_file ] && [[ "$err" == *"FileKey can'"'"'t encrypt a whole disk"* ]] && [ -z "$(ls -A "$W" | grep "^mnt.*filekey")" ] && clean "$W"' \
    "a disk's top folder, mounted in a folder of yours, is refused (FileKey can't encrypt a whole disk), nothing written"
  out=$("$FK" unlock "$ALICE" "$V/u/x.bin.filekey" 2>&1)
  check 'hasheq "$(jget "$out" sha256)" "$(TS sha "$V/x.bin")" && [ "$(nsird)" = 0 ] && clean "$V/u"' "staged on the same disk: lands whole, temp folder removed"
  # A folder whose temp folder is on another disk is built in a private folder beside where it goes, so it still
  # appears in one rename, and an inherited ACL on the destination (everyone may read) never reaches it.
  mkdir -p "$V/tree/Tree/sub" && printf a > "$V/tree/Tree/a.txt" && printf b > "$V/tree/Tree/sub/b.txt" && ln -s a.txt "$V/tree/Tree/l"
  f=$("$FK" lock "$ALICE" "$V/tree/Tree" 2>&1) && mkdir -p "$V/fu" && mv "$f" "$V/fu/"
  chmod +a "everyone allow read,write,file_inherit,directory_inherit" "$V/fu"
  out=$(FK_FORCE_TEMP_SCRATCH=1 FK_PROBE=1 "$FK" unlock "$ALICE" "$V/fu/Tree.zip.filekey" 2> "$W/probe-xfold.txt")
  acl=$({ ls -led "$V/fu/Tree"; ls -leR "$V/fu/Tree"; } | grep -cE '^ [0-9]+: ')
  chmod -N "$V/fu"
  check '[ "$(jget "$out" folder)" = True ] && [ "$(tree "$V/fu/Tree")" = "$(tree "$V/tree/Tree")" ] && [ "$(unmarked "$V/fu/Tree")" = 0 ] && clean "$V/fu"' \
    "a folder unlocked with its temp folder on another disk lands whole and quarantined, no temp folder left on either"
  check 'allmatch "$W/probe-xfold.txt" "^probe (unpack|publish) quarantine=yes new-visible=0$" && [ "$acl" = 0 ]' \
    "...built out of sight in a private folder there, so the destination's inherited ACL never reached it ($acl entries)"
  python3 -I "$CRAFT" dotdot "$W/dotdot.zip" && mkdir -p "$V/fz"
  TS wrap "$ALICE" "$ALICE" "$W/dotdot.zip" Top.zip application/zip "$MARK" "$V/fz/Top.zip.filekey"
  out=$(FK_FORCE_TEMP_SCRATCH=1 "$FK" unlock "$ALICE" "$V/fz/Top.zip.filekey" 2>&1)
  check '[ "$(jget "$out" zip_reason)" = unsafe_name ] && cmp -s "$V/fz/Top.zip" "$W/dotdot.zip" && [ "$(names "$V/fz")" = "Top.zip|Top.zip.filekey|" ] && clean "$V/fz"' \
    "...and one that comes back as its zip there is copied over like any unlocked file"
  # Room on the disk for the zip but not for the folder as well: the zip comes back.
  mkdir -p "$V/ns/Big" "$V/ns/u" && head -c 6000000 /dev/urandom > "$V/ns/Big/data.bin"
  f=$("$FK" lock "$ALICE" "$V/ns/Big" 2>&1) && mv "$f" "$V/ns/u/" && rm -rf "$V/ns/Big"
  TS open "$ALICE" "$V/ns/u/Big.zip.filekey" "$W/ns.zip" > /dev/null
  free_kb=$(df -k "$MNT" | awk 'NR == 2 {print $4}')
  if [ "$free_kb" -gt 12000 ]; then
    head -c $(( (free_kb - 9000) * 1024 )) /dev/zero > "$V/ns/filler"
    out=$("$FK" unlock "$ALICE" "$V/ns/u/Big.zip.filekey" 2>&1)
    rm -f "$V/ns/filler"
    check '[ "$(jget "$out" zip_reason)" = no_space ] && cmp -s "$V/ns/u/Big.zip" "$W/ns.zip" && [ "$(names "$V/ns/u")" = "Big.zip|Big.zip.filekey|" ] && [ "$(nsird)" = 0 ] && clean "$V/ns/u"' \
      "a folder with room on its disk for its zip but not the folder too comes back as the zip (no_space), nothing else left${out:+ ($(jget "$out" zip_detail))}"
  else
    fail "not enough room left on the disk image for the no_space check ($free_kb KB)"
  fi
  rm -rf "$V/ns" "$V/tree" "$V/fu" "$V/fz"
  mkdir -p "$V/full"
  free_kb=$(df -k "$MNT" | awk 'NR == 2 {print $4}')
  head -c $(( free_kb * 1024 * 6 / 10 )) /dev/urandom > "$V/full/big.bin"
  before_kb=$(df -k "$MNT" | awk 'NR == 2 {print $4}')
  err=$("$FK" lock "$ALICE" "$V/full/big.bin" 2>&1)
  after_kb=$(df -k "$MNT" | awk 'NR == 2 {print $4}')
  check '[ "$(swcode <<< "$err")" = write_failed ] && [[ "$err" == *"No space left on device"* ]] && only "$V/full" big.bin && [ "$(nsird)" = 0 ] && clean "$V/full" && [ $(( before_kb - after_kb )) -lt 1024 ]' \
    "disk full mid-lock: write_failed (no space left), no partial file, space given back"
  # And mid-unlock: a locked file there too big to unlock in the room left.
  rm -f "$V/full/big.bin" && mkdir -p "$W/fullu" "$V/fullu"
  free_kb=$(df -k "$MNT" | awk 'NR == 2 {print $4}')
  head -c $(( free_kb * 1024 * 6 / 10 )) /dev/urandom > "$W/fullu/big.bin"
  f=$("$FK" lock "$ALICE" "$W/fullu/big.bin" 2>&1) && mv "$f" "$V/fullu/"
  before_kb=$(df -k "$MNT" | awk 'NR == 2 {print $4}')
  err=$("$FK" unlock "$ALICE" "$V/fullu/big.bin.filekey" 2>&1)
  after_kb=$(df -k "$MNT" | awk 'NR == 2 {print $4}')
  check '[ "$(swcode <<< "$err")" = write_failed ] && [[ "$err" == *"No space left on device"* ]] && only "$V/fullu" big.bin.filekey && [ "$(nsird)" = 0 ] && clean "$V/fullu" && [ $(( before_kb - after_kb )) -lt 1024 ]' \
    "disk full mid-unlock: write_failed (no space left), no partial file, space given back"
  rm -rf "$W/fullu" "$V/fullu"
  # A temp folder a crash left at the top of this disk: while the disk isn't there, the folder it was mounted on
  # (still there) isn't taken for it, and once the disk is back, as another device even, the sweep removes it.
  left=$("$FK" scratch-leave "$MNT")
  dev0=$(stat -f %d "$MNT")
  hdiutil detach -quiet -force "$MNT"
  n1=$("$FK" sweep)
  kept=$(ls "$FK_SCRATCH_LEDGER" | wc -l | tr -d ' ')
  hdiutil create -quiet -size 16m -fs APFS -volname FKOther "$W/other.dmg" && mkdir -p "$W/omnt" \
    && hdiutil attach -quiet -nobrowse -mountpoint "$W/omnt" "$W/other.dmg"
  hdiutil attach -quiet -nobrowse -mountpoint "$MNT" "$W/vol.dmg"
  dev1=$(stat -f %d "$MNT")
  n2=$("$FK" sweep)
  check '[ -n "$left" ] && [[ "$n1" == "removed=0 kept=1"* ]] && [ "$kept" = 1 ] && [ "$n2" = "removed=1" ] && [ ! -e "$left" ] && [ "$dev1" != "$dev0" ] && clean "$MNT"' \
    "a temp folder a crash left on another disk is kept track of while that disk is away (the folder it was mounted on isn't taken for it), and removed once it's back as another device ($n1, then $n2)"
  # A folder being unlocked whose folder is moved while it's decrypted, before the temp folder it's built in is made
  # there, then FileKey force-quit: the ledger's path for that temp folder is out of date, but it still names its disk
  # (asked of the temp folder itself), so once the disk is back as another device, the sweep finds it where it went.
  mkdir -p "$V/rv/Docs" "$V/rv/In" "$V/rv/hold" && head -c 2000000 /dev/urandom > "$V/rv/Docs/big.bin" && printf a > "$V/rv/Docs/a.txt"
  f=$("$FK" lock "$ALICE" "$V/rv/Docs" 2>&1) && mv "$f" "$V/rv/In/" && rm -rf "$V/rv/Docs"
  held=$(python3 -I - "$FK" "$ALICE" "$V/rv" <<'PY'
import os, signal, subprocess, sys, threading, time
fk, key, top = sys.argv[1:4]
hold = os.path.join(top, "hold")
p = subprocess.Popen([fk, "unlock", key, os.path.join(top, "In", "Docs.zip.filekey")], stdout=subprocess.DEVNULL,
                     stderr=subprocess.PIPE, text=True,
                     env=dict(os.environ, FK_SLOW_MS="20", FK_PROGRESS="1", FK_HOLD_AT="unpack", FK_HOLD_DIR=hold))
moved = False
for line in p.stderr:
    if line.startswith("progress working"):
        os.rename(os.path.join(top, "In"), os.path.join(top, "Moved"))
        moved = True
        break
threading.Thread(target=lambda: p.stderr.read(), daemon=True).start()
deadline = time.time() + 60
while moved and not os.listdir(hold) and p.poll() is None and time.time() < deadline:
    time.sleep(0.02)
print("held" if moved and os.listdir(hold) else "not held")
p.send_signal(signal.SIGKILL)
p.wait()
PY
)
  vol=$(cat "$FK_SCRATCH_LEDGER"/* 2> /dev/null | head -1 | awk '{print $5}')
  entries=$(ls "$FK_SCRATCH_LEDGER" | wc -l | tr -d ' ')
  left=$(ls -d "$V/rv/Moved/.filekey-scratch-"* 2> /dev/null)
  dev2=$(stat -f %d "$MNT")
  hdiutil detach -quiet -force "$MNT"
  # The first stand-in disk still holds the device number this disk had at first; a second takes the one it has now.
  hdiutil create -quiet -size 16m -fs APFS -volname FKOther2 "$W/other2.dmg" && mkdir -p "$W/omnt2" \
    && hdiutil attach -quiet -nobrowse -mountpoint "$W/omnt2" "$W/other2.dmg"
  hdiutil attach -quiet -nobrowse -mountpoint "$MNT" "$W/vol.dmg"
  dev3=$(stat -f %d "$MNT")
  n3=$("$FK" sweep)
  hdiutil detach -quiet -force "$W/omnt2"; hdiutil detach -quiet -force "$W/omnt"
  check '[ "$held" = held ] && [ "$entries" = 1 ] && [ -n "$left" ] && [ -n "$vol" ] && [ "$vol" != - ] && [ "$dev3" != "$dev2" ] && [ "$n3" = "removed=1" ] && [ ! -e "$left" ] && [ "$(names "$V/rv/Moved")" = "Docs.zip.filekey|" ] && clean "$V/rv/Moved"' \
    "...and one made after the folder it went in was moved, then force-quit, still names its disk: removed once that disk is back as another device ($held, $n3)"
else
  fail "couldn't create or attach a disk image (hdiutil)"
fi

echo "== an exFAT disk, which has no rename that refuses to replace"
bare() { grep -v '\(^\|/\)\._'; } # without the "._" files that hold xattrs on exFAT and FAT
# There a placeholder of FileKey's own takes the name first (made only if the name is free), and the rename
# replaces it. xattrs live in "._" files beside what they belong to, so those are left out of the comparisons.
if hdiutil create -quiet -size 64m -fs ExFAT -volname FKExFAT "$W/exfat.dmg" && mkdir -p "$W/xmnt" \
  && hdiutil attach -quiet -nobrowse -mountpoint "$W/xmnt" "$W/exfat.dmg"; then
  XMNT="$W/xmnt"
  X="$XMNT/work" && mkdir -p "$X/f" "$X/fu" "$X/T/Tree/sub" "$X/tu" "$X/c"
  head -c 300000 /dev/urandom > "$X/f/x.bin"
  f1=$("$FK" lock "$ALICE" "$X/f/x.bin" 2>&1); f2=$("$FK" lock "$ALICE" "$X/f/x.bin" 2>&1)
  check '[ "$(names "$X/f" | tr "|" "\n" | bare | tr "\n" "|")" = "x (2).bin.filekey|x.bin|x.bin.filekey|" ] && hasheq "$(jget "$(TS open "$ALICE" "$f1")" sha256)" "$(TS sha "$X/f/x.bin")" && hasheq "$(jget "$(TS open "$ALICE" "$f2")" sha256)" "$(TS sha "$X/f/x.bin")" && clean "$X/f"' \
    "a file locks there, and again beside the first ('x (2).bin.filekey'), both whole, no placeholder left"
  mv "$f1" "$X/fu/"
  o1=$("$FK" unlock "$ALICE" "$X/fu/x.bin.filekey" 2>&1); o2=$(FK_PROBE=1 "$FK" unlock "$ALICE" "$X/fu/x.bin.filekey" 2> "$W/probe-exfat.txt")
  check 'hasheq "$(jget "$o1" sha256)" "$(TS sha "$X/f/x.bin")" && [ "$(jget "$o2" output)" = "$X/fu/x (2).bin" ] && cmp -s "$X/fu/x (2).bin" "$X/f/x.bin" && [ -n "$(xattr -p com.apple.quarantine "$X/fu/x.bin" 2> /dev/null)" ] && allmatch "$W/probe-exfat.txt" "^probe publish quarantine=yes new-visible=0$" && clean "$X/fu"' \
    "...unlocks there, twice ('x (2).bin'), marked as downloaded, nothing visible before the file itself"
  printf a > "$X/T/Tree/a.txt" && printf b > "$X/T/Tree/sub/b.txt" && ln -s a.txt "$X/T/Tree/l"
  f=$("$FK" lock "$ALICE" "$X/T/Tree" 2>&1) && mv "$f" "$X/tu/" && cp "$X/tu/Tree.zip.filekey" "$X/c/"
  o1=$("$FK" unlock "$ALICE" "$X/tu/Tree.zip.filekey" 2>&1); o2=$("$FK" unlock "$ALICE" "$X/tu/Tree.zip.filekey" 2>&1)
  check '[ "$(readlink "$X/T/Tree/l")" = a.txt ] && [ "$(readlink "$X/tu/Tree/l")" = a.txt ] && [ "$(jget "$o1" folder)" = True ] && [ "$(tree "$X/tu/Tree" | bare)" = "$(tree "$X/T/Tree" | bare)" ] && [ "$(jget "$o2" output)" = "$X/tu/Tree (2)" ] && [ "$(tree "$X/tu/Tree (2)" | bare)" = "$(tree "$X/T/Tree" | bare)" ] && [ "$(unmarked "$X/tu/Tree")" = 0 ] && clean "$X/tu"' \
    "a locked folder unlocks there to the folder, link and all, quarantined, and again as 'Tree (2)'"
  err=$(FK_CANCEL_AT=publish "$FK" unlock "$ALICE" "$X/c/Tree.zip.filekey" 2>&1)
  check '[ "$(swcode <<< "$err")" = cancelled ] && [ "$(names "$X/c" | tr "|" "\n" | bare | tr "\n" "|")" = "Tree.zip.filekey|" ] && clean "$X/c"' \
    "...and locking FileKey just before it would appear leaves nothing there, no placeholder either"
  # A stop that comes while the placeholder is being made still stops it, for a file and for a folder.
  mkdir -p "$X/cp" && cp "$X/fu/x.bin.filekey" "$X/c/Tree.zip.filekey" "$X/cp/"
  e1=$(FK_CANCEL_AT=placeholder "$FK" unlock "$ALICE" "$X/cp/x.bin.filekey" 2>&1)
  e2=$(FK_CANCEL_AT=placeholder "$FK" unlock "$ALICE" "$X/cp/Tree.zip.filekey" 2>&1)
  e3=$(FK_CANCEL_AT=placeholder "$FK" lock "$ALICE" "$X/f/x.bin" 2>&1)
  check '[ "$(swcode <<< "$e1")" = cancelled ] && [ "$(swcode <<< "$e2")" = cancelled ] && [ "$(swcode <<< "$e3")" = cancelled ] && [ "$(names "$X/cp" | tr "|" "\n" | bare | tr "\n" "|")" = "Tree.zip.filekey|x.bin.filekey|" ] && [ "$(names "$X/f" | tr "|" "\n" | bare | tr "\n" "|")" = "x (2).bin.filekey|x.bin|" ] && clean "$X/cp" "$X/f"' \
    "...and locking FileKey while its placeholder is being made stops a file's unlock, a folder's, and a lock: the placeholder goes, nothing is left"
  # A folder there keeps its extended attributes in "._" files beside its items (here a stray one too, as an item
  # that's gone leaves): they're the attributes, not its files, so like every folder's they stay out of its zip, and
  # it unlocks there again.
  mkdir -p "$X/S/Kept/sub" "$X/su" && printf hi > "$X/S/Kept/a.txt" && printf yo > "$X/S/Kept/sub/Café.txt"
  for i in a.txt sub sub/Café.txt; do xattr -w com.example.test v "$X/S/Kept/$i"; done
  cat "$X/S/Kept/._a.txt" > "$X/S/Kept/._stray"
  f=$("$FK" lock "$ALICE" "$X/S/Kept" 2>&1) && mv "$f" "$X/su/"
  FK_KEEP_ZIPPED=1 "$FK" unlock "$ALICE" "$X/su/Kept.zip.filekey" > /dev/null 2>&1
  inzip=$(zipinfo -1 "$X/su/Kept.zip" 2> /dev/null | LC_ALL=C sort | tr '\n' '|')
  rm -f "$X/su/Kept.zip" "$X/su/._Kept.zip"
  out=$("$FK" unlock "$ALICE" "$X/su/Kept.zip.filekey" 2>&1)
  check '[ "$(grep -o "/\._" <<< "$inzip" | wc -l | tr -d " ")" = 0 ] && [ "$(tr "|" "\n" <<< "$inzip" | grep -c .)" = 4 ] && [ "$(jget "$out" folder)" = True ] && [ "$(tree "$X/su/Kept" | bare)" = "$(tree "$X/S/Kept" | bare)" ] && [ ! -e "$X/su/Kept/._stray" ] && [ "$(unmarked "$X/su/Kept")" = 0 ] && clean "$X/su"' \
    "a folder there with extended attributes locks without the ._ files that hold them, and unlocks there to the folder, quarantined"
  # A file of the person's own with such a name (not one macOS made) is theirs, and is kept, even one that starts with
  # that format's mark (._fake): the zip comes back there, where macOS would take it for the attributes of an item
  # named notes, and the folder on another disk.
  mkdir -p "$X/S/Mine" "$X/mu" "$W/mu" && printf 'my notes\n' > "$X/S/Mine/._notes" && printf hi > "$X/S/Mine/a.txt"
  printf '\000\005\026\007\000\002\000\000 not one macOS made' > "$X/S/Mine/._fake"
  xattr -w com.example.test v "$X/S/Mine/a.txt"
  f=$("$FK" lock "$ALICE" "$X/S/Mine" 2>&1) && cp "$f" "$W/mu/" && mv "$f" "$X/mu/"
  o1=$("$FK" unlock "$ALICE" "$X/mu/Mine.zip.filekey" 2>&1); o2=$("$FK" unlock "$ALICE" "$W/mu/Mine.zip.filekey" 2>&1)
  inzip=$(zipinfo -1 "$X/mu/Mine.zip" 2> /dev/null | LC_ALL=C sort | tr '\n' '|')
  check '[ "$(jget "$o1" zip_reason)" = disk_name ] && [ "$inzip" = "Mine/|Mine/._fake|Mine/._notes|Mine/a.txt|" ] && [ "$(jget "$o2" folder)" = True ] && [ "$(cat "$W/mu/Mine/._notes")" = "my notes" ] && cmp -s "$W/mu/Mine/._fake" "$X/S/Mine/._fake" && [ "$(names "$W/mu/Mine")" = "._fake|._notes|a.txt|" ] && clean "$X/mu" "$W/mu"' \
    "...but a file of the person's own named like those is kept, even one that starts like them: its zip comes back there (disk_name), the folder with it elsewhere"
  python3 -I "$CRAFT" ok-sidecar "$W/sidecar.zip" && mkdir -p "$X/sz"
  TS wrap "$ALICE" "$ALICE" "$W/sidecar.zip" Top.zip application/zip "$MARK" "$X/sz/Top.zip.filekey"
  out=$("$FK" unlock "$ALICE" "$X/sz/Top.zip.filekey" 2>&1)
  check '[ "$(jget "$out" zip_reason)" = disk_name ] && cmp -s "$X/sz/Top.zip" "$W/sidecar.zip" && [ "$(names "$X/sz" | tr "|" "\n" | bare | tr "\n" "|")" = "Top.zip|Top.zip.filekey|" ] && clean "$X/sz"' \
    "...but a zip with an item named like those (._a.txt) comes back as the zip there (disk_name): macOS would take it for a.txt's"
  # exFAT lists a name stored with composed accents (é as one character) decomposed, and doesn't find it by that name
  # to remove it: what an unlock built there before it failed, or was stopped, is still all removed.
  python3 -I - "$W/acc" <<'PY'
import os, sys
f = os.path.join(sys.argv[1], "Acc")
os.makedirs(os.path.join(f, "Caf\u00e9"))
open(os.path.join(f, "Caf\u00e9", "x.txt"), "wb").write(b"0123456789")
open(os.path.join(f, "R\u00e9sum\u00e9.txt"), "wb").write(b"0123456789")
open(os.path.join(f, "big.bin"), "wb").write(os.urandom(1 << 20))
PY
  f=$("$FK" lock "$ALICE" "$W/acc/Acc" 2>&1) && mkdir -p "$X/acc" && cp "$f" "$X/acc/"
  # The temp folders macOS makes there (one per unlock, removed after); "unreadable" fails the check below.
  temps() { local found; found=$(find "$XMNT/.TemporaryItems/folders.$(id -u)/TemporaryItems" -mindepth 1 -maxdepth 1) || { echo unreadable; return 0; }; printf '%s' "$found" | grep -c . || true; }
  t0=$(temps)
  e1=$(FK_FAIL_WRITE=5:1000 "$FK" unlock "$ALICE" "$X/acc/Acc.zip.filekey" 2>&1)
  e2=$(FK_CANCEL_AFTER=unpacking:1000 "$FK" unlock "$ALICE" "$X/acc/Acc.zip.filekey" 2>&1)
  t1=$(temps)
  check '[ "$(swcode <<< "$e1")" = write_failed ] && [ "$(swcode <<< "$e2")" = cancelled ] && [ "$t0" != unreadable ] && [ "$t1" = "$t0" ] && [ "$(names "$X/acc" | tr "|" "\n" | bare | tr "\n" "|")" = "Acc.zip.filekey|" ] && clean "$X/acc"' \
    "an unlock there that fails, or is stopped, after making items with accented names leaves none of them (temp folders $t0, then $t1)"
  # Between FileKey's placeholder and the rename, another program can put something at the name: it keeps it.
  mkdir -p "$X/pf" "$X/pd" && cp "$X/fu/x.bin.filekey" "$X/pf/" && cp "$X/tu/Tree.zip.filekey" "$X/pd/"
  for how in write replace; do
    out=$(FK_PLACEHOLDER=$how "$FK" unlock "$ALICE" "$X/pf/x.bin.filekey" 2>&1)
    check '[ "$(jget "$out" output)" = "$X/pf/x (2).bin" ] && [ "$(cat "$X/pf/x.bin")" = other ] && cmp -s "$X/pf/x (2).bin" "$X/f/x.bin" && clean "$X/pf"' \
      "a placeholder that another program then ${how}s is theirs: the unlocked file is 'x (2).bin'"
    rm -f "$X/pf/x.bin" "$X/pf/x (2).bin" "$X/pf/._x.bin" "$X/pf/._x (2).bin"
    out=$(FK_PLACEHOLDER=$how "$FK" unlock "$ALICE" "$X/pd/Tree.zip.filekey" 2>&1)
    check '[ "$(jget "$out" output)" = "$X/pd/Tree (2)" ] && [ "$(ls "$X/pd/Tree" | tr "\n" "|")" = "other.txt|" ] && [ "$(tree "$X/pd/Tree (2)" | bare)" = "$(tree "$X/T/Tree" | bare)" ] && clean "$X/pd"' \
      "...and a folder's: the unlocked folder is 'Tree (2)' ($how)"
    rm -rf "$X/pd/Tree" "$X/pd/Tree (2)" "$X/pd/._Tree (2)"
  done
  # Where that keeps happening (or a disk never shows FileKey its own placeholder again), it ends after a few names, not
  # with something at every name up to 999.
  mkdir -p "$X/pa" && cp "$X/fu/x.bin.filekey" "$X/tu/Tree.zip.filekey" "$X/pa/"
  e1=$(FK_PLACEHOLDER=write-all "$FK" unlock "$ALICE" "$X/pa/x.bin.filekey" 2>&1)
  e2=$(FK_PLACEHOLDER=write-all "$FK" unlock "$ALICE" "$X/pa/Tree.zip.filekey" 2>&1)
  check '[ "$(swcode <<< "$e1")" = write_failed ] && [ "$(swcode <<< "$e2")" = write_failed ] && [ "$(names "$X/pa" | tr "|" "\n" | bare | tr "\n" "|")" = "Tree|Tree (2)|Tree (3)|Tree (4)|Tree.zip.filekey|x (2).bin|x (3).bin|x (4).bin|x.bin|x.bin.filekey|" ] && clean "$X/pa"' \
    "...and one that takes every placeholder gets four names, then the unlock fails, a file's or a folder's"
  # A server may refuse to put a folder in an empty one's place, as Windows does.
  mkdir -p "$X/pk" && cp "$X/tu/Tree.zip.filekey" "$X/pk/"
  out=$(FK_KEEPS_FOLDERS=1 "$FK" unlock "$ALICE" "$X/pk/Tree.zip.filekey" 2>&1)
  check '[ "$(jget "$out" output)" = "$X/pk/Tree" ] && [ "$(tree "$X/pk/Tree" | bare)" = "$(tree "$X/T/Tree" | bare)" ] && [ "$(names "$X/pk" | tr "|" "\n" | bare | tr "\n" "|")" = "Tree|Tree.zip.filekey|" ] && clean "$X/pk"' \
    "a folder unlocks even where the disk won't put it in its empty placeholder's place"
  mkdir -p "$X/rf" && printf 'old\n' > "$X/rf/old.txt" && python3 -I "$FORK" "$X/rf/old.txt" TEXT:128 \
    && printf 'pic\n' > "$X/rf/icon.txt" && python3 -I "$FORK" "$X/rf/icon.txt" icns:-16455
  e1=$("$FK" lock "$ALICE" "$X/rf/old.txt" 2>&1); f2=$("$FK" lock "$ALICE" "$X/rf/icon.txt" 2>&1)
  check '[ "$(swcode <<< "$e1")" = resource_fork ] && [ "$f2" = "$X/rf/icon.txt.filekey" ] && [ "$(names "$X/rf" | tr "|" "\n" | bare | tr "\n" "|")" = "icon.txt|icon.txt.filekey|old.txt|" ] && clean "$X/rf"' \
    "a file whose resource fork holds data is refused there too (macOS keeps the fork in its ._ file), and one whose fork holds only an icon locks"
  mkdir -p "$X/rfd/Old/sub" "$X/rfd/Pics/sub" && printf 'old\n' > "$X/rfd/Old/sub/old.txt" && python3 -I "$FORK" "$X/rfd/Old/sub/old.txt" TEXT:128 \
    && printf 'pic\n' > "$X/rfd/Pics/sub/icon.txt" && python3 -I "$FORK" "$X/rfd/Pics/sub/icon.txt" icns:-16455
  e1=$("$FK" lock "$ALICE" "$X/rfd/Old" 2>&1); f2=$("$FK" lock "$ALICE" "$X/rfd/Pics" 2>&1)
  check '[ "$(swcode <<< "$e1")" = resource_fork ] && [[ "$e1" == *"Old contains old.txt, which keeps some of its data"* ]] && [ "$f2" = "$X/rfd/Pics.zip.filekey" ] && [ "$(names "$X/rfd" | tr "|" "\n" | bare | tr "\n" "|")" = "Old|Pics|Pics.zip.filekey|" ] && clean "$X/rfd"' \
    "...and on exFAT a folder with such a file deeper inside is refused, naming it, while one whose file there holds only an icon locks"
  # A fork that gets data once its file is zipped still stops the lock: here a.txt's icon-only fork, while b.bin after it
  # is zipped (each report slowed down and printed), written in place: on exFAT that leaves a.txt's times and the
  # folder's as they were.
  mkdir -p "$X/rfl/Race" && printf 'a\n' > "$X/rfl/Race/a.txt" && python3 -I "$FORK" "$X/rfl/Race/a.txt" icns:-16455 \
    && head -c 8388608 /dev/zero > "$X/rfl/Race/b.bin"
  FK_SLOW_MS=300 FK_PROGRESS=1 "$FK" lock "$ALICE" "$X/rfl/Race" > /dev/null 2> "$W/rfl.txt" &
  pid=$!
  for _ in $(seq 1 1500); do grep -q '^progress zipping [0-9][0-9][0-9][0-9]' "$W/rfl.txt" 2> /dev/null && break; sleep 0.02; done
  python3 -I "$FORK" --in-place "$X/rfl/Race/a.txt" TEXT:128; wait "$pid"
  e1=$(grep '^error' "$W/rfl.txt")
  check '[ "$(swcode <<< "$e1")" = resource_fork ] && [[ "$e1" == *"Race contains a.txt, which keeps some of its data"* ]] && [ "$(names "$X/rfl" | tr "|" "\n" | bare | tr "\n" "|")" = "Race|" ] && clean "$X/rfl"' \
    "...and on exFAT a fork that gets data once its file is zipped still stops a folder's lock, naming it, nothing written ($(swcode <<< "$e1"))"
  hdiutil detach -quiet -force "$XMNT" && XMNT=""
else
  fail "couldn't create or attach an exFAT disk image (hdiutil)"
fi

echo "== an HFS+ disk, whose names can be longer than 255 bytes and whose times are kept to the second"
# HFS+ keeps names decomposed (é as e and an accent) and allows 255 UTF-16 units of that.
if hdiutil create -quiet -size 32m -fs HFS+ -volname FKHFS "$W/hfs.dmg" && mkdir -p "$W/hmnt" \
  && hdiutil attach -quiet -nobrowse -mountpoint "$W/hmnt" "$W/hfs.dmg"; then
  HMNT="$W/hmnt"
  python3 -I - "$HMNT" <<'PY'
import os, sys
d = os.path.join(sys.argv[1], "Long")
os.makedirs(d)
open(os.path.join(d, "\u00e9" * 100 + ".txt"), "wb").write(b"accents\n")
open(os.path.join(d, "\u6587" * 200 + ".txt"), "wb").write(b"cjk\n")
PY
  f=$("$FK" lock "$ALICE" "$HMNT/Long" 2>&1) && mkdir -p "$HMNT/u" && mv "$f" "$HMNT/u/"
  out=$("$FK" unlock "$ALICE" "$HMNT/u/Long.zip.filekey" 2>&1)
  check '[ "$(jget "$out" folder)" = True ] && [ "$(tree "$HMNT/u/Long")" = "$(tree "$HMNT/Long")" ] && clean "$HMNT/u"' \
    "a folder there with names of 304 and 604 bytes locks, and unlocks there to the folder, every name as it was"
  mkdir -p "$W/wide/Wide" "$HMNT/w" && python3 -I -c 'import sys; open(sys.argv[1] + "/" + "\u00e9" * 130 + ".txt", "w").write("x")' "$W/wide/Wide"
  f=$("$FK" lock "$ALICE" "$W/wide/Wide" 2>&1) && mv "$f" "$HMNT/w/"
  out=$("$FK" unlock "$ALICE" "$HMNT/w/Wide.zip.filekey" 2>&1)
  check '[ "$(jget "$out" zip_reason)" = disk_name ] && [ "$(names "$HMNT/w")" = "Wide.zip|Wide.zip.filekey|" ] && clean "$HMNT/w"' \
    "...and one locked elsewhere with a name HFS+ can't hold (130 é: 260 units once decomposed) comes back there as its zip (disk_name)"
  # Where macOS can't keep its temp folders out of sight at the top of a disk (here a file has their place), it gives one
  # in plain sight, named in a way the sweep doesn't know. FileKey works in a hidden one of its own beside the file
  # instead, and what a force-quit unlock leaves in it goes at the next launch's sweep.
  mkdir -p "$HMNT/team/Fo" "$HMNT/team/u" && head -c 2000000 /dev/urandom > "$HMNT/team/x.bin" && printf hi > "$HMNT/team/Fo/a.txt"
  # macOS has made its own there by now, which can't be listed, and so not removed, before a chmod.
  chmod 700 "$HMNT/.TemporaryItems" 2> /dev/null; rm -rf "$HMNT/.TemporaryItems" && : > "$HMNT/.TemporaryItems"
  f1=$(FK_PROBE=1 "$FK" lock "$ALICE" "$HMNT/team/x.bin" 2> "$W/probe-team.txt"); f2=$(FK_PROBE=1 "$FK" lock "$ALICE" "$HMNT/team/Fo" 2>> "$W/probe-team.txt")
  mv "$f1" "$f2" "$HMNT/team/u/" 2> /dev/null
  out=$(FK_PROBE=1 "$FK" unlock "$ALICE" "$HMNT/team/u/Fo.zip.filekey" 2>> "$W/probe-team.txt")
  FK_SLOW_MS=50 FK_PROGRESS=1 "$FK" unlock "$ALICE" "$HMNT/team/u/x.bin.filekey" > /dev/null 2> "$W/team.txt" &
  pid=$!
  for _ in $(seq 1 200); do grep -q "^progress working [1-9]" "$W/team.txt" 2> /dev/null && break; sleep 0.05; done
  during=$(LC_ALL=C ls "$HMNT/team/u" | tr '\n' '|'); entry=$(ls "$FK_SCRATCH_LEDGER" | head -1)
  left=""; if [ -n "$entry" ]; then left=$(tail -n +2 "$FK_SCRATCH_LEDGER/$entry"); fi
  kill -9 "$pid"; wait "$pid" 2> /dev/null
  partial=$([ -s "$left/pending" ] && echo yes); n=$("$FK" sweep)
  check '[ "$(jget "$out" folder)" = True ] && [ "$(cat "$HMNT/team/u/Fo/a.txt")" = hi ] && allmatch "$W/probe-team.txt" "new-visible=0$" && [ "$during" = "Fo|Fo.zip.filekey|x.bin.filekey|" ] && [[ "$left" == */team/u/.filekey-scratch-* ]] && [ "$partial" = yes ]' \
    "where macOS can't keep a temp folder at the top of the disk, a file and a folder lock and unlock with nothing in sight but the result: FileKey works in a hidden folder of its own there"
  check '[ "$n" = "removed=1" ] && [ ! -e "$left" ] && [ "$(names "$HMNT/team/u")" = "Fo|Fo.zip.filekey|x.bin.filekey|" ] && [ "$(names "$HMNT/team")" = "Fo|u|x.bin|" ] && clean "$HMNT/team" "$HMNT/team/u"' \
    "...and what a force-quit unlock leaves in it, the next launch's sweep removes ($n)"
  rm -rf "$HMNT/team" "$HMNT/.TemporaryItems"
  # HFS+ keeps a status-change time to the second, so a file changed again in the same second as its last change keeps
  # its times. Here a file whose status-change time is this second (its modification time set by hand, to a date past or
  # ahead) is written again while it's read, the same size, with that date put back: before reading it, the lock waits
  # that second out, so the change shows.
  hfsrace() { # hfsrace <what to lock> <progress stage> <file> change|keep past|future: prints the error code, or ok
    python3 -I - "$FK" "$ALICE" "$@" <<'PY'
import os, subprocess, sys, time
fk, key, target, stage, victim, how, when = sys.argv[1:8]
date = 1577836800 if when == "past" else int(time.time()) + 366 * 86400
while time.time() % 1 > 0.02:
    time.sleep(0.002)
os.utime(victim, (date, date))
env = dict(os.environ, FK_SLOW_MS="100", FK_PROGRESS="1")
p = subprocess.Popen([fk, "lock", key, target], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=env, text=True)
code, done = "", False
for line in p.stderr:
    f = line.split()
    if f and f[0] == "error":
        code = f[1].rstrip(":")
    if how == "change" and not done and len(f) == 4 and f[0] == "progress" and f[1] == stage and int(f[2]) > 0:
        with open(victim, "r+b") as v:
            v.write(b"B" * os.path.getsize(victim))
        os.utime(victim, (date, date))
        done = True
p.wait()
print(code if p.returncode else "ok")
PY
  }
  mkdir -p "$HMNT/race/a/Fo" "$HMNT/race/b/Fo" "$HMNT/race/c/Fo" "$HMNT/race/d" "$HMNT/race/e" "$HMNT/race/o"
  python3 -I -c 'import sys; [open(f, "wb").write(b"A" * (2 << 20)) for f in sys.argv[1:]]' \
    "$HMNT/race/a/Fo/t.bin" "$HMNT/race/b/Fo/t.bin" "$HMNT/race/c/Fo/t.bin" "$HMNT/race/d/t.bin" "$HMNT/race/e/t.bin"
  r1=$(hfsrace "$HMNT/race/a/Fo" zipping "$HMNT/race/a/Fo/t.bin" change past)
  r2=$(hfsrace "$HMNT/race/b/Fo" zipping "$HMNT/race/b/Fo/t.bin" keep past)
  r3=$(hfsrace "$HMNT/race/c/Fo" zipping "$HMNT/race/c/Fo/t.bin" change future)
  r4=$(hfsrace "$HMNT/race/d/t.bin" working "$HMNT/race/d/t.bin" change past)
  r5=$(hfsrace "$HMNT/race/e/t.bin" working "$HMNT/race/e/t.bin" change future)
  cp "$HMNT/race/b/Fo.zip.filekey" "$HMNT/race/o/" 2> /dev/null && "$FK" unlock "$ALICE" "$HMNT/race/o/Fo.zip.filekey" > /dev/null 2>&1
  check '[ "$r1" = source_changed ] && [ "$(names "$HMNT/race/a")" = "Fo|" ] && [ "$r3" = source_changed ] && [ "$(names "$HMNT/race/c")" = "Fo|" ] && [ "$r4" = source_changed ] && [ "$(names "$HMNT/race/d")" = "t.bin|" ] && [ "$r5" = source_changed ] && [ "$(names "$HMNT/race/e")" = "t.bin|" ] && [ "$r2" = ok ] && cmp -s "$HMNT/race/o/Fo/t.bin" "$HMNT/race/b/Fo/t.bin" && clean "$HMNT/race/a" "$HMNT/race/b" "$HMNT/race/c" "$HMNT/race/d" "$HMNT/race/e"' \
    "a file there, alone or in a folder, changed in this second and written again while it's read (same size, its date put back, even a date ahead), is refused (source_changed), never saved half old, half new; left alone, a folder locks ($r1, $r3, $r4, $r5, $r2)"
  mkdir -p "$HMNT/rf" && printf 'old\n' > "$HMNT/rf/old.txt" && python3 -I "$FORK" "$HMNT/rf/old.txt" TEXT:128 \
    && printf 'pic\n' > "$HMNT/rf/icon.txt" && python3 -I "$FORK" "$HMNT/rf/icon.txt" icns:-16455
  e1=$("$FK" lock "$ALICE" "$HMNT/rf/old.txt" 2>&1); f2=$("$FK" lock "$ALICE" "$HMNT/rf/icon.txt" 2>&1)
  check '[ "$(swcode <<< "$e1")" = resource_fork ] && [ "$f2" = "$HMNT/rf/icon.txt.filekey" ] && [ "$(names "$HMNT/rf")" = "icon.txt|icon.txt.filekey|old.txt|" ] && clean "$HMNT/rf"' \
    "on HFS+, which keeps resource forks itself, a file whose fork holds data is refused, and one whose fork holds only an icon locks"
  mkdir -p "$HMNT/rfd/Old/sub" "$HMNT/rfd/Pics/sub" && printf 'old\n' > "$HMNT/rfd/Old/sub/old.txt" && python3 -I "$FORK" "$HMNT/rfd/Old/sub/old.txt" TEXT:128 \
    && printf 'pic\n' > "$HMNT/rfd/Pics/sub/icon.txt" && python3 -I "$FORK" "$HMNT/rfd/Pics/sub/icon.txt" icns:-16455
  e1=$("$FK" lock "$ALICE" "$HMNT/rfd/Old" 2>&1); f2=$("$FK" lock "$ALICE" "$HMNT/rfd/Pics" 2>&1)
  check '[ "$(swcode <<< "$e1")" = resource_fork ] && [[ "$e1" == *"Old contains old.txt, which keeps some of its data"* ]] && [ "$f2" = "$HMNT/rfd/Pics.zip.filekey" ] && [ "$(names "$HMNT/rfd")" = "Old|Pics|Pics.zip.filekey|" ] && clean "$HMNT/rfd"' \
    "...and on HFS+ a folder with such a file deeper inside is refused, naming it, while one whose file there holds only an icon locks"
  mkdir -p "$HMNT/cz/src" "$HMNT/cz/out" && python3 -c 'print("a line that compresses well\n" * 60000, end="")' > "$HMNT/cz/src/big.txt" \
    && ditto --hfsCompression "$HMNT/cz/src" "$HMNT/cz/c" && ditto --hfsCompression "$HMNT/cz/src" "$HMNT/cz/Comp"
  comp=$(ls -lO "$HMNT/cz/c/big.txt" "$HMNT/cz/Comp/big.txt" | grep -c compressed)
  f1=$("$FK" lock "$ALICE" "$HMNT/cz/c/big.txt" 2>&1); f2=$("$FK" lock "$ALICE" "$HMNT/cz/Comp" 2>&1)
  mv "$f1" "$f2" "$HMNT/cz/out/" 2> /dev/null; "$FK" unlock "$ALICE" "$HMNT/cz/out/big.txt.filekey" > /dev/null 2>&1; "$FK" unlock "$ALICE" "$HMNT/cz/out/Comp.zip.filekey" > /dev/null 2>&1
  check '[ "$comp" = 2 ] && cmp -s "$HMNT/cz/out/big.txt" "$HMNT/cz/src/big.txt" && cmp -s "$HMNT/cz/out/Comp/big.txt" "$HMNT/cz/src/big.txt" && clean "$HMNT/cz"' \
    "...and on HFS+ a file macOS compresses itself isn't taken for one with a resource fork either: alone and in a folder, it locks and unlocks whole (comp=$comp)"
  rm -rf "$HMNT/cz"
  hdiutil detach -quiet -force "$HMNT" && HMNT=""
else
  fail "couldn't create or attach an HFS+ disk image (hdiutil)"
fi

echo "== a FAT disk, whose times are kept to 2 seconds"
# There a file written again in the same 2 seconds as before keeps its times, so a lock waits until a change would
# show before it reads something that just changed, and one changed while it's read is still refused.
if hdiutil create -quiet -size 32m -fs MS-DOS -volname FKFAT "$W/fat.dmg" && mkdir -p "$W/fmnt" \
  && hdiutil attach -quiet -nobrowse -mountpoint "$W/fmnt" "$W/fat.dmg"; then
  FMNT="$W/fmnt"
  # race <what to lock> <progress stage> <file to write> change|keep: write the file just as one of FAT's 2-second ticks
  # starts, lock at once, and (change) write into it once the lock has read some of it. Prints the error code, or ok.
  race() { python3 -I - "$FK" "$ALICE" "$@" <<'PY'
import os, subprocess, sys, time
fk, key, target, stage, victim, how = sys.argv[1:7]
while time.time() % 2 > 0.02:
    time.sleep(0.005)
open(victim, "wb").write(os.urandom(4 * 65536))
env = dict(os.environ, FK_SLOW_MS="150", FK_PROGRESS="1")
p = subprocess.Popen([fk, "lock", key, target], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=env, text=True)
code, changed = "", False
for line in p.stderr:
    f = line.split()
    if f and f[0] == "error":
        code = f[1].rstrip(":")
    if how == "change" and not changed and len(f) == 4 and f[0] == "progress" and f[1] == stage and int(f[2]) > 0:
        with open(victim, "r+b") as v:
            v.write(b"\0changed")
        changed = True
p.wait()
print(code if p.returncode else "ok")
PY
  }
  mkdir -p "$FMNT/a" "$FMNT/b" "$FMNT/c/Fo"
  r1=$(race "$FMNT/a/t.bin" working "$FMNT/a/t.bin" change)
  r2=$(race "$FMNT/b/t.bin" working "$FMNT/b/t.bin" keep)
  r3=$(race "$FMNT/c/Fo" zipping "$FMNT/c/Fo/t.bin" change)
  check '[ "$r1" = source_changed ] && [ ! -e "$FMNT/a/t.bin.filekey" ] && [ "$r2" = ok ] && hasheq "$(jget "$(TS open "$ALICE" "$FMNT/b/t.bin.filekey")" sha256)" "$(TS sha "$FMNT/b/t.bin")" && [ "$r3" = source_changed ] && [ ! -e "$FMNT/c/Fo.zip.filekey" ] && clean "$FMNT/a" "$FMNT/b" "$FMNT/c"' \
    "a file just written there and written again while it's read is refused (source_changed), and so is a folder holding one; one left alone locks ($r1, $r2, $r3)"
  # Unlocking there works as on exFAT (no rename that refuses to replace either): a placeholder takes the name first,
  # nothing visible comes before the copy, and the copy is marked as downloaded.
  mkdir -p "$FMNT/u/T/Tree/sub" "$FMNT/u/fu" "$FMNT/u/tu"
  head -c 300000 /dev/urandom > "$FMNT/u/x.bin" && printf a > "$FMNT/u/T/Tree/a.txt" && printf b > "$FMNT/u/T/Tree/sub/b.txt"
  f=$("$FK" lock "$ALICE" "$FMNT/u/x.bin" 2>&1) && mv "$f" "$FMNT/u/fu/"
  o1=$(FK_PROBE=1 "$FK" unlock "$ALICE" "$FMNT/u/fu/x.bin.filekey" 2> "$W/probe-fat.txt")
  f=$("$FK" lock "$ALICE" "$FMNT/u/T/Tree" 2>&1) && mv "$f" "$FMNT/u/tu/"
  o2=$("$FK" unlock "$ALICE" "$FMNT/u/tu/Tree.zip.filekey" 2>&1)
  check '[ "$(jget "$o1" output)" = "$FMNT/u/fu/x.bin" ] && cmp -s "$FMNT/u/fu/x.bin" "$FMNT/u/x.bin" && [ -n "$(xattr -p com.apple.quarantine "$FMNT/u/fu/x.bin" 2> /dev/null)" ] && allmatch "$W/probe-fat.txt" "^probe publish quarantine=yes new-visible=0$" && [ "$(jget "$o2" folder)" = True ] && [ "$(tree "$FMNT/u/tu/Tree" | bare)" = "$(tree "$FMNT/u/T/Tree" | bare)" ] && [ "$(unmarked "$FMNT/u/tu/Tree")" = 0 ] && [ "$(names "$FMNT/u/fu" | tr "|" "\n" | bare | tr "\n" "|")" = "x.bin|x.bin.filekey|" ] && [ "$(names "$FMNT/u/tu" | tr "|" "\n" | bare | tr "\n" "|")" = "Tree|Tree.zip.filekey|" ] && clean "$FMNT/u"' \
    "a file and a folder unlock there, marked as downloaded, nothing visible before the copy, no placeholder left"
  mkdir -p "$FMNT/rf" && printf 'old\n' > "$FMNT/rf/old.txt" && python3 -I "$FORK" "$FMNT/rf/old.txt" TEXT:128 \
    && printf 'pic\n' > "$FMNT/rf/icon.txt" && python3 -I "$FORK" "$FMNT/rf/icon.txt" icns:-16455
  e1=$("$FK" lock "$ALICE" "$FMNT/rf/old.txt" 2>&1); f2=$("$FK" lock "$ALICE" "$FMNT/rf/icon.txt" 2>&1)
  check '[ "$(swcode <<< "$e1")" = resource_fork ] && [ "$f2" = "$FMNT/rf/icon.txt.filekey" ] && [ "$(names "$FMNT/rf" | tr "|" "\n" | bare | tr "\n" "|")" = "icon.txt|icon.txt.filekey|old.txt|" ] && clean "$FMNT/rf"' \
    "on FAT too, a file whose resource fork holds data is refused (its fork is in its ._ file), and one whose fork holds only an icon locks"
  mkdir -p "$FMNT/rfd/Old/sub" "$FMNT/rfd/Pics/sub" && printf 'old\n' > "$FMNT/rfd/Old/sub/old.txt" && python3 -I "$FORK" "$FMNT/rfd/Old/sub/old.txt" TEXT:128 \
    && printf 'pic\n' > "$FMNT/rfd/Pics/sub/icon.txt" && python3 -I "$FORK" "$FMNT/rfd/Pics/sub/icon.txt" icns:-16455
  e1=$("$FK" lock "$ALICE" "$FMNT/rfd/Old" 2>&1); f2=$("$FK" lock "$ALICE" "$FMNT/rfd/Pics" 2>&1)
  check '[ "$(swcode <<< "$e1")" = resource_fork ] && [[ "$e1" == *"Old contains old.txt, which keeps some of its data"* ]] && [ "$f2" = "$FMNT/rfd/Pics.zip.filekey" ] && [ "$(names "$FMNT/rfd" | tr "|" "\n" | bare | tr "\n" "|")" = "Old|Pics|Pics.zip.filekey|" ] && clean "$FMNT/rfd"' \
    "...and on FAT a folder with such a file deeper inside is refused, naming it, while one whose file there holds only an icon locks"
  # A fork that gets data once its file is zipped still stops the lock: here a.txt's icon-only fork, while b.bin after it
  # is zipped (each report slowed down and printed), written in place: on FAT that leaves a.txt's times and the
  # folder's as they were.
  mkdir -p "$FMNT/rfl/Race" && printf 'a\n' > "$FMNT/rfl/Race/a.txt" && python3 -I "$FORK" "$FMNT/rfl/Race/a.txt" icns:-16455 \
    && head -c 8388608 /dev/zero > "$FMNT/rfl/Race/b.bin"
  FK_SLOW_MS=300 FK_PROGRESS=1 "$FK" lock "$ALICE" "$FMNT/rfl/Race" > /dev/null 2> "$W/rfl.txt" &
  pid=$!
  for _ in $(seq 1 1500); do grep -q '^progress zipping [0-9][0-9][0-9][0-9]' "$W/rfl.txt" 2> /dev/null && break; sleep 0.02; done
  python3 -I "$FORK" --in-place "$FMNT/rfl/Race/a.txt" TEXT:128; wait "$pid"
  e1=$(grep '^error' "$W/rfl.txt")
  check '[ "$(swcode <<< "$e1")" = resource_fork ] && [[ "$e1" == *"Race contains a.txt, which keeps some of its data"* ]] && [ "$(names "$FMNT/rfl" | tr "|" "\n" | bare | tr "\n" "|")" = "Race|" ] && clean "$FMNT/rfl"' \
    "...and on FAT a fork that gets data once its file is zipped still stops a folder's lock, naming it, nothing written ($(swcode <<< "$e1"))"
  hdiutil detach -quiet -force "$FMNT" && FMNT=""
else
  fail "couldn't create or attach a FAT disk image (hdiutil)"
fi

echo "== a WebDAV share, a network disk with no rename that refuses to replace, and no hard links"
# macOS's own web server serves a folder over WebDAV, and the Mac mounts it. Such a share gives a file just made another
# creation time once it's closed, needn't say how much room it has, has no place at its top for macOS's temp folders, and
# numbers its folders anew each time it's connected. What's left there is looked for on the server's side.
D="$W/dav" && mkdir -p "$D/root" "$W/dmnt"
port=$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
{
  printf '%s\n' "ServerRoot \"$D\"" "ServerName localhost" "Listen 127.0.0.1:$port" "DefaultRuntimeDir \"$D\"" "PidFile \"$D/pid\"" "ErrorLog \"$D/log\""
  for m in mpm_prefork unixd authz_core dav dav_fs; do echo "LoadModule ${m}_module /usr/libexec/apache2/mod_$m.so"; done
  printf '%s\n' "DavLockDB \"$D/locks\"" "DocumentRoot \"$D/root\"" "<Directory \"$D/root\">" "Dav On" "</Directory>"
} > "$D/conf"
# Told to stop, httpd passes that on to its whole process group, which would be this script's: it gets a session of its own.
python3 -I -c 'import os, sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' /usr/sbin/httpd -f "$D/conf" -DFOREGROUND > "$D/out" 2>&1 &
DPID=$!
for _ in $(seq 1 100); do curl -s --noproxy '*' -o /dev/null "http://127.0.0.1:$port/" && break; sleep 0.05; done
share_up() { mount_webdav -S -o nobrowse "http://127.0.0.1:$port/" "$W/dmnt" 2>> "$D/out" && DMNT="$W/dmnt"; }
share_down() { for _ in $(seq 1 20); do umount "$W/dmnt" 2>> "$D/out" && DMNT="" && return; sleep 0.25; done; return 1; }
# there <dir>: the names in it on the server, without the "._" files that hold xattrs and the server's own .DAV
there() { names "$1" | tr '|' '\n' | bare | grep -vx '\.DAV' | tr '\n' '|'; }
if share_up; then
  S="$DMNT/work"; R="$D/root/work" # the share as the Mac sees it, and as the server does
  mkdir -p "$S/f" "$S/fu" "$S/T/Tree/sub" "$S/tu" "$S/q"
  head -c 300000 /dev/urandom > "$S/f/x.bin"
  f1=$("$FK" lock "$ALICE" "$S/f/x.bin" 2>&1); f2=$("$FK" lock "$ALICE" "$S/f/x.bin" 2>&1)
  check '[ "$(there "$R/f")" = "x (2).bin.filekey|x.bin|x.bin.filekey|" ] && hasheq "$(jget "$(TS open "$ALICE" "$R/f/x.bin.filekey")" sha256)" "$(TS sha "$R/f/x.bin")" && hasheq "$(jget "$(TS open "$ALICE" "$R/f/x (2).bin.filekey")" sha256)" "$(TS sha "$R/f/x.bin")" && clean "$R/f"' \
    "on a WebDAV share a file locks, and again beside the first ('x (2).bin.filekey'), both whole, nothing else left on the server"
  mv "$f1" "$S/fu/"
  o1=$("$FK" unlock "$ALICE" "$S/fu/x.bin.filekey" 2>&1); o2=$(FK_PROBE=1 "$FK" unlock "$ALICE" "$S/fu/x.bin.filekey" 2> "$W/probe-dav.txt")
  check '[ "$(jget "$o1" output)" = "$S/fu/x.bin" ] && [ "$(jget "$o2" output)" = "$S/fu/x (2).bin" ] && cmp -s "$R/fu/x.bin" "$R/f/x.bin" && cmp -s "$R/fu/x (2).bin" "$R/f/x.bin" && [ "$(jget "$o1" quarantined)" = True ] && [ -n "$(xattr -p com.apple.quarantine "$S/fu/x.bin" 2> /dev/null)" ] && allmatch "$W/probe-dav.txt" "^probe publish quarantine=yes new-visible=0$" && [ "$(there "$R/fu")" = "x (2).bin|x.bin|x.bin.filekey|" ] && clean "$R/fu"' \
    "...and unlocks there, twice, marked as downloaded, with nothing in sight before the file itself"
  printf a > "$S/T/Tree/a.txt" && printf b > "$S/T/Tree/sub/b.txt" && head -c 3000000 /dev/urandom > "$S/T/Tree/sub/big.bin"
  f=$("$FK" lock "$ALICE" "$S/T/Tree" 2>&1) && mv "$f" "$S/tu/"
  o1=$("$FK" unlock "$ALICE" "$S/tu/Tree.zip.filekey" 2>&1); o2=$("$FK" unlock "$ALICE" "$S/tu/Tree.zip.filekey" 2>&1)
  room=$(df -k "$S" | awk 'NR == 2 { print $4 }')
  check '[ "$(jget "$o1" folder)" = True ] && [ "$(jget "$o1" output)" = "$S/tu/Tree" ] && [ "$(jget "$o2" output)" = "$S/tu/Tree (2)" ] && [ "$(tree "$S/tu/Tree" | bare)" = "$(tree "$S/T/Tree" | bare)" ] && [ "$(tree "$S/tu/Tree (2)" | bare)" = "$(tree "$S/T/Tree" | bare)" ] && [ "$(unmarked "$S/tu/Tree")" = 0 ] && [ "$(there "$R/tu")" = "Tree|Tree (2)|Tree.zip.filekey|" ] && clean "$R/tu"' \
    "a folder locks there, and unlocks to the folder, marked as downloaded, and again as 'Tree (2)', whatever room the share says it has ($room KB)"
  # A server that keeps to access rules of its own and refuses to change permissions (FK_REFUSE_MODES plays it).
  mkdir -p "$S/ru" && head -c 300000 /dev/urandom > "$S/f/z.bin"
  f1=$(FK_REFUSE_MODES=1 "$FK" lock "$ALICE" "$S/f/z.bin" 2>&1); f2=$(FK_REFUSE_MODES=1 "$FK" lock "$ALICE" "$S/T/Tree" 2>&1)
  mv "$f1" "$f2" "$S/ru/"
  o1=$(FK_REFUSE_MODES=1 "$FK" unlock "$ALICE" "$S/ru/z.bin.filekey" 2>&1); o2=$(FK_REFUSE_MODES=1 "$FK" unlock "$ALICE" "$S/ru/Tree.zip.filekey" 2>&1)
  check '[ "$(jget "$o1" output)" = "$S/ru/z.bin" ] && cmp -s "$R/ru/z.bin" "$R/f/z.bin" && [ "$(jget "$o2" output)" = "$S/ru/Tree" ] && [ "$(tree "$S/ru/Tree" | bare)" = "$(tree "$S/T/Tree" | bare)" ] && [ "$(there "$R/ru")" = "Tree|Tree.zip.filekey|z.bin|z.bin.filekey|" ] && clean "$R/ru"' \
    "...and where the share refuses to change permissions, a file and a folder lock and unlock all the same"
  # A force quit in the middle of an unlock, then the share disconnected and connected again before the next launch.
  head -c 4000000 /dev/urandom > "$S/f/y.bin" && f=$("$FK" lock "$ALICE" "$S/f/y.bin" 2>&1) && mv "$f" "$S/q/"
  FK_SLOW_MS=50 FK_PROGRESS=1 "$FK" unlock "$ALICE" "$S/q/y.bin.filekey" > /dev/null 2> "$W/dav.txt" &
  pid=$!
  for _ in $(seq 1 200); do grep -q "^progress working [1-9]" "$W/dav.txt" 2> /dev/null && break; sleep 0.05; done
  entry=$(ls "$FK_SCRATCH_LEDGER" | head -1)
  left=""; if [ -n "$entry" ]; then left=$(tail -n +2 "$FK_SCRATCH_LEDGER/$entry"); fi
  kill -9 "$pid"; wait "$pid" 2> /dev/null
  partial=$([ -s "$left/pending" ] && echo yes); seen=$(there "$R/q")
  share_down && share_up; again=$?
  n=$("$FK" sweep)
  check '[[ "$left" == "$S/q/.filekey-scratch-"* ]] && [ "$partial" = yes ] && [ "$seen" = "${left##*/}|y.bin.filekey|" ] && [ $again = 0 ]' \
    "a force-quit unlock there leaves part of the file in a hidden temp folder of FileKey's own, recorded in the ledger"
  check '[ "$n" = "removed=1" ] && [ "$(there "$R/q")" = "y.bin.filekey|" ] && clean "$R/q"' \
    "...which the next launch's sweep removes, also once the share was disconnected and connected again ($n)"
  # Such a folder replaced on the server by a link to one of someone's own, which the Mac takes for an ordinary folder.
  left=$("$FK" scratch-leave "$S/q"); swapped="$R/q/${left##*/}"; share_down
  mkdir -p "$D/root/theirs/sub" && printf keep > "$D/root/theirs/a.txt" && printf keep > "$D/root/theirs/sub/b.txt"
  rm -rf "$swapped" && ln -s "$D/root/theirs" "$swapped"; share_up
  seen=$(ls "$left" | tr '\n' '|'); n=$("$FK" sweep)
  check '[ "$seen" = "a.txt|sub|" ] && [ "$n" = "removed=0 refused=1" ] && [ "$(cat "$D/root/theirs/a.txt" "$D/root/theirs/sub/b.txt")" = keepkeep ]' \
    "...while a link made on the server in such a folder's place, which looks like an ordinary folder from the Mac, costs nothing where it leads ($n)"
  rm -f "$swapped"
  share_down
else
  fail "couldn't serve or mount a WebDAV share (httpd, mount_webdav)"
fi
kill "$DPID" 2> /dev/null; wait "$DPID" 2> /dev/null; DPID=""

echo "== a folder's listing, read no further than its names"
# Guard Malloc puts each piece of memory right before some that can't be read, so reading past what a listing gave ends in
# a crash. Here for the folder being locked, and for the temp folder a stopped unlock takes away again.
mkdir -p "$W/gm/Many" "$W/gm/u" && for i in $(seq 1 60); do echo "$i" > "$W/gm/Many/file-$i.txt"; done
f=$(DYLD_INSERT_LIBRARIES=/usr/lib/libgmalloc.dylib "$FK" lock "$ALICE" "$W/gm/Many" 2> "$W/gm/lock.txt"); rc=$?
mv "$f" "$W/gm/u/" 2> /dev/null
err=$(DYLD_INSERT_LIBRARIES=/usr/lib/libgmalloc.dylib FK_CANCEL_AT=publish "$FK" unlock "$ALICE" "$W/gm/u/Many.zip.filekey" 2>&1)
check '[ $rc = 0 ] && grep -q GuardMalloc "$W/gm/lock.txt" && [ "$f" = "$W/gm/Many.zip.filekey" ] && grep -q GuardMalloc <<< "$err" && [ "$(swcode <<< "$err")" = cancelled ] && [ "$(names "$W/gm/u")" = "Many.zip.filekey|" ] && clean "$W/gm" "$W/gm/u"' \
  "listing a folder of 60 files reads no further than its names, to lock it and to take a temp folder away (under Guard Malloc)"

echo "== classification (same routing as the web drop zone)"
mkdir -p "$W/cls"
printf 'FKSP\001\001\000\000rest-of-a-vault-package' > "$W/cls/vault.filekey"
head -c 300 /dev/urandom > "$W/cls/old.filekey"
head -c 300 /dev/urandom > "$W/cls/photo.jpg"
check '[ "$("$FK" classify "$W/cls/vault.filekey")" = vaultPackage ]' "FKSP .filekey -> Vault package"
check '[ "$("$FK" classify "$W/cls/old.filekey")" = legacyV1 ]' ".filekey without magic -> original FileKey (v1)"
check '[ "$("$FK" classify "$W/cls/photo.jpg")" = plain ]' "anything else -> plain"
printf 'FKEY\001\002' > "$W/cls/cut.filekey" && printf 'FKEY\001\002' > "$W/cls/cut.txt"
check '[ "$("$FK" classify "$W/cls/cut.filekey")" = "unsupported(code: \"header_length\")" ] && [ "$("$FK" classify "$W/cls/cut.txt")" = plain ]' \
  "a .filekey with FKEY's magic but cut short -> damaged (unsupported), not an original FileKey file; named otherwise -> plain"
: > "$W/cls/empty.filekey" && printf FKE > "$W/cls/fke.filekey" && printf abc > "$W/cls/abc.filekey"
check '[ "$("$FK" classify "$W/cls/empty.filekey")" = "unsupported(code: \"header_length\")" ] && [ "$("$FK" classify "$W/cls/fke.filekey")" = "unsupported(code: \"header_length\")" ] && [ "$("$FK" classify "$W/cls/abc.filekey")" = legacyV1 ]' \
  "...and so is an empty .filekey, or one cut short inside the magic (FKE); three other bytes -> original FileKey (v1)"
e1=$("$FK" lock "$ALICE" "$W/cls/old.filekey" 2>&1); e2=$("$FK" lock "$ALICE" "$W/cls/empty.filekey" 2>&1); e3=$("$FK" lock "$ALICE" "$W/cls/vault.filekey" 2>&1)
check '[ "$(swcode <<< "$e1")" = legacy_v1 ] && [ "$(swcode <<< "$e2")" = already_locked ] && [ "$(swcode <<< "$e3")" = vault_package ] && [ "$(ls -A "$W/cls" | grep -c "\.filekey\.filekey$")" = 0 ] && clean "$W/cls"' \
  "locking them is refused: an original FileKey file says so (legacy_v1), a Vault package too (vault_package), and an empty .filekey is already locked; nothing written"

echo "== recovery codes: the same codes from both cores, each reads the other's, and both refuse the same broken ones"
same=0; cross=0
for i in $(seq 1 20); do
  m=$(openssl rand -hex 32)
  s=$("$FK" recovery-encode "$m"); t=$(TS recovery-encode "$m")
  sb=$(jget "$s" bip39); sm=$(jget "$s" bech32m); tb=$(jget "$t" bip39); tm=$(jget "$t" bech32m)
  if [ -n "$sb" ] && [ "$sb" = "$tb" ] && [ -n "$sm" ] && [ "$sm" = "$tm" ]; then same=$((same + 1)); fi
  if [ "$(jget "$("$FK" recovery-decode "$tb")" master_prk)" = "$m" ] && [ "$(jget "$("$FK" recovery-decode "$tm")" master_prk)" = "$m" ] \
    && [ "$(jget "$(TS recovery-decode "$sb")" master_prk)" = "$m" ] && [ "$(jget "$(TS recovery-decode "$sm")" master_prk)" = "$m" ]; then
    cross=$((cross + 1))
  fi
done
check '[ "$same" = 20 ]' "20 random keys: the same 24 words and the same fkeyrec1… code from both cores"
check '[ "$cross" = 20 ]' "...and each core reads the other's codes, both forms, back to the key"
vec() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["identity"]["sender"][sys.argv[2]])' "$REF/test/vectors.json" "$1"; }
V_M=$(vec master_prk); V_WORDS=$(vec recovery_bip39); V_CODE=$(vec recovery_bech32m)
TAG=$(printf 'filekey.app' | shasum -a 256 | cut -c1-8)
OTHER=$(printf 'example.com' | shasum -a 256 | cut -c1-8)
# rok <label> <code>: both cores read it as the vectors' key. rbad <label> <code> <error code>: both refuse it so.
rok() {
  local sw ts
  sw=$(jget "$("$FK" recovery-decode "$2" 2> /dev/null)" master_prk)
  ts=$(jget "$(TS recovery-decode "$2")" master_prk)
  check '[ "$sw" = "$V_M" ] && [ "$ts" = "$V_M" ]' "$1: both read it"
}
rbad() {
  local sw ts want="$3" # check's eval sees its own $1..$3, so the expected code goes in a named local
  sw=$("$FK" recovery-decode "$2" 2>&1 | swcode)
  ts=$(jget "$(TS recovery-decode "$2")" error)
  check '[ "$sw" = "$want" ] && [ "$ts" = "$want" ]' "$1 -> $want (Swift: ${sw:-none}, TS: ${ts:-none})"
}
words() { python3 -c 'import sys; w = sys.argv[1].split(); exec(sys.argv[2]); print(" ".join(w))' "$V_WORDS" "$1"; }
rok "the vectors' 24 words" "$V_WORDS"
rok "the vectors' fkeyrec1… code" "$V_CODE"
check '[ "$(jget "$("$FK" recovery-decode "$V_CODE")" namespace)" = filekey.app ] && [ "$(jget "$(TS recovery-decode "$V_CODE")" namespace)" = filekey.app ]' \
  "...which names filekey.app in both"
rok "the 24 words with extra spaces and line breaks" "$(words 'pass' | sed 's/ /  \n /g')"
rok "the fkeyrec1… code in capitals" "$(tr '[:lower:]' '[:upper:]' <<< "$V_CODE")"
# Whitespace is JavaScript's on both sides: a byte order mark is whitespace there and U+0085 isn't, the other
# way round from Swift's own. And /^fkeyrec1/i takes only A to Z as capitals.
BOM=$(printf '\357\273\277'); NEL=$(printf '\302\205')
rok "the fkeyrec1… code after a byte order mark" "$BOM$V_CODE"
rok "the 24 words after a byte order mark, with another between two of them" "$BOM$(words 'pass' | sed "s/ /$BOM/5")"
rbad "the 24 words with U+0085 between them (one word to JavaScript)" "$(words 'pass' | sed "s/ /$NEL/g")" unknown_recovery_format
rbad "the code in capitals with a Kelvin sign for its K" "F$(printf '\342\204\252')$(tr '[:lower:]' '[:upper:]' <<< "${V_CODE:2}")" unknown_recovery_format
rbad "23 words" "$(words 'w = w[:23]')" bip39_word_count
rbad "25 words" "$(words 'w.append("abandon")')" bip39_word_count
rbad "12 words" "$(words 'w = w[:12]')" bip39_word_count
rbad "11 words" "$(words 'w = w[:11]')" unknown_recovery_format
rbad "nothing" "" unknown_recovery_format
rbad "a word that isn't in the list" "$(words 'w[4] = "abandn"')" bip39_invalid
rbad "the first two words swapped (the checksum catches it)" "$(words 'w[0], w[1] = w[1], w[0]')" bip39_invalid
rbad "a word in capitals (both read the list exactly)" "$(words 'w[0] = w[0].capitalize()')" bip39_invalid
rbad "the fkeyrec1… code in mixed case" "$(python3 -c 'import sys; s = sys.argv[1]; print(s[:10] + s[10].upper() + s[11:])' "$V_CODE")" bech32m_decode
rbad "one character of the fkeyrec1… code changed" "$(python3 -c 'import sys; s = sys.argv[1]; print(s[:20] + ("q" if s[20] != "q" else "p") + s[21:])' "$V_CODE")" bech32m_decode
rbad "a Bech32 checksum, not Bech32m" "$("$FK" bech32-raw fkeyrec "01$TAG$V_M" 1)" bech32m_decode
rbad "a prefix that only starts with fkeyrec1" "$("$FK" bech32-raw fkeyrec1x "01$TAG$V_M" m)" wrong_hrp
rbad "a key one byte short" "$("$FK" bech32-raw fkeyrec "01$TAG${V_M:0:62}" m)" payload_length
rbad "recovery code version 2" "$("$FK" bech32-raw fkeyrec "02$TAG$V_M" m)" rec_version
rbad "a code for another site" "$("$FK" bech32-raw fkeyrec "01$OTHER$V_M" m)" wrong_namespace
rbad "padding bits that aren't zero" "$("$FK" bech32-raw fkeyrec "01$TAG$V_M" m 0 1)" bech32m_decode
rbad "too much padding" "$("$FK" bech32-raw fkeyrec "01$TAG$V_M" m 2)" bech32m_decode
rbad "a code longer than 1023 characters" "$("$FK" bech32-raw fkeyrec "$(head -c 700 /dev/zero | xxd -p | tr -d '\n')" m)" bech32m_decode

echo "== the app's recovery code window: how it reads what's typed, and its check against a file (Swift only)"
# The window reads the text as it's typed, so it also has states for a code on its way, and it reads more
# loosely than the decoder above (any case, numbers and commas between the words), since people paste what
# they wrote down. A whole code gives the passkey code it belongs to.
RJ=$("$FK" recovery-of "$ALICE")
RW=$(jget "$RJ" bip39); RC=$(jget "$RJ" bech32m); RD=$(jget "$RJ" display)
RM=$(jget "$("$FK" recovery-decode "$RC")" master_prk)
# entry <label> <text> <state> [passkey code]
entry() {
  local out state disp want="$3" wantd="${4:-None}"
  out=$(printf '%s' "$2" | "$FK" recovery-entry)
  state=$(jget "$out" state); disp=$(jget "$out" display)
  check '[ "$state" = "$want" ] && [ "$disp" = "$wantd" ]' "$1 -> $want${4:+ ($4)}"
}
# The 24 words, changed by a Python statement on w, joined by $2 (a space unless given).
aw() { python3 -c 'import sys; w = sys.argv[1].split(); exec(sys.argv[2]); print(sys.argv[3].join(w), end="")' "$RW" "$1" "${2- }"; }
entry "nothing" "" empty
entry "spaces and a line break" $'   \n ' empty
entry "one word" "$(aw 'w = w[:1]')" words-1
entry "the first word, typed partly" "$(aw 'w = [w[0][:2]]')" words-0
entry "3 words and a space" "$(aw 'w = w[:3]') " words-3
entry "23 words" "$(aw 'w = w[:23]')" words-23
entry "24 words" "$RW" valid "$RD"
entry "24 words in capitals" "$(tr '[:lower:]' '[:upper:]' <<< "$RW")" valid "$RD"
entry "24 words numbered, one per line" "$(aw 'w = [f"{i + 1}. {x}" for i, x in enumerate(w)]' $'\n')" valid "$RD"
entry "24 words with commas" "$(aw 'pass' ', ')" valid "$RD"
entry "24 words, the last typed partly" "$(aw 'w[23] = w[23][:2]')" words-23
entry "word 5 not in the list" "$(aw 'w[4] = "zzzz"')" unknown-word-5
entry "the first two words swapped" "$(aw 'w[0], w[1] = w[1], w[0]')" checksum
entry "25 words" "$(aw 'w.append("abandon")')" too-many-25
entry "the fkeyrec1… code" "$RC" valid "$RD"
entry "the code in capitals" "$(tr '[:lower:]' '[:upper:]' <<< "$RC")" valid "$RD"
entry "the code split over lines" "${RC:0:30}"$'\n'"${RC:30:30}"$'\n'"${RC:60}" valid "$RD"
entry "the code, typed partly" "${RC:0:20}" code-length-20
entry "one character of the code changed" "$(python3 -c 'import sys; s = sys.argv[1]; print(s[:20] + ("q" if s[20] != "q" else "p") + s[21:], end="")' "$RC")" code-invalid
entry "a code for another site" "$("$FK" bech32-raw fkeyrec "01$OTHER$RM" m)" wrong-site
entry "a code from a newer FileKey (version 2)" "$("$FK" bech32-raw fkeyrec "02$TAG$RM" m)" newer-version
# Letters and digits in their full-width forms, as some keyboards type them.
fullwidth() { PYTHONIOENCODING=utf-8 python3 -c 'import sys; print("".join(chr(ord(c) + 0xFEE0) if c.isascii() and c.isalnum() else c for c in sys.argv[1]), end="")' "$1"; }
entry "24 words in full-width letters" "$(fullwidth "$RW")" valid "$RD"
entry "the code in full-width letters and digits" "$(fullwidth "$RC")" valid "$RD"
entry "the code after a byte order mark" "$BOM$RC" valid "$RD"
entry "the code with a zero-width space in it" "${RC:0:30}$(printf '\342\200\213')${RC:30}" valid "$RD"
# "act" is a word, and the start of "action", "actor" and others: if the 24 words don't fit together while it's
# still being typed, it may just not be done yet.
AB23=$(python3 -c 'print(" ".join(["abandon"] * 23), end="")')
entry "23 words, then \"act\" (which starts longer words) still being typed, not fitting" "$AB23 act" checksum-typing
entry "...and with a space after it, so it's done" "$AB23 act " checksum
mkdir -p "$W/trial" && printf 'trial\n' > "$W/trial/t.txt"
TF=$("$FK" lock "$ALICE" "$W/trial/t.txt") && rm "$W/trial/t.txt"
BC=$(jget "$("$FK" recovery-of "$BOB")" bip39)
check '[ "$("$FK" recovery-trial "$RW" "$TF")" = opens ] && [ "$("$FK" recovery-trial "$RC" "$TF")" = opens ] && [ "$("$FK" recovery-trial "$BC" "$TF" 2>&1 | swcode)" = auth_failed ] && only "$W/trial" "$(basename "$TF")" && clean "$W/trial"' \
  "the check against a file before Decrypt: the right code opens it (either form), another key's code doesn't (auth_failed), and nothing is written"
check '[ "$("$FK" recovery-trial "$BC" "$W/ts/ts-shared.bin.shared.filekey")" = opens ] && [ "$("$FK" recovery-trial "$RW" "$W/ts/ts-shared.bin.shared.filekey" 2>&1 | swcode)" != "" ]' \
  "...a file shared with someone (suite 0x01): their recovery code opens it, the sender's doesn't"
# The check reads only the start of a file, so damage further in shows only when Decrypt reads it all.
trial_damaged() { # trial_damaged <folder> <python edit>
  mkdir -p "$1" && cp "$W/ts/ts-self-200000.bin.filekey" "$1/x.filekey" && patch "$1/x.filekey" "$2"
  [ "$("$FK" recovery-trial "$RW" "$1/x.filekey")" = opens ] && [ "$("$FK" unlock "$ALICE" "$1/x.filekey" 2>&1 | swcode)" = auth_failed ] && only "$1" x.filekey && clean "$1"
}
check 'trial_damaged "$W/trial-flip" "b[100000] ^= 1" && trial_damaged "$W/trial-cut" "del b[-100:]"' \
  "...a file damaged past its start (a byte changed, or the end cut off) passes the check, so Decrypt comes on; the unlock then fails (auth_failed) and writes nothing"

echo "== recovery files (Set Up a Backup Key…): Alice's code, encrypted for Bob's backup key"
mkdir -p "$W/bk"
RF="$W/bk/FileKey recovery code.txt.filekey"
"$FK" recovery-file-make "$ALICE" "$BOB" "$RF" > /dev/null
A_WORDS=$(jget "$("$FK" recovery-of "$ALICE")" bip39)
A_CODE=$(jget "$("$FK" recovery-of "$ALICE")" bech32m)
A_SHOWN=$(jget "$("$FK" recovery-of "$ALICE")" display)
A_MASTER=$(jget "$("$FK" recovery-decode "$A_CODE")" master_prk)
RF_TS=$(TS open "$BOB" "$RF" "$W/bk-text.txt")
check '[ "$(jget "$RF_TS" name)" = "FileKey recovery code.txt" ] && [ "$(jget "$RF_TS" suite)" = 2 ] && grep -qxF "$A_WORDS" "$W/bk-text.txt" && [ "$(grep -cxF "$A_WORDS" "$W/bk-text.txt")" = 1 ]' \
  "a Swift-made recovery file opens in TS (filekey.app) with the backup key as ordinary suite 0x02 text, with Alice's 24 words on one line of their own"
check 'python3 -c "import json,sys; e=dict(json.loads(sys.argv[1])[\"extras\"]); sys.exit(0 if bytes.fromhex(e[\"filekey.recovery-code\"]).decode() == sys.argv[2] else 1)" "$RF_TS" "$A_CODE"' \
  "...its filekey.recovery-code extra, as TS reads it, is Alice's fkeyrec1 code"
check '[ "$(jget "$(TS recovery-decode "$(grep -xF "$A_WORDS" "$W/bk-text.txt")")" master_prk)" = "$A_MASTER" ] && [ -n "$A_MASTER" ]' \
  "...and the words from its text work in filekey.app's offline recovery tool (TS decodes them to Alice's master_prk)"
check '[ "$(TS open "$ALICE" "$RF" | python3 -c "import json,sys; print(json.load(sys.stdin).get(\"error\",\"\"))")" = auth_failed ]' \
  "...the main passkey (Alice) can't open it: only the backup key can"
RF_SW=$("$FK" recovery-file-read "$BOB" "$RF")
check '[ "$(jget "$RF_SW" recovery)" = True ] && [ "$(jget "$RF_SW" display)" = "$A_SHOWN" ] && only "$W/bk" "FileKey recovery code.txt.filekey" && clean "$W/bk"' \
  "decrypting it as the app does gives Alice's code (by its passkey code) and writes nothing"
check '[ "$("$FK" unlock "$BOB" "$RF" 2>&1 | swcode)" = recovery_file ] && only "$W/bk" "FileKey recovery code.txt.filekey" && clean "$W/bk"' \
  "...a plain unlock refuses it (recovery_file) rather than save its words, and writes nothing"
mkdir -p "$W/bk-ts"
TS wrap "$BOB" "$BOB" "$W/bk-text.txt" "FileKey recovery code.txt" text/plain "filekey.recovery-code=$A_CODE" "$W/bk-ts/ts-made.filekey"
RF_TSMADE=$("$FK" recovery-file-read "$BOB" "$W/bk-ts/ts-made.filekey")
check '[ "$(jget "$RF_TSMADE" recovery)" = True ] && [ "$(jget "$RF_TSMADE" display)" = "$A_SHOWN" ] && only "$W/bk-ts" ts-made.filekey' \
  "a TS-made recovery file (suite 0x02 for Bob, the same extra and text) is recognized by Swift, with Alice's code"
mkdir -p "$W/bk-shared"
TS wrap "$EVE" "$BOB" "$W/bk-text.txt" "FileKey recovery code.txt" text/plain "filekey.recovery-code=$A_CODE" "$W/bk-shared/from-eve.filekey"
RF_SHARED=$("$FK" recovery-file-read "$BOB" "$W/bk-shared/from-eve.filekey")
check '[ "$(jget "$RF_SHARED" recovery)" = False ] && [ "$(jget "$RF_SHARED" suite)" = 1 ] && [ -f "$W/bk-shared/FileKey recovery code.txt" ]' \
  "a file shared with Bob (suite 0x01, from Eve) with the same extra and text isn't taken for a recovery file: it decrypts as an ordinary file"
mkdir -p "$W/bk-bad"
printf 'FileKey recovery code\nno words here\n' > "$W/bk-bad-text.txt"
TS wrap "$BOB" "$BOB" "$W/bk-bad-text.txt" "FileKey recovery code.txt" text/plain "filekey.recovery-code=$A_CODE" "$W/bk-bad/bad.filekey"
check '[ "$("$FK" recovery-file-read "$BOB" "$W/bk-bad/bad.filekey" 2>&1 | swcode)" = recovery_damaged ] && only "$W/bk-bad" bad.filekey && clean "$W/bk-bad"' \
  "a TS-made one whose text lacks the words line is refused as damaged (recovery_damaged), and nothing is written"

echo
if [ "$FAILS" = 0 ]; then echo "interop: ALL PASS"; else echo "interop: $FAILS FAILURE(S)"; exit 1; fi
