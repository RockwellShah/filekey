#!/usr/bin/env python3
"""Checks that files go between FileKey's apps and filekey.app: each encrypts some on its own system, and the others open them on theirs.

  tests/exchange.py lock FOLDER TOOL...   makes files and folders, encrypts them with TOOL, and leaves the encrypted ones in FOLDER
  tests/exchange.py open FOLDER TOOL...   decrypts all of FOLDER's with TOOL, and compares what comes out with what went in

TOOL is a command line on one app's own code: the Mac app's (mac/Sources/CLI), this one's (core/examples/fk.rs), or filekey.app's
(tests/web-fk.ts). There's nothing secret in it: the keys are made up.
"""
import hashlib, json, os, shutil, stat, subprocess, sys, tempfile, unicodedata, zipfile
from pathlib import Path, PurePosixPath

ALICE, BOB = "11" * 32, "22" * 32
WINDOWS = os.name == "nt"


def content(size):
    return (hashlib.sha256(str(size).encode()).digest() * (size // 32 + 1))[:size]


def write(path, data=b"hello", mode=0o644, time=1_700_000_001):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    path.chmod(mode)
    os.utime(path, (time, time))


def make(home, of_web):
    """What's encrypted: everything in `home`, one by one."""
    for size in 0, 1, 65535, 65536, 65537, 5_000_003:
        write(home / f"{size} bytes.bin", content(size))
    write(home / "Résumé 2026 📄 100% & more.pdf")
    write(home / ".hidden")
    folder = home / "Photos of mine.2026"
    write(folder / "one.txt")
    write(folder / "empty.txt", b"")
    write(folder / ".hidden")
    write(folder / "run.sh", b"#!/bin/sh\n", 0o755, 1_600_000_001)
    write(folder / "Übung" / "größer 📄.bin", content(200_000))
    write(folder / "a" / "b" / "c" / "d" / "deep.txt")
    (folder / "nothing in it" / "here either").mkdir(parents=True)
    for n in range(300):
        write(folder / "many" / f"{n}.txt", str(n).encode())
    (home / "Empty folder").mkdir()
    if not WINDOWS and not of_web:
        write(home / "With links" / "folder" / "file.txt")
        for link, target in ("to a file", "folder/file.txt"), ("to a folder", "folder"), ("to nothing", "missing"):
            (home / "With links" / link).symlink_to(target)
    if not WINDOWS:
        for name in "what?.txt", "CON.txt", "ends with a dot.", "a\\b", "plain.txt":
            write(home / "Not for Windows" / name)


def composed(name):
    return unicodedata.normalize("NFC", name)


def describe(path):
    """All that's in a folder, or the file itself: what each is, a hash of what's in it, whether it can be run, and when it's from."""
    def item(path):
        info = path.lstat()
        if stat.S_ISLNK(info.st_mode):
            return ["link", os.readlink(path), False, 0]
        if path.is_dir():
            return ["folder", "", False, 0]
        return ["file", hashlib.sha256(path.read_bytes()).hexdigest(), bool(info.st_mode & 0o100), int(info.st_mtime)]
    if not path.is_dir():
        return {"": item(path)[:2]}
    return {composed(inside.relative_to(path).as_posix()): item(inside) for inside in path.rglob("*")}


def describe_zip(path, name):
    """The same of a folder that came out as its zip. A folder that has something in it needs no entry of its own."""
    all = {}
    with zipfile.ZipFile(path) as archive:
        for entry in archive.infolist():
            its_name = entry.orig_filename  # On Windows, `filename` has a slash for every backslash.
            inside = composed(its_name).removeprefix(f"{name}/")
            assert inside != its_name, f"{its_name} isn't in {name}"
            for parent in PurePosixPath(inside.rstrip("/")).parents:
                all.setdefault(str(parent), ["folder", "", False, 0])
            mode, data = entry.external_attr >> 16, archive.read(entry)
            if entry.is_dir():
                all[inside.rstrip("/")] = ["folder", "", False, 0]
            elif stat.S_ISLNK(mode):
                all[inside] = ["link", data.decode(), False, 0]
            else:
                all[inside] = ["file", hashlib.sha256(data).hexdigest(), bool(mode & 0o100), 0]
    return {inside: item for inside, item in all.items() if inside not in ("", ".")}


def run(tool, *arguments):
    """What the tool answers, or `None` when it has no such command."""
    done = subprocess.run([*tool, *map(str, arguments)], capture_output=True, encoding="utf-8")
    if done.returncode == 2:
        return None
    assert done.returncode == 0, f"{arguments[0]} {arguments[-1]}: {done.stderr.strip() or done.returncode}"
    return done.stdout.strip()


def lock(folder, tool):
    folder.mkdir(parents=True)
    of_web = "web-fk.ts" in tool[-1]
    with tempfile.TemporaryDirectory() as home:
        home = Path(home).resolve()
        make(home, of_web)
        things = []
        for n, path in enumerate(sorted(home.iterdir())):
            made = Path(run(tool, "lock", ALICE, path))
            assert composed(made.name) == path.name + (".zip" if path.is_dir() else "") + ".filekey", made
            things.append({"name": path.name, "is_folder": path.is_dir(), "items": describe(path)})
            shutil.move(made, folder / f"{n}.filekey")
        has_file = run(tool, "recovery-file-make", ALICE, BOB, folder / "recovery.filekey") is not None
    codes = json.loads(run(tool, "recovery-of", ALICE))
    # The web's zips have neither times nor permissions, and a folder comes out of them as a zip. Windows has no such permission.
    told = {"things": things, "codes": codes, "recovery_file": has_file, "from_web": of_web, "from_windows": WINDOWS}
    (folder / "what.json").write_text(json.dumps(told, indent=1), encoding="utf-8")
    print(f"encrypted {len(things)} things in {folder}")


def check(folder, tool, told, n, thing):
    name, was = thing["name"], thing["items"]
    with tempfile.TemporaryDirectory() as home:
        file = Path(home).resolve() / "it.filekey"
        shutil.copy(folder / f"{n}.filekey", file)
        said = json.loads(run(tool, "unlock", ALICE, file))
        output = Path(said["output"])
        assert composed(said["name"]) == name + (".zip" if thing["is_folder"] else ""), said
        assert said["suite"] == 2, said
        if not thing["is_folder"]:
            # An app never makes a hidden file.
            assert composed(output.name) in (name, name.replace(".", "_", 1) if name[0] == "." else name) and describe(output) == was, said
            return
        # Windows can't have such names, and FileKey can't make links there.
        no_folder = told["from_web"] or "web-fk.ts" in tool[-1] or WINDOWS and name in ("With links", "Not for Windows")
        assert said["folder"] is not no_folder, said
        assert composed(output.name) == name + (".zip" if no_folder else ""), said
        now = describe_zip(output, name) if no_folder else describe(output)
        assert now.keys() == was.keys(), sorted(now.keys() ^ was.keys())
        for inside, (kind, what, runs, time) in was.items():
            is_now = now[inside]
            assert is_now[:2] == [kind, what], (inside, is_now)
            assert is_now[2] == runs or WINDOWS or told["from_web"] or told["from_windows"], (inside, "can it be run?")
            assert kind != "file" or no_folder or abs(is_now[3] - time) <= 2, (inside, is_now[3], time)


def open_all(folder, tool):
    told = json.loads((folder / "what.json").read_text(encoding="utf-8"))
    failed = 0
    def attempt(what, check):
        nonlocal failed
        try:
            check()
            print(f"PASS {what}")
        except Exception as e:
            print(f"FAIL {what}: {type(e).__name__}: {e}")
            failed += 1
    for n, thing in enumerate(told["things"]):
        attempt(thing["name"], lambda: check(folder, tool, told, n, thing))
    def codes():
        mine = json.loads(run(tool, "recovery-of", ALICE))
        assert mine == told["codes"], mine
    attempt("the recovery codes are the same", codes)
    def recovery_file():
        with tempfile.TemporaryDirectory() as home:
            said = run(tool, "recovery-file-read", BOB, shutil.copy(folder / "recovery.filekey", home))
        words = hashlib.sha256(told["codes"]["bip39"].encode()).hexdigest()
        assert said is None or json.loads(said).items() >= {"recovery": True, "display": told["codes"]["display"], "words_sha256": words}.items(), said
    if told["recovery_file"]:
        attempt("the recovery file", recovery_file)
    return failed


if __name__ == "__main__":
    for stream in sys.stdout, sys.stderr:
        stream.reconfigure(encoding="utf-8", errors="backslashreplace")
    if len(sys.argv) < 4 or sys.argv[1] not in ("lock", "open"):
        sys.exit(__doc__)
    what, folder, tool = sys.argv[1], Path(sys.argv[2]).resolve(), sys.argv[3:]
    sys.exit(lock(folder, tool) if what == "lock" else open_all(folder, tool))
