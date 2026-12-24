#!/usr/bin/env python3
"""Windows 11 in a virtual machine with a TPM, on GitHub's Linux machine. It installs itself, and then runs each .github/live/*.ps1 that
the branch has, also those that are pushed while it's up. .github/live/end stops it."""
import base64, http.server, io, json, os, pathlib, re, shutil, socket, subprocess, sys, threading, time

HERE = pathlib.Path(__file__).resolve().parent
REPO = HERE.parents[2]
AT = pathlib.Path("/tmp/vm")
SHARED = AT / "shared"
BRANCH = os.environ["GITHUB_REF_NAME"]
LIMIT = 100 * 60
WINDOWS = "https://go.microsoft.com/fwlink/?LinkId=2382600&clcid=0x409&culture=en-us&country=us"
started = time.time()


def say(*what):
    print(time.strftime("%H:%M:%S"), *what, flush=True)


def run(*command, **more):
    return subprocess.run([str(part) for part in command], check=True, **more)


class Shared(http.server.BaseHTTPRequestHandler):
    """What the virtual machine fetches, and what it says."""
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def answer(self, code, data=b"", kind="application/octet-stream"):
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data) if isinstance(data, bytes) else data.stat().st_size))
        self.end_headers()
        if isinstance(data, bytes):
            self.wfile.write(data)
        else:
            with data.open("rb") as file:
                shutil.copyfileobj(file, self.wfile, 1 << 20)

    def do_GET(self):
        path = (SHARED / self.path.lstrip("/")).resolve()
        if SHARED not in path.parents or not path.is_file():
            return self.answer(404)
        small = path.stat().st_size < 1000
        self.answer(200, path.read_bytes() if small else path, "text/plain; charset=utf-8" if small else "application/octet-stream")

    def do_PUT(self):
        data = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.path == "/say":
            sys.stdout.write(data.decode("utf-8", "replace"))
            sys.stdout.flush()
        elif re.fullmatch(r"/done/\d+", self.path):
            (AT / "done" / self.path[6:]).write_bytes(data)
        self.answer(200)


class Monitor:
    def __init__(self, path):
        self.lock = threading.Lock()
        for _ in range(100):
            try:
                self.socket = socket.socket(socket.AF_UNIX)
                self.socket.connect(str(path))
                break
            except OSError:
                time.sleep(0.1)
        self.file = self.socket.makefile("rw")
        self.file.readline()
        self.do("qmp_capabilities")

    def do(self, what, **arguments):
        with self.lock:
            self.file.write(json.dumps({"execute": what, "arguments": arguments}) + "\n")
            self.file.flush()
            while True:
                answer = json.loads(self.file.readline())
                if "event" in answer:
                    say("the virtual machine:", answer["event"], json.dumps(answer.get("data", {}))[:200])
                if "return" in answer or "error" in answer:
                    return answer

    def human(self, line):
        return self.do("human-monitor-command", **{"command-line": line})


photos = 0
seen = None


def photo(monitor, name, always=False):
    """A picture of its screen in the log, if it changed enough."""
    global photos, seen
    from PIL import Image, ImageChops, ImageStat
    file = AT / "screen.png"
    file.unlink(missing_ok=True)
    answer = monitor.do("screendump", filename=str(file), format="png")
    if "error" in answer or not file.exists():
        return say("no picture:", answer)
    picture = Image.open(file).convert("RGB")
    small = picture.resize((64, 40))
    if not always and seen and max(ImageStat.Stat(ImageChops.difference(small, seen)).mean) < 3:
        return
    seen = small
    kept = io.BytesIO()
    picture.save(kept, "JPEG", quality=60)
    text = base64.b64encode(kept.getvalue()).decode()
    called = f"s{photos:03}-{name}"
    photos += 1
    for at in range(0, len(text), 60000):
        print("PHOTO", called, text[at:at + 60000], flush=True)
    say(f"photo {called}, {picture.size[0]}x{picture.size[1]}, {round(time.time() - started)} s after the start")


def show():
    """The log can be read from outside only in parts of 2 MB while the job runs."""
    for _ in range(36):
        print("." * 60000)
    sys.stdout.flush()


def prepare():
    run("sudo", "chmod", "666", "/dev/kvm")
    run("sudo", "apt-get", "update", "-qq")
    run("sudo", "apt-get", "install", "-yqq", "--no-install-recommends", "qemu-system-x86", "qemu-utils", "ovmf", "swtpm", "swtpm-tools",
        "genisoimage", "python3-pil", stdout=subprocess.DEVNULL)
    say("the programs are there")
    for folder in (SHARED, AT / "done", AT / "tpm"):
        folder.mkdir(parents=True, exist_ok=True)
    (SHARED / "hello").write_text("hello")
    (SHARED / "next").write_text("")
    run("genisoimage", "-quiet", "-J", "-r", "-o", AT / "answer.iso", HERE / "answer")

    def fetch(what, *command, **more):
        try:
            run(*command, **more)
            say(what, "is there")
        except Exception as e:
            say(what, "isn't there:", e)
    def pwsh():
        fetch("PowerShell", "gh", "release", "download", "-R", "PowerShell/PowerShell", "-p", "PowerShell-7.*-win-x64.zip", "-O", AT / "pwsh.zip")
        os.rename(AT / "pwsh.zip", SHARED / "pwsh.zip")
    def node():
        fetch("Node", "bash", "-c", "curl -sSfL https://nodejs.org/dist/latest-v22.x/ | grep -o 'node-v[0-9.]*-win-x64.zip' | head -1 | "
              "xargs -I{} curl -sSfL https://nodejs.org/dist/latest-v22.x/{} -o " + str(AT / "node.zip"))
        os.rename(AT / "node.zip", SHARED / "node.zip")
    def filekey():
        for _ in range(60):
            if subprocess.run(["gh", "run", "download", os.environ["GITHUB_RUN_ID"], "-R", os.environ["GITHUB_REPOSITORY"], "-n",
                               "filekey-x64", "-D", str(AT / "filekey")], capture_output=True).returncode == 0:
                for file in (AT / "filekey").rglob("*.exe"):
                    os.rename(file, SHARED / file.name)
                return say("FileKey is there")
            time.sleep(20)
    for one in (pwsh, node, filekey):
        threading.Thread(target=one, daemon=True).start()
    fetch("Windows", "curl", "-sSfL", "--retry", "3", WINDOWS, "-o", AT / "windows.iso")


def boot():
    run("truncate", "-s", "100G", AT / "disk.raw")
    firmware = pathlib.Path("/usr/share/OVMF")
    say("firmware:", *sorted(file.name for file in firmware.iterdir()))
    shutil.copy(firmware / "OVMF_VARS_4M.ms.fd", AT / "vars.fd")
    tpm = ["swtpm", "socket", "--tpm2", "--tpmstate", f"dir={AT}/tpm", "--ctrl", f"type=unixio,path={AT}/tpm.sock", "--log",
           f"file={AT}/tpm.log,level=1", "--daemon"]
    if subprocess.run(tpm).returncode or not (AT / "tpm.sock").exists():
        say("without swtpm's AppArmor profile")
        subprocess.run("sudo apparmor_parser -R /etc/apparmor.d/usr.bin.swtpm", shell=True)
        run(*tpm)
    processor = "host,-svm,hv_relaxed,hv_vapic,hv_spinlocks=0x1fff,hv_time,hv_vpindex,hv_synic,hv_stimer,hv_runtime,hv_reset,hv_frequencies"
    qemu = subprocess.Popen(
        ["qemu-system-x86_64", "-name", "windows", "-machine", "q35,smm=on,accel=kvm,hpet=off", "-cpu", processor, "-smp", "4,sockets=1,cores=4",
         "-m", "10G", "-global", "driver=cfi.pflash01,property=secure,value=on", "-global", "ICH9-LPC.disable_s3=1", "-global",
         "kvm-pit.lost_tick_policy=delay", "-rtc", "base=localtime,driftfix=slew", "-drive",
         f"if=pflash,format=raw,unit=0,readonly=on,file={firmware}/OVMF_CODE_4M.ms.fd", "-drive", f"if=pflash,format=raw,unit=1,file={AT}/vars.fd",
         "-chardev", f"socket,id=tpm,path={AT}/tpm.sock", "-tpmdev", "emulator,id=tpm,chardev=tpm", "-device", "tpm-crb,tpmdev=tpm",
         "-drive", f"file={AT}/disk.raw,if=none,id=disk,format=raw,cache=unsafe,aio=threads,discard=unmap,detect-zeroes=unmap",
         "-device", "nvme,drive=disk,serial=disk,bootindex=1", "-drive", f"file={AT}/windows.iso,if=none,id=windows,media=cdrom,readonly=on",
         "-device", "ide-cd,drive=windows,bus=ide.0,bootindex=2", "-drive", f"file={AT}/answer.iso,if=none,id=answer,media=cdrom,readonly=on",
         "-device", "ide-cd,drive=answer,bus=ide.1", "-netdev", "user,id=net", "-device", "e1000e,netdev=net,id=nic", "-vga", "none", "-device",
         "VGA,edid=on,xres=1280,yres=800", "-display", "none", "-device", "qemu-xhci", "-device", "usb-tablet", "-serial",
         f"file:{AT}/serial.txt", "-qmp", f"unix:{AT}/qmp.sock,server=on,wait=off"])
    monitor = Monitor(AT / "qmp.sock")
    # No updates while it's setting itself up.
    monitor.do("set_link", name="nic", up=False)
    global booted
    booted = time.time()
    # "Press any key to boot from CD or DVD"
    for _ in range(40):
        monitor.human("sendkey ret")
        time.sleep(0.5)
    return qemu, monitor


def install(qemu, monitor):
    """Until it says over its serial port that somebody's signed in."""
    serial = AT / "serial.txt"
    shown = [2, 5, 10, 15, 20, 30, 45]
    while not (serial.exists() and b"here" in serial.read_bytes()):
        if shown and time.time() - booted > shown[0] * 60:
            photo(monitor, f"after-{shown.pop(0)}-minutes", always=True)
            show()
        if qemu.poll() is not None:
            raise SystemExit(f"the virtual machine ended: {qemu.returncode}")
        if time.time() - started > 60 * 60:
            photo(monitor, "stuck", always=True)
            raise SystemExit("it never got there")
        photo(monitor, "setup")
        time.sleep(10)
    say(f"Windows is installed, {round(time.time() - started)} s after the start")
    monitor.do("set_link", name="nic", up=True)


def go_on(qemu, monitor):
    done, number, last = set(), 0, time.time()
    while time.time() - started < LIMIT and qemu.poll() is None:
        subprocess.run(["git", "fetch", "-q", "--depth", "1", "origin", BRANCH], cwd=REPO)
        files = subprocess.run(["git", "ls-tree", "-r", "FETCH_HEAD", ".github/live/"], cwd=REPO, capture_output=True, text=True).stdout
        if ".github/live/end" in files:
            return say("that's all")
        for line in files.splitlines():
            about, path = line.split("\t")
            if not path.endswith(".ps1") or (about, path) in done:
                continue
            done.add((about, path))
            number += 1
            say(f"######## {path}")
            run("git", "archive", "--format=tar", "-o", SHARED / "tree.tar", "FETCH_HEAD", cwd=REPO)
            (SHARED / "next.new").write_text(f"{number} {path}")
            os.rename(SHARED / "next.new", SHARED / "next")
            begun = time.time()
            while not (AT / "done" / str(number)).exists():
                if time.time() - begun > 15 * 60 or qemu.poll() is not None:
                    say("it never ended")
                    photo(monitor, "never-ended", always=True)
                    break
                time.sleep(1)
            say(f"######## {path} took {round(time.time() - begun)} s")
            photo(monitor, "after", always=True)
            show()
            last = time.time()
        if time.time() - last > 40 * 60:
            return say("nothing more came")
        time.sleep(5)


prepare()
threading.Thread(target=http.server.ThreadingHTTPServer(("127.0.0.1", 8000), Shared).serve_forever, daemon=True).start()
qemu, monitor = boot()
try:
    install(qemu, monitor)
    go_on(qemu, monitor)
finally:
    qemu.kill()
