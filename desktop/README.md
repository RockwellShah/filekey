# FileKey for Windows and Linux

One app for both systems, written in Rust after [FileKey for Mac](../mac). It uses the same passkey as [filekey.app](https://filekey.app/web/) and the Mac app, and files go every way between them. Right-click any file or folder to encrypt it, and double-click an encrypted one to decrypt it.

It needs Windows 11 (22H2 or later, for passkeys), or a Linux desktop about as new as Ubuntu 22.04. Both x64 and ARM. Windows on ARM also takes a processor with instructions for encryption, which all computers that come with it have.

## What's where

| Path | What |
|---|---|
| `core/` | The file format, recovery codes, and everything about files, folders and disks. No windows and no passkeys. |
| `passkeys/` | Asks for a filekey.app passkey. On Windows that's Windows' own passkey window. Linux has none, so there FileKey asks a USB security key and a phone (by QR code) itself. |
| `app/` | The program. `src/app/` is what it does, `src/views/` and `ui/` are its windows ([Slint](https://slint.dev)), and `src/system/` is what each system does its own way. |
| `explorer/` | The library that brings FileKey into the right-click menu of Windows' File Explorer. |
| `windows/`, `linux/` | The package for the Microsoft Store and the installer for Windows, and the packages for Linux. |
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

That includes FileKey from end to end: `app/tests/app/` presses the buttons in its real windows and works on real files, with only the computer around it played (its passkeys, choosers, clipboard and clock). They cover the same cases as [`mac/STORIES.md`](../mac/STORIES.md). On Linux it runs without a screen, but not without D-Bus. How much memory a large file or folder takes is tested too.

`.github/workflows/desktop.yml` runs those on real Windows and Linux machines, and also:

| What | With |
|---|---|
| The same file handling on FAT, exFAT, NTFS, ReFS and network disks | `tests/disks.sh`, `tests/disks.ps1` |
| A security key in software that Linux takes for a USB one, and what Windows makes of FileKey's requests | `passkeys/tests/uhid.rs`, `passkeys/src/windows/tests.rs` |
| Files that go between this app, the Mac app and filekey.app | `tests/exchange.sh` |
| Installing, updating and removing it on Windows, its items in Explorer's menus, and a person's first use, with that key plugged into Windows and its PIN typed into Windows' own passkey window | `tests/package.ps1`, `tests/installer.ps1`, `passkeys/examples/usb_key.rs` |
| Installing and removing it on six Linux systems | `tests/packages.sh` |

What only a person can check is [at the end](#checks-by-hand).

## How it differs from the Mac app

It does what the Mac app does, in the same words. [`mac/README.md`](../mac/README.md) says how all of that behaves. What's different:

- **It has a main window** with everything that the menu has. GNOME shows no icon by the clock without an extension, and Windows 11 hides new ones. Opened at login, FileKey shows nothing.
- **Encrypt Folder…** is an item of its own, since the systems' windows for choosing take either files or folders.
- **Check for Updates** opens the download page, or FileKey's page in the Microsoft Store if it came from there. It doesn't install anything itself.
- **A recovery code** can't be kept out of screenshots on Linux. On Windows it is, and what's copied stays out of the clipboard's history there. Neither system can keep other programs from watching what's typed.
- **Saving a new passkey** takes as long as the person needs on Windows. FileKey can't close the first pages of Windows' window for that, so it sets no time limit there. For the same reason that window stays open after a screen lock.
- **Check Passkey Match…**, a check for developers, isn't there. `cargo run -p filekey-passkeys --example ask` shows a passkey's code on Linux.

## Passkeys

Every way gives the same key for the same passkey, so files open wherever the passkey is.

- **On Windows:** Windows Hello (since the update of February 2026), phones, security keys, and password managers that Windows lists. Windows 10 can't do what FileKey needs.
- **On Linux:** USB security keys, and phones by QR code, which takes Bluetooth on both. An iPhone needs iOS 18.4 or later for that. The packages need no rules for security keys: systems with systemd let the person at the screen use them.
- **Not on either:** passkeys that are only in Chrome's Google Password Manager on that computer. On Linux, password managers' passkeys work only in browsers.

## What people install

`desktop.yml` makes all of it on every push: `FileKey-for-Microsoft-Store`, `FileKey-for-Windows` (an installer), and `FileKey-for-Linux-x64` and `-arm64` (a `.deb`, an `.rpm` and a `.tar.gz` each). They're under Artifacts on the run's page.

**On Windows** people get FileKey from the Microsoft Store. That takes a package (`windows/AppxManifest.xml` says what's in it), one for x64 and ARM, which `windows/make-package.ps1` makes. The Store signs it, so Windows trusts it, and that lets FileKey into Windows 11's own right-click menu. Windows installs, updates and removes it by itself. An update that comes while FileKey runs waits until FileKey starts the next time.

The installer does without the Store. It's for people who'd rather not use that, and for trying a build. It isn't signed, so Windows warns whoever opens it: More info, then Run anyway gets past that, but nothing does where Smart App Control is on. It needs no administrator: FileKey goes into `%LOCALAPPDATA%\Programs\FileKey`. A newer one updates it, also while it runs, and Windows' Settings removes it. Windows 11's own right-click menu takes only packages, so FileKey is in the older one then: right-click with the Shift key down, or Show more options. FileKey's welcome window says so.

**On Linux** the packages are built on Ubuntu 22.04, so they run there and on anything newer. The `.deb` and the `.rpm` also bring FileKey into the menus of the file managers of GNOME, KDE, Cinnamon, MATE and LXQt, and under Send To in Xfce's. GNOME's and MATE's show it once the person has logged out and in. The `.tar.gz` has a script that installs FileKey for one person, or with `sudo` for everyone.

**Removing it:** when FileKey is cut off while it decrypts, its next launch removes what it had written. The installer and the `.tar.gz`'s script have it do that before they remove it. Windows doesn't let a package from the Store do anything then.

### Releasing

The version is in `Cargo.toml`. The build number is when the source was last changed, so it only goes up.

**In the Microsoft Store:** upload `FileKey.msixbundle` from `desktop.yml`'s `FileKey-for-Microsoft-Store` to a new submission in [Partner Center](https://partner.microsoft.com/dashboard). Its version is made of the build number, and has to be higher than the last one's. Microsoft looks at every release before people get it. The names at the top of `windows/AppxManifest.xml` are the ones on FileKey's **Product identity** page there, and the Store turns away a package with any others. Once the Store has the new one, give [filekey.app/windows/](https://filekey.app/windows/) (`reference/web/windows/`) its version and build, in the page and in its `latest.json`.

**The installer for Windows:** it's in a [release](https://github.com/RockwellShah/filekey/releases) of its own, with a tag like `windows-0.9.1`, which goes out as the one for Linux does (below). Its text is in `windows/release.md`, and the last commit's message starts with `release(windows)`. The page has its version, size and SHA-256. It gets those together with the Store's new version, because its `latest.json` is what the installer's FileKey looks for updates in.

**On Linux:** write what's new into `linux/release.md`. When the last commit of a push has a message that starts with `release(linux)`, or with `release(desktop)` for Linux and Windows at once, and everything passes, `desktop.yml` drafts a [release](https://github.com/RockwellShah/filekey/releases) with that text, the packages and their checksums, for a tag like `linux-0.9`. Nobody else sees a draft. To put it out:

1. Give [filekey.app/linux/](https://filekey.app/linux/) (`reference/web/linux/`) the new version, build, sizes and checksums, in its page and in its `latest.json`. The page links to the release's packages.
2. Publish the draft, which makes the tag.
3. Put the page live, from a branch that has the tagged commit in it.

Check for Updates asks for that `latest.json`. FileKey for Windows asks for the one in `windows/`, unless it came from the Store. They look like the Mac app's:

```json
{"version": "1.1", "build": "20270115.0900", "url": "https://filekey.app/linux/", "whatsNew": [{"version": "1.1", "changes": ["…"]}]}
```

## Checks by hand

The tests answer Windows' passkey window only for a security key in software, which nobody has to touch. The rest takes a person. With a passkey that already opens files on filekey.app:

1. Encrypt a file with FileKey, and decrypt it on filekey.app. Then the other way round.
2. Do that with each kind of passkey: Windows Hello, a phone by QR code (iPhone and Android), and a security key, with its PIN and with a fingerprint.
3. In a new account, encrypt a file and choose Create Passkey. Then decrypt it, and show its recovery code.
4. Cancel a prompt, let one for a file run out after a minute, and lock the screen while one is open.
5. Do 1 and 3 with FileKey from the Microsoft Store as well. Before everyone gets it there, a submission can be for a private audience only.
