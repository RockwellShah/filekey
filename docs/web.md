# 🌐 FileKey on the Web

FileKey runs in your browser at **[filekey.app/web](https://filekey.app/web/)**. Back to the [README](../README.md).

---

### 👨‍💻 How to Use FileKey on the Web

1. **Create your FileKey**<br>
   Create a passkey stored in your password manager or security key (iCloud Keychain, Google Password Manager, 1Password, a YubiKey, etc.).

2. **Encrypt files**<br>
   Drop any file (or a whole folder) into FileKey. It's encrypted instantly with AES-256 and saved as `name.filekey`.

3. **Decrypt files**<br>
   Drop the encrypted file back in. Your passkey unlocks it, locally and securely.

4. **Share privately**<br>
   Encrypt a file to someone's Share Key (only they can open it), or share a "send me a file" link to receive encrypted files from anyone.

5. **Save a recovery code**<br>
   Optionally save a one-time recovery code so you can get back into your files even if you lose your passkey.

---

### 💾 Supported Systems for the Web

FileKey needs a passkey provider that supports the WebAuthn **PRF extension**: a compatible password manager (Apple Passwords, Google Password Manager, 1Password, etc.) or a FIDO2 hardware security key (YubiKey 5 / Bio Series). Your browser and OS must also support WebAuthn + PRF. A non-exhaustive compatibility table:

| Platform | Passkey providers | Notes |
|----------|-------------------|-------|
| **macOS** | Apple Passwords, 1Password, YubiKey | Safari ≥ 17 or Chrome ≥ 112. YubiKeys may not work in Safari. |
| **iOS / iPadOS** | Apple Passwords, 1Password | Safari ≥ 17 or Chrome ≥ 112. |
| **Windows** | Windows Hello, 1Password, YubiKey | Edge ≥ 112 or Chrome ≥ 112. Requires Windows 11. Windows Hello needs its update of February 2026 or later, and an up-to-date browser. |
| **Android** | Google Password Manager, 1Password, YubiKey | Chrome ≥ 112. |
| **Linux** | YubiKey (via browser) | Recent Chrome / Chromium browsers. |

> ⚠️ **Notes:**
> - The provider must implement the WebAuthn PRF extension; support varies by app and version, so if a manager doesn't work yet, it likely hasn't shipped PRF.
> - Chromium-based browsers (Brave, Vivaldi, Opera) generally work.
> - Windows 10 and earlier don't support PRF.

---

### 📲 Install FileKey as an App

Installed, FileKey opens like any other app and works offline.

#### 💻 Desktop (Chrome / Edge / Brave)
Open FileKey, click the Install icon in the address bar, and confirm.

#### 📱 iOS / iPadOS (Safari)
Open FileKey in Safari → tap Share → Add to Home Screen → Add.

#### 🤖 Android (Chrome / Edge / Brave / Samsung Internet)
Open FileKey → tap Add to Home screen (banner or ⋮ menu) → confirm.

---

### 🔁 Sharing

Every FileKey user has a unique Share Key, a long public string you'll find in the menu under "Your Share Key." It's safe to share openly; it's a public address, not a secret.

#### 📤 Sharing a file

1. Choose Share when encrypting (or send to a saved contact).
2. Enter the recipient's Share Key.
3. FileKey produces a file only that recipient can open, named `name.shared.filekey`. Send it by any method: email, messaging, file transfer.

#### 📥 Receiving a shared file

1. Open FileKey and authenticate.
2. Drop the `.shared.filekey` file in.
3. FileKey recognizes it and decrypts it with your key.

#### 📨 "Send me a file"

Share a "send me a file" link (it embeds your Share Key). Anyone (no account, no passkey) can use it to encrypt a file *to you* right in their browser, then send you the result. Only you can open it.

#### 🔐 Security details

- Your private keys never leave your device.
- Shared files are locked to a specific recipient (public-key, end-to-end).
- All encryption and decryption happen on your device, with no servers involved.
- Files are sealed with AES-256.
- Your Share Key is public and can be shared openly.
