# Resource forks made by hand, for Tests/interop.sh: writes a resource fork onto a file, laid out as the Resource
# Manager lays one out (a 16-byte header, 240 bytes left for the system and the app, the resources' data, then the
# map), each resource a few bytes of its own.
#   python3 -I forkcraft.py <file> TYPE:ID[,TYPE:ID...]   a fork with those resources (TYPE: 4 characters)
#   python3 -I forkcraft.py <file> empty                  a fork with no resources in it (286 bytes, as Finder leaves one)
#   python3 -I forkcraft.py <file> junk                   bytes that aren't laid out as a fork at all
#   python3 -I forkcraft.py --in-place <file> ...         written as an extended attribute instead (setxattr), which on
#                                                         exFAT and FAT rewrites the "._" file where it is, leaving the
#                                                         folder as it was (written as a fork, it's made anew)
# On a disk that keeps no forks itself (exFAT, FAT), macOS keeps it in the file's "._" file.
import ctypes
import struct
import sys


def fork(resources):
    data = b""
    types = {}
    for i, (code, rid) in enumerate(resources):
        body = b"resource %d" % i
        types.setdefault(code, []).append((rid, len(data)))
        data += struct.pack(">I", len(body)) + body
    # The type list: how many types, less one, then each type's code, how many resources of it, less one, and where
    # its list of references starts (from the start of the type list). The references follow.
    type_list = struct.pack(">H", (len(types) - 1) & 0xFFFF)
    refs = b""
    first_ref = 2 + 8 * len(types)
    for code, items in types.items():
        type_list += code + struct.pack(">HH", len(items) - 1, first_ref + len(refs))
        for rid, at in items:
            refs += struct.pack(">hhB", rid, -1, 0) + at.to_bytes(3, "big") + b"\0\0\0\0"
    # The map: 16 bytes for a copy of the header, 4 + 2 for the Resource Manager's own use, the fork's attributes,
    # where the type list and the name list start (from the start of the map), then the type list and references.
    head = 28
    the_map = b"\0" * 22 + b"\0\0" + struct.pack(">HH", head, head + len(type_list) + len(refs)) + type_list + refs
    data_at = 256
    header = struct.pack(">IIII", data_at, data_at + len(data), len(data), len(the_map))
    return header + b"\0" * (data_at - 16) + data + the_map


def main():
    in_place = sys.argv[1] == "--in-place"
    path, spec = sys.argv[1 + in_place], sys.argv[2 + in_place]
    if spec == "junk":
        body = b"not a resource fork, just bytes an old app kept here" * 4
    elif spec == "empty":
        body = fork([])
    else:
        resources = []
        for part in spec.split(","):
            code, rid = part.split(":")
            code = code.encode("mac_roman")
            assert len(code) == 4, f"a type is 4 characters: {code!r}"
            resources.append((code, int(rid)))
        body = fork(resources)
    if in_place:
        libc = ctypes.CDLL(None, use_errno=True)
        libc.setxattr.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int]
        if libc.setxattr(path.encode(), b"com.apple.ResourceFork", body, len(body), 0, 0) != 0:
            sys.exit("setxattr failed: errno %d" % ctypes.get_errno())
        return
    with open(path + "/..namedfork/rsrc", "wb") as f:
        f.write(body)


if __name__ == "__main__":
    main()
