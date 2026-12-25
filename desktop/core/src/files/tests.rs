//! Locks and unlocks real files in temp folders, on every kind of disk there's a way to play. Set `FILEKEY_TEST_DIR` to a
//! folder on another disk to try that one.

use super::*;
use crate::bytes::MemorySource;
use crate::format::encrypt_for;
use std::collections::BTreeMap;
use std::fs;
use std::sync::atomic::AtomicU32;

struct Temp(PathBuf);

impl Temp {
    fn new(name: &str) -> Self {
        Self::make_in(std::env::var_os("FILEKEY_TEST_DIR").map_or_else(std::env::temp_dir, PathBuf::from), name)
    }

    /// The record is always on this computer's own disk.
    fn ledger() -> Self {
        Self::make_in(std::env::temp_dir(), "ledger")
    }

    fn make_in(base: PathBuf, name: &str) -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let n = NEXT.fetch_add(1, Ordering::Relaxed);
        let dir = base.join(format!("filekey-test-{}-{n}-{name}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }

    fn at(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }

    fn write(&self, name: &str, bytes: impl AsRef<[u8]>) -> PathBuf {
        let path = self.at(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, bytes).unwrap();
        path
    }

    fn names(&self) -> Vec<String> {
        names(&self.0)
    }
}

impl Drop for Temp {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn names(dir: &Path) -> Vec<String> {
    let mut names: Vec<_> = list(dir).iter().map(|entry| entry.file_name().to_string_lossy().into_owned()).collect();
    names.sort();
    names
}

/// What's in a folder. On a network disk, Linux keeps a file that's replaced or removed while it's open there as .nfs… or .__smb…, and takes
/// that away a moment after the file was closed. One that stays for longer is still open somewhere.
fn list(dir: &Path) -> Vec<fs::DirEntry> {
    let is_going = |entry: &fs::DirEntry| [".nfs", ".__smb"].iter().any(|start| entry.file_name().to_string_lossy().starts_with(start));
    let mut waits = 0;
    loop {
        let entries: Vec<_> = fs::read_dir(dir).unwrap().map(|entry| entry.unwrap()).collect();
        if waits == 500 || !entries.iter().any(is_going) {
            return entries;
        }
        waits += 1;
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn names_of<const N: usize>(names: [&str; N]) -> Vec<String> {
    names.map(str::to_owned).to_vec()
}

fn name(path: &Path) -> &str {
    path.file_name().unwrap().to_str().unwrap()
}

/// Everything in a folder: each item's path from there, and what it is or what's in it.
fn tree(root: &Path) -> BTreeMap<String, String> {
    fn add(root: &Path, dir: &Path, out: &mut BTreeMap<String, String>) {
        for entry in list(dir) {
            let path = entry.path();
            let kind = entry.file_type().unwrap();
            let what = if kind.is_symlink() {
                format!("link {}", fs::read_link(&path).unwrap().display())
            } else if kind.is_dir() {
                add(root, &path, out);
                "folder".to_owned()
            } else {
                format!("file {}", crate::hex(&crate::sha256(&fs::read(&path).unwrap())))
            };
            out.insert(path.strip_prefix(root).unwrap().to_string_lossy().replace('\\', "/"), what);
        }
    }
    let mut out = BTreeMap::new();
    add(root, root, &mut out);
    out
}

fn site() -> [Namespace; 1] {
    [Namespace::filekey_app()]
}

fn someone(n: u8) -> Identity {
    Identity::from_master_prk(&[n; 32], &Namespace::filekey_app()).unwrap()
}

fn alice() -> Identity {
    someone(0xA1)
}

fn bob() -> Identity {
    someone(0xB0)
}

fn lock(files: &Files, path: &Path) -> Result<PathBuf> {
    files.lock(path, &alice(), &mut Job { cancel: &CancelFlag::new(), progress: &mut |_| {} })
}

fn unlock(files: &Files, path: &Path) -> Result<Unlocked> {
    unlock_as(files, path, &alice())
}

fn unlock_as(files: &Files, path: &Path, who: &Identity) -> Result<Unlocked> {
    match files.decrypt(path, &site(), &mut |_| Ok(who), &mut Job { cancel: &CancelFlag::new(), progress: &mut |_| {} })? {
        Decrypted::File(unlocked) => Ok(*unlocked),
        Decrypted::RecoveryFile(_) => Err(Error::bare("recovery_file")),
    }
}

fn code<T>(result: Result<T>) -> &'static str {
    result.map_or_else(|e| e.code, |_| "ok")
}

fn message<T>(result: Result<T>) -> String {
    result.map_or_else(|e| e.message, |_| "ok".to_owned())
}

/// The disk the tests run on.
fn disk_of(dir: &Temp) -> Disk {
    Files::new(None).disk(sys::Dir::open(&dir.0).unwrap()).unwrap()
}

/// A FAT disk on Linux, say.
const NEW_NUMBERS: &str = "a disk that numbers its items anew";

/// The ways a disk can be, by what the tests take away from this one.
fn disks() -> Vec<(&'static str, Switches)> {
    let named = || Switches { no_unnamed_files: true, ..Switches::default() };
    vec![
        ("this disk", Switches::default()),
        ("no unnamed files", named()),
        ("no exclusive rename", Switches { no_exclusive_rename: true, ..named() }),
        ("neither that nor links", Switches { no_exclusive_rename: true, no_links: true, ..named() }),
        (NEW_NUMBERS, Switches { loses_numbers: true, no_exclusive_rename: true, no_links: true, ..named() }),
        ("a network disk", Switches { network: true, ..named() }),
        (
            "a network disk that has none of it",
            Switches { network: true, no_exclusive_rename: true, no_links: true, keeps_folders: true, ..named() },
        ),
        ("a network disk that refuses permissions", Switches { network: true, refuse_modes: true, ..named() }),
    ]
}

#[cfg(unix)]
fn mode(path: &Path) -> u32 {
    std::os::unix::fs::PermissionsExt::mode(&fs::metadata(path).unwrap().permissions()) & 0o7777
}

#[cfg(unix)]
fn chmod(path: &Path, mode: u32) {
    fs::set_permissions(path, std::os::unix::fs::PermissionsExt::from_mode(mode)).unwrap();
}

/// Whether the disk the tests run on keeps permissions, as a FAT one doesn't.
#[cfg(unix)]
fn keeps_modes(dir: &Temp) -> bool {
    let probe = dir.write("mode-probe", "");
    let kept = [0o640, 0o600].into_iter().all(|m| {
        let _ = fs::set_permissions(&probe, std::os::unix::fs::PermissionsExt::from_mode(m));
        mode(&probe) == m
    });
    fs::remove_file(probe).unwrap();
    kept
}

/// Whether the disk the tests run on can mark a file as downloaded. On Windows a FAT one can't.
fn marks(dir: &Temp) -> bool {
    let probe = dir.write("mark-probe", "");
    let marked = sys::mark_downloaded(&fs::OpenOptions::new().write(true).open(&probe).unwrap()).is_ok();
    fs::remove_file(probe).unwrap();
    marked
}

/// Give the folder something of every kind it can hold.
fn fill(dir: &Temp, folder: &str) -> PathBuf {
    let at = |name: &str| format!("{folder}/{name}");
    dir.write(&at("a.txt"), "top\n");
    dir.write(&at(".hidden"), "hidden\n");
    dir.write(&at("Sub/Deeper/big.bin"), (0..2_500_000u32).map(|i| (i % 251) as u8).collect::<Vec<_>>());
    dir.write(&at("Sub/empty.txt"), "");
    dir.write(&at("Sub/Résumé 文件 🎉.txt"), "names\n");
    fs::create_dir_all(dir.at(&at("Empty/Emptier"))).unwrap();
    #[cfg(unix)]
    {
        let _ = std::os::unix::fs::symlink("../a.txt", dir.at(&at("Sub/link")));
        let _ = std::os::unix::fs::symlink("nowhere/at all", dir.at(&at("broken")));
        let _ = fs::set_permissions(dir.at(&at("a.txt")), std::os::unix::fs::PermissionsExt::from_mode(0o755));
    }
    dir.at(folder)
}

#[test]
fn a_file_locks_and_unlocks() {
    for (disk, switches) in disks() {
        let (dir, ledger) = (Temp::new("trip"), Temp::ledger());
        let files = Files::with_switches(Some(ledger.0.clone()), switches);
        let text = b"the quick brown fox\n";
        let file = dir.write("Notes.txt", text);
        let locked = lock(&files, &file).unwrap();
        let bytes = fs::read(&locked).unwrap();
        assert_eq!(name(&locked), "Notes.txt.filekey", "{disk}");
        assert!(bytes.starts_with(b"FKEY") && !bytes.windows(text.len()).any(|w| w == text), "{disk}");
        let again = lock(&files, &file).unwrap();
        assert_eq!(name(&again), "Notes (2).txt.filekey", "{disk}");
        assert_eq!(fs::read(&locked).unwrap(), bytes, "{disk}");
        assert_ne!(fs::read(&again).unwrap(), bytes, "{disk}");
        let back = unlock(&files, &locked).unwrap();
        assert_eq!((name(&back.output), back.marked, back.is_folder), ("Notes (2).txt", marks(&dir), false), "{disk}");
        assert_eq!(fs::read(&back.output).unwrap(), text, "{disk}");
        assert_eq!(fs::read(&file).unwrap(), text, "{disk}");
        assert_eq!(back.file.metadata.mime_type, "text/plain");

        let before = dir.names();
        assert_eq!(before, ["Notes (2).txt", "Notes (2).txt.filekey", "Notes.txt", "Notes.txt.filekey"], "{disk}");
        assert_eq!(code(unlock_as(&files, &locked, &bob())), "auth_failed");
        assert_eq!(code(files.preflight_unlock(&locked, &[Namespace::new("example.com").unwrap()])), "wrong_namespace");
        assert_eq!(code(files.preflight_unlock(&locked, &site())), "ok");
        assert_eq!(message(files.preflight_unlock(&file, &site())), "Notes.txt isn't a FileKey file");
        assert_eq!(code(files.trial_open(&locked, &site(), &alice())), "ok");
        assert_eq!(code(files.trial_open(&locked, &site(), &bob())), "auth_failed");
        let opens = |name, who: Identity| files.opens(&dir.at(name), &site(), &who);
        assert_eq!((opens("Notes.txt.filekey", alice()), opens("Notes.txt.filekey", bob())), (Some(true), Some(false)), "{disk}");
        assert_eq!((opens("gone.txt.filekey", alice()), opens("Notes.txt", alice())), (None, None), "{disk}");
        assert_eq!(message(lock(&files, &locked)), "Notes.txt.filekey is already encrypted");
        assert_eq!(dir.names(), before, "{disk}");
        assert!(ledger.names().is_empty(), "{disk}");
    }
}

#[test]
fn files_of_every_size_come_back_whole() {
    let dir = Temp::new("sizes");
    let files = Files::new(None);
    for size in [0usize, 1, 65_535, 65_536, 65_537, 1_000_003] {
        let bytes: Vec<u8> = (0..size).map(|i| (i * 7 + i / 256) as u8).collect();
        let file = dir.write("x.bin", &bytes);
        let locked = lock(&files, &file).unwrap();
        fs::remove_file(&file).unwrap();
        assert_eq!(fs::read(unlock(&files, &locked).unwrap().output).unwrap(), bytes, "{size} bytes");
        fs::remove_file(&file).unwrap();
        fs::remove_file(&locked).unwrap();
    }
}

#[test]
fn a_folder_locks_and_unlocks() {
    for (disk, switches) in disks() {
        let (dir, ledger) = (Temp::new("folder"), Temp::ledger());
        let files = Files::with_switches(Some(ledger.0.clone()), switches);
        let folder = fill(&dir, "Trip");
        let before = tree(&folder);
        files.preflight_lock(&folder, &CancelFlag::new()).unwrap();
        let locked = lock(&files, &folder).unwrap();
        assert_eq!(name(&locked), "Trip.zip.filekey", "{disk}");
        assert_eq!(tree(&folder), before, "{disk}");
        let back = unlock(&files, &locked).unwrap();
        assert!(back.is_folder && back.marked == marks(&dir) && back.zip_reason.is_none(), "{disk}: {:?}", back.zip_reason);
        assert_eq!(name(&back.output), "Trip (2)", "{disk}");
        assert_eq!(tree(&back.output), before, "{disk}");
        assert_eq!(dir.names(), ["Trip", "Trip (2)", "Trip.zip.filekey"], "{disk}");
        assert!(ledger.names().is_empty(), "{disk}");
        // Times are to 2 seconds, and later rather than earlier.
        for item in ["a.txt", "Sub/Deeper/big.bin", "Sub"].into_iter().filter(|_| sets_times(&dir)) {
            let at = |root: &Path| fs::metadata(root.join(item)).unwrap().modified().unwrap().duration_since(UNIX_EPOCH).unwrap().as_secs();
            let (was, is) = (at(&folder), at(&back.output));
            assert!(is >= was && is <= was + 2, "{disk}: {item} {was} {is}");
        }
    }
}

#[test]
#[cfg(unix)]
fn permissions_are_the_mac_apps() {
    let dir = Temp::new("modes");
    if !keeps_modes(&dir) {
        return;
    }
    for (disk, switches) in disks() {
        if switches.refuse_modes {
            continue;
        }
        let files = Files::with_switches(None, switches);
        let tool = dir.write("tool.sh", "#!/bin/sh\n");
        chmod(&tool, 0o4755);
        let locked = lock(&files, &tool).unwrap();
        assert_eq!(mode(&locked), 0o644, "{disk}");
        let back = unlock(&files, &locked).unwrap().output;
        assert_eq!(mode(&back), 0o600, "{disk}");
        let folder = fill(&dir, "Private");
        chmod(&folder, 0o750);
        let locked_folder = lock(&files, &folder).unwrap();
        assert_eq!(mode(&locked_folder), 0o640, "{disk}");
        let out = unlock(&files, &locked_folder).unwrap().output;
        let modes = [&out, &out.join("Sub"), &out.join("Empty/Emptier"), &out.join("a.txt"), &out.join("Sub/empty.txt")].map(|p| mode(p));
        assert_eq!(modes, [0o700, 0o700, 0o700, 0o700, 0o600], "{disk}");
        for path in [tool, locked, back, locked_folder] {
            fs::remove_file(path).unwrap();
        }
        fs::remove_dir_all(folder).unwrap();
        fs::remove_dir_all(out).unwrap();
    }
}

#[test]
fn refused_permissions_stop_only_a_disk_that_keeps_them() {
    for network in [false, true] {
        let dir = Temp::new("refused");
        if !network && !disk_of(&dir).keeps_modes {
            continue;
        }
        let files = Files::with_switches(None, Switches { refuse_modes: true, network, ..Switches::default() });
        let file = dir.write("x.txt", "one\n");
        let folder = fill(&dir, "Fo");
        let before = dir.names();
        for item in [&file, &folder] {
            let locked = lock(&files, item);
            if network {
                assert!(unlock(&files, &locked.unwrap()).is_ok());
            } else {
                assert_eq!(message(locked), format!("can't set permissions: {}", os_message(&io::ErrorKind::PermissionDenied.into())));
                assert_eq!(dir.names(), before);
            }
        }
    }
}

#[test]
fn nothing_is_ever_replaced() {
    for (disk, switches) in disks() {
        let dir = Temp::new("full");
        let files = Files::with_switches(None, switches);
        let file = dir.write("x.bin", "x\n");
        let taken: Vec<_> = (1..=LAST).map(|n| locked_name("x.bin", n, names::NameRules::UNIX)).collect();
        for (n, name) in taken.iter().enumerate() {
            // A folder, or a link that leads nowhere, has a name as much as a file does.
            match n {
                1 => fs::create_dir(dir.at(name)).unwrap(),
                #[cfg(unix)]
                2 if std::os::unix::fs::symlink("nowhere", dir.at(name)).is_ok() => {}
                _ => fs::write(dir.at(name), format!("taken {n}")).unwrap(),
            }
        }
        let before = dir.names();
        assert!(message(lock(&files, &file)).starts_with("no unused name in "), "{disk}");
        assert_eq!(dir.names(), before, "{disk}");
        for (n, name) in taken.iter().enumerate().skip(3) {
            assert_eq!(fs::read_to_string(dir.at(name)).unwrap(), format!("taken {n}"), "{disk}");
        }
        // One name free, far along.
        fs::remove_file(dir.at(&taken[500])).unwrap();
        assert_eq!(name(&lock(&files, &file).unwrap()), taken[500], "{disk}");
    }
}

const LAST: u32 = 999;

#[test]
fn what_cant_be_locked_is_refused() {
    let dir = Temp::new("refuse");
    let files = Files::new(None);
    let locked = lock(&files, &dir.write("plain.txt", "plain\n")).unwrap();
    let bytes = fs::read(&locked).unwrap();
    dir.write("renamed.bin", &bytes);
    let mut newer = bytes.clone();
    newer[5] = 7;
    dir.write("newer.dat", newer);
    dir.write("v.bin", b"FKSP\x01\x01\0\0a vault package");
    for name in ["a.FILEKEY", "b.shared_filekey", "c.Shared.FileKey"] {
        dir.write(name, "an original FileKey file");
    }
    dir.write("cut.filekey", b"FKEY\x01\x02");
    let before = dir.names();
    for (name, want, words) in [
        ("renamed.bin", "already_locked", "renamed.bin is already encrypted"),
        ("newer.dat", "already_locked", "newer.dat is already encrypted"),
        ("cut.filekey", "already_locked", "cut.filekey is already encrypted"),
        ("v.bin", "vault_package", "v.bin is a FileKey Vault package"),
        ("a.FILEKEY", "legacy_v1", "a.FILEKEY was encrypted with the original FileKey"),
        ("b.shared_filekey", "legacy_v1", "b.shared_filekey was encrypted with the original FileKey"),
        ("c.Shared.FileKey", "legacy_v1", "c.Shared.FileKey was encrypted with the original FileKey"),
        ("gone.txt", "not_found", &format!("gone.txt: {}", os_message(&io::Error::from_raw_os_error(2)))),
    ] {
        let check = files.preflight_lock(&dir.at(name), &CancelFlag::new());
        assert_eq!((code(check.clone()), message(check).as_str()), (want, words));
        assert_eq!(code(lock(&files, &dir.at(name))), want);
    }
    assert_eq!(dir.names(), before);
    let top = if cfg!(windows) { r"C:\" } else { "/" };
    assert_eq!(message(files.preflight_lock(Path::new(top), &CancelFlag::new())), "FileKey can't encrypt a whole disk");
}

#[test]
fn what_cant_be_unlocked_is_refused() {
    let dir = Temp::new("not-locked");
    let files = Files::new(None);
    let locked = fs::read(lock(&files, &dir.write("plain.txt", "plain\n")).unwrap()).unwrap();
    let mut newer = locked.clone();
    newer[4] = 9;
    dir.write("newer.filekey", newer);
    dir.write("v.filekey", b"FKSP\x01\x01\0\0a vault package");
    dir.write("old.filekey", "an original FileKey file");
    dir.write("cut.filekey", &locked[..locked.len() - 1]);
    let before = dir.names();
    for (name, want, words) in [
        ("plain.txt", "not_locked", "plain.txt isn't a FileKey file"),
        ("newer.filekey", "unsupported_file", "newer.filekey is damaged, or needs a newer version of FileKey"),
        ("v.filekey", "vault_package", "v.filekey is a FileKey Vault package. Open it in FileKey Vault"),
        ("old.filekey", "legacy_v1", "old.filekey was encrypted with the original FileKey. Decrypt it at v1.filekey.app"),
    ] {
        let check = files.preflight_unlock(&dir.at(name), &site());
        assert_eq!((code(check.clone()), message(check).as_str()), (want, words));
        assert_eq!(code(unlock(&files, &dir.at(name))), want);
    }
    assert_eq!(code(unlock(&files, &dir.at("cut.filekey"))), "auth_failed");
    assert_eq!(code(files.preflight_unlock(&dir.0, &site())), if cfg!(windows) { "open_failed" } else { "not_a_file" });
    assert_eq!(dir.names(), before);
}

#[test]
#[cfg(unix)]
fn what_isnt_a_file_or_folder_is_refused() {
    let dir = Temp::new("special");
    let files = Files::new(None);
    let said = |path: &Path| message(files.preflight_lock(path, &CancelFlag::new()));
    assert_eq!(said(Path::new("/dev/null")), "null isn't a regular file or folder");
    let socket = dir.at("s.sock");
    if std::os::unix::net::UnixListener::bind(&socket).is_err() {
        return; // a disk without them
    }
    assert_eq!(said(&socket), "s.sock isn't a regular file or folder");
    dir.write("Work/a.txt", "a");
    fs::rename(&socket, dir.at("Work/s.sock")).unwrap();
    assert_eq!(said(&dir.at("Work")), "Work contains s.sock, which isn't a regular file or folder");
    assert_eq!(code(lock(&files, &dir.at("Work"))), "not_a_file");
    // A pipe never makes FileKey wait for someone to write to it.
    let pipe = dir.at("pipe");
    rustix::fs::mknodat(rustix::fs::CWD, &pipe, rustix::fs::FileType::Fifo, 0o600.into(), 0).unwrap();
    assert_eq!(said(&pipe), "pipe isn't a regular file or folder");
    assert_eq!(code(unlock(&files, &pipe)), "not_a_file");
    assert_eq!(dir.names(), ["Work", "pipe"]);
}

#[test]
#[cfg(target_os = "linux")]
fn what_filekey_may_not_read_is_named() {
    if rustix::process::geteuid().is_root() {
        return; // root may read everything
    }
    let dir = Temp::new("denied");
    if !keeps_modes(&dir) {
        return;
    }
    let files = Files::new(None);
    let secret = dir.write("secret.txt", "secret\n");
    let inner = dir.write("Work/inner/secret.txt", "secret\n");
    let said = |path: &Path| {
        assert_eq!(code(lock(&files, path)), "open_failed");
        message(files.preflight_lock(path, &CancelFlag::new()))
    };
    chmod(&secret, 0);
    assert_eq!(said(&secret), "secret.txt: Permission denied");
    chmod(&inner, 0);
    assert_eq!(said(&dir.at("Work")), "Work contains secret.txt, which FileKey isn't allowed to open");
    chmod(&dir.at("Work/inner"), 0o600);
    assert_eq!(said(&dir.at("Work")), "Work contains inner, which FileKey isn't allowed to open");
    chmod(&dir.at("Work"), 0);
    assert_eq!(said(&dir.at("Work")), "FileKey isn't allowed to open Work");
    chmod(&dir.at("Work"), 0o700);
    chmod(&dir.at("Work/inner"), 0o700);
    assert_eq!(dir.names(), ["Work", "secret.txt"]);
    // A folder nothing can be saved in, and one that can't be listed but takes new files.
    chmod(&secret, 0o600);
    chmod(&dir.0, 0o500);
    assert_eq!(message(lock(&files, &secret)), format!("can't save in {}: Permission denied", dir.0.display()));
    chmod(&dir.0, 0o300);
    assert_eq!(code(lock(&files, &secret)), "ok");
    chmod(&dir.0, 0o700);
}

#[test]
#[cfg(target_os = "linux")]
fn odd_names_are_kept_inside() {
    let dir = Temp::new("odd");
    let files = Files::new(None);
    let locked = lock(&files, &dir.write(".env", "KEY=1\n")).unwrap();
    assert_eq!(name(&locked), ".env.filekey");
    assert_eq!(name(&unlock(&files, &locked).unwrap().output), "_env");
    let odd = dir.at("a\tb.txt ");
    if fs::write(&odd, "tab\n").is_err() || !dir.names().contains(&"a\tb.txt ".to_owned()) {
        return; // a disk with Windows' rules
    }
    let locked = lock(&files, &odd).unwrap();
    assert_eq!(name(&locked), "a_b.txt.filekey");
    assert_eq!(name(&unlock(&files, &locked).unwrap().output), "a_b.txt");
    // One that isn't text locks alone, under what can be made of it, but not in a folder, whose names must all come back.
    let bytes = <OsStr as std::os::unix::ffi::OsStrExt>::from_bytes(b"caf\xE9.txt");
    if fs::write(dir.0.join(bytes), "latin\n").is_ok() {
        let locked = lock(&files, &dir.0.join(bytes)).unwrap();
        assert_eq!(name(&locked), "caf\u{FFFD}.txt.filekey");
        fs::create_dir(dir.at("Fo")).unwrap();
        fs::write(dir.at("Fo").join(bytes), "latin\n").unwrap();
        assert_eq!(message(lock(&files, &dir.at("Fo"))), "Fo contains caf\u{FFFD}.txt, whose name FileKey can't read");
    }
}

#[test]
fn a_name_too_long_for_the_disk_is_shortened_and_comes_back() {
    let dir = Temp::new("long");
    let files = Files::new(None);
    let long = format!("{}.txt", "n".repeat(251));
    let locked = lock(&files, &dir.write(&long, "long\n")).unwrap();
    assert!(name(&locked).len() == 255 && name(&locked).ends_with("n.txt.filekey"));
    let back = unlock(&files, &locked).unwrap();
    assert_eq!(back.file.metadata.filename, long);
    assert_eq!(name(&back.output), format!("{}.txt", "n".repeat(226)));
}

#[test]
#[cfg(unix)]
fn links_lead_to_what_is_locked() {
    let dir = Temp::new("links");
    let files = Files::new(None);
    dir.write("elsewhere/Real.txt", "the real file\n");
    fill(&dir, "elsewhere/Folder");
    fs::create_dir(dir.at("here")).unwrap();
    if std::os::unix::fs::symlink("../elsewhere/Real.txt", dir.at("here/Link.txt")).is_err() {
        return; // a disk without them
    }
    std::os::unix::fs::symlink("../elsewhere/Folder", dir.at("here/Shortcut")).unwrap();
    let locked = lock(&files, &dir.at("here/Link.txt")).unwrap();
    assert_eq!(locked, dir.at("here/Link.txt.filekey"));
    let locked_folder = lock(&files, &dir.at("here/Shortcut")).unwrap();
    assert_eq!(locked_folder, dir.at("here/Shortcut.zip.filekey"));
    fs::create_dir(dir.at("out")).unwrap();
    for path in [&locked, &locked_folder] {
        fs::rename(path, dir.at("out").join(name(path))).unwrap();
    }
    let back = unlock(&files, &dir.at("out/Link.txt.filekey")).unwrap();
    assert_eq!(fs::read(back.output).unwrap(), b"the real file\n");
    let back = unlock(&files, &dir.at("out/Shortcut.zip.filekey")).unwrap();
    assert_eq!((name(&back.output), tree(&back.output)), ("Shortcut", tree(&dir.at("elsewhere/Folder"))));
    // One picked through a link that's in the folder itself: then the result goes into that folder.
    std::os::unix::fs::symlink(".", dir.at("elsewhere/Folder/me")).unwrap();
    for switches in [Switches::default(), Switches { no_unnamed_files: true, ..Switches::default() }] {
        let files = Files::with_switches(None, switches);
        assert_eq!(name(&lock(&files, &dir.at("elsewhere/Folder/me")).unwrap()), "me.zip.filekey");
        fs::remove_file(dir.at("elsewhere/Folder/me.zip.filekey")).unwrap();
    }
}

#[test]
fn a_folder_the_zip_cant_hold_is_refused() {
    let dir = Temp::new("limits");
    for i in 0..12 {
        dir.write(&format!("Many/{i}.txt"), "x");
    }
    let few = |n| Files::with_switches(None, Switches { most_zip_entries: Some(n), ..Switches::default() });
    let too_many = "Many has too many items to encrypt as one folder. Encrypt the folders in it one at a time";
    assert_eq!(message(few(12).preflight_lock(&dir.at("Many"), &CancelFlag::new())), too_many);
    assert_eq!(message(lock(&few(12), &dir.at("Many"))), too_many);
    assert_eq!(message(lock(&few(11), &dir.at("Many"))), too_many, "found while it's still being listed");
    let locked = lock(&few(13), &dir.at("Many")).unwrap();
    assert_eq!(unlock(&few(12), &locked).unwrap().zip_reason.unwrap().code, "not_unpackable");
    assert!(unlock(&few(13), &locked).unwrap().is_folder);
    if cfg!(windows) {
        return; // its paths don't go that deep
    }
    let mut deep = dir.at("Deep");
    for _ in 0..99 {
        deep.push("d");
    }
    fs::create_dir_all(&deep).unwrap();
    let files = Files::new(None);
    let locked = lock(&files, &dir.at("Deep")).unwrap();
    assert_eq!(tree(&unlock(&files, &locked).unwrap().output), tree(&dir.at("Deep")));
    fs::write(deep.join("e.txt"), "e").unwrap();
    assert_eq!(message(lock(&files, &dir.at("Deep"))), "Deep contains e.txt, which is nested too deep to encrypt");
}

/// Lock `item`, and do something to it once a stage has got going.
fn lock_while(switches: Switches, item: &Path, stage: Stage, meddle: &dyn Fn()) -> Result<PathBuf> {
    let mut done = false;
    let mut progress = |p: Progress| {
        if !done && p.stage == stage && p.done > 0 {
            done = true;
            meddle();
        }
    };
    Files::with_switches(None, switches).lock(item, &alice(), &mut Job { cancel: &CancelFlag::new(), progress: &mut progress })
}

/// Both times, as some disks that a program shows (FUSE) ignore one alone. Gives whether the disk did it.
fn set_modified(path: &Path, at: SystemTime) -> bool {
    let times = fs::FileTimes::new().set_accessed(at).set_modified(at);
    fs::OpenOptions::new().write(true).open(path).and_then(|file| file.set_times(times)).is_ok()
}

/// Whether the disk lets anyone set times, of files and of folders.
fn sets_times(dir: &Temp) -> bool {
    let long_ago = sys::Time { seconds: 1_000_000_000, nanos: 0 };
    let (file, folder) = (dir.write("time-probe", ""), dir.at("time-probes"));
    fs::create_dir(&folder).unwrap();
    let set = set_modified(&file, UNIX_EPOCH + Duration::from_secs(1_000_000_000))
        && sys::set_modified(sys::Dir::open_to_list(&folder).unwrap(), long_ago).is_ok();
    let kept = [&file, &folder].iter().all(|path| sys::look_path(path).unwrap().modified == long_ago);
    fs::remove_file(file).unwrap();
    fs::remove_dir(folder).unwrap();
    set && kept
}

/// Whether the disk says when a file last changed apart from when it was modified, which can be set. FAT and exFAT don't,
/// so there a program that sets that back hides its change.
fn keeps_changes(dir: &Temp) -> bool {
    let probe = dir.write("change-probe", "");
    let set = set_modified(&probe, SystemTime::now() - Duration::from_secs(3600));
    let st = sys::look_path(&probe).unwrap();
    fs::remove_file(probe).unwrap();
    // Windows gives none at all as the year 1601.
    set && st.changed.as_seconds() > st.modified.as_seconds()
}

#[test]
fn a_file_that_changes_meanwhile_isnt_locked() {
    let dir = Temp::new("changes");
    let file = dir.write("big.bin", vec![1u8; 1_000_000]);
    let was = fs::metadata(&file).unwrap().modified().unwrap();
    // Each says whether the system let it. Windows lets nobody write in a file while it's being locked.
    let write_in_place = || {
        use io::{Seek, Write};
        let Ok(mut f) = fs::OpenOptions::new().write(true).open(&file) else { return false };
        // In what's been read already, and in what's still to come.
        for at in [0, 900_000] {
            f.seek(io::SeekFrom::Start(at)).unwrap();
            f.write_all(b"changed").unwrap();
        }
        true
    };
    let grow = || {
        let Ok(mut f) = fs::OpenOptions::new().append(true).open(&file) else { return false };
        io::Write::write_all(&mut f, b"more").is_ok()
    };
    let shrink = || fs::OpenOptions::new().write(true).open(&file).and_then(|f| f.set_len(500_000)).is_ok();
    let save_over = || {
        fs::write(dir.at("new.tmp"), vec![2u8; 1_000_000]).unwrap();
        fs::rename(dir.at("new.tmp"), &file).is_ok()
    };
    let write_and_set_back = || write_in_place() && set_modified(&file, was);
    for (what, meddle) in [
        ("written in", &write_in_place as &dyn Fn() -> bool),
        ("longer", &grow),
        ("shorter", &shrink),
        ("saved over", &save_over),
        ("written in, with its old time", &write_and_set_back),
    ] {
        if what == "written in, with its old time" && !keeps_changes(&dir) {
            continue;
        }
        fs::write(&file, vec![1u8; 1_000_000]).unwrap();
        set_modified(&file, was);
        let changed = std::cell::Cell::new(false);
        let locked = lock_while(Switches::default(), &file, Stage::Working, &|| changed.set(meddle()));
        // A share that GNOME opened lets nobody write in a file that's there already.
        assert!(changed.get() || cfg!(windows) || !disk_of(&dir).local, "{what}");
        if !changed.get() {
            assert_eq!(code(locked.clone()), "ok", "{what}");
            fs::remove_file(locked.unwrap()).unwrap();
        } else {
            assert_eq!(message(locked), "big.bin changed while it was being encrypted. Try again once it's finished saving", "{what}");
        }
        assert_eq!(dir.names().iter().filter(|n| *n != "new.tmp").collect::<Vec<_>>(), ["big.bin"], "{what}");
    }
}

#[test]
fn a_folder_that_changes_meanwhile_isnt_locked() {
    let changed = "Fo changed while it was being encrypted. Try again once it's finished changing";
    let sub = |dir: &Temp| dir.at("Fo/sub");
    type Meddle<'a> = (&'a str, &'a dyn Fn(&Temp));
    let ways: [Meddle; 8] = [
        ("a file is written in once it's in the zip", &|dir| fs::write(dir.at("Fo/a.txt"), "A").unwrap()),
        ("the same, with its old time", &|dir| {
            let was = fs::metadata(dir.at("Fo/a.txt")).unwrap().modified().unwrap();
            fs::write(dir.at("Fo/a.txt"), "A").unwrap();
            set_modified(&dir.at("Fo/a.txt"), was);
        }),
        ("a file is added", &|dir| fs::write(sub(dir).join("new.txt"), "n").unwrap()),
        ("a file goes", &|dir| fs::remove_file(dir.at("Fo/a.txt")).unwrap()),
        ("a file that's still to come goes", &|dir| fs::remove_file(dir.at("Fo/z.txt")).unwrap()),
        ("a file is renamed", &|dir| fs::rename(dir.at("Fo/z.txt"), dir.at("Fo/y.txt")).unwrap()),
        ("another folder takes its name", &|dir| {
            // Windows keeps a folder where it is while something in it is open.
            if fs::rename(dir.at("Fo"), dir.at("Old")).is_ok() {
                fs::create_dir(dir.at("Fo")).unwrap();
            }
        }),
        ("a file still to come is written in", &|dir| fs::write(dir.at("Fo/z.txt"), "a longer one").unwrap()),
    ];
    for (what, meddle) in ways {
        for named in [false, true] {
            let dir = Temp::new("folder-changes");
            if what == "the same, with its old time" && !keeps_changes(&dir) {
                continue;
            }
            for (name, bytes) in [("a.txt", vec![b'a']), ("m.bin", vec![7; 3_000_000]), ("sub/b.txt", vec![b'b']), ("z.txt", vec![b'z'])] {
                dir.write(&format!("Fo/{name}"), bytes);
            }
            let switches = Switches { no_unnamed_files: named, ..Switches::default() };
            // Once more than the first file is in.
            let began = std::cell::Cell::new(false);
            let mut progress = |p: Progress| {
                if p.stage == Stage::Zipping && p.done > 1 && !began.replace(true) {
                    meddle(&dir);
                }
            };
            let locked = Files::with_switches(None, switches).lock(
                &dir.at("Fo"),
                &alice(),
                &mut Job { cancel: &CancelFlag::new(), progress: &mut progress },
            );
            assert!(began.get(), "{what}");
            // Windows kept it where it was, or it's on a network disk, which may number its items by their paths. Then it's
            // still the folder that was asked for that's locked.
            let kept = if cfg!(windows) { !dir.at("Old").exists() } else { !disk_of(&dir).local };
            if let Ok(locked) = &locked
                && what == "another folder takes its name"
                && kept
            {
                let folder = unlock(&Files::new(None), locked).unwrap().output;
                assert_eq!(names(&folder), ["a.txt", "m.bin", "sub", "z.txt"]);
                continue;
            }
            assert_eq!(message(locked), changed, "{what}");
            assert!(dir.names().iter().all(|n| ["Fo", "Old"].contains(&n.as_str())), "{what}: {:?}", dir.names());
        }
    }
}

#[test]
fn an_item_with_another_number_is_another_only_where_they_last() {
    let dir = Temp::new("numbers");
    if !sets_times(&dir) || !disk_of(&dir).keeps_numbers || cfg!(windows) {
        return; // Windows moves nothing that's open
    }
    for (loses_numbers, wanted) in [(false, "source_changed"), (true, "ok")] {
        let dir = Temp::new("numbers");
        dir.write("Fo/big.bin", vec![7; 3_000_000]);
        let time = sys::Time { seconds: 1_000_000_000, nanos: 0 };
        for path in [dir.at("Fo/sub"), dir.at("other")] {
            fs::create_dir(&path).unwrap();
            sys::set_modified(sys::Dir::open_to_list(&path).unwrap(), time).unwrap();
        }
        let top = sys::look_path(&dir.at("Fo")).unwrap().modified;
        let locked = lock_while(Switches { loses_numbers, ..Switches::default() }, &dir.at("Fo"), Stage::Zipping, &|| {
            fs::rename(dir.at("Fo/sub"), dir.at("was")).unwrap();
            fs::rename(dir.at("other"), dir.at("Fo/sub")).unwrap();
            sys::set_modified(sys::Dir::open_to_list(&dir.at("Fo")).unwrap(), top).unwrap();
        });
        assert_eq!(code(locked), wanted);
    }
}

/// Another disk that's mounted in a folder is gone by as what it is. `FILEKEY_TEST_MOUNTS` is a folder that has some.
#[test]
fn a_disk_in_a_folder_is_asked_itself() {
    let Some(folder) = std::env::var_os("FILEKEY_TEST_MOUNTS").map(PathBuf::from) else { return };
    let (files, root) = (Files::new(None), sys::Dir::open_to_list(&folder).unwrap());
    let mut kinds = HashSet::new();
    let walked = files.walk(&folder, &root, &CancelFlag::new(), false, &mut |item| {
        let Some((dir, name)) = item.place else { return Ok(()) };
        let on = if item.stat.kind == Kind::Folder { files.disk(dir.dir(name).unwrap()) } else { files.disk(dir) };
        let shown = String::from_utf8_lossy(item.zip_name);
        assert_eq!(item.disk.map(|disk| (disk.local, disk.keeps_numbers)), on.ok().map(|on| (on.local, on.keeps_numbers)), "{shown}");
        kinds.insert(item.disk.map(|disk| disk.local));
        Ok(())
    });
    assert!(walked.is_ok() && kinds == [Some(true), Some(false)].into(), "{:?} {kinds:?}", walked.err());
}

/// Wine loses track of which disk something open is on once a folder on its path is renamed (Windows lets none be), and gives
/// the wrong path for an item that's opened by its number.
fn loses_what_moves() -> bool {
    #[cfg(windows)]
    return sys::is_wine();
    #[cfg(not(windows))]
    false
}

#[test]
fn a_result_lands_in_the_folder_it_started_in() {
    if loses_what_moves() {
        return;
    }
    for (disk, switches) in disks() {
        let dir = Temp::new("moves");
        let file = dir.write("In/big.bin", vec![1u8; 300_000]);
        let locked = lock_while(switches, &file, Stage::Working, &|| {
            // Windows keeps a folder where it is while something in it is open.
            if fs::rename(dir.at("In"), dir.at("Moved")).is_ok() {
                fs::create_dir(dir.at("In")).unwrap();
            }
        });
        assert!(locked.is_ok(), "{disk}: {locked:?}");
        let there = if dir.at("Moved").exists() { "Moved" } else { "In" };
        assert_eq!(names(&dir.at(there)), ["big.bin", "big.bin.filekey"], "{disk}");
        assert!(there == "In" || names(&dir.at("In")).is_empty(), "{disk}");
    }
}

#[test]
fn a_folder_put_in_its_place_isnt_taken_for_it() {
    let dir = Temp::new("swap");
    dir.write("In/a.txt", "a");
    dir.write("Other/a.txt", "another");
    let (from, to) = (dir.at("In"), dir.at("Was"));
    let other = dir.at("Other");
    let files = Files::with_switches(
        None,
        Switches {
            checkpoint: Some(Box::new(move |at, _| {
                if at == "destination" && fs::rename(&from, &to).is_ok() {
                    fs::rename(&other, &from).unwrap();
                }
                Ok(())
            })),
            ..Switches::default()
        },
    );
    let locked = lock(&files, &dir.at("In/a.txt"));
    // Windows doesn't rename a folder with an open file in it. A network disk may number its items by their paths.
    if cfg!(windows) || !disk_of(&dir).local {
        return;
    }
    assert_eq!(message(locked), "it was moved, or the folder it's in was. Try again");
    assert_eq!((names(&dir.at("In")), names(&dir.at("Was"))), (vec!["a.txt".to_owned()], vec!["a.txt".to_owned()]));
}

#[test]
fn a_zips_own_time_may_settle_on_a_network_disk() {
    for network in [true, false] {
        let dir = Temp::new("settles");
        fill(&dir, "Fo");
        let sets_times = sets_times(&dir);
        let switches = Switches { network, no_unnamed_files: true, ..Switches::default() };
        let locked = lock_while(switches, &dir.at("Fo"), Stage::Working, &|| {
            // The zip, and what it's being locked into. On Windows nobody else can open them.
            let temps = leftovers(&dir);
            assert_eq!(temps.len(), 2);
            if !cfg!(windows) && sets_times {
                for temp in temps {
                    set_modified(&dir.at(&temp), SystemTime::now() + Duration::from_secs(2));
                }
            }
        });
        if network || cfg!(windows) || !disk_of(&dir).local {
            assert!(unlock(&Files::new(None), &locked.unwrap()).unwrap().is_folder);
        } else {
            assert_eq!(code(locked), "source_changed");
        }
        assert!(leftovers(&dir).is_empty());
    }
}

#[test]
fn progress_is_told() {
    let dir = Temp::new("progress");
    let files = Files::new(None);
    let heard = |path: &Path, unlock: bool| {
        let mut heard = Vec::new();
        let mut progress = |p| heard.push(p);
        let cancel = CancelFlag::new();
        let mut job = Job { cancel: &cancel, progress: &mut progress };
        let out = if unlock {
            match files.decrypt(path, &site(), &mut |_| Ok(Box::leak(Box::new(alice()))), &mut job).unwrap() {
                Decrypted::File(u) => u.output,
                Decrypted::RecoveryFile(_) => panic!(),
            }
        } else {
            files.lock(path, &alice(), &mut job).unwrap()
        };
        (out, heard)
    };
    let rises = |heard: &[Progress], total: u64| {
        heard.windows(2).all(|w| w[0].done <= w[1].done) && heard.iter().all(|p| p.total == total) && heard.last().unwrap().done == total
    };
    let size = 5 * 65_536 + 123;
    let (locked, work) = heard(&dir.write("big.bin", vec![0u8; size]), false);
    assert!(work.len() >= 5 && work.iter().all(|p| p.stage == Stage::Working) && rises(&work, size as u64));
    let (_, work) = heard(&locked, true);
    assert!(rises(&work, fs::metadata(&locked).unwrap().len()));

    dir.write("Fo/x.bin", vec![0u8; 3 * 65_536]);
    dir.write("Fo/y.bin", vec![0u8; 2_000_000]);
    let total = 3 * 65_536 + 2_000_000;
    let (locked, all) = heard(&dir.at("Fo"), false);
    assert_eq!(all[0], Progress { stage: Stage::Zipping, done: 0, total: 0 });
    let split = all.iter().position(|p| p.stage == Stage::Working).unwrap();
    assert!(rises(&all[1..split], total) && all[split..].iter().all(|p| p.stage == Stage::Working));
    let (_, all) = heard(&locked, true);
    let split = all.iter().position(|p| p.stage == Stage::Unpacking).unwrap();
    assert!(rises(&all[split..], total) && all[split].done == 0 && all[..split].iter().all(|p| p.stage == Stage::Working));
}

#[test]
fn a_stop_leaves_nothing() {
    for (disk, _) in disks() {
        let switches = || disks().into_iter().find(|(name, _)| *name == disk).unwrap().1;
        let (dir, ledger) = (Temp::new("stop"), Temp::ledger());
        let file = dir.write("long.bin", vec![3u8; 600_000]);
        let folder = fill(&dir, "Fo");
        let files = Files::new(None);
        let (locked, locked_folder) = (lock(&files, &file).unwrap(), lock(&files, &folder).unwrap());
        let before = dir.names();
        for (stage, unlocking, item) in [
            (Stage::Working, false, &file),
            (Stage::Zipping, false, &folder),
            (Stage::Working, false, &folder),
            (Stage::Working, true, &locked),
            (Stage::Working, true, &locked_folder),
            (Stage::Unpacking, true, &locked_folder),
        ] {
            // In the middle of it, and right at its end, when only the name is missing.
            for at_end in [false, true] {
                let files = Files::with_switches(Some(ledger.0.clone()), switches());
                let cancel = CancelFlag::new();
                let mut progress = |p: Progress| {
                    if p.stage == stage && p.done > 0 && (!at_end || p.done == p.total) {
                        cancel.cancel();
                    }
                };
                let mut job = Job { cancel: &cancel, progress: &mut progress };
                let me = alice();
                let got = if unlocking {
                    files.decrypt(item, &site(), &mut |_| Ok(&me), &mut job).map(|_| ())
                } else {
                    files.lock(item, &me, &mut job).map(|_| ())
                };
                assert_eq!(code(got), "cancelled", "{disk}: {stage:?} {unlocking} {at_end}");
                assert_eq!(dir.names(), before, "{disk}: {stage:?} {unlocking} {at_end}");
                assert!(ledger.names().is_empty(), "{disk}: {stage:?} {unlocking} {at_end}");
            }
        }
        let stopped = CancelFlag::new();
        stopped.cancel();
        let mut job = Job { cancel: &stopped, progress: &mut |_| panic!("it began") };
        assert_eq!(code(files.lock(&file, &alice(), &mut job)), "cancelled");
        assert_eq!(code(files.decrypt(&locked, &site(), &mut |_| panic!("it asked"), &mut job).map(|_| ())), "cancelled");
        assert_eq!(dir.names(), before);
    }
}

#[test]
fn a_stop_just_before_the_name_still_stops_it() {
    for (disk, mut switches) in disks() {
        let dir = Temp::new("late-stop");
        let file = dir.write("a.txt", "a");
        let cancel = CancelFlag::new();
        let stop = cancel.clone();
        let at = if switches.no_links && !cfg!(windows) { "placeholder" } else { "publish" };
        switches.checkpoint = Some(Box::new(move |moment, _| {
            if moment == at {
                stop.cancel();
            }
            Ok(())
        }));
        let files = Files::with_switches(None, switches);
        assert_eq!(code(files.lock(&file, &alice(), &mut Job { cancel: &cancel, progress: &mut |_| {} })), "cancelled", "{disk}");
        assert_eq!(dir.names(), ["a.txt"], "{disk}");
    }
}

#[test]
fn a_stop_once_its_there_is_too_late() {
    let dir = Temp::new("too-late");
    let file = dir.write("a.txt", "a");
    let cancel = CancelFlag::new();
    let stop = cancel.clone();
    let checkpoint: Checkpoint = Box::new(move |moment, _| {
        if moment == "published" {
            stop.cancel();
            return Err(Error::bare("test"));
        }
        Ok(())
    });
    let files = Files::with_switches(None, Switches { checkpoint: Some(checkpoint), ..Switches::default() });
    let locked = files.lock(&file, &alice(), &mut Job { cancel: &cancel, progress: &mut |_| {} }).unwrap();
    assert!(cancel.is_cancelled() && locked.exists());
}

// Disks without an exclusive rename

#[test]
#[cfg(not(windows))]
fn another_programs_file_is_never_replaced() {
    let switches = || Switches { network: true, no_unnamed_files: true, no_exclusive_rename: true, no_links: true, ..Switches::default() };
    let meddling = |meddle: fn(&Path)| Switches {
        checkpoint: Some(Box::new(move |at, path| {
            if at == "placeholder" {
                meddle(path);
            }
            Ok(())
        })),
        ..switches()
    };
    // Something writes in FileKey's empty file, or puts its own there: it keeps the name, and the next one is tried.
    let write: fn(&Path) = |path| {
        if name(path) == "a.txt.filekey" {
            fs::write(path, "theirs").unwrap();
        }
    };
    let swap: fn(&Path) = |path| {
        if name(path) == "a.txt.filekey" {
            fs::remove_file(path).unwrap();
            fs::create_dir(path).unwrap();
        }
    };
    for meddle in [write, swap] {
        let dir = Temp::new("placeholder");
        let files = Files::with_switches(None, meddling(meddle));
        let locked = lock(&files, &dir.write("a.txt", "a")).unwrap();
        assert_eq!(name(&locked), "a (2).txt.filekey");
        assert_eq!(dir.names(), ["a (2).txt.filekey", "a.txt", "a.txt.filekey"]);
        assert!(dir.at("a.txt.filekey").is_dir() || fs::read(dir.at("a.txt.filekey")).unwrap() == b"theirs");
    }
    // One that takes every name: FileKey gives up rather than leave an empty file at each.
    let dir = Temp::new("placeholders");
    let files = Files::with_switches(None, meddling(|path| fs::write(path, "theirs").unwrap()));
    assert!(message(lock(&files, &dir.write("a.txt", "a"))).ends_with("a (4).txt.filekey: another program keeps taking its name"));
    assert_eq!(dir.names().len(), 5);
    // The same for a folder that something is put in.
    let dir = Temp::new("folder-placeholder");
    fill(&dir, "Fo");
    let locked = lock(&Files::new(None), &dir.at("Fo")).unwrap();
    let files = Files::with_switches(
        None,
        meddling(|path| {
            if name(path) == "Fo (2)" {
                fs::write(path.join("theirs.txt"), "theirs").unwrap();
            }
        }),
    );
    let back = unlock(&files, &locked).unwrap();
    assert_eq!(name(&back.output), "Fo (3)");
    assert_eq!(names(&dir.at("Fo (2)")), ["theirs.txt"]);
    assert_eq!(tree(&back.output), tree(&dir.at("Fo")));
}

// What a crash leaves

/// Not a test of its own: the one below runs it in another process, which ends as a crash does.
#[test]
#[ignore = "crashes"]
fn crash() {
    let Some(what) = std::env::var_os("FILEKEY_CRASH") else { return };
    let what = what.into_string().unwrap();
    let parts: Vec<_> = what.split('|').collect();
    let [ledger, item, moment, disk] = parts[..] else { panic!("{what}") };
    let mut switches = disks().into_iter().find(|(name, _)| *name == disk).unwrap().1;
    let moment = moment.to_owned();
    switches.checkpoint = Some(Box::new(move |at, _| if at == moment { std::process::abort() } else { Ok(()) }));
    let files = Files::with_switches(Some(ledger.into()), switches);
    let item = Path::new(item);
    let _ = if item.extension() == Some(OsStr::new("filekey")) { unlock(&files, item).map(|u| u.output) } else { lock(&files, item) };
    panic!("it never got to {what}");
}

fn crash_in(ledger: &Temp, item: &Path, moment: &str, disk: &str) {
    let out = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "files::tests::crash", "--ignored", "--nocapture"])
        .env("FILEKEY_CRASH", format!("{}|{}|{moment}|{disk}", ledger.0.display(), item.display()))
        .output()
        .unwrap();
    assert!(
        !out.status.success() && !String::from_utf8_lossy(&out.stderr).contains("panicked"),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

fn leftovers(dir: &Temp) -> Vec<String> {
    dir.names().into_iter().filter(|n| scratch::is_scratch_name(OsStr::new(n))).collect()
}

#[test]
fn what_a_crash_leaves_goes_at_the_next_launch() {
    for (disk, switches) in disks() {
        let (dir, ledger) = (Temp::new("crash"), Temp::ledger());
        let file = dir.write("a.txt", vec![1u8; 300_000]);
        fill(&dir, "Fo");
        let locked = lock(&Files::new(None), &dir.at("Fo")).unwrap();
        let before = dir.names();
        let files = Files::with_switches(Some(ledger.0.clone()), switches);
        crash_in(&ledger, &file, "publish", disk);
        // On Windows a temp file goes by itself, and what's left is its record.
        let (left, recorded) = (leftovers(&dir).len(), ledger.names().len());
        assert_eq!(left, if sys::TEMP_FILES_VANISH { 0 } else { recorded }, "{disk}");
        assert_eq!(files.sweep(), Sweep { removed: left, gone: recorded - left, ..Sweep::default() }, "{disk}");
        assert_eq!((dir.names(), ledger.names().len()), (before.clone(), 0), "{disk}");

        crash_in(&ledger, &locked, "unpack", disk);
        let (left, recorded) = (leftovers(&dir).len(), ledger.names().len());
        assert!(left > 0 && (left == recorded || sys::TEMP_FILES_VANISH && left + 1 == recorded), "{disk}: {left} of {recorded}");
        assert_eq!(files.sweep(), Sweep { removed: left, gone: recorded - left, ..Sweep::default() }, "{disk}");
        assert_eq!((dir.names(), ledger.names().len()), (before, 0), "{disk}");
        assert_eq!(files.sweep(), Sweep::default());
    }
}

#[test]
fn a_leftover_is_found_where_its_folder_went() {
    if loses_what_moves() {
        return;
    }
    for disk in ["this disk", "a network disk"] {
        let (dir, ledger) = (Temp::new("moved"), Temp::ledger());
        fill(&dir, "Project/Sub/Fo");
        let locked = lock(&Files::new(None), &dir.at("Project/Sub/Fo")).unwrap();
        let files = Files::with_switches(Some(ledger.0.clone()), disks().into_iter().find(|(name, _)| *name == disk).unwrap().1);
        crash_in(&ledger, &locked, "unpack", disk);
        let left = names(&dir.at("Project/Sub")).len() - 2;
        assert!(left > 0, "{disk}");
        fs::rename(dir.at("Project"), dir.at("Renamed")).unwrap();
        // Something else at the old path is left alone.
        dir.write("Project/Sub/b.txt", "b");
        assert_eq!(files.sweep().removed, left, "{disk}");
        assert_eq!(
            (names(&dir.at("Renamed/Sub")), names(&dir.at("Project/Sub"))),
            (names_of(["Fo", "Fo.zip.filekey"]), names_of(["b.txt"]))
        );
        assert!(ledger.names().is_empty(), "{disk}");
    }
}

/// The record as it is once the disk has given every item in it another number.
fn renumber(ledger: &Temp) {
    for name in ledger.names() {
        let text = fs::read_to_string(ledger.at(&name)).unwrap();
        let [version, kind, number, rest] = text.splitn(4, ' ').collect::<Vec<_>>()[..] else { panic!("{text}") };
        ledger.write(&name, format!("{version} {kind} {number}1 {rest}"));
    }
}

#[test]
fn a_leftover_goes_from_a_disk_that_numbers_its_items_anew() {
    let (dir, ledger) = (Temp::new("renumbered"), Temp::ledger());
    let file = dir.write("a.txt", vec![1u8; 300_000]);
    fill(&dir, "Fo");
    let locked = lock(&Files::new(None), &dir.at("Fo")).unwrap();
    let before = dir.names();
    for (item, moment) in [(&file, "publish"), (&locked, "unpack")] {
        crash_in(&ledger, item, moment, NEW_NUMBERS);
        let left = leftovers(&dir).len();
        renumber(&ledger);
        let files = Files::with_switches(Some(ledger.0.clone()), Switches { loses_numbers: true, ..Switches::default() });
        let swept = files.sweep();
        assert_eq!((swept.removed, swept.refused, swept.kept), (left, 0, 0), "{moment}: {swept}");
        assert_eq!((dir.names(), ledger.names().len()), (before.clone(), 0), "{moment}");
    }
}

/// `tests/disks.sh` has this pull out a real one, with a command that connects it again.
#[test]
#[ignore = "disconnects a disk"]
fn a_leftover_goes_once_its_disk_is_connected_again() {
    let connect_again = std::env::var("FILEKEY_TEST_RECONNECT").unwrap();
    let (dir, ledger) = (Temp::new("reconnected"), Temp::ledger());
    fill(&dir, "Fo");
    let locked = lock(&Files::new(None), &dir.at("Fo")).unwrap();
    let before = dir.names();
    crash_in(&ledger, &locked, "unpack", "no unnamed files");
    assert!(!leftovers(&dir).is_empty());
    assert!(std::process::Command::new("sh").args(["-c", &connect_again]).status().unwrap().success());
    // Others are looked at first, so numbers that are given out one after another are others now.
    assert!(!tree(&dir.at("Fo")).is_empty());
    let swept = Files::new(Some(ledger.0.clone())).sweep();
    assert_eq!((dir.names(), ledger.names().len()), (before, 0), "{swept}");
}

#[test]
fn a_first_name_that_wouldnt_go_goes_at_the_next_launch() {
    if !sys::MAKES_LINKS {
        return; // a temp file is renamed there
    }
    let (dir, ledger) = (Temp::new("two-names"), Temp::ledger());
    let file = dir.write("a.txt", "a");
    let stubborn = Switches { no_unnamed_files: true, no_exclusive_rename: true, keeps_first_names: true, ..Switches::default() };
    let files = Files::with_switches(Some(ledger.0.clone()), stubborn);
    let locked = lock(&files, &file).unwrap();
    if leftovers(&dir).is_empty() {
        return; // this disk has no links
    }
    assert_eq!(ledger.names().len(), 1);
    assert_eq!(files.sweep(), Sweep { removed: 1, ..Sweep::default() });
    assert_eq!((dir.names(), ledger.names().len()), (names_of(["a.txt", "a.txt.filekey"]), 0));
    // By one that can let go of them: Linux takes a second to open a file on a Windows share by the other one of two names.
    assert_eq!(fs::read(unlock(&Files::new(None), &locked).unwrap().output).unwrap(), b"a");
}

#[test]
fn a_leftover_that_went_already_is_let_go_of() {
    let disk = "a network disk";
    let (dir, ledger) = (Temp::new("went"), Temp::ledger());
    fill(&dir, "Real/Fo");
    let locked = lock(&Files::new(None), &dir.at("Real/Fo")).unwrap();
    let files = Files::with_switches(Some(ledger.0.clone()), disks().into_iter().find(|(name, _)| *name == disk).unwrap().1);
    // Also when its folder was reached through a link.
    #[cfg(unix)]
    let linked = std::os::unix::fs::symlink("Real", dir.at("link")).is_ok();
    #[cfg(windows)]
    let linked = std::os::windows::fs::symlink_dir("Real", dir.at("link")).is_ok() && dir.at("link/Fo").is_dir(); // Wine's don't lead there
    for way in if linked { vec![dir.at("Real"), dir.at("link")] } else { vec![dir.at("Real")] } {
        crash_in(&ledger, &way.join(name(&locked)), "unpack", disk);
        for name in names(&way).iter().filter(|n| scratch::is_scratch_name(OsStr::new(n))) {
            let _ = fs::remove_dir_all(way.join(name)).or_else(|_| fs::remove_file(way.join(name)));
        }
        let recorded = ledger.names().len();
        assert!(recorded > 0);
        assert_eq!(files.sweep(), Sweep { gone: recorded, ..Sweep::default() });
        assert!(ledger.names().is_empty());
    }
}

#[test]
fn a_leftover_that_isnt_filekeys_any_more_is_left_alone() {
    let (dir, ledger) = (Temp::new("theirs"), Temp::ledger());
    fill(&dir, "Fo");
    let locked = lock(&Files::new(None), &dir.at("Fo")).unwrap();
    // On a network disk, someone else's things in the folder FileKey left stay, and the folder with them.
    let disk = "a network disk";
    let files = |disk: &str| Files::with_switches(Some(ledger.0.clone()), disks().into_iter().find(|(name, _)| *name == disk).unwrap().1);
    crash_in(&ledger, &locked, "unpack", disk);
    let left = dir.at(&leftovers(&dir).into_iter().find(|n| dir.at(n).is_dir()).unwrap());
    fs::write(left.join("notes.txt"), "theirs").unwrap();
    let swept = files(disk).sweep();
    assert_eq!((swept.refused, swept.kept, names(&left)), (1, 0, vec!["notes.txt".to_owned()]), "{swept}");
    fs::remove_dir_all(&left).unwrap();
    if !disk_of(&dir).keeps_numbers {
        return;
    }
    // On this computer's own disk, another item with its name isn't it.
    let disk = "this disk";
    crash_in(&ledger, &locked, "unpack", disk);
    let left = dir.at(&leftovers(&dir).into_iter().find(|n| dir.at(n).is_dir()).unwrap());
    fs::rename(&left, dir.at("kept")).unwrap();
    fs::create_dir(&left).unwrap();
    fs::write(left.join("notes.txt"), "theirs").unwrap();
    let swept = files(disk).sweep();
    assert_eq!((swept.refused, swept.kept, names(&left)), (1, 0, vec!["notes.txt".to_owned()]), "{swept}");
}

#[test]
fn work_under_way_is_left_alone() {
    let (dir, ledger) = (Temp::new("live"), Temp::ledger());
    let file = dir.write("big.bin", vec![1u8; 300_000]);
    let files = Files::with_switches(Some(ledger.0.clone()), Switches { no_unnamed_files: true, ..Switches::default() });
    // This copy of FileKey, and another one.
    let other = Files::new(Some(ledger.0.clone()));
    let mut swept = Vec::new();
    let mut progress = |_| swept.extend([files.sweep(), other.sweep()]);
    let locked = files.lock(&file, &alice(), &mut Job { cancel: &CancelFlag::new(), progress: &mut progress });
    assert!(locked.is_ok() && swept.len() > 2);
    assert!(swept.iter().all(|s| *s == Sweep { live: 1, ..Sweep::default() }), "{swept:?}");
    // An entry that makes no sense is let go of, once it isn't new. What isn't an entry stays.
    let damaged = "0123456789abcdef0123456789abcdef";
    for (name, bytes) in [(damaged, &b"\xFFjunk"[..]), ("notes.txt", b"junk"), (&damaged[1..], b"junk")] {
        ledger.write(name, bytes);
    }
    assert_eq!(files.sweep(), Sweep { live: 1, ..Sweep::default() });
    for name in ledger.names() {
        set_modified(&ledger.at(&name), SystemTime::now() - Duration::from_secs(120));
    }
    // A disk that a program shows (FUSE) lets go of a lock a moment after its file is closed.
    let settled = (0..100).map(|_| files.sweep()).inspect(|_| std::thread::sleep(Duration::from_millis(10))).find(|s| s.live == 0);
    assert_eq!(settled, Some(Sweep { refused: 1, ..Sweep::default() }));
    assert_eq!(ledger.names(), [&damaged[1..], "notes.txt"]);
}

#[test]
fn work_that_starts_while_another_copy_looks_is_left_alone() {
    let (dir, ledger) = (Temp::new("looked-at"), Temp::ledger());
    let (files, other) = (Files::new(Some(ledger.0.clone())), Files::new(Some(ledger.0.clone())));
    let folder = sys::Dir::open(&dir.0).unwrap();
    let done = CancelFlag::new();
    std::thread::scope(|scope| {
        for _ in 0..2 {
            scope.spawn(|| {
                while !done.is_cancelled() {
                    other.sweep();
                }
            });
        }
        let ended = std::time::Instant::now() + Duration::from_secs(1);
        let mut taken = 0;
        while std::time::Instant::now() < ended {
            let name = scratch::scratch_name().unwrap();
            let made = sys::stat(folder.new_file(&name).unwrap()).unwrap();
            let entry = files.record(&dir.0.join(&name), &made, sys::disk_identity(&folder)).unwrap().unwrap();
            std::thread::sleep(Duration::from_micros(200));
            taken += u32::from(folder.remove_file(&name).is_err());
            entry.strike(&folder);
        }
        done.cancel();
        assert_eq!(taken, 0);
    });
    assert!(ledger.names().is_empty());
}

#[test]
fn nothing_is_written_without_a_record() {
    let (dir, ledger) = (Temp::new("no-record"), Temp::ledger());
    let file = dir.write("a.txt", "a");
    // The record's folder comes back when something cleared it away...
    fs::remove_dir(&ledger.0).unwrap();
    let files = |ledger: PathBuf| Files::with_switches(Some(ledger), Switches { no_unnamed_files: true, ..Switches::default() });
    let locked = lock(&files(ledger.0.clone()), &file).unwrap();
    assert!(ledger.0.is_dir());
    fs::remove_file(locked).unwrap();
    // ...and when it can't be made, nothing is locked.
    let blocked = ledger.write("blocked", "");
    let failed = lock(&files(blocked), &file);
    assert!(code(failed.clone()) == "ledger_failed" && message(failed).starts_with("FileKey can't write in its own folder: "));
    assert_eq!(dir.names(), ["a.txt"]);
}

// Locked folders' zips, unlocked

/// Lock bytes for oneself.
fn encrypt_own(who: &Identity, bytes: &[u8], metadata: &Metadata) -> Vec<u8> {
    let mut out = Vec::new();
    let mut write = |bytes: &[u8]| {
        out.extend_from_slice(bytes);
        Ok(())
    };
    format::self_encrypt(who, &crate::MemorySource(bytes), metadata, &mut |_| Ok(()), &mut write).unwrap();
    out
}

/// Lock bytes as a folder's zip, from oneself or from someone else, and unlock that in a folder of its own.
fn unlock_zip(files: &Files, zip: &[u8], foreign: bool) -> (Temp, Result<Unlocked>) {
    let dir = Temp::new("zip");
    let metadata = Metadata {
        filename: "Top.zip".into(),
        mime_type: "application/zip".into(),
        extras: vec![(unpack::BUNDLE_KEY.into(), unpack::BUNDLE_FOLDER.to_vec())],
        ..Metadata::default()
    };
    let bytes = if foreign { encrypt_for(&bob(), &alice(), zip, &metadata) } else { encrypt_own(&alice(), zip, &metadata) };
    let path = dir.write("Top.zip.filekey", bytes);
    let unlocked = unlock(files, &path);
    (dir, unlocked)
}

#[derive(Clone)]
struct Item {
    name: Vec<u8>,
    data: Vec<u8>,
    mode: u32,
    host: u16,
    method: u16,
    flags: Option<u16>,
    local_flags: Option<u16>,
    local_name: Option<Vec<u8>>,
    crc: Option<u32>,
    size: Option<u32>,
    /// The sizes come after the data: with the signature or without, and with which checksum.
    after: Option<(bool, Option<u32>)>,
    /// Both sizes in a ZIP64 field.
    sizes64: Option<(u64, u64)>,
    /// Only 4 bytes of the place in one.
    short64: bool,
    time: (u16, u16),
}

fn item(name: impl AsRef<[u8]>, data: impl AsRef<[u8]>) -> Item {
    let name = name.as_ref().to_vec();
    Item {
        mode: if name.ends_with(b"/") { 0o040755 } else { 0o100644 },
        name,
        data: data.as_ref().to_vec(),
        host: 3,
        method: 0,
        flags: None,
        local_flags: None,
        local_name: None,
        crc: None,
        size: None,
        after: None,
        sizes64: None,
        short64: false,
        time: (3 << 11 | 4 << 5 | 3, 44 << 9 | 1 << 5 | 2),
    }
}

fn link(name: &str, target: impl AsRef<[u8]>) -> Item {
    Item { mode: 0o120755, ..item(name, target) }
}

#[derive(Default)]
struct Broken {
    comment: &'static [u8],
    zip64: bool,
    count64_off: u64,
    gap_after: Option<usize>,
    reversed: bool,
    first_twice: bool,
    after_directory: &'static [u8],
}

fn build(items: &[Item], broken: &Broken) -> Vec<u8> {
    fn put(out: &mut Vec<u8>, fields: &[(u64, usize)]) {
        for (n, width) in fields {
            out.extend_from_slice(&n.to_le_bytes()[..*width]);
        }
    }
    let mut out = Vec::new();
    let mut records = Vec::new();
    for (i, e) in items.iter().enumerate() {
        let flags = e.flags.unwrap_or(if e.name.is_ascii() { 0 } else { 0x800 } | if e.after.is_some() { 8 } else { 0 });
        let crc = e.crc.unwrap_or_else(|| crc32fast::hash(&e.data));
        let (packed, size, at) = (e.data.len() as u64, u64::from(e.size.unwrap_or(e.data.len() as u32)), out.len() as u64);
        let local_name = e.local_name.as_ref().unwrap_or(&e.name);
        let (local_crc, local_packed, local_size) = if e.after.is_some() { (0, 0, 0) } else { (crc, packed, size) };
        put(&mut out, &[(0x0403_4B50, 4), (20, 2), (e.local_flags.unwrap_or(flags).into(), 2), (e.method.into(), 2)]);
        put(&mut out, &[(e.time.0.into(), 2), (e.time.1.into(), 2), (local_crc.into(), 4), (local_packed, 4), (local_size, 4)]);
        put(&mut out, &[(local_name.len() as u64, 2), (0, 2)]);
        out.extend_from_slice(local_name);
        out.extend_from_slice(&e.data);
        if let Some((signed, wrong)) = e.after {
            if signed {
                put(&mut out, &[(0x0807_4B50, 4)]);
            }
            put(&mut out, &[(wrong.unwrap_or(crc).into(), 4), (packed, 4), (size, 4)]);
        }
        if broken.gap_after == Some(i) {
            out.extend_from_slice(b"junk");
        }
        let mut extra = Vec::new();
        let (mut packed32, mut size32, mut at32) = (packed, size, at);
        if e.short64 {
            put(&mut extra, &[(1, 2), (4, 2), (at, 4)]);
            at32 = u64::MAX;
        }
        if let Some((a, b)) = e.sizes64 {
            put(&mut extra, &[(1, 2), (16, 2), (a, 8), (b, 8)]);
            (packed32, size32) = (u64::MAX, u64::MAX);
        }
        let mut r = Vec::new();
        put(&mut r, &[(0x0201_4B50, 4), (u64::from(e.host << 8 | 30), 2), (20, 2), (flags.into(), 2), (e.method.into(), 2)]);
        put(&mut r, &[(e.time.0.into(), 2), (e.time.1.into(), 2), (crc.into(), 4), (packed32, 4), (size32, 4)]);
        put(&mut r, &[(e.name.len() as u64, 2), (extra.len() as u64, 2), (0, 2), (0, 2), (0, 2)]);
        put(&mut r, &[(u64::from(e.mode) << 16 | if e.name.ends_with(b"/") { 0x10 } else { 0 }, 4), (at32, 4)]);
        r.extend_from_slice(&e.name);
        r.extend_from_slice(&extra);
        records.push(r);
    }
    if broken.reversed {
        records.reverse();
    }
    if broken.first_twice {
        records.insert(1, records[0].clone());
    }
    let start = out.len() as u64;
    let count = records.len() as u64;
    out.extend(records.concat());
    out.extend_from_slice(broken.after_directory);
    let size = out.len() as u64 - start;
    let (mut count16, mut size32, mut start32) = (count, size, start);
    if broken.zip64 {
        let end = out.len() as u64;
        put(
            &mut out,
            &[
                (0x0606_4B50, 4),
                (44, 8),
                (3 << 8 | 45, 2),
                (45, 2),
                (0, 4),
                (0, 4),
                (count, 8),
                (count + broken.count64_off, 8),
                (size, 8),
                (start, 8),
            ],
        );
        put(&mut out, &[(0x0706_4B50, 4), (0, 4), (end, 8), (1, 4)]);
        (count16, size32, start32) = (0xFFFF, u64::MAX, u64::MAX);
    }
    put(
        &mut out,
        &[(0x0605_4B50, 4), (0, 2), (0, 2), (count16, 2), (count16, 2), (size32, 4), (start32, 4), (broken.comment.len() as u64, 2)],
    );
    out.extend_from_slice(broken.comment);
    out
}

fn top() -> Vec<Item> {
    vec![item("Top/", ""), item("Top/a.txt", "hi"), Item { mode: 0o100755, ..item("Top/sub/b.sh", "run") }, item("Top/empty/", "")]
}

/// What a zip gives when it's from oneself, and when it's from someone else. That one comes back only on a disk that can mark it
/// as downloaded.
#[derive(Debug)]
struct Outcome(&'static str, Option<&'static str>);

impl PartialEq<(&'static str, &'static str)> for Outcome {
    fn eq(&self, (own, foreign): &(&'static str, &'static str)) -> bool {
        self.0 == *own && self.1.is_none_or(|code| code == *foreign)
    }
}

fn outcome(items: &[Item], broken: Broken) -> Outcome {
    let zip = build(items, &broken);
    let files = Files::new(None);
    let [own, foreign] = [false, true].map(|foreign| {
        let (dir, unlocked) = unlock_zip(&files, &zip, foreign);
        if foreign && !marks(&dir) {
            assert_eq!((code(unlocked), dir.names()), ("no_quarantine", names_of(["Top.zip.filekey"])));
            return None;
        }
        let unlocked = unlocked.unwrap();
        let (is_folder, reason) = (unlocked.is_folder, unlocked.zip_reason.as_ref().map(|r| r.code));
        assert_eq!(is_folder, reason.is_none());
        let expected = if is_folder { "Top" } else { "Top.zip" };
        assert_eq!(name(&unlocked.output), expected, "{reason:?}");
        assert_eq!(dir.names().len(), 2, "{:?}", dir.names());
        if !is_folder {
            assert_eq!(fs::read(&unlocked.output).unwrap(), zip);
        }
        Some(reason.unwrap_or("folder"))
    });
    Outcome(own.unwrap(), foreign)
}

fn with_top(more: impl IntoIterator<Item = Item>) -> Vec<Item> {
    std::iter::once(item("Top/", "")).chain(more).collect()
}

const FOLDER: (&str, &str) = ("folder", "folder");

fn both(code: &'static str) -> (&'static str, &'static str) {
    (code, code)
}

#[test]
fn zips_filekey_and_the_web_make_are_unpacked() {
    assert_eq!(outcome(&top(), Broken::default()), FOLDER);
    assert_eq!(outcome(&top(), Broken { zip64: true, ..Broken::default() }), FOLDER);
    let after = |name: &str, signed| Item { after: Some((signed, None)), ..item(name, "hi") };
    assert_eq!(outcome(&[after("Top/a.txt", true), after("Top/b.txt", false)], Broken::default()), FOLDER);
    assert_eq!(outcome(&[item("Top/", "")], Broken::default()), FOLDER);
    assert_eq!(outcome(&[item("Top/x/y/z.txt", "deep")], Broken::default()), FOLDER);
    assert_eq!(outcome(&with_top([Item { sizes64: Some((2, 2)), ..item("Top/a.txt", "hi") }]), Broken::default()), FOLDER);
    assert_eq!(outcome(&with_top([item("Top/a.txt", "hi"), item("Top/._a.txt", "not its attributes")]), Broken::default()), FOLDER);
    // Made on DOS or Windows, it has no Unix type to go by.
    assert_eq!(outcome(&with_top([Item { host: 0, mode: 0, ..item("Top/a.txt", "hi") }]), Broken::default()), FOLDER);
}

#[test]
#[cfg(unix)]
fn only_your_own_programs_and_links_come_back_as_they_were() {
    let files = Files::new(None);
    let zip = build(&top(), &Broken::default());
    let (dir, unlocked) = unlock_zip(&files, &zip, false);
    let keeps = keeps_modes(&dir);
    let runs = |out: &Path| [mode(&out.join("sub/b.sh")), mode(&out.join("a.txt")), mode(&out.join("sub"))];
    assert!(!keeps || runs(&unlocked.unwrap().output) == [0o700, 0o600, 0o700]);
    let (_dir, unlocked) = unlock_zip(&files, &zip, true);
    assert!(!keeps || runs(&unlocked.unwrap().output) == [0o600, 0o600, 0o700]);

    let links = with_top([item("Top/a.txt", "hi"), link("Top/in", "a.txt"), link("Top/out", "/etc/hosts"), link("Top/up", "..")]);
    let holds_links = std::os::unix::fs::symlink("x", Temp::new("a-link").at("y")).is_ok();
    assert_eq!(outcome(&links, Broken::default()), (if holds_links { "folder" } else { "no_links_here" }, "links"));
    if holds_links {
        let (_dir, unlocked) = unlock_zip(&files, &build(&links, &Broken::default()), false);
        let out = unlocked.unwrap().output;
        assert_eq!(fs::read_link(out.join("out")).unwrap(), Path::new("/etc/hosts"));
        assert_eq!(fs::read_link(out.join("up")).unwrap(), Path::new(".."));
    }
}

#[test]
fn times_come_back_and_dates_that_arent_dont() {
    use chrono::TimeZone;
    let day = |y: u16, m: u16, d: u16| (y - 1980) << 9 | m << 5 | d;
    let at = |name: &str, time, date| Item { time: (time, date), ..item(name, "x") };
    let items = with_top([
        at("Top/leap.txt", 3 << 11, day(2024, 2, 29)),
        at("Top/feb31.txt", 0, day(2024, 2, 31)),
        at("Top/feb29.txt", 0, day(2023, 2, 29)),
        at("Top/month13.txt", 0, day(2024, 13, 1)),
        at("Top/day0.txt", 0, day(2024, 1, 0)),
        at("Top/hour24.txt", 24 << 11, day(2024, 1, 1)),
    ]);
    let (dir, unlocked) = unlock_zip(&Files::new(None), &build(&items, &Broken::default()), false);
    let out = unlocked.unwrap().output;
    if !sets_times(&dir) {
        return;
    }
    let secs = |name: &str| fs::metadata(out.join(name)).unwrap().modified().unwrap().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
    assert_eq!(secs("leap.txt"), chrono::Local.with_ymd_and_hms(2024, 2, 29, 3, 0, 0).unwrap().timestamp());
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
    for odd in ["feb31.txt", "feb29.txt", "month13.txt", "day0.txt", "hour24.txt"] {
        assert!((now - secs(odd)).abs() < 60, "{odd}");
    }
    assert_eq!(secs(""), chrono::Local.with_ymd_and_hms(2024, 1, 2, 3, 4, 6).unwrap().timestamp());
}

#[test]
fn names_that_arent_safe_bring_the_zip_back() {
    let bad = |name: &str| outcome(&with_top([item(name, "x")]), Broken::default());
    for name in ["Top/../evil.txt", "Top/a\0b.txt", "Top//x.txt", "/Top/x.txt"] {
        assert_eq!(bad(name), both("unsafe_name"), "{name:?}");
    }
    for name in ["a\\b.txt", "a\u{1}b.txt"] {
        // Not every disk that Linux reaches takes these.
        let dir = Temp::new("names");
        let holds = disk_of(&dir).names == names::NameRules::UNIX && fs::write(dir.at(name), "").is_ok() && dir.names() == [name];
        assert_eq!(bad(&format!("Top/{name}")), (if holds { "folder" } else { "disk_name" }, "unsafe_name"), "{name:?}");
    }
    assert_eq!(bad("Top/invoice\u{202E}txt.exe"), ("folder", "unsafe_name"));
    assert_eq!(outcome(&with_top([Item { flags: Some(0), ..item("Top/Café.txt", "x") }]), Broken::default()), both("unsafe_name"));
    assert_eq!(bad(&format!("Top/{}x.txt", "d/".repeat(99))), both("unsafe_name"));
    assert_eq!(bad(&format!("Top/{}", "L".repeat(256))), both("disk_name"));
    let through = with_top([link("Top/L", "/tmp"), item("Top/L/x.txt", "x")]);
    assert_eq!(outcome(&through, Broken::default()), (if cfg!(windows) { "no_links_here" } else { "unsafe_name" }, "links"));
    let nul = with_top([link("Top/L", "a\0b")]);
    assert_eq!(outcome(&nul, Broken::default()), (if cfg!(windows) { "no_links_here" } else { "unsafe_name" }, "links"));
}

#[test]
fn names_a_windows_disk_cant_hold_bring_the_zip_back() {
    let files = Files::with_switches(None, Switches { windows_names: true, ..Switches::default() });
    let reason = |name: &str| {
        let (_dir, unlocked) = unlock_zip(&files, &build(&with_top([item(name, "x")]), &Broken::default()), false);
        unlocked.unwrap().zip_reason.map_or("folder", |r| r.code)
    };
    for name in ["Top/a:b", "Top/what?", "Top/dot./x", "Top/space ", "Top/NUL.txt", "Top/a|b"] {
        assert_eq!(reason(name), "disk_name", "{name}");
    }
    assert_eq!(reason("Top/fine.txt"), "folder");
    // A single file is only renamed.
    let dir = Temp::new("windows-name");
    let metadata = Metadata { filename: "12:30?.txt".into(), ..Metadata::default() };
    let locked = dir.write("x.filekey", encrypt_own(&alice(), b"x", &metadata));
    assert_eq!(name(&unlock(&files, &locked).unwrap().output), "12_30_.txt");
}

#[test]
fn two_items_with_one_name_bring_the_zip_back() {
    let two = |a: &str, b: &str| outcome(&with_top([item(a, "1"), item(b, "2")]), Broken::default());
    assert_eq!(two("Top/a.txt", "Top/a.txt"), both("same_name"));
    assert_eq!(two("Top/a", "Top/a/b.txt"), both("same_name"));
    assert_eq!(two("Top/a/b.txt", "Top/a"), both("same_name"));
    assert_eq!(outcome(&with_top([item("Top/", "")]), Broken::default()), both("same_name"));
    // A folder may be listed after what's in it, but once.
    let late = |n: usize| outcome(&[vec![item("Top/a/b.txt", "1")], vec![item("Top/a/", ""); n]].concat(), Broken::default());
    assert_eq!(late(1), FOLDER);
    assert_eq!(late(2), both("same_name"));
    // Where case doesn't count, these are one name.
    let dir = Temp::new("case");
    dir.write("a", "");
    let one = dir.at("A").exists();
    assert_eq!(two("Top/A/x.txt", "Top/a/y.txt"), if one { both("same_name") } else { FOLDER });
}

#[test]
fn zips_of_any_other_kind_come_back_as_they_are() {
    let refused = both("not_unpackable");
    let one = |e: Item| outcome(&with_top([e]), Broken::default());
    let a = || item("Top/a.txt", "hi");
    assert_eq!(outcome(&[item("A/", ""), item("B/", "")], Broken::default()), refused);
    assert_eq!(outcome(&[item("x.txt", "x")], Broken::default()), refused);
    assert_eq!(outcome(&[], Broken::default()), refused);
    assert_eq!(one(Item { method: 8, ..a() }), refused);
    assert_eq!(one(Item { flags: Some(1), ..a() }), refused);
    assert_eq!(one(Item { size: Some(5), ..a() }), refused);
    assert_eq!(one(Item { local_name: Some(b"Top/b.txt".to_vec()), ..a() }), refused);
    assert_eq!(one(Item { local_flags: Some(0x800), ..a() }), refused);
    assert_eq!(one(Item { after: Some((true, Some(1))), ..a() }), refused);
    assert_eq!(one(Item { short64: true, ..a() }), refused);
    assert_eq!(one(Item { sizes64: Some((2, 3)), ..a() }), refused);
    assert_eq!(one(Item { mode: 0o020644, ..item("Top/dev", "") }), refused);
    assert_eq!(one(Item { mode: 0o010644, ..item("Top/pipe", "") }), refused);
    assert_eq!(one(item("Top/d/", "x")), refused);
    assert_eq!(one(link("Top/L", "x".repeat(1025))), refused);
    assert_eq!(outcome(&top(), Broken { zip64: true, count64_off: 1, ..Broken::default() }), refused);
    assert_eq!(outcome(&top(), Broken { comment: b"PK\x05\x06 not the end", ..Broken::default() }), refused);
    assert_eq!(outcome(&top(), Broken { first_twice: true, ..Broken::default() }), refused);
    assert_eq!(outcome(&top(), Broken { gap_after: Some(1), ..Broken::default() }), refused);
    assert_eq!(outcome(&top(), Broken { reversed: true, ..Broken::default() }), refused);
    assert_eq!(outcome(&top(), Broken { after_directory: &[0; 46], ..Broken::default() }), refused);
    // Few entries, but with 31 folders and files between them.
    let few = Files::with_switches(None, Switches { most_zip_entries: Some(10), ..Switches::default() });
    let implied: Vec<_> = (0..5).map(|i| item(format!("Top/a{i}/b/c/d/e/f.txt"), "x")).collect();
    assert_eq!(unlock_zip(&few, &build(&implied, &Broken::default()), false).1.unwrap().zip_reason.unwrap().code, "not_unpackable");
}

#[test]
fn damage_is_found_as_the_folder_is_built() {
    let bad = Item { crc: Some(12345), ..item("Top/b.txt", "yo") };
    assert_eq!(outcome(&with_top([item("Top/a.txt", "hi"), bad]), Broken::default()), both("checksum"));
}

#[test]
fn no_room_for_the_folder_brings_the_zip_back() {
    let files =
        |after| Files::with_switches(None, Switches { fail_write: Some((io::ErrorKind::StorageFull, after)), ..Switches::default() });
    let zip = build(&with_top([item("Top/a.txt", "hi"), item("Top/b.txt", vec![5; 3_000_000])]), &Broken::default());
    for after in [0, 2, 1_500_000] {
        let (dir, unlocked) = unlock_zip(&files(after), &zip, false);
        let unlocked = unlocked.unwrap();
        assert_eq!(unlocked.zip_reason.unwrap().message, "there isn't room on this disk to unpack it");
        assert_eq!(dir.names(), ["Top.zip", "Top.zip.filekey"]);
    }
    assert!(unlock_zip(&files(4_000_000), &zip, false).1.unwrap().is_folder);
    // Any other trouble is the unlock's, and then nothing comes back.
    let broken = Files::with_switches(None, Switches { fail_write: Some((io::ErrorKind::TimedOut, 2)), ..Switches::default() });
    let (dir, unlocked) = unlock_zip(&broken, &zip, false);
    assert!(message(unlocked).starts_with("can't write a file: "));
    assert_eq!(dir.names(), ["Top.zip.filekey"]);
}

#[test]
fn what_cant_be_marked_comes_back_only_when_its_yours() {
    let zip = build(&top(), &Broken::default());
    let none = Files::with_switches(None, Switches { no_marks: true, ..Switches::default() });
    let (_dir, own) = unlock_zip(&none, &zip, false);
    let own = own.unwrap();
    assert!(own.is_folder && !own.marked);
    let (dir, foreign) = unlock_zip(&none, &zip, true);
    assert_eq!(code(foreign), "no_quarantine");
    assert_eq!(dir.names(), ["Top.zip.filekey"]);
    let inside = Files::with_switches(None, Switches { no_marks_in_folders: true, ..Switches::default() });
    let (_dir, own) = unlock_zip(&inside, &zip, false);
    let own = own.unwrap();
    assert!(own.is_folder && !own.marked);
    let (dir, foreign) = unlock_zip(&inside, &zip, true);
    if marks(&dir) {
        let foreign = foreign.unwrap();
        assert!(foreign.marked && foreign.zip_reason.unwrap().code == "quarantine");
    }
}

#[test]
fn only_a_marked_zip_is_unpacked() {
    let dir = Temp::new("unmarked");
    let files = Files::new(None);
    let zip = build(&top(), &Broken::default());
    let as_file = |filename: &str, mime: &str, extras: Vec<(String, Vec<u8>)>| {
        let metadata = Metadata { filename: filename.into(), mime_type: mime.into(), extras, ..Metadata::default() };
        let path = dir.write("x.filekey", encrypt_own(&alice(), &zip, &metadata));
        let unlocked = unlock(&files, &path).unwrap();
        (unlocked.is_folder, unlocked.zip_reason)
    };
    let mark = |value: &str| vec![(unpack::BUNDLE_KEY.to_owned(), value.as_bytes().to_vec())];
    assert_eq!(as_file("Top.zip", "application/zip", mark("folder")), (true, None));
    assert_eq!(as_file("Top.zip", "application/zip", vec![]), (false, None));
    assert_eq!(as_file("Top.zip", "application/zip", mark("folders")), (false, None));
    assert_eq!(as_file("Top.zip", "application/x-zip", mark("folder")), (false, None));
    assert_eq!(as_file("Top.txt", "application/zip", mark("folder")), (false, None));
    let keep = Files::with_switches(None, Switches { keep_zipped: true, ..Switches::default() });
    fill(&dir, "Fo");
    let locked = lock(&files, &dir.at("Fo")).unwrap();
    assert_eq!(name(&unlock(&keep, &locked).unwrap().output), "Fo.zip");
}

#[test]
fn a_reason_reads_after_because() {
    use unpack::ZipReason as R;
    let all = [
        R::UNSAFE_NAME,
        R::SAME_NAME,
        R::LINKS,
        R::NO_LINKS_HERE,
        R::NOT_UNPACKABLE,
        R::CHECKSUM,
        R::DISK_NAME,
        R::NO_SPACE,
        R::NO_MARKS,
        R::NO_FOLDERS,
    ];
    assert_eq!(all.iter().map(|r| r.code).collect::<HashSet<_>>().len(), all.len());
    for reason in all {
        let m = reason.message;
        assert!((m.starts_with(char::is_lowercase) || m.starts_with("FileKey ")) && !m.ends_with('.') && !m.contains('_'), "{m}");
        assert_eq!(reason.clone().with("x").message, m);
    }
}

// Recovery files

#[test]
fn a_recovery_file_gives_its_code_and_writes_nothing() {
    let dir = Temp::new("recovery");
    let files = Files::new(None);
    let (main, backup) = (alice(), bob());
    let file = dir.write("FileKey recovery code.txt.filekey", recovery_file_bytes(&main, &backup).unwrap());
    let open =
        |who: &Identity| files.decrypt(&file, &site(), &mut |_| Ok(who), &mut Job { cancel: &CancelFlag::new(), progress: &mut |_| {} });
    match open(&backup).unwrap() {
        Decrypted::RecoveryFile(held) => assert!(held.identity.is(&main) && *held.words == *main.recovery_words()),
        Decrypted::File(_) => panic!("it was saved"),
    }
    assert_eq!(code(open(&main)), "auth_failed");
    let read = |path: &Path, who: &Identity| files.open_recovery_file(path, &site(), who, &CancelFlag::new());
    assert!(read(&file, &backup).unwrap().identity.is(&main));
    assert_eq!(code(read(&file, &main)), "auth_failed");
    assert_eq!(dir.names().len(), 1);
    let note = files.lock(&dir.write("note.txt", "note"), &backup, &mut Job { cancel: &CancelFlag::new(), progress: &mut |_| {} }).unwrap();
    assert_eq!(message(read(&note, &backup)), "note.txt.filekey isn't a recovery file");
}

#[test]
fn a_damaged_recovery_file_is_refused() {
    let (main, backup) = (alice(), bob());
    let words = main.recovery_words();
    let good = format!("FileKey recovery code\n\n{}\n\nThen delete this file.\n", *words);
    let made = |text: &[u8], code: &str| {
        let extras = vec![("filekey.recovery-code".to_owned(), code.as_bytes().to_vec())];
        let metadata = Metadata { filename: RECOVERY_FILE_NAME.into(), mime_type: "text/plain".into(), extras, ..Metadata::default() };
        encrypt_own(&backup, text, &metadata)
    };
    let own = main.recovery_code();
    let elsewhere = Identity::from_master_prk(main.master_prk(), &Namespace::new("example.com").unwrap()).unwrap().recovery_code();
    let mut cut = recovery_file_bytes(&main, &backup).unwrap();
    cut.truncate(cut.len() - 5);
    let cases = [
        ("a code that isn't one", made(good.as_bytes(), "fkeyrec1notacode")),
        ("a code in capitals", made(good.as_bytes(), &own.to_uppercase())),
        ("a code for another site", made(good.as_bytes(), &elsewhere)),
        ("no line of the words", made(b"FileKey recovery code\n", &own)),
        ("the words twice", made(format!("{good}{}\n", *words).as_bytes(), &own)),
        ("another passkey's words", made(format!("{}\n", *someone(3).recovery_words()).as_bytes(), &own)),
        ("Windows line endings", made(good.replace('\n', "\r\n").as_bytes(), &own)),
        ("one carriage return", made(format!("{good}note\rmore\n").as_bytes(), &own)),
        ("too much in it", made(format!("{good}{}", " ".repeat(4100)).as_bytes(), &own)),
        ("contents that aren't text", made(&[good.as_bytes(), b"\xFF\xFE"].concat(), &own)),
        ("its end missing", cut),
    ];
    let files = Files::new(None);
    for (what, bytes) in cases {
        let dir = Temp::new("damaged");
        let file = dir.write("r.filekey", bytes);
        assert_eq!(code(unlock_as(&files, &file, &backup)), "recovery_damaged", "{what}");
        assert_eq!(dir.names(), ["r.filekey"], "{what}");
    }
    let dir = Temp::new("undamaged");
    assert_eq!(code(unlock_as(&files, &dir.write("r.filekey", made(good.as_bytes(), &own)), &backup)), "recovery_file");
}

#[test]
fn a_recovery_file_is_checked_before_its_named() {
    let dir = Temp::new("staged");
    let files = Files::new(None);
    let (main, backup, stranger) = (alice(), bob(), someone(0xC3));
    let Ok(folder) = files.recovery_folder(&dir.0) else {
        return; // this disk can't take one
    };
    let mut staged = folder.stage(&main, &backup).unwrap();
    if !sys::TEMP_FILES_VANISH {
        assert!(dir.names().is_empty());
    }
    assert_eq!(code(staged.check(&backup, &main, &site())), "ok");
    assert_eq!(
        message(staged.check(&stranger, &main, &site())),
        "the backup key's answer doesn't open the file just written (auth_failed)"
    );
    assert_eq!(message(staged.check(&backup, &stranger, &site())), "the file holds another passkey's code");
    let first = staged.publish(&CancelFlag::new()).unwrap();
    assert_eq!(dir.names(), ["FileKey recovery code.txt.filekey"]);
    let bytes = fs::read(&first).unwrap();
    assert_eq!(code(unlock_as(&files, &first, &backup)), "recovery_file");
    let second = folder.stage(&main, &backup).unwrap().publish(&CancelFlag::new()).unwrap();
    assert_eq!(name(&second), "FileKey recovery code (2).txt.filekey");
    assert_eq!(fs::read(&first).unwrap(), bytes);
    drop(folder.stage(&main, &backup).unwrap());
    let stopped = CancelFlag::new();
    stopped.cancel();
    let mut staged = folder.stage(&main, &backup).unwrap();
    assert_eq!(code(staged.publish(&stopped)), "cancelled");
    assert_eq!(dir.names().iter().filter(|name| !super::scratch::is_scratch_name(name.as_ref())).count(), 2);
    // One that couldn't have its name can be tried again.
    assert_eq!(name(&staged.publish(&CancelFlag::new()).unwrap()), "FileKey recovery code (3).txt.filekey");
}

/// Files that fail this way at a moment, once.
fn failing_at(moment: &'static str, code: &'static str) -> Files {
    let failed = AtomicBool::new(false);
    let check =
        move |at: &str, _: &Path| if at == moment && !failed.swap(true, Ordering::Relaxed) { Err(Error::bare(code)) } else { Ok(()) };
    Files::with_switches(None, Switches { checkpoint: Some(Box::new(check)), ..Switches::default() })
}

#[test]
fn a_recovery_file_the_disk_couldnt_write_is_never_named() {
    let dir = Temp::new("unwritten");
    let (main, backup) = (alice(), bob());
    // A disk says so once, and then no more of the same file.
    let files = failing_at("sync", "write_failed");
    let Ok(folder) = files.recovery_folder(&dir.0) else { return };
    assert_eq!(code(folder.stage(&main, &backup).map(drop)), "write_failed");
    assert!(dir.names().is_empty());
    let mut staged = folder.stage(&main, &backup).unwrap();
    assert_eq!(code(staged.check(&backup, &main, &site())), "ok");
    assert_eq!(name(&staged.publish(&CancelFlag::new()).unwrap()), "FileKey recovery code.txt.filekey");
}

#[test]
fn a_disk_that_cant_read_a_recovery_file_is_said_as_that() {
    let (dir, main, backup) = (Temp::new("unreadable"), alice(), bob());
    let files = failing_at("read back", "read_failed");
    if let Ok(folder) = files.recovery_folder(&dir.0) {
        let staged = folder.stage(&main, &backup).unwrap();
        assert_eq!(code(staged.check(&backup, &main, &site())), "read_failed");
        assert_eq!(code(staged.check(&backup, &main, &site())), "ok");
    }
    // Its start can be read, and the rest can't.
    struct Bad(Vec<u8>, u64);
    impl ByteSource for Bad {
        fn size(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_at(&self, offset: u64, buf: &mut [u8]) -> Result<usize> {
            if offset + buf.len() as u64 > self.1 { Err(Error::bare("read_failed")) } else { MemorySource(&self.0).read_at(offset, buf) }
        }
    }
    let bytes = recovery_file_bytes(&main, &backup).unwrap();
    let all = bytes.len() as u64;
    let mut source = Bad(bytes, all);
    let opened = format::open_head(&source, &site(), &mut |_| Ok(&backup)).unwrap();
    let read = |source: &Bad| code(recovery_file::read(source, &opened, &site(), &CancelFlag::new()));
    assert_eq!(read(&source), "ok");
    source.1 = all - 1;
    assert_eq!(read(&source), "read_failed");
}

#[test]
fn only_some_folders_take_a_recovery_file() {
    let dir = Temp::new("recovery-folder");
    let refused = Files::with_switches(None, Switches { no_unnamed_files: true, network: true, ..Switches::default() });
    let words = "FileKey can't save a recovery file there. Choose a folder on this computer; you can copy the file to the drive afterward";
    assert_eq!(message(refused.recovery_folder(&dir.0)), words);
    assert_eq!(code(Files::new(None).recovery_folder(&dir.at("missing"))), "not_found");
}
