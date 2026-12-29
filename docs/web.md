# 🌐 FileKey on the Web

FileKey runs in your browser at **[filekey.app/web](https://filekey.app/web/)**. Back to the [README](../README.md).

---

### 👨‍💻 How to Use FileKey on the Web

1. **Drop files in**<br>
   A file, several at once, or a whole folder. On a phone, tap **Choose Files**.

2. **Use your passkey**<br>
   The first time, FileKey creates one with you, and you can give it a name. It's kept in your password manager or security key (iCloud Keychain, Google Password Manager, 1Password, a YubiKey, etc.). FileKey asks for it every time. Files that you drop in together need it once, unless you leave them waiting for 5 minutes.

3. **Save the encrypted file**<br>
   It's called `name.filekey`. Your original stays where it is, not encrypted. Before you delete it, make sure that the encrypted file is there. Several files or a folder become one `.zip.filekey`. On an iPhone, an iPad, or in Safari on a Mac, you can also share it right away, with AirDrop for example, if it isn't bigger than 250 MB. It only opens with your passkey, or with its recovery code.

4. **Drop it in again to decrypt it**<br>
   Your passkey opens it, and you save the file.

5. **Save your recovery code**<br>
   Choose **Recovery** in the menu, and then **Show My Code**. If you lose your passkey, the code gets you back into your files: choose **Recovery** again, and then **Use a Code**. Each passkey has a code of its own.

6. **Or set up a backup key**<br>
   That's a second passkey, and a file that goes with it. Choose **Recovery**, and then **Set Up**. Save the backup key somewhere other than your main passkey, like another password manager or a security key, and keep a copy of the file somewhere you can always reach. To get back in, choose **Recovery**, and then **Use My Backup**. It opens everything that was encrypted with the passkey you made it for.

Everything happens on your device. Nothing is uploaded.

---

### 💾 Supported Systems for the Web

FileKey needs a passkey provider that supports the WebAuthn **PRF extension**: a compatible password manager (Apple Passwords, Google Password Manager, 1Password, etc.) or a FIDO2 hardware security key (YubiKey 5 / Bio Series). Your browser and OS must also support WebAuthn + PRF. A non-exhaustive compatibility table:

| Platform | Passkey providers | Notes |
|----------|-------------------|-------|
| **macOS** | Apple Passwords, 1Password, YubiKey | macOS 15 or later, in Safari, Chrome or Firefox. A YubiKey may not work in Safari. |
| **iOS / iPadOS** | Apple Passwords, 1Password | iOS 18.4 or later. |
| **Windows** | Windows Hello, 1Password, YubiKey | Windows 11, in an up-to-date Chrome, Edge or Firefox. Windows Hello needs Windows' update of February 2026 or later. |
| **Android** | Google Password Manager, 1Password, YubiKey | An up-to-date Chrome. |
| **Linux** | YubiKey (via browser) | An up-to-date Chrome, Chromium or Firefox. |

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

### 📨 Get Files From Someone

You can let anyone encrypt files for you. They don't need FileKey, an account or a passkey.

1. Choose **Get Files From Someone** in the menu, and send them the link.
2. They open it and drop their files in. Their browser encrypts them for you.
3. They send you the file it makes, `name.shared.filekey`, any way they like: email, messaging, file transfer.
4. Drop that file into FileKey. It only opens with your passkey or its recovery code, so even they can't decrypt it again.

The link has your public key in it, which can only encrypt, so it isn't a secret. It stays the same for as long as you use the same passkey.

> **Share Keys and contacts** were part of FileKey on the web until version 1.13. Files that were encrypted for your Share Key still open, and links you sent back then still work.
>
> If you need the version that had them, it's at [v113.filekey.app](https://v113.filekey.app), and your passkey works there, too. The first time you open it, it copies the contacts that you saved on filekey.app in the same browser. They stay encrypted with your passkey, and contacts that you already have there stay as they are. In Safari, your browsing history may keep the encrypted copy, too. Contacts that you saved in a FileKey on your iPhone's home screen or in your Mac's Dock can't be copied.
