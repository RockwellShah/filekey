# FileKey for Windows and Linux

One app for both systems, written in Rust after [FileKey for Mac](../mac). It uses the same passkey as [filekey.app](https://filekey.app/web/) and the Mac app, and files go every way between them. Right-click any file or folder to encrypt it, and double-click an encrypted one to decrypt it.

It needs Windows 11 (22H2 or later, for passkeys), or a Linux desktop about as new as Ubuntu 22.04. Both x64 and ARM.

## What's where

| Path | What |
|---|---|
| `core/` | The file format, recovery codes, and everything about files, folders and disks. No windows and no passkeys. |
| `passkeys/` | Asks for a filekey.app passkey. On Windows that's Windows' own passkey window. Linux has none, so there FileKey asks a USB security key and a phone (by QR code) itself. |
| `app/` | The program. `src/app/` is what it does, `src/views/` and `ui/` are its windows ([Slint](https://slint.dev)), and `src/system/` is what each system does its own way. |
| `explorer/` | The library that brings FileKey into the right-click menu of Windows' File Explorer. |
| `windows/`, `linux/` | The installer for Windows, and the packages for Linux. |
| `icons/`, `licenses/` | FileKey's icons, and what collects the licenses of the libraries in it. |
| `tests/` | What's tested from the outside: installing it, other kinds of disks, and files that go between FileKey's apps. |

Most files say at their top what they're for.

## Build

With [Rust](https://rustup.rs), and on Linux with `libdbus-1-dev`, `libfontconfig1-dev` and `pkg-config` too:

```bash
cargo run -p filekey
```

`cargo build --release` makes the program that people get. `cargo run --example gallery -- FOLDER` saves a picture of every window.

## Test

```bash
cargo test --workspace
```

That includes FileKey from end to end: `app/tests/app/` presses the buttons in its real windows and works on real files, with only the computer around it played (its passkeys, choosers, clipboard and clock). They cover the same cases as [`mac/STORIES.md`](../mac/STORIES.md). On Linux it runs without a screen, but not without D-Bus.

`.github/workflows/desktop.yml` runs those on real Windows and Linux machines, and also:

| What | With |
|---|---|
| The same file handling on FAT, exFAT, NTFS, ReFS and network disks | `tests/disks.sh`, `tests/disks.ps1` |
| A security key in software that Linux takes for a USB one, and what Windows makes of FileKey's requests | `passkeys/tests/uhid.rs`, `passkeys/src/windows/tests.rs` |
| Files that go between this app, the Mac app and filekey.app | `tests/exchange.sh` |
| Installing, updating and removing it on Windows, and its items in Explorer's menus | `tests/installer.ps1` |
| Installing and removing it on six Linux systems | `tests/packages.sh` |

What only a person can check is [at the end](#checks-by-hand).

## How it differs from the Mac app

It does what the Mac app does, in the same words. [`mac/README.md`](../mac/README.md) says how all of that behaves. What's different:

- **It has a main window** with everything that the menu has. GNOME shows no icon by the clock without an extension, and Windows 11 hides new ones. Opened at login, FileKey shows nothing.
- **Encrypt Folder…** is an item of its own, since the systems' windows for choosing take either files or folders.
- **Check for Updates** opens the download page. It doesn't install anything itself.
- **A recovery code** can't be kept out of screenshots on Linux. On Windows it is, and what's copied stays out of the clipboard's history there. Neither system can keep other programs from watching what's typed.
- **Check Passkey Match…**, a check for developers, isn't there. `cargo run -p filekey-passkeys --example ask` shows a passkey's code on Linux.

## Passkeys

Every way gives the same key for the same passkey, so files open wherever the passkey is.

- **On Windows:** Windows Hello (since the update of February 2026), phones, security keys, and password managers that Windows lists. Windows 10 can't do what FileKey needs.
- **On Linux:** USB security keys, and phones by QR code, which takes Bluetooth on both. An iPhone needs iOS 18.4 or later for that. The packages need no rules for security keys: systems with systemd let the person at the screen use them.
- **Not on either:** passkeys that are only in Chrome's Google Password Manager on that computer. On Linux, password managers' passkeys work only in browsers.

## What people install

`desktop.yml` makes all of it on every push: `FileKey-for-Windows` (one installer for x64 and ARM) and `FileKey-for-Linux-x64` and `-arm64` (a `.deb`, an `.rpm` and a `.tar.gz` each). They're under Artifacts on the run's page.

**On Windows** the installer needs no administrator: FileKey goes into `%LOCALAPPDATA%\Programs\FileKey`. A newer installer updates it, also while it runs, and Windows' Settings removes it. How it gets into the right-click menu depends on its signature:

- Windows 11's own menu takes only apps that come as a package signed by someone Windows trusts. The installer has such a package, which holds nothing but a description (`windows/AppxManifest.xml`). Its one item is Encrypt or Decrypt with FileKey, by what's selected.
- Where Windows doesn't take the package, the installer registers FileKey for the older menu instead: right-click with the Shift key down, or Show more options. FileKey's welcome window says so.

**On Linux** the packages are built on Ubuntu 22.04, so they run there and on anything newer. The `.deb` and the `.rpm` also bring FileKey into the menus of the file managers of GNOME, KDE, Cinnamon, MATE and LXQt, and under Send To in Xfce's. GNOME's and MATE's show it once the person has logged out and in. The `.tar.gz` has a script that installs FileKey for one person, or with `sudo` for everyone.

### Signing for Windows

Nothing is signed for real yet. Without a signature Windows warns people when they open the installer, and FileKey is in the older menu only. It takes a certificate for signing code from someone that Windows trusts, and then, in this order:

1. Sign `filekey.exe` and `filekey_explorer.dll`.
2. Make the package with `windows/make-package.ps1 FOLDER PUBLISHER`, where `PUBLISHER` is the very subject of the certificate (`CN=…`), and sign it.
3. Make the installer with `windows/make-installer.sh`, and sign that.

For the tests, `tests/sign.ps1` signs the package with a certificate that's made on the spot, which only the machine that runs the test trusts.

### Releasing

The version is in `Cargo.toml`. The build number is when the source was last changed, so it only goes up. Check for Updates asks filekey.app for `windows/latest.json` or `linux/latest.json`, which look like the Mac app's:

```json
{"version": "1.1", "build": "20270115.0900", "url": "https://filekey.app/windows/", "whatsNew": [{"version": "1.1", "changes": ["…"]}]}
```

## Checks by hand

Nobody is there to answer a passkey prompt on GitHub's machines. With a passkey that already opens files on filekey.app:

1. Encrypt a file with FileKey, and decrypt it on filekey.app. Then the other way round.
2. Do that with each kind of passkey: Windows Hello, a phone by QR code (iPhone and Android), and a security key, with its PIN and with a fingerprint.
3. In a new account, encrypt a file and choose Create Passkey. Then decrypt it, and show its recovery code.
4. Cancel a prompt, let one run out after a minute, and lock the screen while one is open.
