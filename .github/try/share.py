import os, sys, time
os.chdir(sys.argv[1])
def read(name):
    try:
        with open(name, "rb") as f: return f.read()
    except OSError as e: return f"{e.strerror} ({e.errno})"
def make(name):
    fd = os.open(name, os.O_CREAT | os.O_EXCL | os.O_RDWR, 0o600); os.write(fd, b"a"); os.fsync(fd); os.close(fd)
for i in range(3):
    make(f"s{i}"); os.link(f"s{i}", f"t{i}")
    print("two names:", read(f"t{i}"), "| the first one:", read(f"s{i}"), end=" ")
    time.sleep(1.5); print("| 1.5 seconds later:", read(f"t{i}"))
bad = 0
for i in range(200):
    make(f"u{i}"); os.link(f"u{i}", f"v{i}"); os.remove(f"u{i}")
    bad += read(f"v{i}") != b"a"
print("the first one removed at once, times it couldn't be read, of 200:", bad)
bad = 0
for i in range(200):
    make(f"w{i}"); os.rename(f"w{i}", f"x{i}")
    bad += read(f"x{i}") != b"a"
print("renamed, times it couldn't be read, of 200:", bad)
