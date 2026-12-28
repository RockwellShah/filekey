---
title: How to encrypt files with a passkey
description: A passkey can encrypt files, not just sign you in. How to do it for free, how it works, which passkeys can do it, and what to do in case you lose yours.
path: /passkey-encryption
button: "[Encrypt a File](/web/)"
---

Yes, you can encrypt files with a passkey. Most websites use passkeys only to sign you in. But a passkey can also give an app a secret that nobody else can get, and that secret can encrypt your files. That's what FileKey does. It's free and open source, it works offline, and your files never leave your device.

## Encrypt a file with your passkey

1. Open [FileKey in your browser](/web/), on a computer or a phone. Or get the app for [Mac](/mac/), [Windows](/windows/) or [Linux](/linux/).
2. Choose a file or a folder, and use your passkey: your face, your fingerprint or a PIN. The first time, FileKey helps you create one.
3. You get an encrypted copy. Its name ends in `.filekey`, and you can keep it wherever you like.

To decrypt it, open the `.filekey` file in FileKey and use the same passkey.

> Your original file stays where it was, and it isn't encrypted. If you don't want to keep it, check that the encrypted copy opens, then delete the original.

## How passkey encryption works

The main job of a passkey is signing in. The key inside it can sign things, but it can't encrypt a file. That's why you'll often read that passkeys aren't for encryption.

Many passkeys can do one more thing, called [PRF](https://www.w3.org/TR/webauthn-3/#prf-extension). An app gives the passkey a value, and the passkey answers with a secret. It answers only after you've used your face, fingerprint or PIN. The same passkey always gives the same secret, and no other passkey gives that one.

FileKey uses the secret like this:

1. It combines the secret with a random value to make a key (HKDF-SHA-256). The random value is new every time, so every file gets its own key.
2. It encrypts the file with that key (AES-256-GCM).
3. It writes the random value into the encrypted file, but never the secret or the key. To decrypt the file, your passkey has to give the secret again.

So there's no password to guess or forget. And because a passkey works only on the site it was made for, a fake FileKey site can't use yours to open your files.

All of FileKey's code is [on GitHub](https://github.com/RockwellShah/filekey), with more about the encryption.

## Which passkeys work

- **iPhone and iPad:** iOS 18.4 or later
- **Android:** Chrome, with Google Password Manager
- **Mac:** macOS 15 or later
- **Windows:** Windows 11 with the latest updates. Windows 10 can't do it.
- **Linux:** a security key, or a passkey on your phone

Security keys, such as a YubiKey 5, work on Mac and Windows 11 too.

If you keep your passkeys in a password manager, it has to support PRF. Apple Passwords, Google Password Manager and 1Password do, but some others don't yet. If yours doesn't, FileKey tells you before it encrypts anything.

## What if you lose your passkey?

If the passkey is gone and you have no recovery code, nobody can open your files. We can't either. That's why [some experts advise against encrypting with passkeys](https://blog.timcappalli.me/p/passkeys-prf-warning/): people may delete an old one without knowing that it also opens their files.

Two things keep you safe:

- **Save your recovery code.** It's 24 words that open your files without the passkey, and you'll find it in FileKey's menu. It works in the apps for Mac, Windows and Linux, and in an offline tool ([download](/recover.html)) that doesn't need filekey.app. Keep the code somewhere safe, because anyone who has it can open your files.
- **Keep the passkey.** Don't delete the one for filekey.app while you still have files that it encrypted.

Losing a phone or a computer usually doesn't mean losing the passkey. Apple Passwords, Google Password Manager and 1Password keep it on your other devices too. A passkey in Windows Hello or on a security key is only in that one place, so save the recovery code before you encrypt anything important.

## Passkey, password, GPG or age?

| | What opens your files | Good to know |
|---|---|---|
| **Passkey**, with FileKey | Your face, fingerprint or PIN | Save the recovery code, in case you lose the passkey. |
| **Password** on a ZIP or PDF | The password | A short one can be guessed. Some ZIP apps still use old, weak encryption. |
| **GPG** | A secret key, or a password | You make, back up and move the keys yourself. |
| **age** | A key file, or a password | The same, in a simpler tool. A plugin adds security keys. |

GPG and age are good tools, and the better choice for scripts and servers. FileKey is for people who don't want to look after keys.

## More questions

### Can I use a passkey I already have?

No. A passkey works only on the site it was made for, so FileKey needs one of its own. That one then works in your browser and in FileKey's apps.

### Can I encrypt files with a YubiKey?

Yes, with one that can hold passkeys, such as a YubiKey 5 or Bio. In your browser, use Chrome, Edge or Firefox, because many security keys can't do this in Safari yet. Save your recovery code too: a passkey on a YubiKey can't be copied to another one.

### Can I keep encrypted files in the cloud?

Yes. iCloud, Google Drive and Dropbox can't open them. They still see each file's name and size.

### What is a .filekey file?

It's a file that FileKey encrypted. Open it in FileKey, with the passkey it was encrypted for. No other passkey works.
