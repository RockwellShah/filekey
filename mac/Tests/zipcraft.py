# Folder zips made by hand, for Tests/interop.sh: each case is a zip that a locked folder could hold, made right or
# broken in one particular way, and what unlocking it should give: "folder", or the reason fkcli gives when the zip
# comes back instead (its "zip_reason").
#   python3 -I zipcraft.py list               every case and what it should give, one per line
#   python3 -I zipcraft.py <case> <out.zip>   write that case's zip
#   python3 -I zipcraft.py tree <case>        what a case that gives "folder" unpacks to, as interop.sh's tree() lists it
import hashlib
import os
import struct
import sys
import zlib

def dos_date(y, m, d):
    return ((y - 1980) << 9) | (m << 5) | d


def dos_time(h, mi, s):
    return (h << 11) | (mi << 5) | (s // 2)


TIME = dos_time(3, 4, 6)
DATE = dos_date(2024, 1, 2)


def E(name, data=b"", **kw):
    """An entry: its name and data, plus whatever is to be wrong with it (see build)."""
    e = dict(name=name.encode() if isinstance(name, str) else name, data=data.encode() if isinstance(data, str) else data)
    e.update(kw)
    return e


def build(entries, comment=b"", zip64=False, zip64_bad=False, gap_after=None, reverse_cd=False, dup_cd=False, trailing_cd=b""):
    """A zip of `entries`. Per entry (E's keywords): mode, descriptor (sizes after the data) and desc_sig/desc_crc,
    flags, method, crc, usize, local_name, local_flags, host, date/time, zip64_short (the offset in a ZIP64 field
    of 4 bytes), zip64_sizes=(u, c) (both sizes in a ZIP64 field, all ones in their places)."""
    out = bytearray()
    records = []
    for i, e in enumerate(entries):
        name, data = e["name"], e["data"]
        folder = name.endswith(b"/")
        mode = e.get("mode", 0o040755 if folder else 0o100644)
        desc = e.get("descriptor", False)
        flags = e.get("flags", (0x800 if any(b >= 0x80 for b in name) else 0) | (0x8 if desc else 0))
        method = e.get("method", 0)
        crc = e.get("crc", zlib.crc32(data))
        csize, usize = len(data), e.get("usize", len(data))
        offset = len(out)
        lname = e.get("local_name", name)
        lcrc, lc, lu = (0, 0, 0) if desc else (crc, csize, usize)
        t, dt = e.get("time", TIME), e.get("date", DATE)
        out += struct.pack("<IHHHHHIIIHH", 0x04034B50, 20, e.get("local_flags", flags), method, t, dt, lcrc, lc, lu, len(lname), 0)
        out += lname + data
        if desc:
            out += (struct.pack("<I", 0x08074B50) if e.get("desc_sig", True) else b"") + struct.pack("<III", e.get("desc_crc", crc), csize, usize)
        if gap_after == i:
            out += b"junk"
        extra, off32, c32, u32 = b"", offset, csize, usize
        if e.get("zip64_short"):  # the offset moved to a ZIP64 field, but only 4 bytes of it
            extra, off32 = struct.pack("<HHI", 1, 4, offset), 0xFFFFFFFF
        if "zip64_sizes" in e:
            extra, u32, c32 = struct.pack("<HHQQ", 1, 16, *e["zip64_sizes"]), 0xFFFFFFFF, 0xFFFFFFFF
        records.append(struct.pack("<IHHHHHHIIIHHHHHII", 0x02014B50, (e.get("host", 3) << 8) | 30, 20, flags, method, t, dt, crc,
                                   c32, u32, len(name), len(extra), 0, 0, 0, (mode << 16) | (0x10 if folder else 0), off32) + name + extra)
    if reverse_cd:
        records.reverse()
    if dup_cd:  # a second entry reading the first one's bytes
        records.insert(1, records[0])
    cd_start = len(out)
    cd = b"".join(records) + trailing_cd
    out += cd
    n = len(records)
    if zip64:
        end64 = len(out)
        out += struct.pack("<IQHHIIQQQQ", 0x06064B50, 44, (3 << 8) | 45, 45, 0, 0, n, n + (1 if zip64_bad else 0), len(cd), cd_start)
        out += struct.pack("<IIQI", 0x07064B50, 0, end64, 1)
        out += struct.pack("<IHHHHIIH", 0x06054B50, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFFFFFF, 0xFFFFFFFF, len(comment)) + comment
    else:
        out += struct.pack("<IHHHHIIH", 0x06054B50, 0, 0, n, n, len(cd), cd_start, len(comment)) + comment
    return bytes(out)


LINK = 0o120755
TOP = [E("Top/"), E("Top/a.txt", "hi"), E("Top/sub/b.sh", "run", mode=0o100755), E("Top/empty/")]
CASES = {
    "ok": (TOP, {}, "folder"),
    "ok-zip64-end": (TOP, {"zip64": True}, "folder"),
    "ok-descriptors": ([E("Top/a.txt", "hi", descriptor=True), E("Top/b.txt", "yo", descriptor=True, desc_sig=False)], {}, "folder"),
    "ok-top-only": ([E("Top/")], {}, "folder"),
    "ok-implied": ([E("Top/x/y/z.txt", "deep")], {}, "folder"),
    "ok-control": ([E("Top/"), E("Top/a\x01b.txt", "c")], {}, "folder"),
    "ok-links": ([E("Top/"), E("Top/a.txt", "hi"), E("Top/in", "a.txt", mode=LINK), E("Top/out", "/etc/hosts", mode=LINK)], {}, "folder"),
    "ok-zip64-sizes": ([E("Top/"), E("Top/a.txt", "hi", zip64_sizes=(2, 2))], {}, "folder"),
    # A leap day is a day; the others aren't dates, and those items keep the time they're made at.
    "ok-dates": ([E("Top/"), E("Top/leap.txt", "x", date=dos_date(2024, 2, 29)), E("Top/feb31.txt", "x", date=dos_date(2024, 2, 31)),
                  E("Top/feb29.txt", "x", date=dos_date(2023, 2, 29)), E("Top/month13.txt", "x", date=dos_date(2024, 13, 1)),
                  E("Top/day0.txt", "x", date=dos_date(2024, 1, 0)), E("Top/hour24.txt", "x", time=dos_time(24, 0, 0))], {}, "folder"),
    # A file named like the "._" files exFAT and FAT disks keep extended attributes in: a file like any other here.
    "ok-sidecar": ([E("Top/"), E("Top/a.txt", "hi"), E("Top/._a.txt", "not really their attributes")], {}, "folder"),
    "dotdot": ([E("Top/"), E("Top/../evil.txt", "x")], {}, "unsafe_name"),
    "absolute": ([E("/Top/x.txt", "x")], {}, "unsafe_name"),
    # In your own files, a backslash or a bidi control is a name your Mac had; interop.sh runs these from someone else
    # too, where they're unsafe_name.
    "backslash": ([E("Top/"), E("Top/a\\b.txt", "x")], {}, "folder"),
    "nul": ([E("Top/"), E(b"Top/a\x00b.txt", "x")], {}, "unsafe_name"),
    "empty-part": ([E("Top/"), E("Top//x.txt", "x")], {}, "unsafe_name"),
    "bidi": ([E("Top/"), E("Top/invoice‮txt.exe", "x")], {}, "folder"),
    "unmarked-utf8": ([E("Top/"), E("Top/Café.txt", "x", flags=0)], {}, "unsafe_name"),
    "deep": ([E("Top/" + "d/" * 99 + "x.txt", "x")], {}, "unsafe_name"),
    "in-link": ([E("Top/"), E("Top/L", "/tmp", mode=LINK), E("Top/L/x.txt", "x")], {}, "unsafe_name"),
    "nul-link": ([E("Top/"), E("Top/L", "a\x00b", mode=LINK)], {}, "unsafe_name"),
    "long-part": ([E("Top/"), E("Top/" + "L" * 256, "x")], {}, "disk_name"),
    "dup": ([E("Top/"), E("Top/a.txt", "1"), E("Top/a.txt", "2")], {}, "same_name"),
    "case": ([E("Top/"), E("Top/A/x.txt", "1"), E("Top/a/y.txt", "2")], {}, "same_name"),
    "file-as-folder": ([E("Top/"), E("Top/a", "1"), E("Top/a/b.txt", "2")], {}, "same_name"),
    "two-tops": ([E("A/"), E("B/")], {}, "not_unpackable"),
    "loose": ([E("x.txt", "x")], {}, "not_unpackable"),
    "deflate": ([E("Top/"), E("Top/a.txt", "hi", method=8)], {}, "not_unpackable"),
    "encrypted": ([E("Top/"), E("Top/a.txt", "hi", flags=1)], {}, "not_unpackable"),
    "sizes": ([E("Top/"), E("Top/a.txt", "hi", usize=5)], {}, "not_unpackable"),
    "badcrc": ([E("Top/"), E("Top/a.txt", "hi"), E("Top/b.txt", "yo", crc=12345)], {}, "checksum"),
    "local-name": ([E("Top/"), E("Top/a.txt", "hi", local_name=b"Top/b.txt")], {}, "not_unpackable"),
    "local-flags": ([E("Top/"), E("Top/a.txt", "hi", local_flags=0x800)], {}, "not_unpackable"),
    "descriptor-crc": ([E("Top/"), E("Top/a.txt", "hi", descriptor=True, desc_crc=1)], {}, "not_unpackable"),
    "zip64-short": ([E("Top/"), E("Top/a.txt", "hi", zip64_short=True)], {}, "not_unpackable"),
    "zip64-sizes": ([E("Top/"), E("Top/a.txt", "hi", zip64_sizes=(2, 3))], {}, "not_unpackable"),
    "zip64-disagree": (TOP, {"zip64": True, "zip64_bad": True}, "not_unpackable"),
    "comment": (TOP, {"comment": b"PK\x05\x06 not the end"}, "not_unpackable"),
    "overlap": (TOP, {"dup_cd": True}, "not_unpackable"),
    "gap": (TOP, {"gap_after": 1}, "not_unpackable"),
    "order": (TOP, {"reverse_cd": True}, "not_unpackable"),
    "trailing-directory": (TOP, {"trailing_cd": b"\0" * 46}, "not_unpackable"),
    "device": ([E("Top/"), E("Top/dev", "", mode=0o020644)], {}, "not_unpackable"),
    "fifo": ([E("Top/"), E("Top/pipe", "", mode=0o010644)], {}, "not_unpackable"),
    "folder-with-data": ([E("Top/"), E("Top/d/", "x")], {}, "not_unpackable"),
    "long-link": ([E("Top/"), E("Top/L", "x" * 1025, mode=LINK)], {}, "not_unpackable"),
    "many": ([E("Top/")] + [E(f"Top/f{i}", "x") for i in range(20)], {}, "not_unpackable"),  # run with FK_MAX_ZIP_ENTRIES=10
    # Few entries, but each brings folders the zip doesn't list: 31 items, more than twice FK_MAX_ZIP_ENTRIES=10.
    "implied-many": ([E(f"Top/a{i}/b/c/d/e/f.txt", "x") for i in range(5)], {}, "not_unpackable"),
    "empty": ([], {}, "not_unpackable"),
    # 65,535 entries without ZIP64 records, the last name ending in bytes shaped like a ZIP64 locator, right where a
    # real one would be: the end record's own numbers say where the directory is.
    "fake-locator-65535": (lambda: [E("Top/")] + [E(f"Top/f{i}") for i in range(65533)] + [E(b"Top/x PK\x06\x07abcdefghijklmnop", "a")],
                           {}, "folder"),
}

def tree(entries):
    """What unpacking `entries` gives, one row per item below the top folder, the folders the names imply included,
    sorted: "<path> dir", "<path> link <target>", or "<path> file <x|-> <sha256>" (x: its owner can run it)."""
    rows = {}
    for e in entries:
        name = e["name"]
        parts = name.rstrip(b"/").split(b"/")[1:]
        for i in range(1, len(parts)):
            rows.setdefault(b"/".join(parts[:i]), "dir")
        if not parts:
            continue
        mode = e.get("mode", 0o040755 if name.endswith(b"/") else 0o100644)
        if name.endswith(b"/"):
            row = "dir"
        elif mode & 0o170000 == 0o120000:
            row = "link " + os.fsdecode(e["data"])
        else:
            row = f"file {'x' if mode & 0o100 else '-'} {hashlib.sha256(e['data']).hexdigest()}"
        rows[b"/".join(parts)] = row
    return "\n".join(sorted(f"{os.fsdecode(k)} {v}" for k, v in rows.items()))


if __name__ == "__main__":
    if sys.argv[1] == "list":
        for k, (_, _, want) in CASES.items():
            print(k, want)
    elif sys.argv[1] == "tree":
        entries = CASES[sys.argv[2]][0]
        print(tree(entries() if callable(entries) else entries))
    else:
        entries, options, _ = CASES[sys.argv[1]]
        open(sys.argv[2], "wb").write(build(entries() if callable(entries) else entries, **options))
