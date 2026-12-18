# 🔐 FileKey

FileKey encrypts files with passkeys, on your own device. Use it in your browser or download it for desktop. No accounts, no tracking, no cloud.

> 🛡️ **FileKey is free, open source, and privacy-first.** Live at **[filekey.app](https://filekey.app)**.

---

### 🚀 Features

- ✅ **Free & Open Source** – Licensed under GPLv3.
- ✅ **Accountless** – No logins, no tracking.
- ✅ **Passkey-Based Encryption** – Uses your existing passkey, password manager, or hardware security key.
- ✅ **No Cloud** – Files are sealed with AES-256 on your device. Nothing is ever uploaded.
- ✅ **Secure Sharing** – Encrypt a file to someone's Share Key, or post a "send me a file" link.
- ✅ **Recovery Codes & Backup Keys** – Optional recovery codes and backup keys so you're never locked out.
- ✅ **Folders & Large Files** – Encrypt whole folders and multi-gigabyte files easily.
- ✅ **Offline** – Runs 100% offline. Installable as a PWA or desktop app.

---

### 🗣️ What People Say 

- French cybersecurity blogger Korben wrote a nice [breakdown of FileKey](https://korben.info/filekey-chiffrement-fichiers-passkeys-local-opensource.html).
- Tom Dörr's [X thread](https://x.com/tom_doerr/status/1921957643444273491?s=20). (40k+ views)
- Launch Post on [Reddit](https://www.reddit.com/r/yubikey/comments/1iiptny/introducing_filekey_encrypt_decrypt_files_using/). (100k+ views)
- Sharing Feature Launch on [Reddit](https://www.reddit.com/r/yubikey/comments/1jbbvwd/update_filekey_encrypt_share_files_using/) (45k+ views)
- PrivacyGuide [Discussion](https://discuss.privacyguides.net/t/filekey-passkey-file-encryption/26326/3)

---

### 🖥️ Get FileKey

| | Where | What you get |
|---|---|---|
| **Web** | [filekey.app/web](https://filekey.app/web/) | Runs in your browser. Encrypt, decrypt, share, and receive files. Works offline. Can be installed as a PWA. [How it works and supported systems](docs/web.md) |
| **Mac** | [filekey.app/mac](https://filekey.app/mac/) | Encrypt and decrypt from Finder's right-click menu. macOS 15 or later. |
| **Windows/Linux** | Coming Soon... | ⏳ |

---

### 🛠️ How the Encryption Works

FileKey derives your encryption identity from a passkey. When you create your FileKey, a passkey is registered against the app's domain (`filekey.app`) as the relying party. Authenticating runs the passkey's PRF extension over a fixed input, producing a deterministic secret that never leaves your device. That secret is run through HKDF-SHA-256 to derive a master key, and from it your long-term identity key pair, so the same passkey always reproduces the same keys, and nothing has to be stored beyond the passkey itself.

Files you lock for yourself use symmetric encryption only: each file gets a random 32-byte salt, and its keys are derived from your master key with HKDF-SHA-256, so every file has its own keys and no public key is involved.

Shared files are encrypted to the recipient's public key with HPKE (Hybrid Public Key Encryption, [RFC 9180](https://www.rfc-editor.org/rfc/rfc9180.html)) in Auth mode, using the DHKEM-P256 + HKDF-SHA-256 suite, which derives fresh per-file keys. Either way, the file body is sealed with AES-256-GCM in a streaming, chunked construction so files of any size encrypt and decrypt without being held entirely in memory. Every operation runs entirely on your device through audited crypto libraries.

> 🛡️ Your passkey is the only credential. There's nothing else to store, and nothing ever leaves your device.

---

### 🔑 Recovery

Your keys come from your passkey, so losing it would normally mean losing your files. FileKey gives you two ways back in:

- **Recovery code:** a 24-word phrase (BIP39) that backs up your identity. Save it once and keep it somewhere safe.
- **Backup key** (FileKey for Mac): a second passkey plus an encrypted recovery file that holds your recovery code. Set it up under **Recovery > Set Up a Backup Key**. Save the backup key somewhere other than your main passkey, like another password manager or a security key, and keep a copy of the file somewhere you can always reach. To get back in, choose **Recovery > Decrypt with Backup Key**. Neither works alone: the file is unreadable without the backup key, and the backup key opens only the file.

FileKey also ships a self-contained offline recovery tool (`recover.html`): a single HTML file you can keep on disk. With your recovery code it decrypts your `.filekey` files entirely offline, even if the FileKey website ever disappears.

---

### 🫥 What Happens if FileKey Disappears?

Two safety nets:

1. **The offline recovery tool** (above) opens your files with just your recovery code, no website required.
2. **Install FileKey as an app** so it keeps working offline:

#### 💻 Desktop (Chrome / Edge / Brave)
Open FileKey, click the Install icon in the address bar, and confirm. It opens as a standalone offline app.

#### 📱 iOS / iPadOS (Safari)
Open FileKey in Safari → tap Share → Add to Home Screen → Add.

#### 🤖 Android (Chrome / Edge / Brave / Samsung Internet)
Open FileKey → tap Add to Home screen (banner or ⋮ menu) → confirm.

Because FileKey is a static site with no backend, you can also self-host it (see below).

---

### 🛠️ Build & Self-Host

This repository holds both apps:

| Folder | What |
|--------|------|
| [`reference/`](reference) | The web app: the crypto core (`src/`), the site (`web/`) and their tests |
| [`mac/`](mac) | FileKey for Mac, in Swift, tested against the core in `reference/` |

The web app is a static site built with [Bun](https://bun.sh):

```bash
cd reference
bun install
bun test            # crypto-core tests
bun run build:web   # build the app
bun run serve       # serve it locally
```

The build output is plain static files. Host them on any static host or your own server.

> **Self-hosting note:** the passkey relying-party ID is derived as the registrable domain (the last two labels of the host). Host FileKey on your own apex or subdomain (e.g. `files.example.com` → RP-ID `example.com`). A host whose registrable domain is a public suffix (e.g. `you.github.io`, where browsers reject an RP-ID of `github.io`) won't work; use a custom domain instead.

FileKey for Mac builds with Apple's Command Line Tools, with no Xcode project: see [`mac/README.md`](mac/README.md).

---

### 📦 Older Files

FileKey 1.1 uses a new, standards-based format and cannot open files made by the original FileKey. Old files still open at **[v1.filekey.app](https://v1.filekey.app)** with the same passkey, and FileKey links you there automatically when it detects one. The original v1 source lives on the [`v1` branch](../../tree/v1).

---

### 🔗 Links

> 🔒 **[filekey.app/web](https://filekey.app/web/)**: the web app
>
> 🖥️ **[filekey.app/mac](https://filekey.app/mac/)**: FileKey for Mac
>
> 📜 **[Substack](https://filekey.substack.com/)**: our blog
>
> 💬 **[Signal Group](https://signal.group/#CjQKIDpdakX0nr1V00ciNv3dsWCFZgUwm_NylulFJz4VOUJ_EhBtY-bq759RNExzcCWMUGIB)**: chat with us

---

### 📜 License

[GPLv3](LICENSE).
