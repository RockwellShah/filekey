# FileKey for Mac: user stories

Everything FileKey for Mac does that a person could notice, as stories: what someone can do and why, what it takes
for the story to hold (Accept), the tests that check it (Tests) and what no test checks yet (Gaps). Each test named
is checked to exist by `python3 Tests/stories.py`; given the suites' output, it also says how each story's tests went:

    bash Tests/unit.sh > unit.txt
    bash Tests/interop.sh > interop.txt
    fkcli selftest > selftest.txt                  (fkcli as Tests/interop.sh builds it)
    bash Tests/services.sh > services.txt          (takes the keyboard and screen while it runs)
    python3 Tests/stories.py --unit unit.txt --interop interop.txt --selftest selftest.txt --services services.txt

The tests a story names:

- `interop: "..."`: a check in Tests/interop.sh (file handling through fkcli, against the web app's own core), named
  by the start of its description, as written up to its first `$`. A check a helper makes (neg, nm, crafted and the
  like) is named by the label its call passes, which is how its PASS line starts, and one made in a loop over a list
  (the hand-made zips of Tests/zipcraft.py, the metadata rules in BADMETA) by its item's label.
- `services: "..."`: a check in Tests/services.sh, which drives a test build of the app through Finder's Services,
  its menu and its windows.
- `selftest: "..."`: a check in fkcli's selftest (Sources/CLI/main.swift).
- `unit`: the checks in Tests/Unit tagged with the story's ID (Tests/unit.sh).
- `checklist: N`: a check by hand in the table at the end of README.md, for what only a real passkey or a person's
  eyes can check.

## Locking: What can be locked

### LK-01 Lock a file
As someone who has a file to keep private, I can choose Encrypt with FileKey on it in Finder and touch my passkey so that a locked copy appears beside it that only my passkey opens, here or on filekey.app.
- Accept: Encrypt with FileKey shows in Finder's right-click menu for a file.
- Accept: Once a passkey is set up (a first lock on a Mac opens the setup window first: PK-23, PK-24), one passkey sheet comes up; after the touch, Name.ext.filekey appears in the file's folder and the original is left exactly as it was.
- Accept: filekey.app (the TypeScript core) opens the locked copy to the same bytes, for an empty file, files at the 64 KiB chunk edges and a 128 MiB file.
- Accept: The locked copy also opens with the passkey's recovery code in recover.html.
- Accept: A file on the Desktop, in Documents or in Downloads locks like any other.
- Accept: The key is freed once the work ends.
- Tests: interop: "Swift-locked " | interop: "Swift-locked 128 MiB file opens in TS (lock took " | interop: "anything else -> plain" | services: "Lock from Finder asks for the key (the test key here), locks, and frees the key when it's done" | checklist: 6 | checklist: 7 | checklist: 9 | checklist: 10 | checklist: 11 | unit
- Gaps: none

### LK-02 A file that's already locked
As someone who picks a file that's already locked, I can have FileKey turn it down before it asks for my passkey so that I don't end up with a file locked twice.
- Accept: A file that starts with a FileKey header is refused before any sheet, whatever its name, with "<name> is already encrypted".
- Accept: So is a file with a whole FileKey header this version can't read (a newer format, an unknown kind of lock), whatever its name.
- Accept: The progress window comes up with "Not encrypted: <name> is already encrypted." and OK, and stays until OK; nothing is written.
- Tests: interop: "won't lock a file that's already locked" | services: "Lock on an already-locked file is refused without asking for the key, and the progress window says so until OK" | services: "...in the progress window and the Logs window both, naming the file: “Not encrypted: <name> is already encrypted.”" | unit
- Gaps: none

### LK-03 Some items in a selection can't be locked
As someone who selects several items when some can't be locked, I can still lock the rest with one touch so that one bad item doesn't hold up the others.
- Accept: Every item is checked before the sheet, and those that can't be locked are left out.
- Accept: One passkey sheet covers the rest, and they lock.
- Accept: Once the sheet is done, the progress window says what was refused and why, one line each, with OK.
- Tests: services: "...and in a mixed selection the other files still lock, after one key step, and the progress window then says what was refused" | unit
- Gaps: Only an already-locked file is mixed in, and the report's lines aren't read. Test idea: mix in a package and a named pipe and read both lines.

### LK-04 A FileKey Vault package
As someone who picks a FileKey Vault package, I can have FileKey refuse to lock it so that the Vault's own file isn't wrapped up by mistake.
- Accept: A file whose first bytes are a Vault package's (FKSP) is refused before any sheet with "<name> is a FileKey Vault package", whatever its name.
- Accept: Nothing is written.
- Tests: interop: "FKSP .filekey -> Vault package" | interop: "locking them is refused: an original FileKey file says so (legacy_v1), a Vault package too (vault_package), and an empty .filekey is already locked; nothing written" | unit
- Gaps: The lock is tried through fkcli only, with a package named .filekey (one under another name is classified by the unit tests); the app's line isn't read back.

### LK-05 A file from the original FileKey
As someone who picks a file locked with the original FileKey, I can have FileKey refuse to lock it so that it isn't locked again on top of the old lock.
- Accept: A file named .filekey, .shared.filekey or .shared_filekey (in any case) that doesn't start with FileKey's magic is refused before any sheet with "<name> was encrypted with the original FileKey".
- Accept: An empty .filekey, or one cut short inside FileKey's magic or inside its 12-byte header, counts as damaged and is refused as already locked, not as an original FileKey file.
- Accept: Nothing is written.
- Tests: interop: ".filekey without magic -> original FileKey (v1)" | interop: "a .filekey with FKEY's magic but cut short -> damaged (unsupported), not an original FileKey file; named otherwise -> plain" | interop: "...and so is an empty .filekey, or one cut short inside the magic (FKE); three other bytes -> original FileKey (v1)" | interop: "locking them is refused: an original FileKey file says so (legacy_v1), a Vault package too (vault_package), and an empty .filekey is already locked; nothing written" | unit
- Gaps: The lock is tried through fkcli only; the app's line isn't read back. Unlike Unlock's, the lock's message doesn't say where such a file opens (v1.filekey.app).

### LK-06 A named pipe, socket or device
As someone who selects something that isn't a regular file or folder, I can have FileKey refuse it at once so that it never hangs waiting on it.
- Accept: A named pipe, a socket or a device is refused before any sheet with "<name> isn't a regular file or folder".
- Accept: A named pipe is refused without waiting for a program to write to it.
- Accept: Nothing is written.
- Tests: selftest: "a named pipe is refused before any passkey prompt" | selftest: "...without waiting for a writer" | selftest: "a named pipe is refused when opened" | unit
- Gaps: Only a named pipe is selected directly; a socket and a device aren't, and the message isn't read. Test idea: fkcli lock a Unix socket and /dev/null, expecting not_a_file and nothing written.

### LK-07 Apps and other packages
As someone who selects an app, a Photos library or another package, I can have FileKey refuse it so that I don't get a locked copy that wouldn't work once unlocked.
- Accept: A package is refused before any sheet with "<name> is an app, library or other package, and FileKey can't encrypt those yet".
- Accept: Nothing is written.
- Tests: interop: "packages (apps, Photos libraries) are refused, nothing written" | selftest: "packages (apps, libraries) are refused" | unit
- Gaps: The message isn't read. Test idea: compare fkcli's error text for Thing.app.

### LK-08 A package inside a folder
As someone who selects a folder with an app or library somewhere inside, I can have FileKey refuse the folder, naming the package, so that I know what to move out first.
- Accept: The folder is refused before any sheet with "<folder> contains <name>, an app, library or other package, and FileKey can't encrypt those yet".
- Accept: That holds however deep the package is, also inside a folder whose name starts with "._", and for a folder picked through a link.
- Accept: Nothing is written.
- Tests: interop: "...and so is a folder with a package somewhere inside, nothing written" | selftest: "...and a folder with a package in a folder whose name starts with ._ (Foundation doesn't look in there)" | selftest: "...and a link to a folder with a package inside" | unit
- Gaps: The message, and that it names the package, aren't read. Test idea: check that fkcli's error names Inner.app.

### LK-09 The startup disk
As someone who selects the whole startup disk, I can have FileKey refuse it before anything else so that it doesn't try to zip the whole Mac.
- Accept: Selecting / or the top folder of any other disk (a USB stick, a disk image), wherever it's mounted, is refused before any sheet: "Not encrypted: <name>: FileKey can't encrypt a whole disk."
- Accept: Nothing is written.
- Tests: interop: "a disk's top folder, mounted in a folder of yours, is refused (FileKey can't encrypt a whole disk), nothing written" | unit
- Gaps: The refusal isn't tried through Finder; the unit tests check it in the checks a Finder request runs before its sheet (preflightLock).

### LK-10 A file that can't be read, or is gone
As someone who selects a file FileKey can't read, or one that's gone by the time it's checked, I can get a reason so that I know nothing was locked.
- Accept: A file FileKey isn't allowed to read is refused before any sheet: "Not encrypted: <name>: Permission denied."
- Accept: A file that's gone is refused: "Not encrypted: <name>: No such file or directory."
- Accept: One that goes after the sheet fails with "Couldn't encrypt <name>: <name>: No such file or directory." and nothing is written.
- Tests: interop: "a file FileKey isn't allowed to read is refused (open_failed: Permission denied), and one that's gone too (not_found: No such file or directory), for a lock and an unlock, nothing written" | unit
- Gaps: Through fkcli only: the app's lines aren't read back, nor a file that goes after the sheet.

### LK-63 A file that keeps data in a resource fork
As someone who locks an older Mac file that keeps some of its data in a hidden resource fork, I can be told before my passkey is asked for that FileKey won't lock it, why, and what to do instead, so that I never lock a copy that would come back incomplete and then delete the original.
- Accept: A file whose resource fork holds anything but a custom icon is refused before any sheet: "Not encrypted: <name> keeps some of its data in a hidden resource fork FileKey can't keep, so it would come back incomplete. Compress it in Finder first, then encrypt the zip." Nothing is written.
- Accept: A folder with such a file anywhere inside is refused the same way, naming the file: "Not encrypted: <folder> contains <name>, which keeps some of its data in a hidden resource fork FileKey can't keep, so it would come back incomplete. Compress the folder in Finder first, then encrypt the zip."
- Accept: A link to such a file is refused too (a lock follows a link to its file).
- Accept: So is a fork that isn't laid out as macOS lays one out, even one that claims only icons (every byte past the header's room belongs to the layout or to an icon: no gaps, nothing extra, the map and its type list where they should be, its references and names inside it, at most 4096 icons), and one with an icon and anything else in it.
- Accept: A fork FileKey can't read stops the lock too, saying what went wrong ("<name>: Permission denied"; in a folder, "<folder> contains <name>, which FileKey isn't allowed to open"). An access rule that only stops FileKey reading a file's extended attributes doesn't stop a file with no fork on an APFS or HFS+ disk, where macOS still says it has none; elsewhere (a network disk) it does, as the disk may not say, and there every file is opened to look at its fork.
- Accept: The fork is looked at again on the very file that was read, once it's read (in a folder, as each file is zipped, and once more when the whole folder is), so one added or changed after the first look still stops the lock and nothing is written, on exFAT and FAT too, where changing one leaves the file's own times as they were.
- Accept: A fork that holds only a custom icon (icns or the older icon families: Finder's Get Info icon paste, sips -i, Photoshop's icon previews, the Icon file that gives a folder its icon), or no resources at all, doesn't stop a lock; the icon isn't kept (LK-20).
- Accept: The same on APFS, HFS+, and exFAT and FAT (where macOS keeps the fork in the file's ._ file), for a file alone and one deeper inside a folder.
- Accept: Files macOS compresses itself, which keep their data in a hidden fork of their own, aren't refused: macOS doesn't show that fork as a resource fork. They lock and unlock whole, alone and in a folder.
- Tests: interop: "a file whose resource fork holds data is refused before anything is written, saying why and to compress it in Finder first: text, an icon with other data, bytes that aren't a fork (" | interop: "...and so is a folder with such a file anywhere inside, naming it and saying to compress the folder first, nothing written" | interop: "a file whose fork holds only a custom icon (sips adds one, as Finder's Get Info paste does) locks, and unlocks with its data whole and no icon; one whose fork has no resources locks too" | interop: "a folder with a custom icon of its own (its Icon file's fork holds only the icon) and a picture with one locks, and unlocks to the same files" | interop: "a file whose resource fork holds data is refused there too (macOS keeps the fork in its ._ file), and one whose fork holds only an icon locks" | interop: "on HFS+, which keeps resource forks itself, a file whose fork holds data is refused, and one whose fork holds only an icon locks" | interop: "on FAT too, a file whose resource fork holds data is refused (its fork is in its ._ file), and one whose fork holds only an icon locks" | interop: "a fork with data added after a lock first looked still stops it, checked again on the very file read: a file's while its lock waits to write, a later file's in a folder while an earlier one is zipped, nothing written (" | interop: "a file macOS compresses itself, which keeps its data in a hidden fork of its own, isn't taken for one with a resource fork: alone and in a folder, it locks and unlocks whole (" | interop: "...and on exFAT a folder with such a file deeper inside is refused, naming it, while one whose file there holds only an icon locks" | interop: "...and on HFS+ a folder with such a file deeper inside is refused, naming it, while one whose file there holds only an icon locks" | interop: "...and on HFS+ a file macOS compresses itself isn't taken for one with a resource fork either: alone and in a folder, it locks and unlocks whole (" | interop: "...and on FAT a folder with such a file deeper inside is refused, naming it, while one whose file there holds only an icon locks" | interop: "...and on exFAT a fork that gets data once its file is zipped still stops a folder's lock, naming it, nothing written (" | interop: "...and on FAT a fork that gets data once its file is zipped still stops a folder's lock, naming it, nothing written (" | services: "Lock on a file whose resource fork holds data is refused without asking for the key, and both windows say why and what to do: “Not encrypted: <name> keeps some of its data in a hidden resource fork FileKey can't keep, so it would come back incomplete. Compress it in Finder first, then encrypt the zip.”" | unit
- Gaps: No suite uses a real file from an older Mac: the forks are made to the format by Tests/forkcraft.py, and the icon ones by sips and NSWorkspace. The folder's refusal isn't read back in the app, only through fkcli and the unit tests. The access-rule case is tried only by the unit tests, on APFS, and a network disk that can't say there's no fork only by a test switch. Test idea: a folder with such a file locked through services.sh.

### LK-64 A file bigger than the Mac's memory
As someone who locks a big file, I can have FileKey work through it a chunk at a time so that the lock doesn't need as much memory as the file and my Mac stays usable while it runs.
- Accept: Each chunk's memory is let go once that chunk is locked, so a lock takes a few MB of memory however big the file is: under 32 MB for a 128 MiB file.
- Accept: Once the lock is done, FileKey's memory is back where it was, not held at the file's size.
- Tests: interop: "...and the lock's memory stayed small, not the file's size (peak "
- Gaps: The suite measures fkcli, which runs the same lock code. The app's own memory, during a lock and after it, is checked by hand only. Test idea: services.sh reads the test app's footprint after locking a big file.

## Locking: The locked file's name and permissions

### LK-11 The locked copy's name
As someone who locks a file, I can find the locked copy under the original's name with .filekey added so that I can tell which file it holds.
- Accept: Report.pdf locks to Report.pdf.filekey beside it.
- Accept: Bidi controls (a right-to-left override, say) are left out of the .filekey's name, so x.exe.filekey can't pass for another kind of file; the name stored inside keeps them.
- Accept: A name that's nothing once they're gone gives file.filekey.
- Accept: A name that starts with a dot (.env) gives .env.filekey, which Finder hides like the original.
- Tests: selftest: "short names are untouched" | selftest: "locked files' names drop bidi controls (the name stored inside keeps them)" | unit
- Gaps: The hidden .env.filekey is a README known gap and no test locks a dot file (Tests/Unit G-04 and G-11 check the rest). Test idea: fkcli lock .env, expecting .env.filekey.

### LK-12 Never replacing what's there
As someone who locks a file twice, or where a locked copy of that name is already there, I can get a numbered copy so that nothing is ever replaced.
- Accept: A second lock of x.bin gives "x (2).bin.filekey", and the first stays whole.
- Accept: The number goes before the extension, and is kept when a long name is shortened.
- Accept: With all 999 names taken, the lock fails with "no unused file name in <folder>" and replaces none of them.
- Tests: interop: "a file locks there, and again beside the first ('x (2).bin.filekey'), both whole, no placeholder left" | selftest: "locked names always fit in 255 bytes and keep the copy number" | selftest: "short names are untouched" | unit
- Gaps: The interop check is on exFAT; on APFS a second lock is tried only at the same time as the first (LK-44) and in Tests/Unit G-05. The 999-name limit is tried only for unlocks. Test idea: make x.bin.filekey to x (999).bin.filekey, lock x.bin, expect write_failed and all 999 unchanged.

### LK-13 Long names
As someone who has a file with a very long name, I can still lock it so that the name doesn't stop me.
- Accept: A name too long for the .filekey is shortened on disk to fit 255 bytes, keeping its extension and copy number.
- Accept: The full name is stored inside: filekey.app gives all of it back on unlock, and FileKey for Mac at most 230 bytes of it, extension kept (UL-29).
- Accept: An extension longer than 16 bytes isn't kept when shortening.
- Tests: interop: "a 249-byte name locks (shortened on disk to fit, extension kept, full name stored inside)" | selftest: "a shortened locked name keeps its extension" | selftest: "locked names always fit in 255 bytes and keep the copy number" | interop: "...and unlocks here under a name of at most 230 bytes, extension kept, though the full name is what's stored" | unit
- Gaps: The long-extension rule is checked only in Tests/Unit (G-04). Names are cut by bytes, not by the 255 UTF-16 units disks allow, so a long Japanese name is cut shorter than needed (README known gap). Test idea: none until that changes.

### LK-14 The name stored inside
As someone who locks a file and later unlocks it somewhere else, I can count on the name inside being one other systems read the same way so that it comes back with the name I gave it.
- Accept: The name is stored composed (NFC), as browsers send names.
- Accept: Control characters, "/" and "\" are stored as "_", spaces at the ends are trimmed (one with an accent on it too), and a name of nothing, "." or ".." is stored as "file".
- Accept: The .filekey's own name is made from that stored name.
- Tests: interop: "names are stored composed (NFC), like browsers send them" | unit
- Gaps: The replacing and trimming are checked only in Tests/Unit (G-03), and no lock checks that the .filekey's own name follows them. Test idea: fkcli lock "a<tab>b.txt " and check both names.

### LK-15 The locked copy's permissions
As someone who locks a private file or folder, I can count on the locked copy being no more open than the original so that locking never widens who can read it.
- Accept: The .filekey keeps the read and write bits of the file: 0600 gives 0600, 0644 gives 0644.
- Accept: Execute, setuid, setgid and sticky bits are never kept (0755 gives 0644).
- Accept: A folder's .filekey takes the folder's read and write bits (a 0700 folder gives 0600).
- Accept: The .filekey doesn't take on access rules (ACLs) that its folder passes to new items.
- Accept: A disk of the Mac's own that won't take the permissions fails the lock ("can't set permissions: ..."). On a network disk the server may refuse and keep to rules of its own (LK-41).
- Tests: interop: "a private (0600) file locks to a private .filekey" | unit
- Gaps: 0644 is checked only in Tests/Unit (G-11); the dropped execute and special bits, a folder's .filekey mode and inherited ACLs on a locked copy aren't tested (ACLs only for unlocks). Test idea: lock a 4755 file and a 0700 folder in a folder with an inherited ACL, expecting 0644 and 0600 and no ACL entries.

## Locking: Folders

### LK-16 Lock a folder
As someone who has a folder to keep private, I can lock it in one go so that I get one locked file that unlocks to the whole folder.
- Accept: Encrypt with FileKey shows in Finder's right-click menu for a folder.
- Accept: The folder locks to "Name.zip.filekey" beside it, as filekey.app names bundles, and no temp folders are left.
- Accept: The locked file is marked as a folder's (the extra app.filekey.bundle = folder), so FileKey for Mac unlocks it to the folder; filekey.app gives the zip.
- Accept: The zip holds the folder under its own name, with no __MACOSX entries, every file byte for byte.
- Tests: interop: "folder locks to 'My Folder.zip.filekey' (web bundle naming), no temp folders left" | interop: "a folder's lock marks it as a folder (the extra app.filekey.bundle = folder), which TS reads like any extra" | interop: "TS opens it to a zip with My Folder/a.txt, sub/b.bin, empty/ (no __MACOSX)" | interop: "...and every file in it matches the original byte for byte" | interop: "listing a folder of 60 files reads no further than its names, to lock it and to take a temp folder away (under Guard Malloc)" | services: "a folder shows that it's being looked through (a moving bar), then how much of it is zipped (Zero KB of 100 KB), then how far its lock has got (" | checklist: 6 | unit
- Gaps: none

### LK-17 What goes into a folder's zip
As someone who locks a folder, I can count on everything in it going in as it is so that its unlock gives back the same folder.
- Accept: Every file, folder, empty folder, empty file and hidden file goes in, stored (not compressed), each folder's contents right after it.
- Accept: Links stay links, whether they lead inside the folder, outside it or nowhere.
- Accept: Hard links go in as separate files.
- Accept: Odd names are kept: a leading "-", "[1]", "*", "?", a backslash, a bidi control, a line break.
- Tests: interop: "a folder named '" | interop: "...and unlocks to the folder '" | interop: "a locked folder unlocks to the folder: every file, folder, hidden file, empty folder and empty file as it was, links kept as links (in, out, dangling)" | interop: "your own folder with a backslash, a bidi control and a line break in names unlocks to the folder with those names, and its hard links as separate files"
- Gaps: none

### LK-18 Names that aren't plain ASCII
As someone who has names with accents, other scripts or emoji in a folder, I can lock it so that any unzip tool reads those names right.
- Accept: Names that aren't plain ASCII are marked as UTF-8 in the zip, as filekey.app's bundles are; plain ones aren't.
- Accept: The mark is there for entries past 4 GiB too.
- Accept: Every entry reads back whole, and the folder unlocks with those names, byte for byte.
- Tests: interop: "names that aren't plain ASCII are marked as UTF-8 in the zip (as the web's bundles are), plain ones aren't, and every entry reads back whole" | interop: "...and the folder comes back with those names, byte for byte" | interop: "...and its names that aren't plain ASCII are marked as UTF-8, also those past 4 GiB, whose places are in ZIP64 fields ("
- Gaps: none

### LK-19 Times in a folder's zip
As someone who locks a folder, I can count on each item's modification time going in so that the unlocked folder's items have their times back.
- Accept: Every item's time is kept to the 2 seconds a zip holds, in the Mac's local time.
- Accept: An odd second rounds up; a time before 1980 is kept as 1 January 1980, and one after 2107 as 31 December 2107, 23:59:58.
- Tests: interop: "...every item with its time, to the 2 seconds a zip keeps"
- Gaps: The rounding and the 1980 and 2107 limits aren't tested. Test idea: lock files dated 1970, 2200 and an odd second, and read the zip's times.

### LK-20 Attributes and ._ files
As someone who locks a file or a folder, I can know what the lock leaves out so that nothing surprises me when it unlocks.
- Accept: A folder's zip keeps no extended attributes (Finder tags among them), ACLs or custom icons. A folder holding a file whose resource fork holds more than a custom icon isn't locked at all (LK-63).
- Accept: A single file's lock keeps its data and name, not its extended attributes (Finder tags among them) or a custom icon. A file whose resource fork holds more than a custom icon isn't locked at all (LK-63).
- Accept: On disks that keep attributes in "._" files beside each item (exFAT, FAT), those files are left out of the zip.
- Accept: A file of the person's own with such a name (not one macOS made) is kept.
- Tests: interop: "a folder there with extended attributes locks without the ._ files that hold them, and unlocks there to the folder, quarantined" | interop: "...but a file of the person's own named like those is kept, even one that starts like them: its zip comes back there (disk_name), the folder with it elsewhere" | unit
- Gaps: No test checks that attributes are left out on APFS (a tagged file coming back without its tag), for a folder or a single file. Test idea: tag a file, lock and unlock it, alone and in a folder, and expect no tag.

### LK-21 Big folders and ZIP64
As someone who locks a folder over 4 GiB, or one with a great many items, I can count on a zip any unzip tool reads so that big folders come back whole.
- Accept: A file of 4 GiB less a byte or more, and every item placed past that point, gets ZIP64 fields for its sizes and place.
- Accept: A folder of 65,535 items or more gets ZIP64 end records for its count.
- Accept: A last name whose bytes happen to look like a ZIP64 locator still locks, and the zip opens with that name intact.
- Accept: Python's zipfile reads every entry back whole, and the folder unlocks byte for byte.
- Tests: interop: "...and its 4.4 GB file comes back from the zip at its full size (ZIP64), and the one of 4 GiB less a byte at its, every entry reading back whole in Python's zipfile" | interop: "a file of 4 GiB less a byte past 4 GiB, its sizes and place in a ZIP64 field (" | interop: "...and unlocks to the folder again, its big files the same byte for byte, read through the zip's ZIP64 records and fields (took " | interop: "a folder of 65,535 items, whose zip has ZIP64 end records for its count (" | interop: "...and with one more, too" | interop: "a folder whose last name ends in bytes shaped like a ZIP64 locator still locks, and the zip opens with that name intact" | interop: "...and unlocks to the folder with that name intact (the zip's end records are read only where they must be)"
- Gaps: none

### LK-22 Long names in and of a folder
As someone who has a folder with a long name, or long names inside it, I can lock it so that names longer than 255 bytes still come back.
- Accept: A folder with a 252-byte name locks; it's stored as "<name>.zip", and the .filekey's own name is shortened to fit.
- Accept: Names inside of more than 255 bytes (each within 255 UTF-16 units) lock and come back as they were, on APFS and on HFS+.
- Tests: interop: "a folder with a 252-byte name locks (stored as '<name>.zip', the .filekey's own name shortened to fit)" | interop: "a folder with names of 264, 270 and 604 bytes (each within 255 UTF-16 units) locks and unlocks to the folder, every name as it was" | interop: "a folder there with names of 304 and 604 bytes locks, and unlocks there to the folder, every name as it was"
- Gaps: none

### LK-23 A folder its unlock couldn't give back
As someone who selects a folder a zip couldn't give back as it is, I can have it refused before the sheet, naming the problem, so that I never get a locked folder that won't unlock whole.
- Accept: More than 500,000 items, or names filling more than a zip's 128 MiB directory: "<folder> has too many items to encrypt as one folder. Encrypt the folders in it one at a time".
- Accept: A folder nested more than 100 deep, "<folder> contains <name>, which is nested too deep to encrypt", or a path inside over 4,096 bytes, "...whose path is too long to encrypt".
- Accept: A link whose target is over 1,024 bytes ("a link too long to encrypt"), a name that isn't valid UTF-8 ("whose name FileKey can't read") or one over 255 UTF-16 units ("whose name is too long to encrypt") is refused, and so is a folder whose own name is over 255 units.
- Accept: A folder 100 deep locks and unlocks; nothing is written for a refused one.
- Tests: interop: "a folder with more items than a folder's zip may hold is refused (10 files and the folder, with the most set to 10), nothing written; with the most at 11 it locks" | interop: "a folder 100 deep locks; one 101 deep is refused (too_deep), and so is one with a path over 4096 bytes (name_too_long), nothing written" | interop: "...and the one 100 deep unlocks to the folder"
- Gaps: The 128 MiB directory limit, a long link target, a name that isn't UTF-8 and one over 255 units aren't tested (this Mac's disks can't hold some of these, so a test needs a stand-in), and no message is read. Test idea: a knob for the directory limit like FK_MAX_ZIP_ENTRIES, and a walk hook that plays an odd name.

### LK-24 Something in a folder FileKey can't zip or read
As someone who selects a folder holding something FileKey can't put in a zip or can't read, I can have it refused before the sheet, naming that item, so that I don't get a locked folder with something missing.
- Accept: A named pipe or a socket inside: "<folder> contains <name>, which isn't a regular file or folder".
- Accept: A file or folder inside that FileKey can't open: "<folder> contains <name>, which FileKey isn't allowed to open" (or "which FileKey couldn't read: <reason>").
- Accept: A selected folder FileKey can go into but not list is refused ("FileKey isn't allowed to open <folder>"), not locked as an empty folder.
- Accept: Nothing is written.
- Tests: interop: "a folder holding a named pipe or a socket, or a file or folder FileKey can't open, is refused, nothing written (" | interop: "a folder FileKey can go into but not list is refused, not locked empty, nothing written" | selftest: "a folder FileKey can go into but not list is refused before any passkey prompt" | selftest: "...and so is a folder holding a named pipe"
- Gaps: The messages, and that they name the item, aren't read. Test idea: check fkcli's error text in each of the four cases.

## Locking: Links

### LK-25 A link to a folder
As someone who selects a link (symlink) to a folder, I can lock the folder it leads to so that I get the folder's contents, not just the link.
- Accept: The folder the link leads to is zipped and locked; the .filekey takes the link's name and lands beside the link.
- Accept: Its unlock lands beside the link, never through it ("Shortcut (2)" when "Shortcut" is taken), with the folder's files.
- Tests: interop: "a link to a folder locks the folder it leads to, not just the link" | interop: "...and unlocks beside the link, never through it: 'Shortcut (2)', with the folder's files" | selftest: "...and a link to a folder with a package inside"
- Gaps: none

### LK-26 A link inside the folder it leads to
As someone who selects a link that sits in the folder it leads to (or in a folder below it), I can lock that folder so that it works even though the locked file lands inside it.
- Accept: The folder locks, and the .filekey lands in it.
- Accept: FileKey's own work there doesn't count as the folder changing.
- Tests: interop: "a link to the folder it's in (or to the one above that) locks that folder, the locked file landing in it"
- Gaps: On a network disk that keeps links, FileKey's own temp folder there counts as the folder changing, so the lock is refused.

### LK-27 A link or alias to a file
As someone who selects a link to a file, I can lock the file it leads to so that the locked copy holds that file's contents.
- Accept: A symbolic link to a file locks the file it leads to; the .filekey takes the link's name and lands beside the link.
- Accept: A Finder alias isn't followed: it's a file of its own and is locked as it is.
- Tests: unit
- Gaps: Untested. Test idea: fkcli lock a symlink to a file in another folder, expecting <link name>.filekey beside the link that opens to the target's bytes.

## Locking: Changes while locking

### LK-28 A file that changes while it's locked
As someone who locks a file that's still being written or saved, I can have the lock refused so that I never get a locked copy that's half old and half new.
- Accept: A file written to while it's read (its size, modification time or status-change time moved) is refused: "<name> changed while it was being encrypted. Try again once it's finished saving".
- Accept: So is a file saved over by an editor (its name now leads to another file), and one cut short while it's read.
- Accept: A same-size change with its modification time put back is caught by the status-change time.
- Accept: Nothing is saved, and the progress window says why.
- Tests: interop: "a file written to while it's being locked is refused, nothing saved" | interop: "a file cut short while it's being locked is refused as changed, nothing saved" | selftest: "a file that grew while open is caught (source_changed)" | selftest: "a file saved over by an editor while it's read is caught" | selftest: "a same-size change with its modification time put back is caught (the status-change time moves anyway)" | selftest: "an unchanged file passes" | selftest: "reads stop at the size seen when the file was opened (no crash past the end)" | services: "a first lock where only some items lock (one changed while it was being locked): the setup window says how many and nothing about deleting originals, and the progress window says why the other didn't"
- Gaps: The message isn't read anywhere (services counts the failure and a report line). Test idea: read "Couldn't encrypt <name>: <name> changed while it was being encrypted..." in the report.

### LK-29 Renamed while it's locked
As someone who renames or moves the folder a file is in while it's being locked, I can let the lock go on so that the locked copy still lands with the file.
- Accept: The folder a file or folder is in, renamed while it's locked: the lock goes on and lands there, whole.
- Accept: The file or folder itself renamed while it's locked is refused as changed, and nothing is written.
- Tests: interop: "the folder a file or a folder is in, renamed while it's locked: the lock goes on and lands there, whole; the file or folder itself renamed then is refused (source_changed), nothing written ("
- Gaps: none

### LK-30 A folder that changes while it's zipped
As someone who locks a folder that's still changing, I can have the lock refused so that the locked folder is never a mix of before and after.
- Accept: Anything inside added, removed, renamed, resized, re-dated, saved over or given other permissions between FileKey's first look and the end of zipping, or the folder itself replaced, refuses the lock: "<folder> changed while it was being encrypted. Try again once it's finished changing".
- Accept: The size a disk gives for a folder itself doesn't count, only what's in it: NTFS-3G gives another one on the next look, with nothing changed.
- Accept: A file inside written over in place, the same size with its times put back, is caught, both while it's read and once it's read while the rest is zipped.
- Accept: A file inside written over in place before FileKey reaches it (while earlier ones are zipped), the same size with its times put back, isn't caught: it's zipped as it is when read (README known gap).
- Accept: Nothing is saved.
- Tests: interop: "a folder that changes while it's zipped is refused, nothing saved" | interop: "a file in a folder written over in place while it's read, the same size and its times put back, is caught (source_changed), nothing saved" | interop: "...and so is one written over that way once it's read, while the rest is zipped" | unit
- Gaps: The only other change made is a file growing inside; an item added, removed or renamed, a permission change and the folder replaced aren't each tried, and the message isn't read. Test idea: a lock-mutating mode for each kind of change.

### LK-31 Disks that keep times coarsely
As someone who locks on a disk that keeps times only to the second (HFS+) or to 2 seconds (exFAT, FAT), I can count on a change right after the last one still being caught so that the lock is never half old and half new.
- Accept: Before reading a file changed within that grain (by either of its times, even when the other is a date set far off), FileKey waits the second or two out, also for files inside a folder.
- Accept: A file changed again while it's read there, alone or in a folder, is refused as changed; one left alone locks.
- Accept: A stop during that wait takes effect at once.
- Tests: interop: "a file there, alone or in a folder, changed in this second and written again while it's read (same size, its date put back, even a date ahead), is refused (source_changed), never saved half old, half new; left alone, a folder locks (" | interop: "a file just written there and written again while it's read is refused (source_changed), and so is a folder holding one; one left alone locks ("
- Gaps: exFAT's wait isn't tested (only FAT's and HFS+'s), nor a stop during the wait. Test idea: run the FAT race on the exFAT image too.

### LK-32 A file only in the cloud
As someone who has a file only in iCloud Drive (or another cloud folder), I can lock it so that FileKey brings it down first and locks what's really in it.
- Accept: A selected file that's only in the cloud comes down when FileKey first reads it, during its checks before the sheet; one inside a folder comes down as it's zipped.
- Accept: Coming down isn't taken for a change; after that, a change while it's read is caught as for any file.
- Accept: A file still only partly down after its first byte is read is checked by its size and modification time alone (README known gap).
- Accept: A file inside that goes back to the cloud once it's zipped doesn't refuse the folder.
- Tests: unit | checklist: 14
- Gaps: No suite can make a file that's only in the cloud (that takes a cloud folder's own software): the unit tests check FileKey's own handling of one (told apart by its dataless flag, its change time weighed once it's here), and the real thing is checked by hand (checklist 14, not run yet).

## Locking: Where results are written

### LK-33 The folder the locked copy goes into
As someone who renames or swaps the folder while a lock runs, I can count on the locked copy landing in the folder that held the file so that it's never written somewhere else.
- Accept: The folder is opened when the work starts, once FileKey has checked that it still holds what's being locked, and everything is made through that open folder.
- Accept: Renamed while the lock runs, with a link to another folder put in its place, it still gets the locked copy, and nothing reaches the other folder.
- Tests: interop: "...and a lock" | interop: "...of a folder, on a disk that doesn't clone files"
- Gaps: A file's lock is tried only on APFS and a folder's only on a disk that doesn't clone files. Test idea: add the two other swapped cases.

### LK-34 The folder moved just before it's opened
As someone who moves a folder, and puts a new one in its place, just as a lock in it starts, I can have the lock refused so that nothing is written in the wrong folder.
- Accept: The lock is refused: "it was moved, or the folder it's in was. Try again".
- Accept: Nothing is written anywhere.
- Tests: interop: "a file's folder moved, and a new one put in its place, just before it's opened: the unlock or lock is refused (moved), and nothing is written anywhere"
- Gaps: Only a folder's lock is tried (a file only for unlock), and the app's line ("Couldn't encrypt <name>: it was moved, or the folder it's in was. Try again.") isn't read. Test idea: run the moved case for a file's lock too.

### LK-35 Nothing to see while a lock runs on APFS
As someone who locks on a disk that clones files (APFS), I can count on nothing half-written ever showing in the folder so that no app or sync service picks up a partial file.
- Accept: The locked copy is written into a file with no name, made in a private folder there and taken out of it before anything is written.
- Accept: Once whole, it's cloned into a new private folder and renamed into place from there, so it appears whole in one step.
- Accept: Nothing else is left in the folder.
- Tests: interop: "on a disk that clones files, a file's lock and a folder's partway through show nothing and record nothing, and a force-quit then leaves nothing"
- Gaps: none

### LK-36 Temp folders are private
As someone who locks anything, I can count on FileKey's temp folders being private so that nobody else can read what's in them.
- Accept: Every temp folder is 0700, with any access rules (ACL entries) it inherits removed.
- Accept: If those can't be removed, the work fails: "can't make a private folder because it inherited access rules that couldn't be removed".
- Accept: On a network disk whose server refuses either, macOS's temp folder at the top of the disk isn't used: the work goes on in a hidden one of FileKey's own (.filekey-scratch-...) next to where the result goes, which is then as open as the server makes the result.
- Accept: A temp folder is removed once the work is done, and its ledger entry with it.
- Tests: selftest: "a temp folder made where access rules are inherited drops them (0700, no ACL entries)" | selftest: "...and once removed, its ledger entry goes too" | unit
- Gaps: A server that refuses is played by a test switch; no real one is tried.

### LK-37 Temp folders are recorded first
As someone who might have FileKey crash mid-lock, I can count on every temp folder being recorded before anything goes in it so that a crash never leaves one that nobody will clean up.
- Accept: Each temp folder is recorded in the ledger (~/Library/Application Support/app.filekey.mac/Scratch) before anything is written in it.
- Accept: One that can't be recorded isn't used: the lock is refused ("FileKey can't write to its Application Support folder. ..."), and nothing is written or left.
- Accept: If the ledger's own folder was cleared away while FileKey runs (it's empty most of the time), it's made again and the lock goes on.
- Accept: If that folder can't be made at launch, the Logs window says "FileKey can't write to its folder in Application Support, so it can't encrypt or decrypt files."
- Tests: interop: "a temp folder that can't be recorded in the ledger isn't used: refused, nothing written, no temp folder left" | selftest: "a temp folder that can't be recorded in the ledger is removed and the work refused" | selftest: "a ledger folder that was cleared away since FileKey opened is made again, and the work goes on, recorded"
- Gaps: The launch line and the refusal's words aren't read. Test idea: start the test build with an unwritable ledger folder and read the Logs window.

### LK-38 A drop folder
As someone who locks a file or folder in a drop folder (one I can put things in but not list), I can lock it as anywhere else so that drop folders aren't a problem.
- Accept: A file and a folder lock there, and their locked copies unlock there.
- Accept: Nothing else is left in it.
- Tests: interop: "in a drop folder (one you can put things in but not list), a file and a folder lock and unlock as anywhere, nothing else left"
- Gaps: none

### LK-39 A folder that takes new files but not new folders
As someone who locks in a folder whose access rules allow new files but not new folders, I can still lock there so that the rule doesn't stop me.
- Accept: A file locks there (made in a temp folder elsewhere on its disk, since no private folder can be made there).
- Accept: A folder locks there too.
- Tests: interop: "where an access rule allows new files but not new folders, a file locks and unlocks, a folder locks, and comes back as its zip (no_folders)"
- Gaps: none

### LK-40 A folder nothing can be saved in
As someone who locks something in a folder I can't write to, I can get a clear refusal so that I know to move it first.
- Accept: On APFS, the lock is refused before any work: "can't save in <folder>: Permission denied".
- Accept: On other disks, it's refused only once the work is done, when the locked copy can't be put in place.
- Accept: Nothing is written.
- Tests: interop: "a folder nothing can be saved in is refused at once (write_failed, can't save in, "
- Gaps: Only APFS is tried; the late refusal on other disks, and that its temp folder goes, aren't. Test idea: the same check with FK_NO_CLONE=1.

### LK-41 A disk that doesn't clone files
As someone who locks on a disk that doesn't clone files (HFS+, exFAT, FAT, a network disk), I can still get a locked copy that appears whole so that nothing partial shows there.
- Accept: The locked copy is written as a private (0600) file in a private folder in macOS's temp folder for that disk, then renamed into place.
- Accept: Where macOS doesn't keep its temp folders at the top of the disk (a WebDAV share, say), the private folder is FileKey's own, hidden next to where the locked copy goes (.filekey-scratch-...), never one in plain sight.
- Accept: When that temp folder can't be on the same disk, it's on the boot disk, and the locked copy is copied 1 MiB at a time into a hidden private folder (.filekey-scratch-...) next to where it goes, then renamed; nothing shows before that rename.
- Accept: No temp folder is left on either disk.
- Accept: On a network disk, a folder's lock isn't refused as changed because the server settles the time of its zip's last write seconds later, while FileKey reads the zip back: there FileKey goes by its own zip's size alone.
- Accept: On a network disk whose server refuses to change permissions (a NAS or a Windows share can be set up so), files and folders still lock and unlock: the server's own rules say who can open them.
- Tests: interop: "staged on the boot disk, published on another: lands whole, no temp folder left on either" | interop: "...copied into a hidden folder there first, chunk by chunk, and nothing visible until the final rename" | interop: "where macOS can't keep a temp folder at the top of the disk, a file and a folder lock and unlock with nothing in sight but the result: FileKey works in a hidden folder of its own there" | interop: "on a WebDAV share a file locks, and again beside the first ('x (2).bin.filekey'), both whole, nothing else left on the server" | interop: "...and where the share refuses to change permissions, a file and a folder lock and unlock all the same" | unit
- Gaps: That nothing shows during an ordinary lock on such a disk (temp folder on the same disk) isn't checked. Test idea: an FK_PROBE run of a lock on the HFS+ image. The only network disk tried is a WebDAV share (see UL-56), which doesn't move the zip's time: the unit test does, on the Mac's own disk, as a server would.

### LK-42 exFAT, FAT and network shares: taking the name first
As someone who locks on an exFAT or FAT disk or a network share, which can't rename without replacing, I can count on FileKey still never replacing a file so that one already there is safe.
- Accept: FileKey first takes the name with an empty file of its own (made only if the name is free), checks it's still its own, then renames the locked copy over it.
- Accept: On a network share, which may give a file just made another creation time once it's closed, FileKey goes by the empty file still being there and still empty.
- Accept: A second lock lands beside the first as "x (2).bin.filekey", and no placeholder is left.
- Tests: interop: "a file locks there, and again beside the first ('x (2).bin.filekey'), both whole, no placeholder left" | interop: "...and locking FileKey while its placeholder is being made stops a file's unlock, a folder's, and a lock: the placeholder goes, nothing is left" | interop: "on a WebDAV share a file locks, and again beside the first ('x (2).bin.filekey'), both whole, nothing else left on the server"
- Gaps: Another program can still get in between the check and the rename (README known gap). The cases where another program writes into the placeholder or swaps it are tried only for unlocks ("a placeholder that another program then "), and FAT isn't tried. Test idea: run the FK_PLACEHOLDER cases for a lock.

### LK-43 A full disk
As someone who runs out of disk space during a lock, I can get a clear failure so that no partial locked copy is left and the space comes back.
- Accept: A file's lock fails with write_failed, "...: No space left on device"; no partial file is left, and the space is given back.
- Accept: A folder's lock that runs out of room while zipping fails with "there isn't room on the disk to zip it", and its zip is removed.
- Accept: A folder's lock needs room for its zip and its locked copy at the same time.
- Tests: interop: "disk full mid-lock: write_failed (no space left), no partial file, space given back"
- Gaps: Only a file is tried; a folder running out of room while it's zipped, or while its locked copy is written, isn't. Test idea: lock a folder on a nearly full disk image, expecting the zip message and nothing left.

### LK-44 Two locks of the same file at once
As someone who locks the same file twice at the same moment, I can get two whole locked copies so that neither replaces the other.
- Accept: Both lock; one is x.bin.filekey and the other x (2).bin.filekey, both whole.
- Tests: interop: "two locks of the same file at once, both held just before the rename and let go together: both kept whole (x.bin.filekey, x (2).bin.filekey)"
- Gaps: none

## Locking: Stopping a lock

### LK-45 Stop a lock partway
As someone who stops a lock (Stop, sleep or Quit), I can count on it stopping soon and leaving nothing so that a stop means nothing was saved.
- Accept: A stop while a file is encrypted takes effect at the next 64 KiB chunk.
- Accept: A stop after the last chunk, before the locked copy is renamed into place, still stops it.
- Accept: Nothing is left beside the file, and the key is freed.
- Accept: Stop in the progress window closes it, with nothing to report.
- Tests: interop: "locking FileKey mid-file stops at the next chunk and leaves nothing" | interop: "locking FileKey after the last chunk, just before the file would appear, still stops it: nothing saved" | services: "Stop in the background during a lock stops it at the next chunk: no output, nothing left beside the file, key freed" | services: "while a request works, the menu has Show Progress (which brings FileKey to the front) and Stop, the progress window shows how far it has got with Stop, and that Stop stops it: no output, nothing to report, and the window closes" | interop: "...at its next chunk indeed: stopped once 1 MiB was done, it went no further than the chunk it was on (" | interop: "...and locking FileKey while its placeholder is being made stops a file's unlock, a folder's, and a lock: the placeholder goes, nothing is left" | unit
- Gaps: none

### LK-46 A stop that comes too late
As someone who stops a lock just as the locked copy is renamed into place, I can see that it finished anyway so that I'm not surprised to find it.
- Accept: The locked copy stays, whole, and the next item in the request never starts.
- Accept: The progress window says "Encrypted <name> anyway, since it was almost done."; the Logs line adds "(finished anyway, since it was almost done)".
- Accept: Once the screen has locked, it says so without the file's name: "Encrypted a file anyway, since it was almost done."
- Tests: services: "a Stop just after a file is renamed into place: it stays, whole, the next file never starts, and the progress window says it finished anyway" | services: "...and once the screen has locked: the same, said without the file's name in the progress window and the Logs window"
- Gaps: none

### LK-47 Stop while a folder is listed or zipped
As someone who stops the lock of a big folder, I can count on it stopping partway so that I don't wait for the whole folder.
- Accept: A stop while a big folder is still being listed takes effect at the next name.
- Accept: A stop while it's zipped takes effect at the next 1 MiB read, before any encryption starts.
- Accept: Nothing is left, the zip included.
- Tests: interop: "locking FileKey while a big folder is still being listed stops the listing (" | interop: "locking FileKey while a folder is zipped stops the zip partway and leaves nothing"
- Gaps: Code and README differ: the README says work stops at its next 64 KiB chunk, but zipping checks before each read of up to 1 MiB. No app-level test stops a folder's lock. Test idea: Stop during a slowed folder lock in services.sh.

### LK-48 Stop while the request is still checking
As someone who stops a request while FileKey is still checking its items, I can end it right there so that no sheet comes up and nothing is written.
- Accept: The request ends with the rest unchecked; no sheet comes up and nothing is written.
- Accept: A folder being looked through stops within 256 items.
- Accept: The menu soon stops saying Working…, and the stop's note counts the request as in progress.
- Tests: services: "Stop while a request is still checking its files ends it there, with the rest unchecked: no sheet, nothing written, the menu soon no longer says Working…, and the stop counts it as in progress"
- Gaps: The 256-item step while a folder is looked through before the sheet isn't tested (the listing stop is tried only during the lock). Test idea: Stop during a slowed check of a big folder.

### LK-49 A screen lock or sleep during a lock
As someone who leaves a big lock running, I can count on it going on when the screen locks, and on being told when sleep stopped it, so that it's done when I'm back, or I know to start it again.
- Accept: A screen lock leaves the lock going: the locked copy appears, whole, and the key is freed once it's done.
- Accept: From the screen lock on, nothing names the file: its row says "Encrypting a file: 1.2 GB of 4 GB", and the Logs window, cleared, "Encrypted a file (12.3s)" once it's done.
- Accept: Sleep stops the lock: no output, nothing left beside the file, and the key is freed. The progress window says "The Mac went to sleep, so FileKey stopped 1 job in progress.", with OK, and a screen lock just after keeps that note.
- Tests: services: "a screen lock during a lock leaves it going: the locked copy appears, whole, and the key is freed" | services: "...and names nothing from then on: its row says only that a file is being encrypted, and the Logs window, cleared, that one was" | services: "sleep and then a screen lock (a lid closed mid-job): the lock clears the logs but keeps the note about what sleep stopped" | checklist: 12 | unit
- Gaps: The suite uses the test build's stand-ins for the system's sleep and screen-lock notices; a real screen lock is checklist 12 only. Test idea: none beyond check 12.

### LK-50 "Stopping…" while stopped work finishes
As someone who locks the screen while a stopped lock is still finishing (a slow disk), I can see a row that names nothing so that no file name shows once the screen has locked.
- Accept: The row says only "Stopping…" from then on, and goes once the work ends.
- Accept: Nothing is written.
- Tests: services: "a screen lock while stopped work is still finishing (held just before its rename): its row names nothing from then on, it goes once the work ends, and nothing is written"
- Gaps: none

### LK-51 Quit during a lock
As someone who quits FileKey during a lock, I can count on it cleaning up before it goes so that nothing half-written is left.
- Accept: The lock stops, and FileKey waits up to 5 seconds for what it wrote to be removed, then quits; when that takes longer it quits anyway, and the next launch removes what's left.
- Tests: services: "Quit in the background during a lock stops it, waits for what it wrote to be removed, then quits" | services: "Quit while stopped work can't finish in time waits 5 seconds, then quits anyway: what it wrote is left in its recorded temp folder, and nothing is published" | services: "...and the next launch removes it"
- Gaps: The 5-second limit is tried with an unlock (the same quit), not a lock.

### LK-52 Stop during a copy to another disk
As someone who stops a lock while its locked copy is being copied to another disk, I can count on it stopping there so that nothing appears.
- Accept: The copy stops, and both temp folders are removed.
- Accept: Nothing appears where the locked copy was going.
- Tests: interop: "...and so does a stop during a lock's copy there: no locked copy appears, both temp folders removed"
- Gaps: Only through fkcli, where a test setting stands in for Stop; the app's Stop checks are on one disk.

## Locking: Crashes and the launch sweep

### LK-53 A crash during a lock on APFS
As someone who has FileKey crash, or force quits it, during a lock on APFS, I can count on nothing of the lock being left so that there's nothing to clean up.
- Accept: A crash while the locked copy is written leaves nothing: it has no name yet.
- Accept: A crash in the last step, once it's cloned into its private folder and before the rename, leaves that recorded folder, which the next launch removes.
- Tests: interop: "on a disk that clones files, a file's lock and a folder's partway through show nothing and record nothing, and a force-quit then leaves nothing" | interop: "a force-quit just after a lock's finished copy is cloned into its private folder leaves only that folder, recorded, with the whole copy in it, and the sweep removes it ("
- Gaps: none

### LK-54 A crash during a lock on another kind of disk
As someone who has FileKey crash during a lock on a disk that doesn't clone files, I can count on the next launch removing what it left so that half-done work doesn't stay.
- Accept: What a crash leaves is in a private temp folder recorded in the ledger: a partial .filekey or, for a folder, the folder's zip, which isn't encrypted.
- Accept: The next launch removes it in the background, and the Logs window says how many folders it removed ("Removed 2 leftover temporary folders.", say).
- Tests: interop: "on a disk that doesn't clone files, a force-quit folder lock leaves its zip in a private (0700) temp folder recorded in the ledger, and nothing beside the folder" | interop: "...which the next launch's sweep removes, every temp folder it left (and nothing was published)" | services: "...and the Logs window says it removed a leftover temporary folder"
- Gaps: The Logs line is read after an unlock's crash, not a lock's. Until the next launch, a crashed folder lock leaves a readable zip of the folder in a private (0700) temp folder (by design: only the person's own account can read it).

### LK-55 The sweep removes only what FileKey recorded
As someone who had FileKey crash, I can count on the next launch removing only FileKey's own leftovers so that nothing of mine is ever deleted.
- Accept: The next launch removes each recorded temp folder, off the main thread, and the Logs window says how many.
- Accept: It removes only the very folder recorded (the same disk and inode), not another made at that path since, and only paths named the way FileKey names its temp folders; a broken ledger entry is refused.
- Accept: Anything else in the folder FileKey keeps those entries in (another file, even one that reads like an entry, a folder, a link) stays as it is.
- Accept: A recorded folder that was moved is found and removed where it went (APFS and Mac OS Extended), and another folder put at its old path is left alone.
- Accept: A link inside is removed without being followed; what it leads to is left as it was.
- Tests: interop: "the next launch's sweep removes it (and nothing was published)" | services: "the next launch removes it (in the background), and nothing was published" | selftest: "the sweep removes only the very folder that was recorded (same inode), not another one made at that path since" | selftest: "the sweep only touches paths named the way FileKey names its scratch folders" | selftest: "ledger entries name the folder's disk, or don't ("-", or entries from before), and a broken one is refused" | selftest: "a temp folder moved away while in use is removed where it went, and another folder put at its path is left alone" | interop: "...and when the folder it was unpacked in was moved before the force-quit, the sweep finds the hidden temp folder where it went (" | interop: "a link in a temp folder is removed with it, and the folder it leads to is left as it was" | interop: "...and when a copy of that folder has been put back where it was, the sweep still finds the moved temp folder and removes it, and leaves the copy alone (" | unit
- Gaps: none

### LK-56 The sweep leaves alone what a running FileKey uses
As someone who starts another copy of FileKey while a lock is running, I can count on that launch's sweep not touching the lock's temp folder so that the lock isn't broken.
- Accept: A temp folder whose recorded process still runs (the same pid and start time) is left alone; a reused pid doesn't count.
- Accept: The lock using it then finishes whole.
- Accept: A finished process's entries count as abandoned, and entries in another format are refused, not acted on.
- Tests: interop: "a temp folder a running FileKey still uses is left alone by another one's sweep (" | selftest: "a ledger entry is in use only while its pid runs with the same start time (a reused pid doesn't count)" | selftest: "...a finished process's entries are abandoned, and entries in another format are refused"
- Gaps: none

### LK-57 The sweep keeps what it can't remove yet
As someone who has a temp folder left by a crash on a disk that's now unplugged (or one that can't be emptied yet), I can count on FileKey trying again at each launch so that it's removed once it can be.
- Accept: A folder the sweep can't empty yet stays in the ledger, and a later sweep removes it.
- Accept: A folder on a disk that isn't connected stays in the ledger with no time limit, the folder that disk was mounted on isn't taken for it, and it's removed once the disk is back, even as another device.
- Accept: An entry whose disk is there but whose folder isn't is dropped. One that can't be read yet stays.
- Accept: The Logs window says "Couldn't remove 1 leftover temporary folder. A disk may be disconnected. FileKey will try again next time it opens."
- Tests: interop: "a temp folder the sweep can't empty yet stays in the ledger (" | interop: "a temp folder a crash left on another disk is kept track of while that disk is away (the folder it was mounted on isn't taken for it), and removed once it's back as another device (" | interop: "...and one made after the folder it went in was moved, then force-quit, still names its disk: removed once that disk is back as another device (" | selftest: "the sweep keeps an entry whose folder's disk isn't the one there now, folder untouched, and removes the folder once its disk is back, as another device" | selftest: "...an entry whose folder's disk is there and the folder isn't (nor some of its path) is dropped, and one whose disk isn't connected is kept" | unit
- Gaps: The Logs line isn't read. Test idea: launch the test build with a ledger entry for a disk that's away and read the Logs window.

## Locking: Progress and what the app says

### LK-58 A quick lock shows only the sheet
As someone who locks a small file, I can see just the passkey sheet so that a quick lock doesn't flash windows at me.
- Accept: With a passkey set up (PK-23 covers a first lock) and no other work or report showing, only the sheet comes up (from a window that shows nothing and goes once the sheet has); no other window comes up before the sheet or after.
- Accept: A lock never opens the Logs window.
- Tests: services: "a quick lock: only its sheet comes up (its window shows nothing, and goes once the sheet has); no other window comes up, before the sheet or after" | services: "locking and unlocking never opened the Logs window" | checklist: 7
- Gaps: none

### LK-59 A slow lock shows how far it has got
As someone who locks a big file, I can see how far the lock has got so that I know it's working.
- Accept: The progress window comes up once the lock has taken a second (while FileKey is in front with no sheet up), not before.
- Accept: Its row says "Encrypting “<name>”: <amount> of <total>" with a bar that rises as it goes, and Stop.
- Accept: The window closes when the lock is done.
- Tests: services: "a slow lock brings the progress window up once it has taken a second (after " | services: "while a request works, the menu has Show Progress (which brings FileKey to the front) and Stop, the progress window shows how far it has got with Stop, and that Stop stops it: no output, nothing to report, and the window closes" | unit
- Gaps: none

### LK-60 A folder's lock shows its stages
As someone who locks a folder, I can see it being looked through, then zipped, then locked so that a long wait at the start makes sense.
- Accept: First "Preparing “<name>” to encrypt…" with a moving bar, while the folder is looked through and there's no total yet.
- Accept: Then "Preparing “<name>” to encrypt: <amount> of <total>" as it's zipped ("Zero KB of 100 KB", say), the amounts rising toward the files' total.
- Accept: Then "Encrypting “<name>”: <amount> of <total>".
- Tests: services: "a folder shows that it's being looked through (a moving bar), then how much of it is zipped (Zero KB of 100 KB), then how far its lock has got (" | interop: "zipping a folder says how far it has got: no total while the folder is looked through, then amounts rising toward its files' " | unit
- Gaps: none

### LK-61 Rows for several items, the last step and a copy
As someone who locks several items, or a file whose locked copy goes to another disk, I can see which item it's on and what it's doing at the end so that the window never looks stuck.
- Accept: With several items, the row says which it is: "Encrypting “<name>” (2 of 3): ...".
- Accept: Once every byte is through, the row says "Saving “<name>”…" with a full bar.
- Accept: While the locked copy is copied to another disk: "Copying “<name>” to its folder: <amount> of <total>".
- Accept: Names in rows have no bidi or control characters.
- Tests: selftest: "names shown in the window drop bidi and control characters" | unit
- Gaps: The app's suite shows "(1 of 2)" only for an unlock and never shows Saving or Copying for a lock (the README lists the copy's progress as not tested); Tests/Unit G-23 checks the wording alone. Test idea: a slowed lock of two files read back from the window.

### LK-62 What the Logs window and the report say
As someone who looks back at what FileKey did, I can read a line for each lock so that I know what was locked, what it's called, and why anything wasn't.
- Accept: Each lock adds "Encrypted <name> → <locked name> (<seconds>)" to the Logs window, and nothing to the progress window.
- Accept: A refusal before the sheet reads "Not encrypted: <reason>." in both windows, the reason naming the item (or with its name put in front).
- Accept: A failure after the sheet reads "Couldn't encrypt <name>: <reason>." in both windows; after a screen lock, "Couldn't encrypt a file (<code>)." without the name.
- Accept: A stopped lock adds nothing beyond the stop's own note.
- Tests: services: "...the passkey code it used and how it got the key, and what it locked into what, with how long it took" | services: "...in the progress window and the Logs window both, naming the file: “Not encrypted: <name> is already encrypted.”"
- Gaps: A failure after the sheet ("Couldn't encrypt <name>: <reason>.") isn't read back for a lock, nor the nameless line after a screen lock. Test idea: report_has after a services lock whose folder is made read-only once its sheet is up.

## Unlocking: Starting an unlock

### UL-01 Unlock from Finder's right-click menu
As someone who has a .filekey file in Finder, I can right-click it and choose Decrypt with FileKey so that an unlocked copy appears next to it after one passkey touch.
- Accept: Decrypt with FileKey shows in the right-click menu (Quick Actions and Services) for a .filekey file, with no setting changed.
- Accept: it is offered for FileKey's own file type (.filekey) only.
- Accept: choosing it asks for the passkey, and the unlocked copy, identical to what was locked, appears in the same folder.
- Tests: services: "Unlock right after asks again (nothing stays unlocked), comes back identical, and frees its key" | checklist: 6 | checklist: 8
- Gaps: That the item is offered for .filekey files only (the service takes FileKey's own type, app.filekey.file) is looked at by hand only. Idea: read the built app's service file types back, and check `pbs -dump` lists it for a .filekey and not for a .txt.

### UL-02 Double-click a .filekey, even with FileKey not running
As someone who double-clicks a .filekey file, or opens it with any program, I can have FileKey unlock it so that I don't need a menu.
- Accept: an open event asks for the passkey, and asks to bring FileKey to the front as it arrives.
- Accept: the unlocked copy appears next to the file, and the key is freed when the work ends.
- Accept: with FileKey not running, the double-click starts it and the file unlocks, with no welcome window then or at a later launch.
- Tests: services: "open events (a double-click, or any program running open) ask too, ask to bring FileKey to the front as they arrive, and free the key" | services: "a first launch that opens a locked file shows no welcome window: the file just opens (" | checklist: 8
- Gaps: The README lists open events that arrive while FileKey is still starting (it holds them until launch is done) as not tested. That macOS gives .filekey files to FileKey (its document type, as their viewer) is seen by hand only. Idea: a test hook that holds the end of launch while an open event arrives.

### UL-03 Decrypt Files… from the menu
As someone who starts from the menu bar, I can choose Decrypt Files… and pick .filekey files so that unlocked copies are saved next to them.
- Accept: the chooser says "Choose .filekey files to decrypt. Decrypted copies are saved next to them.", its button says Decrypt, and it takes several files at once but no folders.
- Accept: picking Decrypt Files… brings FileKey to the front.
- Accept: there's one chooser at a time: asking again brings it forward, and asking for Encrypt Files… closes it first.
- Accept: it isn't modal, so requests from Finder still go ahead while it's open.
- Accept: other files aren't greyed out in it; one that isn't a FileKey file is turned away before the passkey, as in UL-11.
- Tests: services: "one chooser at a time: asking for it again brings it forward, and asking for the other one closes it first" | services: "the items that open a window (Encrypt Files…, Decrypt Files…, Create Passkey…, Logs, Check Passkey Match…, the four Recovery items and Check for Updates…) bring FileKey to the front when picked; Open filekey.app, Contact Us, Open at Login and Quit don't" | services: "Decrypt Files… opens a chooser that says what to pick"
- Gaps: The test answers the chooser itself, as its button would (a chooser can't be made to pick files); a click in it is by hand only. A Finder request is sent while Encrypt Files… is open, not Decrypt Files….

### UL-04 Every unlock asks for the passkey
As someone who unlocks files, I can count on every unlock asking for my passkey so that nothing opens on an earlier touch.
- Accept: an unlock right after a lock asks again, and so does each request after it.
- Accept: a request of several files asks once for all of them.
- Accept: each request's key is freed when its work ends, so nothing stays unlocked.
- Tests: services: "Unlock right after asks again (nothing stays unlocked), comes back identical, and frees its key" | services: "two requests at once each get their own key step, one after the other, and both keys are freed" | services: "a file locked with another passkey and one changed since it was locked: one key step, then each fails with its reason, and nothing is written" | checklist: 8
- Gaps: none

### UL-05 An unlock never opens the passkey setup window
As someone who hasn't set up a passkey in FileKey on this Mac yet, I can unlock a file locked elsewhere so that I go straight to the passkey sheet instead of setting up a new passkey.
- Accept: with no passkey set up here yet, an unlock goes straight to the usual sheet, and the setup window doesn't open.
- Accept: once a passkey has answered an unlock's sheet, a first lock after it goes straight to its sheet too.
- Tests: services: "an unlock on a Mac with no passkey set up yet goes straight to the usual sheet"
- Gaps: None.

### UL-06 Cancel, or no answer, writes nothing
As someone who has second thoughts at the passkey sheet, I can press Cancel or just leave it so that nothing is unlocked.
- Accept: Cancel on the sheet writes nothing, and no window comes up to report it; the Logs window notes "Didn't decrypt “x.filekey” because the passkey prompt was cancelled."
- Accept: a sheet nobody answers closes by itself after a minute and writes nothing.
- Accept: then the progress window says "Didn't decrypt “x.filekey” because the passkey prompt closed after a minute with no answer.", with OK in place of Stop, until OK closes it.
- Tests: services: "declining the key step writes nothing" | services: "a key step nobody answers ends at the time limit and writes nothing" | services: "...and the progress window says so, with OK in place of Stop, until OK closes it" | checklist: 8
- Gaps: That Cancel brings up no window and reports nothing is checked for a lock only ("saying no at the key step shows nothing: ..."), and neither Logs line is read back after an unlock. The suite shortens the time limit, so the minute itself is checked by hand only (checklist 8). Idea: send the lock's no-window check as an unlock.

### UL-07 The sheet opens in front of me, never behind another app
As someone who starts an unlock from Finder, I can answer a passkey sheet that opens in front of me so that it never waits behind another app.
- Accept: a request from Finder asks to bring FileKey to the front as it arrives, and its sheet opens once FileKey is in front, with no Continue.
- Accept: while it waits for the key, only the sheet is up (no progress window, no Logs window), and the menu leads with Show Passkey Prompt and Stop.
- Accept: if macOS keeps another app in front anyway, the progress window, titled "Decrypt “x.filekey”", goes on top saying "Click Continue to open the passkey prompt for decrypting “x.filekey”, started through the right-click menu.", with Continue and Stop, and the sheet opens only after Continue; left alone, the wait ends at the time limit, nothing is written, and the window says "Didn't decrypt “x.filekey” because the Continue button wasn't clicked within a minute."
- Accept: once it's done, the app that was in front before gets the keyboard back.
- Tests: services: "a request from Finder asks to bring FileKey to the front as it arrives, and its sheet opens once FileKey is in front, with no Continue (in front: " | services: "while a request waits for its key, only its sheet is up (from a window that shows nothing: not the progress window, not the Logs window), and the menu leads with Show Passkey Prompt, which brings FileKey and the sheet forward, and Stop" | services: "if macOS keeps another app in front anyway, the sheet doesn't open behind it: the progress window goes on top with Continue and Stop, FileKey stays out of the Dock, FileKey coming forward some other way doesn't open the sheet, and Continue does" | services: "...and with FileKey's own test of being in front: after Continue, the sheet opens once macOS has FileKey in front" | services: "...and if nobody presses Continue, the time limit ends the wait: nothing is written, and the progress window says Continue wasn't clicked, until OK" | services: "...and once it's done (its sheet gone, the file written), the app that was in front before gets the keyboard back"
- Gaps: A real click on Continue isn't tested (the test build presses it). The window's title is read back, but its line only as wording, by unit checks tagged for other stories. Checklist 7, Apple's real sheet over another app, was run with a lock, and the sheet coming down on the screen in use is tested with locks only.

### UL-08 Back to a sheet left behind
As someone who clicked away from the passkey sheet, I can get back to it from the Dock so that the unlock can still go ahead.
- Accept: a key step left behind puts FileKey in the Dock and Command-Tab and bounces it once; FileKey leaves the Dock once the request is done.
- Accept: one that runs out of time in the background keeps FileKey in the Dock with a "!" badge until it comes forward; then the progress window says what didn't happen, and the badge and Dock icon go.
- Accept: with an app that has no Dock icon in front (like Spotlight), FileKey stays in the Dock instead of bringing another app forward.
- Tests: services: "a key step left behind puts FileKey in the Dock and Command-Tab and bounces it once, even if it goes to the background again; it leaves the Dock once the request is done" | services: "a key step that runs out of time in the background keeps FileKey in the Dock with a badge until it comes forward; then the progress window says so and the badge goes, and the Dock icon goes once FileKey is in the background again" | services: "with an app that has no Dock icon in front (like Spotlight), FileKey stays in the Dock instead of bringing another app forward; it leaves once an ordinary app is in front"
- Gaps: A real click on the Dock icon with Apple's sheet (checklist 13) was run with a lock only.

### UL-09 Requests take turns, and Stop ends the waiting ones
As someone who starts several unlocks at once, I can answer one sheet at a time, or stop them all, so that each request gets its own touch.
- Accept: two requests at once each get their own key step, one after the other, and both keys are freed.
- Accept: an unlock that arrives while a lock is still checking its files waits for that lock's sheet, though its own checks finish first.
- Accept: a request waiting behind a passkey match check nobody answered gets its own turn after the time limit.
- Accept: Stop ends the request at the sheet and those in line at once, nothing is written, and no key is left over.
- Tests: services: "two requests at once each get their own key step, one after the other, and both keys are freed" | services: "a request that comes while an earlier one is still checking its files waits for that one's sheet, though its own checks finish first" | services: "a passkey match check nobody answers ends at the time limit too, and the request waiting behind it then gets its own turn (the progress window reports both)" | services: "Stop ends every request waiting for the key at once (the one at the sheet and those in line): nothing is written, and the queued match check never opens" | services: "...and no key is left over: every one handed out was freed"
- Gaps: none

### UL-10 No folder-access prompt in Desktop, Documents or Downloads
As someone who keeps .filekey files in Desktop, Documents or Downloads, I can unlock them there so that macOS doesn't stop me with a folder-access prompt.
- Accept: unlocking a file on the Desktop, in Documents and in Downloads brings up no folder-access prompt (this build isn't sandboxed).
- Tests: checklist: 9
- Gaps: Checked by hand on a development build only, and the checklist asks to write down what happens rather than naming a pass; the README lists privacy prompts among what an install by normal download still has to check.

### UL-65 A passkey that can't unlock, or a sheet that fails
As someone who touches a passkey that can't give FileKey its key, or whose passkey sheet fails, I can be told why so that I know what to try next.
- Accept: a passkey that can't give FileKey its key writes nothing, and the progress window, until OK, and the Logs window say "Didn't decrypt “x.filekey”. This passkey doesn't work with FileKey. Try one saved in Apple's Passwords app."
- Accept: an error from Apple's sheet writes nothing, and both say the prompt couldn't finish, with the error's number: "Didn't decrypt “x.filekey”. The passkey prompt couldn't finish (error 1004). Try again."
- Accept: an answer FileKey can't use writes nothing, and both say "Didn't decrypt “x.filekey”. The passkey prompt gave an answer FileKey can't use. Try again."
- Tests: services: "a passkey that can't give FileKey its key (no PRF) writes nothing, and the progress window and the Logs window say so, and where to keep one that can" | services: "...an error from Apple's sheet writes nothing, and both say the prompt couldn't finish, with the error's number, and to try again" | services: "...and so does an answer FileKey can't use"
- Gaps: The errors are played by a test setting standing in for Apple's sheet (FKTestKeyError); none has been seen from the real sheet during an unlock.

## Unlocking: Turned away before the passkey

### UL-11 A file that isn't a FileKey file, or isn't a file
As someone who picks the wrong thing to unlock, I can be told so before any passkey prompt so that I don't touch for nothing.
- Accept: a plain file gets "Not decrypted: plain.txt isn't a FileKey file." in the progress window and the Logs window, and the progress window stays until OK.
- Accept: the file's first bytes decide, whatever its name, except that a plain file whose name ends .filekey is taken for an original FileKey file (UL-13).
- Accept: a named pipe, even one named .filekey, is refused without waiting for a writer: "Not decrypted: <name> isn't a regular file." A folder sent by an open event gets the same line.
- Accept: no passkey sheet comes up, and nothing is written or changed.
- Tests: services: "Unlock refuses, before the key step, a file that isn't locked, a Vault package, an original FileKey file, one that needs a newer FileKey and one for another site, each with its reason, changing nothing" | interop: "anything else -> plain" | selftest: "a named pipe is refused when opened" | selftest: "a named pipe is refused before any passkey prompt" | selftest: "...without waiting for a writer" | unit
- Gaps: The "isn't a regular file" line is never read back in the app, and no test sends a folder to Unlock. Idea: an open event with a named pipe and a folder, reading both lines.

### UL-12 A FileKey Vault package
As someone who tries to unlock a FileKey Vault package, I can be told to open it in FileKey Vault so that I know where it belongs.
- Accept: the progress window and the Logs window say "Not decrypted: vault.filekey is a FileKey Vault package. Open it in FileKey Vault.", before any passkey prompt.
- Accept: nothing is written or changed.
- Tests: services: "Unlock refuses, before the key step, a file that isn't locked, a Vault package, an original FileKey file, one that needs a newer FileKey and one for another site, each with its reason, changing nothing" | interop: "FKSP .filekey -> Vault package" | unit
- Gaps: none

### UL-13 A file from the original FileKey
As someone who has a file locked by the original FileKey, I can be pointed to v1.filekey.app so that I can still open it.
- Accept: a .filekey without FileKey's magic at its start gets "Not decrypted: old.filekey was encrypted with the original FileKey. Decrypt it at v1.filekey.app.", before any passkey prompt.
- Accept: names ending .filekey, .shared.filekey or .shared_filekey count, in any mix of capitals.
- Accept: nothing is written or changed.
- Tests: services: "Unlock refuses, before the key step, a file that isn't locked, a Vault package, an original FileKey file, one that needs a newer FileKey and one for another site, each with its reason, changing nothing" | interop: ".filekey without magic -> original FileKey (v1)" | unit
- Gaps: none

### UL-14 A damaged file, or one that needs a newer FileKey
As someone who has a file from a newer FileKey, or one damaged at its start, I can be told so before any passkey prompt so that I know to update or find another copy.
- Accept: a FileKey file with a kind of lock (suite) or flags this version doesn't know gets "Not decrypted: newer.filekey is damaged, or needs a newer version of FileKey."
- Accept: a .filekey that starts with FileKey's magic but ends inside its 12-byte header gets the same line, not the original-FileKey one; under a name not ending .filekey, the same bytes are "isn't a FileKey file".
- Accept: so does an empty .filekey, or one cut short inside the magic itself (as FKE); a .filekey of three other bytes is an original FileKey file.
- Tests: services: "Unlock refuses, before the key step, a file that isn't locked, a Vault package, an original FileKey file, one that needs a newer FileKey and one for another site, each with its reason, changing nothing" | interop: "unknown suite" | interop: "unknown flags byte" | interop: "a .filekey with FKEY's magic but cut short -> damaged (unsupported), not an original FileKey file; named otherwise -> plain" | interop: "...and so is an empty .filekey, or one cut short inside the magic (FKE)" | unit
- Gaps: A newer format version and a reserved byte that isn't zero are tried by the unit tests only.

### UL-15 A file locked for another FileKey site
As someone who has a file locked for another FileKey site, I can be told so before any passkey prompt so that I don't touch for a file this site's passkey can't open.
- Accept: the progress window and the Logs window say "Not decrypted: other-site.filekey was encrypted for a different FileKey site.", and nothing is written.
- Accept: sites are told apart by the tag in the header, and the same site configured twice isn't taken for two.
- Tests: services: "Unlock refuses, before the key step, a file that isn't locked, a Vault package, an original FileKey file, one that needs a newer FileKey and one for another site, each with its reason, changing nothing" | interop: "other site's namespace" | selftest: "the same RP ID configured twice isn't a tag collision" | selftest: "namespaces that share a tag (" | unit
- Gaps: none

### UL-16 A mix of files: the ones that can be unlocked still are
As someone who picks several files at once, I can get the ones that open even if others don't so that one bad file doesn't cost me the rest.
- Accept: each file turned away before the key step gets its own "Not decrypted:" line, in the progress window and the Logs window.
- Accept: when every file is turned away, the progress window comes up at once with the reasons and OK, and no sheet comes.
- Accept: when some pass, their one sheet comes first, they unlock, and the progress window then says what was turned away.
- Accept: past six lines, the report ends with how many more there are and points to the Logs window, which has them all (AP-23).
- Accept: a file that fails after the key step gets its "Couldn't decrypt" line, and the others in the request still unlock.
- Tests: services: "Unlock refuses, before the key step, a file that isn't locked, a Vault package, an original FileKey file, one that needs a newer FileKey and one for another site, each with its reason, changing nothing" | services: "a file locked with another passkey and one changed since it was locked: one key step, then each fails with its reason, and nothing is written" | services: "the code that starts with fkeyrec1 works too, typed in capitals and split over lines; with a file it doesn't open in the mix, it unlocks the rest, and the progress window says which it couldn't, until OK" | services: "a mixed unlock (a file that isn't locked, one locked with another passkey, then a good one)" | services: "eight files turned away at once: the report shows six, then how many more and where to see them all (Logs), and the Logs window has all eight" | services: "a mixed unlock cancelled at the key step: the file already turned away stays reported, the cancel adds nothing, and nothing is written" | unit
- Gaps: None.

### UL-67 A locked file that can't be read, or is gone
As someone who picks a locked file FileKey can't read, or one that's gone by the time it's checked, I can get a reason so that I know nothing was unlocked.
- Accept: a .filekey FileKey isn't allowed to read is refused before any sheet (open_failed): "Not decrypted: <name>: Permission denied."
- Accept: one that's gone is refused (not_found): "Not decrypted: <name>: No such file or directory."
- Accept: nothing is written.
- Tests: interop: "a file FileKey isn't allowed to read is refused (open_failed: Permission denied), and one that's gone too (not_found: No such file or directory), for a lock and an unlock, nothing written"
- Gaps: Through fkcli only: the app's lines aren't read back, nor a file that goes after the sheet.

### UL-17 A locked file whose name was changed
As someone who renamed a locked file, even dropping its .filekey ending, I can still unlock it so that the copy gets its original name back.
- Accept: a FileKey file is known by its first bytes, whatever it's called.
- Accept: the copy takes the name stored inside, not the locked file's name: x.filekey can unlock to Top.zip.
- Tests: interop: "a zip locked without the folder mark (as filekey.app's bundles are today) unlocks to the zip" | interop: "unicode name kept" | unit
- Gaps: No test unlocks a locked file whose name doesn't end in .filekey; being known by its first bytes is checked only by the unit tests. Finder doesn't offer Decrypt with FileKey for such a file, so it would come in by Decrypt Files… or an open event.

## Unlocking: After the passkey

### UL-18 Another passkey's file, or a changed one
As someone who unlocks a file another passkey locked, or one changed since it was locked, I can be told so after one touch so that nothing wrong is written.
- Accept: the request asks for the passkey once; then each such file gets "Couldn't decrypt theirs.txt.filekey: it was encrypted with a different passkey, or it has been changed." in the progress window and the Logs window.
- Accept: a byte changed in the stored details or the contents, a byte added at the end, or the wrong passkey each fail this way (auth_failed), and nothing is written.
- Accept: with a recovery code instead, the line says "this recovery code is for a different passkey, or the file has been changed".
- Tests: services: "a file locked with another passkey and one changed since it was locked: one key step, then each fails with its reason, and nothing is written" | services: "the code that starts with fkeyrec1 works too, typed in capitals and split over lines; with a file it doesn't open in the mix, it unlocks the rest, and the progress window says which it couldn't, until OK" | interop: "flipped payload byte" | interop: "flipped metadata byte" | interop: "byte appended" | interop: "wrong passkey" | unit
- Gaps: none

### UL-19 A file cut short
As someone who has a download that stopped early, I can be told the file is incomplete or changed so that I fetch it again.
- Accept: a file cut right after its header fails as truncated, one cut where its encrypted data starts as no_chunks, and one cut partway into its first chunk as incomplete_chunk; the app words each as "Couldn't decrypt x.filekey: the file is incomplete or damaged (<code>)."
- Accept: a file cut inside its last chunk, or missing its whole last chunk, fails as auth_failed, which the app words as "it was encrypted with a different passkey, or it has been changed".
- Accept: nothing is written.
- Tests: interop: "cut after the header" | interop: "cut where the payload starts -> " | interop: "cut 10 bytes into the first chunk -> " | interop: "last chunk cut short" | interop: "whole last chunk removed" | unit
- Gaps: No cut-short file goes through the app, so its line isn't read back there; the unit tests check the wording of each of the six codes.

### UL-20 Stored details that break the format's rules
As someone who has a file whose stored details open with the key but break one of the format's rules, I can have it refused so that nothing odd is written.
- Accept: each of 20 rule breaks gives that rule's own code, the same as filekey.app's core: an unknown details version; a slash, backslash or control character in the name; a name starting or ending with a space, or one that is "." or ".."; a name or type that isn't UTF-8 or is longer than the format allows; more extras than allowed, an extra with an empty key, a key that isn't UTF-8 or a value longer than allowed, or two with one key; bytes left over; a size or a time too large; and more or less data than the size says.
- Accept: nothing is written.
- Accept: the app words these as "it's damaged, or needs a newer version of FileKey", or, for data that doesn't match the size, "the file is incomplete or damaged (size_mismatch)" (or size_overrun).
- Tests: interop: "make-badmeta made all " | interop: "version -> metadata_version" | interop: "separator -> filename_separator" | interop: "backslash -> filename_separator" | interop: "control -> filename_control" | interop: "space -> filename_space" | interop: "dotdot -> filename_dotdot" | interop: "name-utf8 -> filename_utf8" | interop: "mime-utf8 -> mime_utf8" | interop: "dup-extras -> extras_duplicate" | interop: "empty-extras-key -> extras_key_length" | interop: "trailing -> metadata_trailing" | interop: "size-too-large -> size_too_large" | interop: "created-too-large -> created_too_large" | interop: "overrun -> size_overrun" | interop: "short -> size_mismatch" | interop: "name-length -> filename_length (Swift: " | interop: "mime-length -> mime_length (Swift: " | interop: "extras-count -> extras_count (Swift: " | interop: "extras-value-length -> extras_value_length (Swift: " | interop: "extras-key-utf8 -> extras_key_utf8 (Swift: "
- Gaps: No such file goes through the app; the unit tests check the wording of every code.

## Unlocking: filekey.app and other people

### UL-21 Files go both ways with filekey.app
As someone who uses filekey.app too, I can unlock here what it locked and unlock there what I lock here so that I'm not tied to one of them.
- Accept: files of many sizes around the chunk edges (0, 1, 100, 65,535 to 65,537, 196,608 and 200,000 bytes) locked by filekey.app's core unlock here with the same bytes and name.
- Accept: files locked here, one of 128 MiB among them, open in filekey.app's core with the same bytes, and FileKey unlocks that one again, leaving no temp folder.
- Accept: extras come back with the same keys, values and order, and with the same salt the Mac's lock is byte for byte filekey.app's.
- Accept: by hand, files come back identical both ways between the app and filekey.app, and one locked here opens with recover.html and a recovery code.
- Tests: interop: "suite 0x02, " | interop: "Swift-locked " | interop: "Swift unlocks it again, no temp folders left (took " | interop: "metadata extras decode with the same keys, values and order in both" | interop: "Swift encryption == TS encryption (fixed salt, 200,000 bytes)" | interop: "Swift core matches vectors.json (" | checklist: 10 | checklist: 11
- Gaps: none

### UL-22 A file shared with me opens, and its sender is checked
As someone who was sent a file shared from filekey.app, I can unlock it with my passkey so that I get it and know whose it is.
- Accept: a file shared from Alice to Bob unlocks for Bob with the same bytes, and the sender is verified as Alice's passkey.
- Accept: the Logs window's line for it adds ", shared by" and the sender's passkey code: "Decrypted x.bin.filekey → x.bin, shared by <code> (0.1s)".
- Accept: since it's from someone else, it's always marked as downloaded, or not unlocked at all (UL-33).
- Tests: interop: "suite 0x01 shared file from Alice opens for Bob, sender verified as Alice (b29f9a14)"
- Gaps: The app never unlocks a shared file in services, so the ", shared by" part is untested. Idea: a services unlock of a shared fixture that checks the Logs window has ", shared by".

### UL-23 A shared file that isn't mine to open, or was tampered with
As someone who shares files, or is sent them, I can count on a shared file opening only for its recipient, and only as it was sent, so that nobody else reads it and nothing forged gets through.
- Accept: the sender's passkey can't open a file shared to someone else.
- Accept: a shared file whose sender key was swapped for another real key, is off the curve or has a bad prefix, whose one-time key is off the curve, whose details length is out of bounds, with a byte changed in its details or contents, or cut short or cut inside its keys, is refused with the same code as filekey.app's core.
- Accept: nothing is written.
- Tests: interop: "the sender can't open a file shared to someone else" | interop: "opened by the sender, not the recipient" | interop: "sender key swapped for another real key" | interop: "sender key off the curve" | interop: "sender key with a bad prefix" | interop: "ephemeral key off the curve" | interop: "metadata length out of bounds" | interop: "flipped metadata byte" | interop: "flipped payload byte" | interop: "last chunk cut short" | interop: "cut inside the keys"
- Gaps: What the app says for each of these is never read back.

### UL-24 A folder locked here, opened on filekey.app
As someone who locks a folder here, I can open it on filekey.app so that I get its files there as a zip.
- Accept: a folder locks to "My Folder.zip.filekey", the name filekey.app gives its bundles.
- Accept: filekey.app's core opens it to a zip of the folder (My Folder/a.txt, sub/b.bin, empty/, and no __MACOSX) whose files match the originals byte for byte.
- Accept: the lock marks it as a folder (the extra app.filekey.bundle = folder), which filekey.app reads like any extra.
- Tests: interop: "folder locks to 'My Folder.zip.filekey' (web bundle naming), no temp folders left" | interop: "TS opens it to a zip with My Folder/a.txt, sub/b.bin, empty/ (no __MACOSX)" | interop: "...and every file in it matches the original byte for byte" | interop: "a folder's lock marks it as a folder (the extra app.filekey.bundle = folder), which TS reads like any extra"
- Gaps: Checklist 10 tries single files; nobody has opened a folder locked here on the real filekey.app site.

### UL-25 A zip comes back as a zip unless it's marked as a folder
As someone who unlocks a zip, I can get the very zip back unless it was locked as a folder so that FileKey unpacks only what it locked as one.
- Accept: a zip locked without the folder mark (as filekey.app's bundles are today) unlocks to the zip, byte for byte; so does one with a mark FileKey doesn't know, one whose type isn't a zip, and one whose name doesn't end in .zip (it stays Top.bin).
- Accept: a .zip of my own, locked as a file, unlocks to the same .zip.
- Accept: a zip made the way filekey.app makes bundles, marked as a folder, unpacks to its folder, empty folder and UTF-8 name included; unmarked, it stays the zip.
- Tests: interop: "a zip locked without the folder mark (as filekey.app's bundles are today) unlocks to the zip" | interop: "...and so does one with a mark FileKey doesn't know" | interop: "...or a marked one whose type isn't a zip" | interop: "...or whose name doesn't end in .zip (it stays Top.bin)" | interop: "a .zip of your own, locked as a file, unlocks to the same .zip" | interop: "a zip made the way filekey.app makes bundles, marked, unpacks to its folder (empty folder, UTF-8 name and all)" | interop: "...unmarked, as filekey.app makes them today, it stays the zip"
- Gaps: Zips in filekey.app's layout are made in the test by the TypeScript helper (with fflate), not by filekey.app itself, which doesn't mark its bundles yet.

## Unlocking: The unlocked copy

### UL-26 The copy lands next to the .filekey, under its own name
As someone who unlocks a file, I can find the copy next to the .filekey under its original name so that I know where it went.
- Accept: the copy goes in the folder the .filekey is in, and the .filekey stays.
- Accept: its name is the one stored inside, other scripts and emoji included ("Résumé 2026 📄.pdf").
- Tests: interop: "unicode name kept" | interop: "suite 0x02, " | services: "Unlock right after asks again (nothing stays unlocked), comes back identical, and frees its key" | unit
- Gaps: none

### UL-27 Nothing already there is replaced
As someone who already has a file or folder of that name, I can unlock without losing it so that nothing is overwritten.
- Accept: when the name is taken, the copy gets the next number ("Résumé 2026 📄 (2).pdf"), whole, and the file already there, with whatever was written into it since, is untouched.
- Accept: a folder already there is never touched, and the copy is "Tree (2)".
- Accept: a link of that name isn't followed: the copy lands beside it as "Shortcut (2)".
- Accept: with all 999 names a file or folder could take already there, the unlock fails (write_failed), changing none of them, and a folder's half-built copy is removed; the app says "Couldn't decrypt x.filekey: no unused file name in <folder>." ("no unused name in" for a folder).
- Tests: interop: "existing file never replaced (what was put in it since is still there): the second copy is 'Résumé 2026 📄 (2).pdf', whole" | interop: "a folder already there is never touched (what was put in it since is still there), and the second copy is 'Tree (2)'" | interop: "...and unlocks beside the link, never through it: 'Shortcut (2)', with the folder's files" | interop: "with all 999 names a file could take already there, the unlock fails (write_failed), every one of them as it was" | interop: "...and so does a folder's, the folder it built removed again" | unit
- Gaps: The app's line when no name is free is never read back.

### UL-28 Names that could mislead are made safe
As someone who gets a file whose stored name was made to mislead, I can unlock it under a safe name so that it can't pass for another kind of file or hide.
- Accept: direction-changing (bidi) and control characters are dropped: "invoice<RLO>txt.exe" comes back as "invoicetxt.exe".
- Accept: a name starting with a dot doesn't make a hidden file: ".zshrc" comes back as "_zshrc".
- Accept: a name with nothing left once cleaned up, such as "...", comes back as "filekey-output".
- Accept: names in the progress window and the Logs window drop bidi and control characters too.
- Tests: interop: "bidi override stripped (invoice<RLO>txt.exe)" | interop: "no dotfiles: .zshrc -> _zshrc" | interop: "'...' -> filekey-output" | selftest: "unlocked files' names drop bidi marks too, like the window" | selftest: "names shown in the window drop bidi and control characters" | unit
- Gaps: A folder whose stored name starts with a dot comes back as "_name" the same way; untested. No test reads a window showing such a name; the unit tests check the functions that clean names up.

### UL-29 Long names are shortened to fit
As someone who has a file with a very long name, I can still unlock it so that the copy gets a name the disk can hold.
- Accept: a stored name over 230 bytes comes back shortened to at most 230 bytes, keeping an extension of up to 16 bytes, and cut between characters, never inside one.
- Accept: names inside an unlocked folder aren't shortened: names of 264, 270 and 604 bytes (each within 255 UTF-16 units) come back as they were.
- Tests: selftest: "a 304-byte name keeps .pdf when shortened (" | selftest: "multi-byte names are shortened on character boundaries" | interop: "a folder with names of 264, 270 and 604 bytes (each within 255 UTF-16 units) locks and unlocks to the folder, every name as it was" | interop: "...and unlocks here under a name of at most 230 bytes, extension kept, though the full name is what's stored" | unit
- Gaps: The cut is by bytes, so a long name in, say, Japanese is cut shorter than the disk needs (it allows 255 UTF-16 units: README known gap); an unlocked folder's own name is cut the same way, untested.

### UL-30 Only I can read the unlocked copy
As someone who unlocks a private file, I can count on the copy being readable only by me so that other accounts on the Mac can't read it.
- Accept: an unlocked file is 0600 (only my account can read or change it), even when the .filekey could be read by anyone.
- Accept: in an unlocked folder, folders are 0700 and files 0600, or 0700 when their owner could run them.
- Accept: access rules (ACLs) that the destination folder passes to new items aren't taken on.
- Accept: on a disk that keeps no owners or permissions (exFAT and FAT, as most USB sticks and camera cards are), none of this holds: any account on the Mac can read the copy there (README known gap). On a network share, the server decides who can.
- Tests: interop: "...and unlocks to a private file" | interop: "a .filekey anyone can read still unlocks to a file only you can read (0600)" | interop: "...private: folders 0700, files 0600, or 0700 when their owner could run them" | interop: "in a folder whose access rules pass to new items, nothing an unlock makes on a disk that clones files takes them on" | interop: "...built out of sight in a private folder there, so the destination's inherited ACL never reached it (" | selftest: "a temp folder made where access rules are inherited drops them (0700, no ACL entries)" | unit
- Gaps: On a disk that doesn't clone files, inherited access rules are tried only for a folder unlocked through a temp folder on another disk, not for a single file. Whether FileKey should warn, or refuse, before unlocking onto exFAT or FAT is an open question.

### UL-31 Marked as downloaded before it appears
As someone who unlocks a file, I can have macOS check it before it opens, as it does a download, so that an unlocked app or document gets the usual warning.
- Accept: the unlocked file carries the quarantine flag, already set the moment before it appears.
- Accept: in an unlocked folder, every file and folder is marked, from the start.
- Accept: a copy that is marked is reported as marked, even one moved, with its folder, just after the unlock put it in place.
- Tests: interop: "unlocked file carries the quarantine flag, already set the moment before it appears" | interop: "...and every file and folder in it marked as downloaded" | interop: "...the folder is built out of sight, marked as downloaded from the start, and appears whole in one rename" | interop: "a file or folder moved, with the folder it's in, just after its unlock puts it in place is still reported as marked as downloaded" | unit
- Gaps: No test opens an unlocked file to see macOS's warning come up, or checks the flag's contents against what macOS expects of a download. Idea: a hand check that opens an unlocked script and an unlocked app.

### UL-32 My own file or folder on a disk that can't mark it
As someone who unlocks files they locked themselves on a disk that can't store the quarantine flag, I can still get them, with a warning, so that I know macOS won't check them.
- Accept: my own file comes back whole, and my own folder as the folder.
- Accept: the progress window says "Decrypted x.filekey, but its disk can't mark it as downloaded, so macOS won't warn before it's opened." (for a folder: "Decrypted F.zip.filekey, but its disk can't mark the files in it as downloaded, so macOS won't warn before they're opened.").
- Accept: the Logs window says "This disk can't mark the file as downloaded, so macOS won't warn before it's opened." under the line for that unlock (for a folder, "the files in it").
- Tests: services: "on a disk that can't mark files as downloaded, a file and your own folder still unlock, and the progress window and the Logs window say they aren't marked" | interop: "a folder of yours on a disk that can't take the quarantine flag unlocks to the folder, saying it isn't marked" | interop: "...and a file there comes back whole, saying it isn't marked"
- Gaps: The disk is played by a test setting (FK_FAIL_QUARANTINE, FKTestFailQuarantine); no real disk that can't store the flag, such as a network share, was tried. The line used after a screen lock ("That file's disk can't mark it as downloaded, ...") is untested.

### UL-33 Someone else's file or folder on a disk that can't mark it
As someone who is sent files and folders by other people, I can be kept from getting them unmarked so that macOS always checks what others send me.
- Accept: where nothing can be marked as downloaded, a file or folder from someone else is refused (no_quarantine), on either kind of disk, and nothing appears; the app says "Couldn't decrypt x.filekey: it's from someone else, and its disk can't mark what's in it as downloaded. Copy it to your Mac and decrypt it there."
- Accept: where the zip can be marked but the items in a folder can't, a folder from someone else comes back as the zip that was locked, itself marked, and no folder: "“Name” came back as a zip because this disk can't mark the files in it as downloaded."
- Accept: where a file's copy can be marked in its temp folder but not in the folder it's going to, a file from someone else is refused (no_quarantine) with nothing left on either disk, and one of the person's own comes back, not marked.
- Tests: interop: "a file or folder from someone else, where nothing can be marked as downloaded, is refused (no_quarantine) on either kind of disk, and nothing appears" | interop: "...one from someone else comes back as the zip that was locked (quarantine), itself marked, and no folder" | interop: "...where the copy there can't be marked as downloaded, a file from someone else is refused (no_quarantine) with nothing left on either disk, and one of yours comes back saying it isn't marked"
- Gaps: Both disks are played by a test setting (FK_FAIL_QUARANTINE), and neither line is read back in the app. Idea: services with FKTestFailQuarantine and a shared .filekey.

### UL-34 Nothing shows until the copy is whole
As someone who watches the folder while a file unlocks, I can see nothing until the copy is whole so that I never open half a file.
- Accept: on a disk that clones files (APFS), what an unlock writes has no name until it's done, so nothing shows partway through.
- Accept: when the copy has to come from a temp folder on another disk, it's copied into a hidden folder in the destination first, and nothing is visible until the final rename.
- Accept: on exFAT and FAT, which can't rename without replacing, an empty file of FileKey's own takes the name just before the copy is renamed over it, so an empty file shows under that name for a moment; nothing with the copy's data in it shows before the copy is whole.
- Tests: interop: "on a disk that clones files, an unlock partway through shows nothing and records nothing, and a force-quit then leaves nothing" | interop: "...with the quarantine flag set on the copy before it is renamed into place" | interop: "...unlocks there, twice ('x (2).bin'), marked as downloaded, nothing visible before the file itself"
- Gaps: The checks look at what's visible up to the last step, not at the moment the empty file takes the name.

### UL-35 The copy lands in the folder the .filekey is in, or not at all
As someone who renames or replaces a folder while an unlock into it runs, I can count on the copy landing in that folder or nowhere so that it never ends up somewhere else.
- Accept: renamed while the unlock runs, with a link to another folder put at its old path, the folder still gets the copy and the other folder nothing: for a file, a folder, and a file on a disk that doesn't clone files.
- Accept: moved, with a new folder put at its path, just before the .filekey is opened, the unlock is refused (moved) and nothing is written anywhere; the app says "Couldn't decrypt x.filekey: it was moved, or the folder it's in was. Try again."
- Tests: interop: "the folder an unlock writes into, renamed while it runs and a link to another folder put in its place: the file still lands in it, none in the other" | interop: "...a folder too" | interop: "...and on a disk that doesn't clone files" | interop: "a file's folder moved, and a new one put in its place, just before it's opened: the unlock or lock is refused (moved), and nothing is written anywhere"
- Gaps: The "moved" line is never read back in the app, and a folder's unlock with its folder swapped isn't tried on a disk that doesn't clone files.

### UL-36 Drop folders, and folders nothing can be saved in
As someone who unlocks in a folder with unusual permissions, I can get the copy where that's allowed, or a clear failure, so that nothing goes astray.
- Accept: in a drop folder (one I can put things in but not list), a file and a folder unlock as anywhere, and nothing else is left.
- Accept: in a folder nothing can be saved in, the unlock fails after the key step, writing nothing; on a Mac disk (APFS) the app says "Couldn't decrypt x.filekey: can't save in <folder>: Permission denied."
- Tests: interop: "in a drop folder (one you can put things in but not list), a file and a folder lock and unlock as anywhere, nothing else left"
- Gaps: A folder nothing can be saved in is tested for a lock only ("a folder nothing can be saved in is refused at once ..."). Idea: the same chmod 555 check with an unlock, and an unlock on a read-only disk image.

### UL-37 A .filekey only in iCloud Drive
As someone who keeps a .filekey in iCloud Drive, not downloaded yet, I can unlock it so that FileKey brings it down first.
- Accept: reading the file's start brings it down, and the unlock then goes on as for any file.
- Tests: checklist: 14
- Gaps: Only by hand: no test here puts a file in iCloud Drive and takes it off the Mac.

### UL-66 A disk too full for the unlocked file
As someone who unlocks a big file on a nearly full disk, I can be told it didn't fit so that no part of it is left taking up space.
- Accept: when the disk fills up partway through, the unlock fails (write_failed), and no part of the copy is left, in its folder or in a temp folder.
- Accept: the space it had taken is given back.
- Accept: the app says "Couldn't decrypt x.filekey: <folder>: No space left on device."
- Tests: interop: "disk full mid-unlock: write_failed (no space left), no partial file, space given back"
- Gaps: The app's line for it is put together as for every failed unlock; the disk-full case itself is tried through fkcli only.

### UL-68 A file bigger than the Mac's memory
As someone who unlocks a big file, I can have FileKey work through it a chunk at a time so that the unlock doesn't need as much memory as the file and my Mac stays usable while it runs.
- Accept: Each chunk's memory is let go once that chunk is unlocked, so an unlock takes a few MB of memory however big the file is: under 32 MB for a 128 MiB file.
- Accept: Once the unlock is done, FileKey's memory is back where it was, not held at the file's size.
- Tests: interop: "...and the unlock's memory stayed small too (peak "
- Gaps: The suite measures fkcli, which runs the same unlock code. The app's own memory, during an unlock and after it, is checked by hand only. Test idea: services.sh reads the test app's footprint after unlocking a big file.

## Unlocking: Folders

### UL-38 A locked folder comes back as the folder
As someone who locked a folder, I can unlock it to the folder itself so that I don't have to unzip anything.
- Accept: every file, folder, hidden file, empty folder and empty file comes back as it was, and links stay links (inside it, leading out, and dangling).
- Accept: the folder is named after the stored name without ".zip" ("Tree.zip.filekey" comes back as "Tree"), and no zip is left beside it.
- Accept: a folder 100 deep, one of 65,535 items and more, and one over 4 GiB, its big files read through ZIP64, come back whole, byte for byte.
- Accept: a zip made another way that FileKey accepts gives exactly what the zip holds, nothing more: one with ZIP64 end records, data descriptors, only the top folder, folders it doesn't list, ZIP64 sizes, odd dates, a "._" file, or a last name shaped like a ZIP64 locator among 65,535 entries.
- Tests: interop: "a locked folder unlocks to the folder: every file, folder, hidden file, empty folder and empty file as it was, links kept as links (in, out, dangling)" | interop: "...and the one 100 deep unlocks to the folder" | interop: "a folder of 65,535 items, whose zip has ZIP64 end records for its count (" | interop: "...and with one more, too" | interop: "...and unlocks to the folder again, its big files the same byte for byte, read through the zip's ZIP64 records and fields (took " | interop: "a file of 4 GiB less a byte past 4 GiB, its sizes and place in a ZIP64 field (" | interop: "...and a plain one has exactly what its zip lists" | interop: "ok -> folder" | interop: "ok-zip64-end -> folder" | interop: "ok-descriptors -> folder" | interop: "ok-top-only -> folder" | interop: "ok-implied -> folder" | interop: "ok-zip64-sizes -> folder" | interop: "ok-dates -> folder" | interop: "ok-sidecar -> folder" | interop: "fake-locator-65535 -> folder" | services: "a locked folder unlocks to the folder: the window shows the unlock, how much of the folder is unpacked (" | unit
- Gaps: none

### UL-39 Each item keeps its time
As someone who unlocks a folder, I can see each item's date as it was so that sorting by date still works.
- Accept: every item comes back with its modification time, to the 2 seconds a zip keeps.
- Accept: a leap day keeps its date, and times that can't be real (a 31st of February, a 13th month, hour 24) aren't turned into other dates: those items keep the time they were made at.
- Tests: interop: "...every item with its time, to the 2 seconds a zip keeps" | interop: "...a leap day keeps its date, and times that aren't real (a 31st of February, a 13th month, hour 24) aren't made into others ("
- Gaps: A zip keeps local times, so a folder locked in one time zone and unlocked in another comes back with its times moved by the difference (README known gap); untested.

### UL-40 Built out of sight, appearing whole in one rename
As someone who watches the folder while a locked folder unlocks, I can see nothing until the whole folder appears so that I never work in a half-built folder.
- Accept: the folder is built out of sight, in a private temp folder, already marked as downloaded, and appears whole in one rename.
- Accept: if the unlock fails or is stopped, no part of the folder appears.
- Tests: interop: "...the folder is built out of sight, marked as downloaded from the start, and appears whole in one rename" | interop: "a locked folder cut short fails to unlock (auth_failed), and no part of it appears"
- Gaps: none

### UL-41 My own links and odd names come back as they were
As someone who locked a folder with links, odd names or hard links, I can get them back as they were so that the folder works as before.
- Accept: my own links come back as links, even one leading out of the folder.
- Accept: my own names with a backslash, a bidi control, another control character or a line break come back with those characters, and hard links come back as separate files.
- Accept: names that aren't plain ASCII come back byte for byte, a last name shaped like a ZIP64 locator included.
- Accept: a folder whose own name holds characters a shell treats specially ("-Odd [1] *x?") comes back under that very name, its link and hidden file included.
- Tests: interop: "...your own links come back as they were, even one leading out of the folder" | interop: "...and unlocks to the folder '" | interop: "your own folder with a backslash, a bidi control and a line break in names unlocks to the folder with those names, and its hard links as separate files" | interop: "ok-links -> folder" | interop: "ok-control -> folder" | interop: "backslash -> folder" | interop: "bidi -> folder" | interop: "...and the folder comes back with those names, byte for byte" | interop: "...and unlocks to the folder with that name intact (the zip's end records are read only where they must be)" | unit
- Gaps: none

### UL-42 The progress window shows how far it has got
As someone who unlocks a big file or folder, I can watch how far it has got so that I know it's working.
- Accept: once the work has gone on for a second, the progress window comes up while FileKey is the front app and no sheet is up (in the background it stays down); a folder's row says "Decrypting “Tree.zip.filekey”: X of Y", then "Unpacking “Tree.zip.filekey”: X of Y" with amounts rising, then "Saving “Tree.zip.filekey”…".
- Accept: a request of several files says which it's on: "(1 of 2)", then "(2 of 2)".
- Accept: the window closes when the work is done.
- Accept: closing it while the work goes on hides it for the requests there are now; Show Progress in the menu brings it back.
- Tests: services: "a locked folder unlocks to the folder: the window shows the unlock, how much of the folder is unpacked (" | services: "an unlock of two files shows which of them it's on (" | interop: "...saying how far the unpacking has got on the way (" | unit
- Gaps: That a quick unlock brings up no window, that the window waits a second and that it closes at the end are tested with locks only (the unlock checks see its rows clear). The row for a copy onto another disk ("Copying “x.filekey” to its folder: X of Y") isn't tested in the app (the README says so), only its wording, by the unit tests.

### UL-43 A name that isn't safe brings the zip back (unsafe_name)
As someone who unlocks a folder whose zip holds a name that isn't safe, I can get the zip back, with the reason, so that nothing lands outside the folder.
- Accept: a name that climbs out (".."), is absolute, holds a NUL or an empty part, isn't marked as UTF-8 though it isn't plain ASCII, nests too deep, or leads through a link, or a link whose target holds a NUL, gives back the very zip that was locked, and no folder.
- Accept: the progress window and the Logs window say "“Name” came back as a zip because a name in it isn't safe to use."
- Tests: services: "a locked folder FileKey can't unpack exactly as it is comes back as its zip, and the progress window and the Logs say why" | interop: "dotdot -> unsafe_name" | interop: "absolute -> unsafe_name" | interop: "nul -> unsafe_name" | interop: "empty-part -> unsafe_name" | interop: "unmarked-utf8 -> unsafe_name" | interop: "deep -> unsafe_name" | interop: "in-link -> unsafe_name" | interop: "nul-link -> unsafe_name" | unit
- Gaps: none

### UL-44 Two items with one name bring the zip back (same_name)
As someone who unlocks a folder whose zip holds two items that would share a name, I can get the zip back so that neither item replaces the other.
- Accept: two items of one name, two that differ only in capitals on a disk that ignores case (as a Mac's does by default), or a file and a folder of one name give back the zip (same_name), and no folder.
- Accept: the message reads "“Name” came back as a zip because two of the items in it would have the same name here."
- Tests: interop: "dup -> same_name" | interop: "case -> " | interop: "file-as-folder -> same_name" | unit
- Gaps: The app's line is read back only for unsafe_name (UL-43). On a disk that tells capitals apart, the two names unpack, as the test expects there.

### UL-45 A name the disk can't hold brings the zip back (disk_name)
As someone who unlocks a folder with a name this disk can't hold, I can get the zip back so that no item is lost or renamed.
- Accept: a name of more than 255 characters gives back the zip (disk_name), and no folder.
- Accept: on HFS+, a name it can't hold (130 é, 260 units once decomposed) gives back the zip there.
- Accept: on exFAT, an item named like the "._" files that hold extended attributes (._a.txt) gives back the zip there, since macOS would take it for a.txt's; a folder of my own holding such a file comes back there as its zip too, so the file is kept, and as the folder on other disks.
- Accept: the message reads "“Name” came back as a zip because this disk can't hold one of the names in it."
- Tests: interop: "long-part -> disk_name" | interop: "...and one locked elsewhere with a name HFS+ can't hold (130 é: 260 units once decomposed) comes back there as its zip (disk_name)" | interop: "...but a zip with an item named like those (._a.txt) comes back as the zip there (disk_name): macOS would take it for a.txt's" | interop: "...but a file of the person's own named like those is kept, even one that starts like them: its zip comes back there (disk_name), the folder with it elsewhere" | unit
- Gaps: The app's line is read back only for unsafe_name.

### UL-46 No room for the folder brings the zip back (no_space)
As someone who unlocks a big folder on a nearly full disk, I can get the zip back when there's room for it but not the folder so that I still have my files.
- Accept: a disk that fills up while a folder is unpacked gives the zip back instead, whole, and no part of the folder.
- Accept: a disk with room for the zip but not the folder too gives the zip back, and nothing else is left.
- Accept: a network share that says it has no room at all may only not know, so the folder is unpacked there anyway.
- Accept: the message reads "“Name” came back as a zip because there isn't room on this disk to unpack it."
- Tests: interop: "a disk that fills up while a folder is unpacked gives the zip back instead (no_space), whole, and no part of the folder" | interop: "a folder with room on its disk for its zip but not the folder too comes back as the zip (no_space), nothing else left" | interop: "a folder locks there, and unlocks to the folder, marked as downloaded, and again as 'Tree (2)', whatever room the share says it has ("
- Gaps: The app's line is read back only for unsafe_name. A disk too full for even the zip fails the unlock, as a file's does (UL-66); untested for a folder.

### UL-47 A folder that takes files but not folders brings the zip back (no_folders)
As someone who unlocks a folder where an access rule allows new files but not new folders, I can still get my files so that the rule doesn't cost me the unlock.
- Accept: there, a single file unlocks as usual, and a locked folder comes back as its zip (no_folders), marked as downloaded.
- Accept: the message reads "“Name” came back as a zip because the folder it's in doesn't allow new folders."
- Tests: interop: "where an access rule allows new files but not new folders, a file locks and unlocks, a folder locks, and comes back as its zip (no_folders)"
- Gaps: The app's line is read back only for unsafe_name.

### UL-48 A damaged entry brings the zip back (checksum)
As someone who unlocks a folder whose zip has an entry that doesn't match its checksum, I can get the zip back so that no damaged file is unpacked as if it were fine.
- Accept: such a zip comes back as the very zip (checksum), and no folder.
- Accept: the message reads "“Name” came back as a zip because part of it is damaged."
- Tests: interop: "badcrc -> checksum"
- Gaps: The app's line is read back only for unsafe_name.

### UL-49 A zip FileKey doesn't unpack comes back whole (not_unpackable)
As someone who unlocks a folder whose zip FileKey doesn't unpack, I can get the very zip back so that I can open it another way.
- Accept: a zip with more than one top folder or files outside one, compressed or encrypted entries, sizes, names, flags, checksums or ZIP64 records that disagree between its parts, a ZIP64 field cut short, a comment, entries that overlap, a gap, entries out of order, bytes after its directory, a device or a pipe, a folder holding data, a link target over 1,024 bytes, more than 500,000 entries or a million items, or nothing at all comes back as the very zip (not_unpackable), and no folder.
- Accept: the message reads "“Name” came back as a zip because FileKey can't unpack this kind of zip."
- Tests: interop: "two-tops -> not_unpackable" | interop: "loose -> not_unpackable" | interop: "deflate -> not_unpackable" | interop: "encrypted -> not_unpackable" | interop: "sizes -> not_unpackable" | interop: "local-name -> not_unpackable" | interop: "local-flags -> not_unpackable" | interop: "descriptor-crc -> not_unpackable" | interop: "zip64-short -> not_unpackable" | interop: "zip64-sizes -> not_unpackable" | interop: "zip64-disagree -> not_unpackable" | interop: "comment -> not_unpackable" | interop: "overlap -> not_unpackable" | interop: "gap -> not_unpackable" | interop: "order -> not_unpackable" | interop: "trailing-directory -> not_unpackable" | interop: "device -> not_unpackable" | interop: "fifo -> not_unpackable" | interop: "folder-with-data -> not_unpackable" | interop: "long-link -> not_unpackable" | interop: "many (more entries than allowed) -> not_unpackable" | interop: "implied-many (more items than allowed, from folders the zip doesn't list) -> not_unpackable" | interop: "empty -> not_unpackable" | interop: "...and one with files under two top folders comes back as the zip (not_unpackable)" | unit
- Gaps: The app's line is read back only for unsafe_name. The real limits (500,000 entries, and a million items once the folders a zip doesn't list are counted) are tried only lowered to 10 entries (FK_MAX_ZIP_ENTRIES).

### UL-50 A folder from someone else unpacks only when it's plain (links, unsafe_name)
As someone who is sent a folder by another person, I can have it unpacked when it's plain, and get the zip when it has links or tricky names, so that nothing they made can trick me.
- Accept: a plain folder from someone else unpacks like mine, every item marked as downloaded and private.
- Accept: one with links in it comes back as the zip: "“Name” came back as a zip because it came from someone else and has links in it."
- Accept: one with a control character, a backslash or a bidi control in a name, or a name that climbs out, comes back as the zip (unsafe_name), though folders of my own keep the first three (UL-41).
- Tests: interop: "a folder from someone else (shared to you)" | interop: "...is marked as downloaded throughout, and private" | interop: "...but one with links in it" | interop: "...or a control character in a name" | interop: "...or a name that climbs out of its folder (every check applies to every file)" | interop: "...or a backslash in a name (yours keep theirs: see backslash above)" | interop: "...or a bidi control in a name (yours keep theirs: see bidi above)" | unit
- Gaps: The app's line is read back only for unsafe_name, and only for a folder of my own.

### UL-51 Other trouble writing a folder fails the unlock
As someone who unlocks a folder that can't be written for some other reason, I can be told the unlock failed so that I never get part of a folder.
- Accept: trouble writing a folder other than a full disk or a name the disk can't hold fails the unlock (write_failed) and leaves nothing: no folder and no zip.
- Accept: the app says "Couldn't decrypt Tree.zip.filekey: <what went wrong>."
- Tests: interop: "...and any other trouble writing it fails the unlock (write_failed), leaving nothing"
- Gaps: The app's line isn't read back.

## Unlocking: Other disks

### UL-52 Another Mac disk (APFS)
As someone who unlocks a .filekey on an external Mac disk, I can get the copy there as on my own disk so that the disk makes no difference.
- Accept: on another APFS disk, a file unlocks there whole, with no temp folder left.
- Accept: when its temp folder can't be on that disk, the copy is brought over, marked as downloaded before it's renamed into place, and no temp folder is left on either disk.
- Accept: a folder lands whole and marked, built out of sight in a private folder there, and one that comes back as its zip is copied over like any unlocked file.
- Tests: interop: "staged on the same disk: lands whole, temp folder removed" | interop: "...and unlocks the same way, quarantined" | interop: "...with the quarantine flag set on the copy before it is renamed into place" | interop: "a folder unlocked with its temp folder on another disk lands whole and quarantined, no temp folder left on either" | interop: "...and one that comes back as its zip there is copied over like any unlocked file"
- Gaps: The progress row for that copy ("Copying “x.filekey” to its folder: X of Y") isn't tested in the app (the README says so).

### UL-53 An exFAT disk
As someone who unlocks on an exFAT disk (a USB stick or a camera card, say), I can get the copy there as on a Mac disk so that the disk's limits don't cost me a file.
- Accept: a file unlocks there, twice ("x (2).bin"), marked as downloaded, and nothing visible comes before the file itself but the empty file that takes its name for a moment (UL-34).
- Accept: a folder unlocks there to the folder, link and all, marked, and again as "Tree (2)"; a folder with extended attributes, locked there without the "._" files that hold them, unlocks there to the folder, marked.
- Accept: an unlock there that fails, or is stopped, after making items with accented names leaves none of them, and no temp folder.
- Tests: interop: "...unlocks there, twice ('x (2).bin'), marked as downloaded, nothing visible before the file itself" | interop: "a locked folder unlocks there to the folder, link and all, quarantined, and again as 'Tree (2)'" | interop: "a folder there with extended attributes locks without the ._ files that hold them, and unlocks there to the folder, quarantined" | interop: "an unlock there that fails, or is stopped, after making items with accented names leaves none of them (temp folders " | interop: "...and locking FileKey while its placeholder is being made stops a file's unlock, a folder's, and a lock: the placeholder goes, nothing is left"
- Gaps: A known gap in the README: on exFAT and FAT a temp folder a crash leaves can't be found by its number on the disk, so a hidden one next to the work whose folder moved before the next launch may not be found, and stays until removed by hand; untested.

### UL-54 exFAT: another program's file is never replaced
As someone who unlocks on exFAT while another program writes there, I can count on its file being kept so that FileKey's stand-in never costs anyone a file.
- Accept: exFAT can't rename without replacing, so FileKey first takes the name with an empty file or folder of its own; if another program then writes into it or puts its own in its place, that one is left as theirs, and the copy is "x (2).bin" (a folder: "Tree (2)").
- Accept: a program that keeps doing that gets four names, and then the unlock fails (write_failed), so FileKey never leaves something at every name there is.
- Accept: stopped just before the copy would appear, nothing is left there, no stand-in either.
- Tests: interop: "a placeholder that another program then " | interop: "...and a folder's: the unlocked folder is 'Tree (2)' (" | interop: "...and one that takes every placeholder gets four names, then the unlock fails, a file's or a folder's" | interop: "...and locking FileKey just before it would appear leaves nothing there, no placeholder either"
- Gaps: A known gap in the README: another program could still change the stand-in in the instant between FileKey's check and its rename.

### UL-55 An HFS+ disk
As someone who unlocks on a Mac OS Extended (HFS+) disk, I can get my folders back there with their long names so that older disks still work.
- Accept: a folder with names of 304 and 604 bytes unlocks there to the folder, every name as it was.
- Accept: one locked elsewhere with a name HFS+ can't hold comes back there as its zip (UL-45).
- Tests: interop: "a folder there with names of 304 and 604 bytes locks, and unlocks there to the folder, every name as it was" | interop: "...and one locked elsewhere with a name HFS+ can't hold (130 é: 260 units once decomposed) comes back there as its zip (disk_name)"
- Gaps: No single file is unlocked on HFS+.

### UL-56 FAT disks and network shares
As someone who unlocks on a FAT disk or a network share, I can get the copy there as on other disks so that the kind of disk doesn't matter.
- Accept: on FAT, as on exFAT, an empty file of FileKey's own takes the name first, for a moment (UL-34), and nothing else visible comes before the copy.
- Accept: on a network share, the copy likewise appears only once it's whole and never replaces anything, and something from someone else is refused if the share can't mark it as downloaded.
- Accept: a share that won't put a folder in an empty one's place, as Windows won't, takes the folder once FileKey's empty one is out of the way.
- Accept: a share that refuses to change permissions doesn't stop an unlock (LK-41).
- Tests: interop: "a file and a folder unlock there, marked as downloaded, nothing visible before the copy" | interop: "...and unlocks there, twice, marked as downloaded, with nothing in sight before the file itself" | interop: "a folder locks there, and unlocks to the folder, marked as downloaded, and again as 'Tree (2)', whatever room the share says it has (" | interop: "a folder unlocks even where the disk won't put it in its empty placeholder's place" | interop: "...and where the share refuses to change permissions, a file and a folder lock and unlock all the same" | unit
- Gaps: The only network share tried is a WebDAV one, which the Mac serves to itself: macOS can't share a folder over SMB to itself without File Sharing turned on in System Settings, so SMB, NFS and AFP aren't tried. The share that won't put a folder in an empty one's place is played by a test switch, on exFAT, and so is the one that refuses to change permissions, on the WebDAV share.

## Unlocking: Stop, crashes and cleanup

### UL-57 Stop partway through leaves nothing
As someone who stops an unlock partway, I can count on nothing being left so that no half-unlocked file or folder is lying around.
- Accept: a stop (Stop or sleep) partway through decrypting a file stops it at its next chunk, and no plaintext appears; one just before the copy would appear still stops it.
- Accept: a stop during a copy onto another disk leaves nothing, and both temp folders are removed.
- Accept: Stop while a folder is unpacked stops it after the file it's on (inside a big file, at its next MiB): no folder appears, the temp folder is removed, and the key is freed; a stop just before the folder would appear still leaves nothing.
- Tests: interop: "locking FileKey partway through decrypting a file stops it at its next chunk (" | interop: "...the same for an unlock: no plaintext appears" | interop: "locking FileKey during that copy stops it: no plaintext appears, both temp folders removed" | services: "Stop while a folder is unpacked stops it after the file it's on: no folder appears, temp folder removed, key freed" | interop: "locking FileKey while a folder is unpacked stops it after the file it's on: nothing appears" | interop: "...and partway through unpacking a folder's one big file, at its next MiB (" | interop: "...and just before the finished folder would appear: still nothing" | services: "Stop during a file's unlock stops it at the next chunk" | interop: "...and locking FileKey while its placeholder is being made stops a file's unlock, a folder's, and a lock: the placeholder goes, nothing is left" | unit
- Gaps: None.

### UL-58 A stop that comes too late
As someone who presses Stop just as an unlock finishes, I can be told it finished anyway so that I'm not surprised to find the copy.
- Accept: a stop that comes once the copy is renamed into place is too late: the copy stays, whole, the next file never starts, and the progress window says "Decrypted x.filekey anyway, since it was almost done."
- Accept: once the screen has locked it says "Decrypted a file anyway, since it was almost done.", naming no file.
- Tests: services: "a Stop just after an unlocked file is renamed into place" | services: "...and an unlock the same, once the screen has locked too"
- Gaps: None.

### UL-59 Screen lock, sleep or Quit during an unlock
As someone who leaves a big unlock running, I can count on it going on when only the screen locks, and on nothing being left when the lid closes or I quit, so that it's done when I'm back, or never half done.
- Accept: a screen lock leaves an unlock going: its copy comes out whole, and nothing names it from then on (its row says "Decrypting a file: 1.2 GB of 4 GB").
- Accept: sleep stops an unlock at its next chunk and writes nothing, and the progress window says "The Mac went to sleep, so FileKey stopped 1 job in progress.", with OK.
- Accept: a screen lock also clears whatever names files: the Logs window, but for the line saying what it stopped, and any report nobody has seen, with its badge and Dock icon.
- Accept: Quit stops the unlock and waits up to 5 seconds for what it wrote to be removed, then quits; anything still left is removed at the next launch.
- Tests: unit | services: "a screen lock clears what nobody has seen yet: the report naming the file goes, and its badge and Dock icon with it, and the Logs window is empty" | services: "...while a screen lock during a file's unlock leaves it going" | services: "...and sleep during a file's unlock" | services: "Quit during a file's unlock stops it" | services: "Quit while stopped work can't finish in time waits 5 seconds, then quits anyway: what it wrote is left in its recorded temp folder, and nothing is published" | services: "...and the next launch removes it"
- Gaps: Only the test build's stand-ins for the system's sleep and screen lock notices are tested (a real screen lock is checklist 12, during a lock).

### UL-60 A crash leaves no plaintext once FileKey starts again
As someone who has FileKey crash or force quit mid-unlock, I can count on no plaintext being left once FileKey starts again so that nothing of mine lies around in hidden folders.
- Accept: on a disk that clones files, a crash mid-unlock leaves nothing, since what it wrote had no name yet, and the ledger stays empty.
- Accept: on a disk that doesn't clone files, it leaves half-written plaintext in a temp folder recorded in the ledger, and nothing in place, until the next launch removes it in the background and the Logs window says "Removed 1 leftover temporary folder."
- Accept: a force quit while a folder is unpacked leaves the part built in a hidden temp folder beside it, recorded in the ledger, which the next launch removes, also when the folder it was unpacked in had been moved.
- Accept: so does a force quit during any unlock where macOS doesn't keep its temp folders at the top of the disk (a WebDAV share, say), and the next launch removes that one too, also when the share was disconnected and connected again in between.
- Tests: services: "a crash in the middle of an unlock on a disk that clones files leaves nothing: what it wrote had no name yet, and the ledger is empty" | services: "...and the next launch's sweep has nothing to remove (" | services: "a crash in the middle of an unlock on a disk that doesn't clone files leaves half-written plaintext in a temp folder, recorded in the ledger" | services: "the next launch removes it (in the background), and nothing was published" | services: "...and the Logs window says it removed a leftover temporary folder" | interop: "on a disk that clones files, an unlock partway through shows nothing and records nothing, and a force-quit then leaves nothing" | interop: "on a disk that doesn't clone files, a force-quit unlock leaves partial plaintext in its temp folder, recorded in the ledger" | interop: "the next launch's sweep removes it (and nothing was published)" | interop: "a force-quit while a folder is unpacked leaves the part built in a hidden temp folder beside it, recorded in the ledger, and nothing in place" | interop: "...which the next launch's sweep removes" | interop: "...and when the folder it was unpacked in was moved before the force-quit, the sweep finds the hidden temp folder where it went (" | interop: "...and what a force-quit unlock leaves in it, the next launch's sweep removes (" | interop: "a force-quit unlock there leaves part of the file in a hidden temp folder of FileKey's own, recorded in the ledger" | interop: "...which the next launch's sweep removes, also once the share was disconnected and connected again ("
- Gaps: none

### UL-61 The launch cleanup removes only FileKey's own temp folders
As someone who starts FileKey after a crash, I can trust its cleanup so that it removes FileKey's leftovers and never anything of mine.
- Accept: it touches only paths named the way FileKey names its temp folders, and only the very folder that was recorded (same disk and inode), not another made at that path since. A network disk may number its folders anew when it comes back, or say they're someone else's, so there it's the same disk and path, which ends in a random name.
- Accept: on a network disk, only what FileKey makes in its temp folders goes, by name and kind, and if there's anything else in one, that stays and the folder with it: others can put things there, and a link made on the server looks like an ordinary folder from the Mac. An item the server won't tell about yet never keeps the others from going, and is tried again at the next launch.
- Accept: a temp folder moved while in use is removed where it went, and another folder put at its path is left alone; a link inside one is removed, not followed.
- Accept: a temp folder a running FileKey still uses is left alone; one it can't empty yet, or one on a disk that isn't connected, stays in the ledger and is tried again at each launch, and is removed once its disk is back, even as another device.
- Accept: when one is kept that way, the Logs window says "Couldn't remove 1 leftover temporary folder. A disk may be disconnected. FileKey will try again next time it opens."
- Tests: selftest: "the sweep only touches paths named the way FileKey names its scratch folders" | selftest: "the sweep removes only the very folder that was recorded (same inode), not another one made at that path since" | selftest: "a temp folder moved away while in use is removed where it went, and another folder put at its path is left alone" | selftest: "a ledger entry is in use only while its pid runs with the same start time (a reused pid doesn't count)" | selftest: "...a finished process's entries are abandoned, and entries in another format are refused" | selftest: "ledger entries name the folder's disk, or don't" | selftest: "the sweep keeps an entry whose folder's disk isn't the one there now, folder untouched, and removes the folder once its disk is back, as another device" | selftest: "...an entry whose folder's disk is there and the folder isn't (nor some of its path) is dropped, and one whose disk isn't connected is kept" | selftest: "...and once removed, its ledger entry goes too" | interop: "...while a link made on the server in such a folder's place, which looks like an ordinary folder from the Mac, costs nothing where it leads (" | interop: "a link in a temp folder is removed with it, and the folder it leads to is left as it was" | interop: "a temp folder a running FileKey still uses is left alone by another one's sweep (" | interop: "a temp folder the sweep can't empty yet stays in the ledger (" | interop: "a temp folder a crash left on another disk is kept track of while that disk is away (the folder it was mounted on isn't taken for it), and removed once it's back as another device (" | interop: "...and one made after the folder it went in was moved, then force-quit, still names its disk: removed once that disk is back as another device (" | unit
- Gaps: The "Couldn't remove" line in the Logs window is never read back. Idea: a services launch with a ledger entry whose disk is away, reading the Logs window.

### UL-62 Work FileKey can't keep track of is refused
As someone who has a FileKey that can't write its Application Support folder, I can have an unlock refused so that no plaintext is left where nothing would clean it up.
- Accept: a temp folder that can't be recorded in the ledger is removed, and the unlock is refused, writing nothing.
- Accept: the app says "Couldn't decrypt x.filekey: FileKey can't write to its Application Support folder. <reason>."
- Accept: when FileKey can't write there as it starts, the Logs window says "FileKey can't write to its folder in Application Support, so it can't encrypt or decrypt files."
- Tests: selftest: "a temp folder that can't be recorded in the ledger is removed and the work refused"
- Gaps: The end-to-end check uses a lock ("a temp folder that can't be recorded in the ledger isn't used: ..."), and neither of the app's lines is ever read back. Idea: the same fkcli check with an unlock.

## Unlocking: The Logs window and the system log

### UL-63 Each unlock leaves a line in the Logs window
As someone who checks what FileKey did, I can read a line for each unlock in the Logs window so that I can see what came back and where.
- Accept: each unlock adds "Decrypted notes.txt.filekey → notes.txt (0.4s)"; one that failed adds "Couldn't decrypt x.filekey: <why>."; one turned away adds "Not decrypted: <why>."
- Accept: the Logs window never opens by itself for a lock or an unlock.
- Tests: services: "Unlock refuses, before the key step, a file that isn't locked, a Vault package, an original FileKey file, one that needs a newer FileKey and one for another site, each with its reason, changing nothing" | services: "a file locked with another passkey and one changed since it was locked: one key step, then each fails with its reason, and nothing is written" | services: "locking and unlocking never opened the Logs window" | services: "the Logs window has stayed closed through every lock and unlock, and is a log: titled FileKey Logs, this copy's version and build above the log, the log under a heading for each day, Copy All and Clear below it, and no other buttons ("
- Gaps: The "Decrypted notes.txt.filekey → notes.txt" line itself is never read back.

### UL-64 Nothing about my files reaches the system log
As someone who unlocks private files, I can be sure their names stay out of the system log so that an administrator's log settings can't reveal them.
- Accept: the system log gets short event codes only (such as "event done mode=unlock"), at debug level, with no file names and none of the Logs window's lines.
- Accept: nothing is written under ~/Library/Logs.
- Tests: services: "the system log has the event codes and nothing else: no file names, and none of the Logs window's lines (" | services: "everything FileKey writes to the system log is at debug level, which macOS doesn't keep on disk unless an administrator sets it to (" | services: "no log file: nothing written under ~/Library/Logs"
- Gaps: none

## The app: How requests arrive

### AP-01 Lock from Finder's right-click menu
As someone who has a file or folder selected in Finder, I can choose Encrypt with FileKey from its right-click menu so that a locked copy is saved next to it after one passkey touch.
- Accept: Encrypt with FileKey shows in the right-click menu (or under Services, when Finder groups them) for a file and for a folder, with no setting changed.
- Accept: FileKey asks to come to the front as the request arrives, so the sheet opens in front of the app that was in front, with no Continue.
- Accept: Once a passkey is set up (a first lock on a Mac opens the setup window first: PK-23), the request asks for the passkey before anything is written, then saves "<name>.filekey" next to a file, or "<name>.zip.filekey" next to a folder.
- Accept: The key is freed once the work ends.
- Tests: services: "Lock from Finder asks for the key (the test key here), locks, and frees the key when it's done" | services: "a request from Finder asks to bring FileKey to the front as it arrives, and its sheet opens once FileKey is in front, with no Continue (in front: " | services: "a folder shows that it's being looked through (a moving bar), then how much of it is zipped (Zero KB of 100 KB), then how far its lock has got (" | checklist: 6 | checklist: 8
- Gaps: none

### AP-02 Unlock from Finder's right-click menu
As someone who has a .filekey file selected in Finder, I can choose Decrypt with FileKey from its right-click menu so that the unlocked copy is saved next to it after a passkey touch.
- Accept: Decrypt with FileKey shows for a .filekey file, with no setting changed.
- Accept: It asks for the passkey every time, even right after the same file was locked, and the unlocked copy matches the original.
- Accept: The key is freed once the work ends, so nothing stays unlocked.
- Tests: services: "Unlock right after asks again (nothing stays unlocked), comes back identical, and frees its key" | checklist: 6 | checklist: 8
- Gaps: That Decrypt with FileKey stays out of the menu for files that aren't .filekey (its Services entry takes only the app.filekey.file type) isn't checked; add it to checklist 6 (needs Finder).

### AP-03 Open a locked file, or drop it on FileKey
As someone who double-clicks a .filekey file (or drops one on FileKey's icon, or a program runs open on it), I can unlock it so that its unlocked copy appears next to it after a touch.
- Accept: Each open event (a double-click, open, a drop on FileKey's Dock or Finder icon) is one unlock request that asks for the passkey and frees the key when done.
- Accept: FileKey asks to come to the front as the file arrives, so its sheet opens in front.
- Accept: FileKey declares only .filekey files as its documents and treats everything opened as an unlock, so a drop can't start a lock, and a file that isn't locked is refused with its reason.
- Tests: services: "open events (a double-click, or any program running open) ask too, ask to bring FileKey to the front as they arrive, and free the key" | services: "Unlock refuses, before the key step, a file that isn't locked, a Vault package, an original FileKey file, one that needs a newer FileKey and one for another site, each with its reason, changing nothing" | checklist: 8
- Gaps: No test drops a file on the Dock icon or the app's icon (FileKey is in the Dock only while a sheet or a report waits); a by-hand checklist row would cover it (needs the app).

### AP-04 Files opened while FileKey starts
As someone who double-clicks a locked file while FileKey isn't running, I can have FileKey start and unlock it so that a file opened during startup isn't dropped.
- Accept: Files that arrive before FileKey has finished launching are held, then each batch becomes its own unlock request once the launch is done.
- Accept: The file unlocks after one touch, and that launch shows no welcome window.
- Tests: services: "a first launch that opens a locked file shows no welcome window: the file just opens ("
- Gaps: The README lists open events during startup as not tested: this check opens a file as FileKey launches but can't tell whether it came before the launch finished; a test-build event when a batch is held for later would let services.sh confirm that path (needs the app).

### AP-05 One touch for one request
As someone who locks or unlocks several files at once, I can do it with one passkey touch so that I don't touch once per file, while separate requests never share a touch.
- Accept: All the files of one Finder selection, or of one open event, share one key step.
- Accept: Two requests each get their own key step.
- Tests: services: "...and in a mixed selection the other files still lock, after one key step, and the progress window then says what was refused" | services: "a file locked with another passkey and one changed since it was locked: one key step, then each fails with its reason, and nothing is written" | services: "two requests at once each get their own key step, one after the other, and both keys are freed"
- Gaps: none

### AP-06 A right-click request with no files
As someone who used Encrypt or Decrypt with FileKey where no file reached FileKey, I can find out why nothing happened so that I'm not left guessing.
- Accept: Nothing is asked for or written.
- Accept: The Logs window says "The right-click menu sent no files (<the kinds of data it sent>)." and macOS is told "FileKey got no files from Finder".
- Tests: services: "a right-click request that brings no files asks for nothing, and the Logs window says the menu sent no files, and what it sent"
- Gaps: What macOS is told (“FileKey got no files from Finder”) isn't read back.

## The app: Choosing files from the menu

### AP-07 Encrypt Files… chooser
As someone who uses FileKey's menu, I can choose Encrypt Files… and pick files or folders so that they lock without going through Finder's menu.
- Accept: A chooser opens with FileKey in front, takes several files and folders, says "Choose files or folders to encrypt. Encrypted copies are saved next to them." and has the button Encrypt.
- Accept: Choosing Lock starts one request from the menu, which asks for the passkey like any other; Cancel closes the chooser and nothing happens.
- Accept: It isn't modal: Encrypt with FileKey from Finder still works while it's open, and the chooser stays open.
- Tests: services: "Lock from Finder still works while the Encrypt Files chooser is open, and the chooser stays open" | services: "the items that open a window (Encrypt Files…, Decrypt Files…, Create Passkey…, Logs, Check Passkey Match…, the four Recovery items and Check for Updates…) bring FileKey to the front when picked; Open filekey.app, Contact Us, Open at Login and Quit don't" | services: "Encrypt Files… opens a chooser that says what to pick (its button says Encrypt; several files and folders), and a file and a folder it's answered with encrypt next to them after one key step"
- Gaps: The chooser is answered by a test-build hook that runs what its Lock button runs, not by a click.

### AP-08 Decrypt Files… chooser
As someone who uses FileKey's menu, I can choose Decrypt Files… and pick .filekey files so that they unlock without going through Finder's menu.
- Accept: A chooser opens with FileKey in front, takes several files (no folders), says "Choose .filekey files to decrypt. Decrypted copies are saved next to them." and has the button Decrypt.
- Accept: It doesn't limit the choice to .filekey files; a file that isn't locked is refused before the passkey, with its reason.
- Tests: services: "one chooser at a time: asking for it again brings it forward, and asking for the other one closes it first" | services: "the items that open a window (Encrypt Files…, Decrypt Files…, Create Passkey…, Logs, Check Passkey Match…, the four Recovery items and Check for Updates…) bring FileKey to the front when picked; Open filekey.app, Contact Us, Open at Login and Quit don't" | services: "Decrypt Files… opens a chooser that says what to pick (its button says Decrypt; several files, no folders), and the files it's answered with decrypt next to them after one key step"
- Gaps: That it doesn't limit the choice to .filekey files isn't read back; the chooser is answered by a test-build hook that runs what its Unlock button runs, not by a click.

### AP-09 One chooser at a time
As someone who asks for a chooser while one is already open, I can get that one brought forward, or the other one in its place, so that choosers never pile up.
- Accept: Asking for the same chooser again brings it forward.
- Accept: Asking for the other one closes the open one first.
- Tests: services: "one chooser at a time: asking for it again brings it forward, and asking for the other one closes it first"
- Gaps: none

## The app: Several requests at once

### AP-10 Requests take turns in the order they came
As someone who starts another lock or unlock while one is going, I can have each get its own passkey sheet, in the order I asked, so that one touch never answers for another request.
- Accept: Two requests at once each get their own key step, one after the other, and both keys are freed.
- Accept: A request that comes while an earlier one is still checking its files waits for that one's sheet, though its own checks finish first.
- Accept: A passkey match check takes its turn the same way; one nobody answers ends at the time limit, so the request behind it still gets its turn, and the progress window reports both.
- Tests: services: "two requests at once each get their own key step, one after the other, and both keys are freed" | services: "a request that comes while an earlier one is still checking its files waits for that one's sheet, though its own checks finish first" | services: "a passkey match check nobody answers ends at the time limit too, and the request waiting behind it then gets its own turn (the progress window reports both)"
- Gaps: none

### AP-11 A row for each request at work
As someone who has two requests working at once, I can see a row for each in the progress window so that I can follow both.
- Accept: Each working request has its own row and bar, the one that started first on top.
- Accept: A request's row is there from the moment its work starts, and goes when that work ends.
- Tests: services: "a slow lock brings the progress window up once it has taken a second (after " | services: "two slow locks at once: a row and a bar for each, the one that started first on top, and the other's row stays once the first's work has ended" | unit
- Gaps: none

## The app: The menu bar menu

### AP-12 The menu
As someone who clicks FileKey's lock icon in the menu bar, I can see what FileKey offers in a short menu so that I can find it quickly.
- Accept: With nothing going on: Encrypt Files…, Decrypt Files…; a line; Create Passkey…, Logs, Recovery (a submenu with Set Up a Backup Key…, Show Recovery Code…, Decrypt with Recovery Code… and Decrypt with Backup Key…); a line; Open filekey.app, Check for Updates…, Contact Us; a line; Open at Login, Quit FileKey; nothing above Encrypt Files….
- Accept: Holding Option while clicking adds Check Passkey Match… right after Logs.
- Tests: services: "the menu: Encrypt Files… and Decrypt Files…, then Create Passkey…, Logs and Recovery (a submenu with Set Up a Backup Key…, Show Recovery Code…, Decrypt with Recovery Code… and Decrypt with Backup Key…), then Open filekey.app, Check for Updates… and Contact Us, then Open at Login and Quit, with no line above them; Option-click adds Check Passkey Match… after Logs"
- Gaps: none

### AP-13 Picks that open a window bring FileKey forward
As someone who picks a menu item that opens a window, I can have FileKey come to the front first so that the window or sheet opens in front, with the keyboard.
- Accept: Encrypt Files…, Decrypt Files…, Create Passkey…, Logs, Check Passkey Match…, the Recovery items and Check for Updates… bring FileKey to the front when picked; Open filekey.app, Contact Us, Open at Login and Quit FileKey don't.
- Accept: Show Progress, Show Passkey Prompt and Enter Recovery Code come forward only while there's something to show, so one left in a menu that stayed open while the work ended does nothing.
- Tests: services: "the items that open a window (Encrypt Files…, Decrypt Files…, Create Passkey…, Logs, Check Passkey Match…, the four Recovery items and Check for Updates…) bring FileKey to the front when picked; Open filekey.app, Contact Us, Open at Login and Quit don't" | services: "a Show Progress left in a menu that stayed open while the work ended shows nothing and doesn't bring FileKey to the front" | services: "while a request waits for its key, only its sheet is up (from a window that shows nothing: not the progress window, not the Logs window), and the menu leads with Show Passkey Prompt, which brings FileKey and the sheet forward, and Stop" | services: "while a request works, the menu has Show Progress (which brings FileKey to the front) and Stop, the progress window shows how far it has got with Stop, and that Stop stops it: no output, nothing to report, and the window closes" | services: "while it waits for the code, the menu leads with Enter Recovery Code (which brings FileKey to the front) and Stop" | services: "Decrypt with Recovery Code…, picked from the menu, asks to bring FileKey to the front and opens a chooser for the locked files first (active="
- Gaps: Only Decrypt with Recovery Code… is picked and seen to ask for the front (whether macOS lets a test's pick bring it forward is shown, not checked); for the others, the menu's own list of which items ask is read back.

### AP-14 The menu bar icon while a passkey is wanted
As someone who glances at the menu bar, I can see FileKey's icon turn into a fingerprint while a request waits for my passkey so that I know it's waiting on me.
- Accept: The icon is a fingerprint (read out as "FileKey, waiting for your passkey") from the start of a request's turn at the sheet to its end, including while Continue waits and while the first lock's setup window waits for a press.
- Accept: Otherwise it's a lock, read out as "FileKey, working" while requests are in progress and "FileKey" when idle.
- Tests: services: "the menu bar icon is a fingerprint while a request has its turn at the sheet (for Accessibility, “FileKey, waiting for your passkey”), and the lock otherwise: “FileKey, working” while work goes on, “FileKey” once nothing is" | unit
- Gaps: The icon isn't read while Continue waits or while the setup window waits for a press.

### AP-15 The top of the menu says what's going on
As someone who has something in progress, I can see at the top of the menu what FileKey is doing, and get to it or stop it, so that a hidden sheet or window is never a dead end.
- Accept: While a passkey sheet waits: Show Passkey Prompt (Show Passkey Setup while the first lock's setup window has the turn), a line, Working… (dimmed) and Stop, a line, then the usual items.
- Accept: While work runs: Working…, Show Progress and Stop, then a line and the usual items; Show Progress isn't there while any request has its turn at the passkey sheet (Show Passkey Prompt leads instead).
- Accept: While a request waits for its recovery code: Enter Recovery Code, a line, Working… and Stop.
- Accept: Show Passkey Prompt brings FileKey and the sheet forward; Show Progress brings FileKey and the progress window forward.
- Tests: services: "while a request waits for its key, only its sheet is up (from a window that shows nothing: not the progress window, not the Logs window), and the menu leads with Show Passkey Prompt, which brings FileKey and the sheet forward, and Stop" | services: "while a request works, the menu has Show Progress (which brings FileKey to the front) and Stop, the progress window shows how far it has got with Stop, and that Stop stops it: no output, nothing to report, and the window closes" | services: "while it waits for the code, the menu leads with Enter Recovery Code (which brings FileKey to the front) and Stop" | services: "the first lock on a Mac opens the setup window before any passkey sheet (the menu leads with Show Passkey Setup); Cancel closes it, writes nothing and reports nothing"
- Gaps: none

### AP-16 No Stop in the menu for a sheet that isn't a lock or unlock
As someone who is at the sheet for Check Passkey Match…, Show Recovery Code… or Create Passkey… with nothing else going on, I can get back to it with Show Passkey Prompt (Show Passkey Setup for Create Passkey…) at the top of the menu so that I can answer or cancel it, since the menu has no Working… or Stop for it.
- Accept: None of them counts as a job in progress, so the menu has Show Passkey Prompt or Show Passkey Setup, a line and the usual items only.
- Accept: Sleep, a screen lock and quitting still end them, and so does Stop in the progress window when that's up (for Continue, say).
- Accept: A match check or a new passkey that sleep or a screen lock ended says so in the progress window, such as "The screen locked, so the passkey match check stopped." or "The Mac went to sleep, so creating a passkey stopped." A passkey saved just as that came is there all the same, so the window says what losing it means instead (PK-25).
- Tests: unit | services: "a passkey match check at its sheet with nothing else going on: the menu leads with Show Passkey Prompt, with no Working… or Stop, and a screen lock ends it, saying so in the progress window and the Logs window" | services: "...and one saved from Create Passkey… in the menu just as the screen locks: the progress window says what losing it means, not that creating one stopped" | services: "a screen lock while Show Recovery Code…'s sheet is up ends it with nothing shown, and the progress window and the Logs window say the recovery code wasn't shown"
- Gaps: Create Passkey… (Show Passkey Setup) and sleep aren't tried this way, nor Stop in the progress window for one of these.

### AP-17 Open filekey.app
As someone who wants FileKey's website, I can choose Open filekey.app so that https://filekey.app opens in my browser.
- Accept: The site opens in the default browser, and FileKey doesn't come to the front.
- Tests: services: "Open filekey.app opens https://filekey.app (read back here without opening a browser)"
- Gaps: The browser isn't opened in the test: the address FileKey would hand macOS is read back.

## The app: The progress window

### AP-18 The window comes up only for slow work
As someone who locks or unlocks a file, I can see just the passkey sheet for quick work, and a progress window only when work takes a while, so that FileKey doesn't flash windows at me.
- Accept: For quick work, with a passkey set up (PK-23 covers a first lock) and nothing else showing, only the sheet comes up, from a clear window that goes once the sheet has; no FileKey window comes up before, around or after it.
- Accept: Work still going a second after it started brings the window up (titled FileKey, with a row and Stop), once per request, while FileKey is the front app and no sheet is underway; with FileKey in the background it stays down.
- Accept: It closes by itself a moment after the work is done, unless it has something to report.
- Tests: services: "a quick lock: only its sheet comes up (its window shows nothing, and goes once the sheet has); no other window comes up, before the sheet or after" | services: "a slow lock brings the progress window up once it has taken a second (after " | checklist: 7
- Gaps: Checklist 7 hasn't been run from Finder's own menu since the sheet started coming up on its own (README); a by-hand rerun.

### AP-19 Rows say which file and how far
As someone who is watching slow work, I can see which file it's on and how far it has got so that I know how long to wait.
- Accept: A row reads like "Encrypting “Video.mov” (2 of 3): 1.2 GB of 4 GB", with a bar that rises; "(2 of 3)" shows only when the request has several files.
- Accept: A folder first shows "Preparing “Photos” to encrypt…" with a moving bar while it's looked through, then "Preparing “Photos” to encrypt: 3 GB of 18 GB", then its lock.
- Accept: A folder's unlock shows the unlock, then "Unpacking “Photos”: A of B"; once every byte is through, a row says "Saving “Photos”…".
- Accept: When a temp folder had to be on another disk, the row then shows "Copying “Video.mov” to its folder: A of B".
- Tests: services: "a slow lock brings the progress window up once it has taken a second (after " | services: "an unlock of two files shows which of them it's on (" | services: "a folder shows that it's being looked through (a moving bar), then how much of it is zipped (Zero KB of 100 KB), then how far its lock has got (" | services: "a locked folder unlocks to the folder: the window shows the unlock, how much of the folder is unpacked (" | unit
- Gaps: The copy row never comes up in a services run (README), and the app's rows are read back only as patterns with names masked; every row's words are pinned by Tests/Unit's G-23 checks (Wording.progressRow), which aren't tagged AP-19 yet; a test-build switch like fkcli's FK_FORCE_TEMP_SCRATCH, with a slow unlock into a folder on a disk image, would bring up the copy row (needs the app).

### AP-20 The title and bottom line say what the sheet is for
As someone who sees the passkey sheet come down from the progress window, I can read what it's for and how many requests wait behind it so that I know what my touch will do.
- Accept: The window's title names the request, such as "Encrypt “a.txt”" (plain "FileKey" otherwise).
- Accept: Its bottom line reads "This passkey prompt is for encrypting “a.txt”, started through the right-click menu." (or "from the FileKey menu", "by opening the file"), with " Another one is waiting." or " 2 others are waiting." after it.
- Accept: Names show up to three, in quotes, then "and N more".
- Accept: A sheet that comes up on its own, with no progress window, shows none of this.
- Tests: services: "if macOS keeps another app in front anyway, the sheet doesn't open behind it: the progress window goes on top with Continue and Stop, FileKey stays out of the Dock, FileKey coming forward some other way doesn't open the sheet, and Continue does" | unit
- Gaps: The check reads the title (names masked) and that the line is there, never its words or the waiting count (Tests/Unit's G-20 checks cover only the names and routes it's built from, and aren't tagged AP-20); a read-back of the line's text with two requests queued behind a held sheet (needs the app).

### AP-21 The report says what didn't happen
As someone who made a request that didn't fully happen, I can read what didn't in the progress window so that nothing fails quietly.
- Accept: The window comes up with a line for each thing that didn't happen and OK in place of Stop, and stays until OK or its close button.
- Accept: A sheet nobody answered reads "Didn't decrypt “a.txt.filekey” because the passkey prompt closed after a minute with no answer."
- Tests: services: "a key step nobody answers ends at the time limit and writes nothing" | services: "...and the progress window says so, with OK in place of Stop, until OK closes it" | services: "Lock on an already-locked file is refused without asking for the key, and the progress window says so until OK" | services: "a passkey match check nobody answers ends at the time limit too, and the request waiting behind it then gets its own turn (the progress window reports both)" | unit
- Gaps: The app's report line isn't read back (the check counts one line); Tests/Unit's G-24 checks pin Wording.keyFailure's words for each ending but aren't tagged AP-21, and none joins them to the "Didn't decrypt “…”" start the app gives; a report_has for that line in the time-limit check would (needs the app).

### AP-22 Stop and Cancel aren't reported
As someone who pressed Stop, or Cancel on a sheet, I can get on without a window about it so that I'm not told what I already know.
- Accept: Stop and Cancel add nothing to report, so no window comes up for them.
- Accept: What was turned away before the sheet (a file that isn't locked, in a mixed selection) is still reported after a Stop or a Cancel.
- Tests: services: "while a request works, the menu has Show Progress (which brings FileKey to the front) and Stop, the progress window shows how far it has got with Stop, and that Stop stops it: no output, nothing to report, and the window closes" | services: "saying no at the key step shows nothing: no window comes up, and there's nothing to report (whoever said no knows)" | services: "the first lock on a Mac opens the setup window before any passkey sheet (the menu leads with Show Passkey Setup); Cancel closes it, writes nothing and reports nothing" | services: "a mixed unlock cancelled at the key step: the file already turned away stays reported, the cancel adds nothing, and nothing is written"
- Gaps: A Stop after a refusal isn't tried (a Cancel is, and both leave the report alone the same way).

### AP-23 At most six report lines
As someone who has many things reported at once, I can see the first six and a count of the rest so that the window stays a sensible size.
- Accept: Past six lines, the report ends with "…and N more. See Logs in the FileKey menu for all of them."
- Tests: services: "eight files turned away at once: the report shows six, then how many more and where to see them all (Logs), and the Logs window has all eight" | unit
- Gaps: none

### AP-24 An unlock that came back different says so
As someone who unlocked something that didn't come back quite as expected, I can read how and why so that I'm not surprised later.
- Accept: A folder that came back as its zip is reported in both windows as "“Photos” came back as a zip because <reason>.", for example "a name in it isn't safe to use".
- Accept: A file on a disk that can't mark it as downloaded is reported as "Decrypted a.txt.filekey, but its disk can't mark it as downloaded, so macOS won't warn before it's opened." (a folder: "…can't mark the files in it as downloaded, so macOS won't warn before they're opened."), with a matching line in the Logs window.
- Tests: services: "a locked folder FileKey can't unpack exactly as it is comes back as its zip, and the progress window and the Logs say why" | services: "on a disk that can't mark files as downloaded, a file and your own folder still unlock, and the progress window and the Logs window say they aren't marked" | unit
- Gaps: none

### AP-25 Continue when macOS keeps another app in front
As someone who uses a Mac that keeps another app in front when a sheet should open, I can click Continue so that the sheet never opens hidden behind that app.
- Accept: If FileKey isn't in front within a second, the progress window goes on top with Continue and Stop, its title naming the request, and its bottom line says "Click Continue to open the passkey prompt for …"; FileKey stays out of the Dock while the window can be seen.
- Accept: Only a go-ahead opens the sheet: Continue, the Dock icon, or Show Passkey Prompt in the menu; FileKey coming forward some other way, such as a click elsewhere in the window, doesn't.
- Accept: After Continue, the sheet opens once macOS has FileKey in front.
- Accept: If other windows cover the whole progress window while it waits, FileKey shows in the Dock and bounces once.
- Tests: services: "if macOS keeps another app in front anyway, the sheet doesn't open behind it: the progress window goes on top with Continue and Stop, FileKey stays out of the Dock, FileKey coming forward some other way doesn't open the sheet, and Continue does" | services: "...and with FileKey's own test of being in front: after Continue, the sheet opens once macOS has FileKey in front" | unit
- Gaps: The Dock icon and Show Passkey Prompt as the go-ahead, a real click on Continue (README), and a covered window sending FileKey to the Dock are untested; services could pick Show Passkey Prompt while Continue waits and look for continue-pressed by=menu, and open -a for by=dock (needs the app).

### AP-26 A Continue nobody clicks
As someone who doesn't click Continue, I can trust the wait to end on its own so that nothing hangs or gets written.
- Accept: After the minute, nothing is written and the window says "<what didn't happen> because the Continue button wasn't clicked within a minute." until OK.
- Accept: If Continue was clicked but FileKey never came to the front, it says "…because the passkey prompt couldn't open within a minute." instead.
- Tests: services: "...and if nobody presses Continue, the time limit ends the wait: nothing is written, and the progress window says Continue wasn't clicked, until OK"
- Gaps: A Continue clicked with FileKey never coming forward isn't tried in the app; both lines' words are pinned by Tests/Unit's G-24 checks (Wording.keyFailure with Wording.continueNotClicked and Wording.neverInFront), which aren't tagged AP-26 yet; pressing Continue with the test build still holding FileKey back from the front, then report_has for the line, would try it (needs the app).

### AP-27 Closing the window while work runs
As someone who closes the progress window during slow work, I can get on with other things so that the window doesn't come back at me.
- Accept: The close button only puts it away: the work goes on and finishes, and the same work doesn't bring it up again.
- Accept: The app that was in front before gets the keyboard back right away.
- Accept: Show Progress in the menu, or opening FileKey again, brings it back.
- Tests: services: "...and so does the progress window of slow work, closed while the work goes on: right away; the work finishes without it, and the window doesn't come back"
- Gaps: Bringing it back isn't checked; pick Show Progress after the close in that check's slow lock and read open=yes (needs the app).

### AP-28 The window's keyboard and Return
As someone who is typing in another app when the progress window comes forward, I can keep typing without pressing its buttons so that nothing is chosen by accident, while Return still puts a report away.
- Accept: The window takes the keyboard itself, not a button, and has no text field, so typing lands nowhere; Return presses OK when OK shows.
- Accept: While a sheet hangs from it, the sheet has the keyboard.
- Tests: unit
- Gaps: That the window itself takes the keyboard as it comes forward (not a button), and that a sheet on it has the keyboard, aren't read back in the app.

### AP-29 Windows open on the screen in use
As someone who has more than one display, I can see FileKey's progress, Logs and update windows on the screen I'm using so that I don't miss them.
- Accept: The progress window and the Logs window open on the screen with the pointer; one left on another screen moves over, to the same place on the new one.
- Accept: A window on another Space comes to the current Space instead of taking me there.
- Accept: The update window opens a little above the middle of the screen in use.
- Tests: unit
- Gaps: Which screen is in use (the one with the pointer) is checked only for the passkey sheet's window, and only on a Mac with two screens; the Space behaviour and the update window's place aren't checked.

### AP-30 The keyboard goes back when FileKey is done
As someone who started a lock from another app, I can get the keyboard back in that app when FileKey is done so that my typing doesn't go nowhere.
- Accept: Once the sheet is gone and the work is finished (or the window is put away or closed), the app that was in front before FileKey came forward is active again.
- Accept: Not if I went to another app meanwhile, nor while something is left to report, another request still checks its files or waits for its sheet, or another FileKey window is up.
- Tests: services: "...and once it's done (its sheet gone, the file written), the app that was in front before gets the keyboard back" | services: "...and so does the progress window of slow work, closed while the work goes on: right away; the work finishes without it, and the window doesn't come back" | checklist: 7
- Gaps: The cases where FileKey keeps the keyboard aren't checked; a services check with a second request held in its checks (FKTestCheckHold), looking for "front kept for=request" (needs the app).

## The app: The Dock icon

### AP-31 A sheet left behind puts FileKey in the Dock
As someone who clicked into another app while a passkey sheet was open, I can find my way back through the Dock so that the sheet isn't lost behind other windows.
- Accept: FileKey shows in the Dock and in Command-Tab, and its icon bounces once, not again if FileKey comes forward and goes back.
- Accept: A click on the Dock icon brings the sheet back in front, and a touch then works.
- Tests: services: "a key step left behind puts FileKey in the Dock and Command-Tab and bounces it once, even if it goes to the background again; it leaves the Dock once the request is done" | checklist: 13
- Gaps: The services check opens FileKey with open -a in place of a click; checklist 13 wants a run on the current build (README).

### AP-32 Leaving the Dock
As someone who uses FileKey from the menu bar, I can count on its Dock icon going once nothing needs it so that FileKey doesn't stay in my Dock.
- Accept: About 2 seconds after nothing needs it (no sheet open, nothing unseen, FileKey in the background), FileKey leaves the Dock and Command-Tab.
- Accept: While an app with no Dock icon (Spotlight, a menu bar app's window) is in front, FileKey stays in the Dock rather than make macOS bring another app forward, and leaves once an ordinary app is in front.
- Tests: services: "a key step left behind puts FileKey in the Dock and Command-Tab and bounces it once, even if it goes to the background again; it leaves the Dock once the request is done" | services: "with an app that has no Dock icon in front (like Spotlight), FileKey stays in the Dock instead of bringing another app forward; it leaves once an ordinary app is in front"
- Gaps: none

### AP-33 A "!" badge for a report nobody saw
As someone who was in another app when something didn't happen, I can see a "!" on FileKey's Dock icon so that I don't miss it.
- Accept: A report made while FileKey is in the background keeps FileKey in the Dock with a "!" badge, and the icon bounces once for the first line, not once per line.
- Accept: When FileKey next comes forward, the progress window shows the report and the badge goes; the Dock icon stays while FileKey is in front, and goes about 2 seconds after it's in the background again (AP-32).
- Tests: services: "a key step that runs out of time in the background keeps FileKey in the Dock with a badge until it comes forward; then the progress window says so and the badge goes, and the Dock icon goes once FileKey is in the background again" | checklist: 13
- Gaps: Only a sheet that ran out of time is tried; a request refused in full, a failed file, a match check, and sleep or a screen lock in the background aren't (the README says they take the same path); a services check like this one for a refusal sent with FileKey in the background (needs the app).

### AP-34 Opening FileKey again shows what's going on
As someone who opens FileKey again (its Dock icon, Spotlight, or the app in Finder), I can see whatever needs me so that reopening is always a way back.
- Accept: It brings forward, in this order of what there is: the open passkey sheet, the setup window, the progress window while it has work or a report, the window waiting for a recovery code, the welcome window; with none of those, the Logs window.
- Accept: While Continue waits, opening FileKey counts as Continue.
- Tests: services: "a key step left behind puts FileKey in the Dock and Command-Tab and bounces it once, even if it goes to the background again; it leaves the Dock once the request is done" | services: "a key step that runs out of time in the background keeps FileKey in the Dock with a badge until it comes forward; then the progress window says so and the badge goes, and the Dock icon goes once FileKey is in the background again" | services: "...opening FileKey again while it's up brings it forward with the keyboard, not the Logs window"
- Gaps: The setup window, the window waiting for a code, Continue, and nothing going on (the Logs window) aren't tried; open -a in each state, looking for which window came forward (needs the app).

## The app: The Logs window

### AP-35 Every step is in the log
As someone who wonders what FileKey did, I can read every step in the Logs window, with file names, so that I can check what happened to which file.
- Accept: It starts with "FileKey started".
- Accept: Each request gets a line as it arrives, naming its files and how it came: "Finder: encrypt “a.txt”", "Opened: decrypt “a.txt.filekey”" or "Menu: encrypt …" (up to three names, then "and N more").
- Accept: After each touch it says "Passkey code <code>, via <how>.", and each finished file gets a line such as "Encrypted a.txt → a.txt.filekey (0.4s)".
- Tests: services: "...and the Logs window keeps the request, naming its file and the way it came (Finder)" | services: "...the passkey code it used and how it got the key, and what it locked into what, with how long it took" | unit
- Gaps: The first line ("FileKey started") isn't read back.

### AP-36 The Logs window's layout
As someone who opens the Logs window, I can read a plain log so that nothing in it changes, or gets pressed, by accident.
- Accept: Titled "FileKey Logs", the log fills it, under a heading for each day (the full date), each line starting with its time (HH:mm:ss).
- Accept: Above the log, this copy's version and build: "FileKey for Mac 1.2 (build 20261214.0900)". Clear and a screen lock leave it.
- Accept: Below it: Copy All, Clear, and the note "Not saved to disk. Cleared when the screen locks or FileKey quits."; no other buttons.
- Accept: The log can't be edited, and opening the window puts the keyboard in it, so typing meant for another app can't press a button.
- Tests: services: "the Logs window has stayed closed through every lock and unlock, and is a log: titled FileKey Logs, this copy's version and build above the log, the log under a heading for each day, Copy All and Clear below it, and no other buttons ("
- Gaps: The note's words, the times and where the keyboard goes aren't read back (the check sees note=shown and counts days and lines); add the note's text and the view with the keyboard to the window read-back (needs the app).

### AP-37 The Logs window opens only when asked
As someone who locks and unlocks files, I can open the Logs window when I ask for it so that it's never pushed at me otherwise.
- Accept: Locking and unlocking never open it.
- Accept: It opens for Logs in the menu, a passkey match check's result (its codes, to compare with filekey.app), Contact Us with no email app, and opening FileKey with nothing in progress and no welcome window up.
- Tests: services: "locking and unlocking never opened the Logs window" | services: "the Logs window has stayed closed through every lock and unlock, and is a log: titled FileKey Logs, this copy's version and build above the log, the log under a heading for each day, Copy All and Clear below it, and no other buttons (" | checklist: 1 | checklist: 2 | checklist: 5
- Gaps: The suite never opens it, so Logs in the menu, Contact Us's fallback and opening FileKey with nothing going on are untested; services picks Logs from the menu and looks for "logs-window shown" (needs the app; the last privacy check would then have to count only locks and unlocks).

### AP-38 Clear
As someone who wants a clean log, I can press Clear so that the log starts over.
- Accept: Clear empties the log, but not the version line above it, and the next line starts under a new heading for the day.
- Tests: services: "Clear empties the log but leaves the version above it, and the next line starts under a new heading for the day"
- Gaps: none

### AP-39 Copy All
As someone who is writing to FileKey about a problem, I can press Copy All so that the whole log is on the clipboard, ready to paste.
- Accept: Copy All replaces what's on the clipboard with this copy's version and the whole log, as plain text.
- Tests: unit
- Gaps: The button itself isn't pressed in the app; the unit test runs what it runs, on a clipboard of its own.

### AP-40 A screen lock clears the log
As someone who locks the screen, I can trust FileKey's windows to forget my file names so that whoever comes to my Mac can't read them.
- Accept: A screen lock empties the Logs window and the progress window's report, including a report nobody had seen, with its badge and Dock icon.
- Accept: Only the notes about what the lock (or sleep just before it) stopped stay, and they name no file, such as "The screen locked, so FileKey stopped 1 job waiting for your passkey." What's said from then on about work still going names none either.
- Accept: What already didn't happen in work that goes on stays too, without the name, such as "Couldn't decrypt a file (auth_failed).": the rest of that work can end without a word, so nothing else would say it.
- Tests: services: "a screen lock clears what nobody has seen yet: the report naming the file goes, and its badge and Dock icon with it, and the Logs window is empty" | services: "...and names nothing from then on: its row says only that a file is being encrypted, and the Logs window, cleared, that one was" | services: "sleep and then a screen lock (a lid closed mid-job): the lock clears the logs but keeps the note about what sleep stopped" | services: "a file that failed before a screen lock, in a request that goes on past it: the progress window and the Logs window still say one wasn't decrypted, without its name" | unit | checklist: 12
- Gaps: The services checks send the test build's stand-in, not macOS's own notice, and checklist 12 wants a run on the current build (README).

## The app: The welcome window

### AP-41 A welcome window on the first launch
As someone who just installed FileKey, I can read a welcome window a moment after the first launch so that I know where FileKey is and how to lock a file.
- Accept: About a second after the first launch, a window opens, laid out as macOS's own welcome windows are: FileKey's icon on top, then "Welcome to FileKey", centered, with no gray line under it and no title in the title bar.
- Accept: Three rows follow, each with a symbol at its left: "Right-click any file or folder to encrypt" over "In Finder, choose “Encrypt with FileKey”.", "Double-click to decrypt" over "Only you can open it.", and "Find us up top" over "Look for the little lock in your menu bar."
- Accept: It has one button, "Let's Go" (the default), and doesn't take the keyboard from the app in front unless FileKey was made the active app.
- Accept: It shows once: the next launch shows none.
- Tests: services: "the first launch shows the welcome window a moment later (where FileKey is, how to lock and unlock), without taking the keyboard from the app in front when FileKey wasn't made the active app" | services: "...once only: the next launch shows no welcome window"
- Gaps: The read-back checks the title, the button, the default, that the three rows show with their symbols and that it mentions Encrypt with FileKey, not the rest of the text or how it looks (looked at by hand in light and dark mode).

### AP-42 Getting to and out of the welcome window
As someone who has the welcome window up, I can bring it back by opening FileKey and close it with "Let's Go" so that I'm returned to what I was doing.
- Accept: Opening FileKey again while it's up brings it forward with the keyboard, not the Logs window.
- Accept: "Let's Go" (or Return, or its close button) closes it, and the app that was in front before gets the keyboard back.
- Tests: services: "...opening FileKey again while it's up brings it forward with the keyboard, not the Logs window" | services: "...and pressing Let's Go closes it and gives the keyboard back to the app that was in front before"
- Gaps: Return and the close button aren't tried (README); a test-build close of the window, then the hand-back event (needs the app).

### AP-44 No welcome when the launch has something to do
As someone who starts FileKey for the first time by locking or opening a file, I can have that request go ahead with no welcome window so that my file just locks or unlocks.
- Accept: A first launch that opens a locked file, or that a Finder request starts, shows no welcome window, then or later.
- Accept: A lock or unlock that starts while the window is up closes it, and the request goes on as usual.
- Tests: services: "a first launch that opens a locked file shows no welcome window: the file just opens (" | services: "a first launch for a lock from Finder (the request starts FileKey) shows no welcome window: the lock just goes on (" | services: "Encrypt with FileKey from Finder while the welcome window is up closes it, and the lock goes on as usual"
- Gaps: none

### AP-45 No welcome while FileKey is already busy
As someone who already started something in FileKey's first second, I can carry on with no welcome window so that it doesn't get in the way.
- Accept: If FileKey already has a request, a sheet, a chooser, a recovery code step or a window of its own up when the welcome window would open, it never opens, then or later.
- Tests: services: "a first launch where something of FileKey's began first (Encrypt Files… picked at once) shows no welcome window, then or later"
- Gaps: Only a chooser is tried; the other kinds of busy (a request, a sheet, a recovery code step, a window of FileKey's) aren't.

## The app: Buttons

### AP-84 Buttons answer the pointer
As someone moving the pointer over a FileKey window, I can see which button I'm on so that the window feels alive and I know what a click will press.
- Accept: On macOS 26, a button in any of FileKey's windows turns a shade darker (lighter in dark mode) while the pointer is over it, and pressing it goes a shade further, so a press still shows: the default button a darker accent color, its title still white, any other a darker gray with its title in the usual text color. It's its own look again once the pointer leaves, its window hides, or FileKey isn't the app in front.
- Accept: A button that can't be pressed takes no shade. On macOS 15 buttons keep macOS's own look.
- Tests: unit | checklist: 18
- Gaps: The suites set the pointer's coming and going as the pointer would; a real pointer, and how the shade looks, are checked by eye (checklist 18), and macOS 15 isn't tried.

## The app: Check for Updates

### AP-46 Only when asked, and only from filekey.app
As someone who wants to know if there's a newer FileKey, I can choose Check for Updates… so that it asks filekey.app, and only then.
- Accept: It runs only when chosen from the menu, never on its own. Nothing is downloaded unless I then choose Install (AP-76). After an Install, the new version asks for the same file once more, the same way, for its What's new lines (AP-83).
- Accept: It asks https://filekey.app/mac/latest.json once, with no cookies, no cache and the user agent "FileKey"; it follows redirects only within filekey.app, reads at most 64 KiB and gives up after 15 seconds.
- Accept: The test build asks nothing online: it reads only a local file named with FKTestUpdateURL, and with none it says "This test build checks only a local file, named with FKTestUpdateURL."
- Accept: Each answer is also a line in the Logs window: "FileKey 0.1.0 (build …) is up to date.", "FileKey 0.2.0 (build …) is available. You have 0.1.0 (build …)." or "Couldn't check for updates: " and the reason.
- Tests: services: "Check for Updates in a test build never asks filekey.app: with no local file named, it has nothing to check"
- Gaps: The real request is never made by a test (README), and no check reads the Logs lines; Tests/Unit's G-27 checks exercise UpdateCheck.isFileKeyPage (which the redirect rule also uses) through the download page only; a plain unit test of UpdateCheck.fetch against a small local server (a 404, other statuses, a redirect off filekey.app, the 64 KiB cap, the time limit) would cover the rest.

### AP-47 Checking, and Cancel
As someone who started a check, I can see it working and cancel it so that I'm never stuck waiting.
- Accept: The window "FileKey Updates" comes forward with the keyboard, saying "Checking for updates…" and "Checking filekey.app for the latest version.", with a spinner and Cancel.
- Accept: Cancel, or the close button, stops the check and drops any answer.
- Accept: Choosing Check for Updates… again while it checks brings the window forward instead of starting another check.
- Tests: services: "while it checks, the update window says so, with a spinner and Cancel; choosing Check for Updates… again doesn't start another; closing it cancels the check, and its answer never comes"
- Gaps: Cancel itself isn't pressed (the close button runs the same cancel), and the line under the headline isn't read back.

### AP-48 A newer version
As someone who has an older build, I can find out a newer one is ready and get it so that I can update.
- Accept: "A new version is available", with Install and Not Now and "Version 0.2.0 is ready to install. You have 0.1.0." when FileKey can install it itself (AP-76), otherwise Download and Not Now and "Version 0.2.0 is ready to download. You have 0.1.0." (AP-81); "Build B is ready to install (or download). You have build Y." when only the build differs.
- Accept: Download opens the download page in the browser: the file's url when it's https on filekey.app or one of its subdomains, otherwise https://filekey.app/mac/.
- Accept: Builds (yyyymmdd.hhmm) are what's compared, not versions.
- Accept: Under the line that says which version is ready, the window lists what's new in it (AP-82).
- Tests: services: "a newer build with no SHA-256 listed for its .dmg: the window offers Download and Not Now, and a download page that isn't on filekey.app is ignored" | services: "with the .dmg's SHA-256 listed, the update window offers Install and Not Now" | unit
- Gaps: Download opening the page isn't checked (the test build opens nothing).

### AP-49 Up to date
As someone who is already on the newest build, I can check for updates so that I'm told I'm up to date.
- Accept: When the listed build isn't newer (the same or older), the window says "FileKey is up to date" and "You have version X (build Y).", with OK.
- Tests: services: "an older build listed, or this very build: FileKey is up to date" | unit
- Gaps: none

### AP-50 Couldn't check
As someone who checked for updates and got no answer, I can read why in plain words so that I know what to do next.
- Accept: "Couldn't check for updates", with OK and one of: "filekey.app doesn't list a version of FileKey for Mac yet." (nothing listed: a 404, or no file), "The version information on filekey.app couldn't be read." (a broken file, a version over 32 characters or with anything but plain letters and digits (A to Z, 0 to 9), dots, dashes and spaces, or more than 64 KiB), "Couldn't reach filekey.app. Check your internet connection and try again." or "filekey.app answered with an error (<reason>). Try again later."
- Tests: services: "nothing listed says so; a broken file, or one whose version has a direction-changing character, isn't read" | unit
- Gaps: Only the answer codes are read back, not the words, and an unreachable filekey.app or an HTTP error is never tried; how a file is read is covered by Tests/Unit's G-26 checks (UpdateCheck.judge, UpdateCheck.isShowable), which aren't tagged AP-50 yet; the fetch test suggested under AP-46 would cover the rest.

### AP-51 The update window's buttons and keyboard
As someone who has moved on while a check runs, I can count on the answer not taking my typing so that what I type elsewhere can't press its buttons, and the window doesn't hold FileKey up.
- Accept: Its main button answers Return and the other Escape, with a 20-point margin under the buttons for every answer.
- Accept: If I've gone to another app by the time the answer comes, it shows on top without taking the keyboard.
- Accept: It isn't modal: Finder's Lock and Unlock keep working while it's open.
- Tests: services: "the update window leaves its 20-point margin under the buttons for every answer ("
- Gaps: Only the margin is checked; a Finder lock while it's open (as the chooser check does) and a read-back of whether it took the keyboard (needs the app).

### AP-76 Install a new version from FileKey
As someone told a new version is ready, I can choose Install so that FileKey updates itself and opens again, without my going to the website.
- Accept: When filekey.app's latest.json gives the SHA-256 of the .dmg beside it and this copy can replace itself (AP-81), the update window offers Install and Not Now (AP-48).
- Accept: Install shows "Installing FileKey X…" and "FileKey will reopen when it's done.", with a spinner and Cancel. It downloads https://filekey.app/mac/FileKey.dmg the way the check asks for latest.json (no cookies, no cache, the user agent "FileKey", redirects only within filekey.app), at most 64 MB, giving up after 10 minutes, and keeps it only if its SHA-256 is the one listed.
- Accept: It opens the .dmg out of sight (read-only, not in Finder, nothing on it opened), copies the app out without the quarantine flag into a private temp folder on the same disk as this copy, puts the .dmg away, and checks the copy (AP-77).
- Accept: The new version takes this copy's place in one step (the two swap places), so there's never a moment with no FileKey there. FileKey quits and opens again as the new version once this copy is gone (AP-80). The Logs window says "Installed FileKey X (build B). FileKey is reopening."
- Tests: services: "with the .dmg's SHA-256 listed, the update window offers Install and Not Now" | services: "once the work is done, and not before, the new version takes FileKey's place, and FileKey quits and reopens as it" | unit | checklist: 16
- Gaps: The test build installs a test build from local files, moved out of the repository first (in the Documents folder it isn't offered Install, AP-81); the download from filekey.app, a Developer ID release replacing itself in Applications and Open at Login carrying over are the check by hand (checklist 16).

### AP-77 Only FileKey's own release
As someone installing an update, I can trust that only a genuine FileKey release replaces my FileKey so that a changed or swapped download never gets in.
- Accept: The app in the .dmg must be signed with FileKey's Developer ID (team PQV6T4HT58) as app.filekey.mac and notarized by Apple, with every part intact: all its architectures, its resources and anything nested in it, and no link leading out of it. A test build installs only test builds (app.filekey.mac.test).
- Accept: It must be the very version and build latest.json lists, newer than this copy, and made for this Mac's macOS and processor.
- Accept: Anything else stops the install with nothing changed and "Couldn't install the update", with Download and Not Now and one of: "The download didn't match the version filekey.app lists. Try again in a few minutes." (a SHA-256, version or build that doesn't match), "The download isn't signed by FileKey, so it wasn't installed.", "The download couldn't be opened. Try again in a few minutes." (not a disk image with FileKey in it), "Couldn't download it from filekey.app. Check your internet connection and try again." or "Something went wrong. Download the new version from filekey.app instead."; or, with OK only, "FileKey X needs macOS N or later." (or "FileKey X doesn't run on this Mac.").
- Tests: services: "a download whose SHA-256 isn't the one listed, or whose app isn't the very version and build listed, isn't installed: the window says it didn't match, and offers Download" | services: "an app signed under another name, or changed after it was signed, isn't installed: the window says it isn't signed by FileKey" | services: "one that needs a newer macOS than this Mac's isn't installed, and the window says which, with OK" | services: "a download that isn't a disk image with the app in it, or that isn't there, isn't installed either; and none of these changes the app or leaves a temp folder" | unit
- Gaps: The release rule is checked (Tests/Unit) against FileKey's real release .dmg, a copy changed after signing, a copy signed again ad hoc and Calculator, not against another developer's notarized app (none comes with macOS); an app for another processor only isn't tried, and "doesn't run on this Mac" and "Something went wrong" aren't read back.

### AP-78 Install waits for work in progress
As someone in the middle of locking or unlocking, I can choose Install anyway so that the update waits for FileKey to finish instead of cutting it off.
- Accept: The new version is downloaded and checked right away, then waits while quitting would get in the way of something: work in progress or waiting its turn, a passkey sheet or the setup window, a chooser, the recovery code shown, on the clipboard or waiting to be typed in, or a report I haven't seen.
- Accept: Meanwhile the window says "Installing FileKey X…" and "FileKey will reopen once it's done with what it's doing.", with a spinner and Cancel. Once nothing's left, it goes on by itself.
- Tests: services: "with work in progress, the checked new version waits (the window says FileKey will reopen once it's done), and Cancel then removes it with nothing changed" | services: "once the work is done, and not before, the new version takes FileKey's place, and FileKey quits and reopens as it"
- Gaps: Only a lock in progress is tried; the other things it waits for (a sheet, the recovery code shown or copied, a report) aren't.

### AP-79 Cancel an install
As someone who changed my mind, I can cancel an install so that nothing changes.
- Accept: Cancel, or the window's close button, stops the install at any point before the swap and removes what was downloaded; quitting FileKey does too. Nothing changes until the swap, the last step, which happens all at once.
- Accept: Quitting while the download is open to be checked waits for it to be put away first (up to 5 seconds, like work in progress), and a .dmg a crash left open is put away the next time FileKey opens.
- Accept: The Logs window says "Stopped installing the update. Nothing was changed."
- Tests: services: "while it installs, the window says so, with a spinner and Cancel, and Cancel stops it with nothing changed" | services: "with work in progress, the checked new version waits (the window says FileKey will reopen once it's done), and Cancel then removes it with nothing changed" | unit
- Gaps: The close button and quitting during an install aren't tried in the app (they run the same cancel), nor a crash during one: its temp folder goes in the next launch's sweep, as for any work, and putting away a .dmg it left open is a unit check (UpdateInstall.sweepMounts).

### AP-80 After an update
As someone whose FileKey just updated, I can see that it worked so that I know which version I have now.
- Accept: The first launch after Install shows "FileKey is up to date" and "You now have version X (build B).", with what's new in it (AP-83) and OK, and the Logs window says "FileKey was updated to X (build B)."
- Accept: The old copy, which the swap leaves in the temp folder, goes with that folder before FileKey quits (macOS lets only the app that made the folder into it, and the new version may not count as that app), and comes off macOS's list of apps before the new version opens if it's still there.
- Tests: services: "...says it's up to date, with the version and build it is now, and the old copy is gone, with the temp folder the swap left it in"
- Gaps: That macOS forgot the old copy isn't checked, nor a first launch of a build other than the one installed (it says nothing).

### AP-81 The download page when FileKey can't install it
As someone whose FileKey can't replace itself, I can still get the new version so that I'm never stuck on an old one.
- Accept: Download (the page, AP-48) is offered instead of Install when latest.json lists no SHA-256 for the .dmg, when this copy runs from where macOS runs a downloaded app until it's moved, from a read-only disk (a disk image), from where macOS asks before an app changes anything there (the Desktop, Documents and Downloads folders, iCloud Drive and other cloud storage, or any disk but the Mac's own: the swap would wait for that question, and FileKey with it) or from a disk that can't swap two items in one step (the Mac's own disk can), when this Mac account can't change it where it is, or when this copy isn't a FileKey release itself (a development build).
- Accept: The Logs window says why: "To install updates from FileKey, move FileKey to your Applications folder and open it from there.", "This Mac account can't change FileKey where it is, so download the new version from filekey.app.", "FileKey can't install updates on the disk it's on, so download the new version from filekey.app.", "This copy of FileKey isn't a release, so it can't install updates itself." or "This version is a download only. Get it from filekey.app."
- Accept: A failed install offers Download too (AP-77), and so does one where FileKey couldn't put the new version in its place: "FileKey couldn't replace itself. Download the new version from filekey.app instead."
- Tests: services: "with no SHA-256 listed, the window offers Download instead of Install" | services: "from a folder macOS asks about before an app changes anything there (Desktop, Documents, Downloads, cloud storage), the update window offers Download, not Install" | unit
- Gaps: In the app, the missing SHA-256 is tried, and a folder macOS asks about only when the repository is in one (on the Mac these tests are written on, it's in Documents); the other reasons are unit checks (UpdateInstall.placementProblem and blocker), and of the Logs lines only the one about moving FileKey is read back.

### AP-82 What's new before installing
As someone told a new version is ready, I can see what's new in it before I install so that I know what I'm getting.
- Accept: Under "Version X is ready to install. You have Y." (or "ready to download") the update window lists "What's new": the lines filekey.app's latest.json gives (the Mac page's What's new lines) for every version newer than this copy, up to the one offered, newest first, each after a bullet, in the gray of the line above. A new build of this same version has none, and with none the window is as it always was.
- Accept: At most 8 lines, and the list stops before it would be taller than 240 points, keeping at least the newest line, so the window always fits on the screen (the Mac page has them all). A line over 300 characters, or with control, invisible or direction-changing characters, is left out, and so is an entry whose version isn't digits and dots; nothing there stops the check.
- Tests: services: "with What's new lines listed, the update window shows those of every version newer than this one up to the one offered" | services: "the new version's What's new lines show before Install, and again in the window after FileKey reopens" | unit
- Gaps: 1.2 and earlier can't show the list: their update window has no place for it, so updating from them shows it only after FileKey reopens (AP-83).

### AP-83 What's new after an update
As someone whose FileKey just updated, I can see what's new in the version I have now so that I find the new things, even coming from a version whose update window had no list.
- Accept: The window after an update (AP-80) lists "What's new" too: the lines for every version after the one it replaced, up to this one. FileKey reads them from latest.json, asked for once more the way the check asks (AP-46), right after the Install the person chose, for 5 seconds at most; with no answer in time, the window shows without them.
- Accept: Updated from 1.2 or earlier, which don't say which version they were, it lists only this version's own lines.
- Accept: If I choose Check for Updates before the lines come, they never replace that window (its answer says which version I have).
- Tests: services: "the new version's What's new lines show before Install, and again in the window after FileKey reopens" | services: "a check chosen while the window after an update waits for its What's new lines keeps the window" | unit
- Gaps: The test reads a local file, as the check does, never filekey.app; no answer in time isn't tried.

## The app: Contact Us

### AP-52 Contact Us starts an email
As someone who has a question, I can choose Contact Us so that an email to FileKey is ready to write, with my version in it.
- Accept: A new email to contact@filekey.app opens in my email app, with the subject "FileKey for Mac" and, after a few blank lines, "FileKey for Mac <version> (build <build>), macOS <a.b.c>"; nothing is sent until I send it.
- Accept: If no email app opens, the Logs window comes forward saying "No email app opened. You can write to contact@filekey.app."
- Tests: services: "Contact Us starts an email to contact@filekey.app with the version in it (read back here without opening an email app)"
- Gaps: The test reads back the link only: the email app opening and the fallback are untested; a test-build setting that makes the open fail, then logs_have and "logs-window shown" (needs the app).

## The app: Open at Login

### AP-74 FileKey opens at login
As someone who has opened FileKey once, I can find its lock icon in the menu bar after I restart my Mac so that its menu is there without my opening FileKey again.
- Accept: The first launch from a lasting place turns on Open at Login, so FileKey opens when I log in. Not from the disk image, nor from the temporary spot macOS runs a downloaded app from until it's moved: those leave it for a launch from a lasting place.
- Accept: Once only. After that, my choice stands, whether made in FileKey's menu or in System Settings: a FileKey I removed from Login Items stays removed.
- Accept: A launch that couldn't turn it on leaves it for the next launch to try again, unless macOS left it waiting for my approval: that's mine to give, in System Settings.
- Accept: A test build never adds anything to the Mac's Login Items: it has a stand-in, kept in its own preferences.
- Tests: services: "the first launch turns on Open at Login, and the menu shows it checked" | services: "...once only: turned off, it stays off when FileKey opens again" | unit | checklist: 15
- Gaps: In the tests, the test build's stand-in plays the Mac's Login Items; the real thing is only the check by hand (checklist 15). A launch that couldn't turn it on, then the next launch's try, isn't run.

### AP-75 Turning Open at Login off and on
As someone who doesn't want FileKey opening when I log in, I can choose Open at Login in its menu to turn it off, and again to turn it back on, so that FileKey opens only when I want it to.
- Accept: Open at Login is after a line, just above Quit FileKey, with a checkmark while it's on. Picking it turns it off, or on. It doesn't bring FileKey to the front.
- Accept: While macOS waits for me to allow it, it isn't checked, and picking it opens Login Items in System Settings, where I can. So does a pick that macOS turns down but leaves waiting for me (as it does once I've turned FileKey off there), with no message.
- Accept: Otherwise, if macOS won't make the change, nothing changes and the Logs window opens saying "Couldn't turn on Open at Login. You can add FileKey in System Settings under Login Items." (or, turning it off, "Couldn't turn off Open at Login. You can remove FileKey in System Settings under Login Items.").
- Tests: services: "Open at Login in the menu turns it off and on again, with the checkmark following, and doesn't bring FileKey to the front" | services: "Open at Login waiting for the person to allow it: picking it opens Login Items in System Settings (not in a test build), again while it waits, and it isn't checked meanwhile; so does one macOS turns down but leaves waiting, with no message" | services: "Open at Login that macOS won't turn on stays off, and the Logs window opens to say so and where to add FileKey instead" | unit | checklist: 15
- Gaps: The test build opens no System Settings, and its stand-in plays macOS's answers; turning it off failing isn't tried.

## The app: Stop, sleep, screen lock and quitting

### AP-53 Stop ends everything waiting for a passkey
As someone who changed my mind, I can press Stop so that the open sheet closes and nothing waiting behind it goes ahead.
- Accept: Stop closes the open sheet and drops every request waiting in line; nothing is written, and a queued match check never opens.
- Accept: No key is left over, and a passkey answer that arrives after the stop is thrown away, so the next request waits for its own.
- Tests: services: "Stop ends every request waiting for the key at once (the one at the sheet and those in line): nothing is written, and the queued match check never opens" | services: "...and no key is left over: every one handed out was freed" | services: "a late passkey answer for a stopped request is dropped: the next request keeps waiting for its own and gets it once (" | unit
- Gaps: none

### AP-54 Stop while files are still being checked
As someone who stops a request while it's still checking its files, I can have it end there so that it never reaches a sheet.
- Accept: The rest of its files go unchecked, no sheet opens, nothing is written, and the menu soon no longer says Working….
- Accept: The Logs window says "Stopped 1 job in progress." (a request still checking counts as in progress).
- Tests: services: "Stop while a request is still checking its files ends it there, with the rest unchecked: no sheet, nothing written, the menu soon no longer says Working…, and the stop counts it as in progress"
- Gaps: none

### AP-55 Stop during work
As someone who stops slow work, I can count on nothing half-done being left so that I don't find partial files.
- Accept: Stop, in the progress window or the menu, with FileKey in front or not, stops work at its next chunk (64 KiB, or 1 MiB while a folder is zipped), removes what it wrote and frees the key; no output appears.
- Accept: A folder being unpacked stops after the file it's on; no folder appears and its temp folder is removed.
- Tests: services: "while a request works, the menu has Show Progress (which brings FileKey to the front) and Stop, the progress window shows how far it has got with Stop, and that Stop stops it: no output, nothing to report, and the window closes" | services: "Stop in the background during a lock stops it at the next chunk: no output, nothing left beside the file, key freed" | services: "Stop while a folder is unpacked stops it after the file it's on: no folder appears, temp folder removed, key freed" | unit
- Gaps: none

### AP-56 A stop that comes too late
As someone who pressed Stop just as a file was saved, I can read that it finished anyway so that I'm not surprised to find it.
- Accept: The file stays whole, the next file never starts, and the report says "Encrypted a.txt anyway, since it was almost done."; the file's line in the Logs window ends "(finished anyway, since it was almost done)".
- Accept: A screen lock after that leaves the report's line, without the name: "Encrypted a file anyway, since it was almost done."
- Tests: services: "a Stop just after a file is renamed into place: it stays, whole, the next file never starts, and the progress window says it finished anyway" | services: "sleep just after an unlocked file is renamed into place, then a screen lock: both windows still say that a file was decrypted anyway, without its name" | unit
- Gaps: none

### AP-57 Sleep stops everything and says so
As someone who puts the Mac to sleep mid-job, I can find out what was stopped so that I know to start it again.
- Accept: Sleep stops everything as Stop does, and the report says "The Mac went to sleep, so FileKey stopped 1 job in progress." (the counts can also be "waiting for your passkey" and "waiting for a recovery code").
- Accept: Nothing is said when nothing was stopped.
- Accept: While FileKey works on files, a Mac left alone doesn't go to sleep by itself, so a long job isn't lost that way. The screen can still go dark, and a closed lid or Sleep in the Apple menu still puts the Mac to sleep. A stop takes this back at once, even while a disk that went away holds up the stopped work.
- Tests: services: "sleep and then a screen lock (a lid closed mid-job): the lock clears the logs but keeps the note about what sleep stopped" | services: "...and until then macOS was told not to put the Mac to sleep when it's left alone, in words that name no file" | unit
- Gaps: Only the test build's stand-in is sent, never macOS's own sleep notice (README), and the app's line isn't read back; its words are pinned by Tests/Unit's G-25 checks (Wording.stopLine), which aren't tagged AP-57 yet; a by-hand sleep in the checklist would cover the real notice.

### AP-58 A screen lock stops what still needs me, and says so
As someone who locks the screen with a request still waiting for me, I can find out that it was stopped so that I know to ask again.
- Accept: A screen lock closes the open sheet, the setup window and the recovery code window, and ends every request that waits for a passkey or a code or is still checking its files; nothing is written for those.
- Accept: The progress window then says "The screen locked, so FileKey stopped 1 job waiting for your passkey.", with OK (the counts can also be "in progress", for a request still checking its files, and "waiting for a recovery code").
- Accept: Work that has its key already goes on (LK-49, UL-59), and isn't counted.
- Tests: services: "...while a request at its passkey sheet then is stopped, and the progress window and the Logs window say so" | services: "a screen lock closes the setup window and ends its request: nothing is written, and the progress window says what the lock stopped" | services: "a screen lock while the passkey sheet is up closes it and writes nothing, and the progress window and the Logs window say it stopped a job waiting for the passkey" | services: "...a screen lock while Decrypt Files with This Code… is still checking its files stops it" | unit
- Gaps: The services checks send the stand-in, not macOS's own screen lock notice (README).

### AP-59 After a screen lock, nothing names a file
As someone who locked the screen while work was finishing, I can trust what FileKey shows afterwards so that no file is named on screen.
- Accept: Work still going shows how far it has got without a name, such as "Encrypting a file (2 of 3): 1.2 GB of 4 GB", and each file done is "Encrypted a file (12.3s)" in the Logs window.
- Accept: A file that was almost done when its work was stopped is reported then, in both windows, as "Encrypted a file anyway, since it was almost done."
- Accept: A row still up while stopped work finishes says only "Stopping…", and the progress window's title and its line about a request at its passkey go at once.
- Accept: A recovery file opened then never shows its code, and both windows say "A recovery file's code wasn't shown, since the screen locked. Decrypt the file again to see it."
- Accept: A folder that came back as its zip, or a file its disk couldn't mark as downloaded, is reported then as "A folder came back as a zip because <reason>." or "That file's disk can't mark it as downloaded, so macOS won't warn before it's opened."
- Tests: unit | services: "...and names nothing from then on: its row says only that a file is being encrypted, and the Logs window, cleared, that one was" | services: "...and once the screen has locked: the same, said without the file's name in the progress window and the Logs window" | services: "a screen lock while stopped work is still finishing (held just before its rename): its row names nothing from then on, it goes once the work ends, and nothing is written" | services: "a screen lock while a stopped request is still letting go of its passkey: the progress window's title and its line about the request go at once, and the lock it's up for goes on"
- Gaps: The nameless zip, quarantine and recovery file lines aren't tried; the same held rename on an unlock with FKTestFailQuarantine set, then report_has for the line (needs the app).

### AP-60 Quitting stops work and cleans up first
As someone who quits FileKey mid-job, I can count on it to clean up before it goes so that no partial file is left.
- Accept: Quit FileKey (in the menu, or Command-Q while FileKey is in front) stops everything, waits up to 5 seconds for stopped work to remove what it wrote, then quits; anything still left is removed at the next launch.
- Accept: The welcome and setup windows close on the way.
- Tests: services: "Quit in the background during a lock stops it, waits for what it wrote to be removed, then quits" | services: "Quit while stopped work can't finish in time waits 5 seconds, then quits anyway: what it wrote is left in its recorded temp folder, and nothing is published" | services: "...and the next launch removes it"
- Gaps: Command-Q itself isn't pressed (the test sends a notice that runs the menu item's action), and a disk that really hangs isn't tried (the test holds each chunk 7 seconds).

## The app: The launch sweep after a crash

### AP-61 A crash mid-unlock leaves nothing once FileKey opens again
As someone who force-quit FileKey mid-unlock, or whose Mac crashed then, I can count on the next launch to clear away half-written plaintext so that none is left lying around.
- Accept: On a disk that doesn't clone files, the half-written output sits in a temp folder recorded in the ledger, and the next launch removes it in the background; nothing was published.
- Accept: A folder being unpacked leaves its part-built hidden temp folder beside it, which the next launch removes, also when the folder it was in was moved first.
- Accept: On a disk that clones files, what was written had no name, so nothing is left and the sweep has nothing to remove.
- Tests: services: "a crash in the middle of an unlock on a disk that doesn't clone files leaves half-written plaintext in a temp folder, recorded in the ledger" | services: "the next launch removes it (in the background), and nothing was published" | services: "a crash in the middle of an unlock on a disk that clones files leaves nothing: what it wrote had no name yet, and the ledger is empty" | services: "...and the next launch's sweep has nothing to remove (" | interop: "on a disk that doesn't clone files, a force-quit unlock leaves partial plaintext in its temp folder, recorded in the ledger" | interop: "the next launch's sweep removes it (and nothing was published)" | interop: "on a disk that clones files, an unlock partway through shows nothing and records nothing, and a force-quit then leaves nothing" | interop: "a force-quit while a folder is unpacked leaves the part built in a hidden temp folder beside it, recorded in the ledger, and nothing in place" | interop: "...which the next launch's sweep removes" | interop: "...and when the folder it was unpacked in was moved before the force-quit, the sweep finds the hidden temp folder where it went ("
- Gaps: none

### AP-62 The sweep removes only what FileKey recorded
As someone who keeps other files in the same places, I can trust the sweep to remove only FileKey's own temp folders so that nothing of mine goes with them.
- Accept: It removes only the very folder that was recorded (same disk and inode), only at paths named the way FileKey names them, and finds one that was moved while in use where it went.
- Accept: A link inside one is removed without following it, and a folder that a running copy of FileKey still uses (same pid and start time) is left alone.
- Tests: selftest: "the sweep only touches paths named the way FileKey names its scratch folders" | selftest: "a ledger entry is in use only while its pid runs with the same start time (a reused pid doesn't count)" | selftest: "...a finished process's entries are abandoned, and entries in another format are refused" | selftest: "the sweep removes only the very folder that was recorded (same inode), not another one made at that path since" | selftest: "a temp folder moved away while in use is removed where it went, and another folder put at its path is left alone" | interop: "a link in a temp folder is removed with it, and the folder it leads to is left as it was" | interop: "a temp folder a running FileKey still uses is left alone by another one's sweep (" | interop: "...and when the folder it was unpacked in was moved before the force-quit, the sweep finds the hidden temp folder where it went (" | interop: "...and when a copy of that folder has been put back where it was, the sweep still finds the moved temp folder and removes it, and leaves the copy alone ("
- Gaps: none

### AP-63 A disk that's away is tried again later
As someone who unplugged a disk after a crash left a temp folder on it, I can count on FileKey to remove it once the disk is back so that nothing is left there.
- Accept: A temp folder on a disk that isn't connected, or one that can't be emptied yet, stays in the ledger and is tried again at each launch until it can be removed, even if the disk comes back as another device.
- Tests: interop: "a temp folder the sweep can't empty yet stays in the ledger (" | interop: "a temp folder a crash left on another disk is kept track of while that disk is away (the folder it was mounted on isn't taken for it), and removed once it's back as another device (" | interop: "...and one made after the folder it went in was moved, then force-quit, still names its disk: removed once that disk is back as another device (" | selftest: "ledger entries name the folder's disk, or don't ("-", or entries from before), and a broken one is refused" | selftest: "the sweep keeps an entry whose folder's disk isn't the one there now, folder untouched, and removes the folder once its disk is back, as another device" | selftest: "...an entry whose folder's disk is there and the folder isn't (nor some of its path) is dropped, and one whose disk isn't connected is kept"
- Gaps: none

### AP-64 The sweep says what it did
As someone who reads the Logs window after a crash, I can see what the launch cleaned up so that I know what, if anything, was left.
- Accept: "Removed 1 leftover temporary folder." ("folders" for more) when it removed some.
- Accept: "Couldn't remove 1 leftover temporary folder. A disk may be disconnected. FileKey will try again next time it opens." when some stay; nothing when there was nothing to do.
- Tests: services: "...and the Logs window says it removed a leftover temporary folder"
- Gaps: The "Couldn't remove…" line (a disk disconnected) isn't read back.

### AP-65 No record, no work
As someone who locks or unlocks files, I can count on FileKey to refuse work it couldn't clean up after a crash so that a crash never leaves plaintext I can't find.
- Accept: A temp folder that can't be recorded in the ledger isn't used: the work is refused and nothing is written.
- Accept: If FileKey can't make its folder in Application Support at launch, the Logs window says "FileKey can't write to its folder in Application Support, so it can't encrypt or decrypt files."
- Tests: interop: "a temp folder that can't be recorded in the ledger isn't used: refused, nothing written, no temp folder left" | selftest: "a temp folder that can't be recorded in the ledger is removed and the work refused"
- Gaps: The launch line isn't checked; a services launch with that folder unwritable, then logs_have (needs the app).

## The app: Privacy

### AP-66 The system log gets only event codes, and there's no log file
As someone who cares who can see what I lock, I can trust FileKey to keep my file names out of the system log and off the disk so that no log names them.
- Accept: The system log gets only short public event codes (such as "event request mode=lock origin=finder count=1"), at debug level, which macOS doesn't keep on disk unless an administrator sets it to.
- Accept: No file names, paths, keys or Logs window lines go there, not even as private data.
- Accept: FileKey writes no log file: nothing under ~/Library/Logs.
- Tests: services: "the system log has the event codes and nothing else: no file names, and none of the Logs window's lines (" | services: "everything FileKey writes to the system log is at debug level, which macOS doesn't keep on disk unless an administrator sets it to (" | services: "no log file: nothing written under ~/Library/Logs"
- Gaps: none

### AP-67 Names on screen can't be disguised
As someone who reads what FileKey shows, I can trust a name to read as what it is so that a file can't pass for another kind.
- Accept: Names in FileKey's windows drop bidi and control characters, so an .exe can't read as a .pdf.
- Accept: Locked and unlocked files' own names drop them too (the name stored inside a locked file keeps them).
- Tests: selftest: "names shown in the window drop bidi and control characters" | selftest: "locked files' names drop bidi controls (the name stored inside keeps them)" | selftest: "unlocked files' names drop bidi marks too, like the window" | unit
- Gaps: none

## The app: Locked files in Finder

### AP-68 .filekey files show FileKey's icon
As someone who browses in Finder, I can tell locked files at a glance so that I know which ones FileKey made.
- Accept: A .filekey file shows a white page with the logo's lock in the middle, in the logo's blue, once macOS has registered FileKey (at the latest when it first opens).
- Accept: Finder calls its kind "FileKey encrypted file".
- Tests: services: "the build gives .filekey files FileKey's own icon (FileKeyDocument, for the document type and the type) and calls their kind “FileKey encrypted file”"
- Gaps: What Finder shows is checked by hand with the signed app.

## The app: Messages for refused files

### AP-69 Lock refuses a file that's already locked
As someone who tries to lock a .filekey file, I can find out it's already locked, without being asked for my passkey, so that I don't lock it twice.
- Accept: The progress window says "Not encrypted: a.txt.filekey is already encrypted." until OK, and nothing is asked for or written.
- Accept: A FileKey Vault package or an original FileKey file is refused the same way ("is a FileKey Vault package", "was encrypted with the original FileKey").
- Tests: services: "Lock on an already-locked file is refused without asking for the key, and the progress window says so until OK" | interop: "won't lock a file that's already locked" | unit
- Gaps: The words aren't read back in the app (the check sees the event and one report line), and the app's Lock is never tried on a Vault package or an original FileKey file (Tests/Unit's G-14, G-17 and G-22 checks cover these refusals and their words in the core, not tagged AP-69 yet); both_have checks like the Unlock refusals' (needs the app).

### AP-70 Lock refuses packages and what a folder's zip can't hold
As someone who locks a folder, I can find out before any passkey, by name, if it holds something FileKey can't lock so that I know what to take out.
- Accept: Apps, Photos libraries and other packages are refused, also inside a selected folder: "Not encrypted: <name> is an app, library or other package, and FileKey can't encrypt those yet."
- Accept: A folder holding a named pipe, a socket, or something FileKey can't open, or a folder it can go into but not list, is refused before the passkey, naming the item, with nothing written.
- Tests: interop: "packages (apps, Photos libraries) are refused, nothing written" | interop: "...and so is a folder with a package somewhere inside, nothing written" | interop: "a folder holding a named pipe or a socket, or a file or folder FileKey can't open, is refused, nothing written (" | interop: "a folder FileKey can go into but not list is refused, not locked empty, nothing written" | selftest: "a named pipe is refused before any passkey prompt" | selftest: "packages (apps, libraries) are refused" | selftest: "a folder FileKey can go into but not list is refused before any passkey prompt" | selftest: "...and so is a folder holding a named pipe" | selftest: "...and a link to a folder with a package inside" | selftest: "...and a folder with a package in a folder whose name starts with ._ (Foundation doesn't look in there)" | unit
- Gaps: These run in fkcli (and in Tests/Unit's G-17 checks, not tagged AP-70); the app's "Not encrypted: …" lines for them aren't checked; a services lock of an .app bundle with report_has (needs the app).

### AP-71 Unlock refuses what it can't unlock, before the passkey
As someone who unlocks a file FileKey can't unlock, I can find out why before being asked for my passkey so that I don't touch it for nothing.
- Accept: "Not decrypted: plain.txt isn't a FileKey file."
- Accept: "Not decrypted: vault.filekey is a FileKey Vault package. Open it in FileKey Vault."
- Accept: "Not decrypted: old.filekey was encrypted with the original FileKey. Decrypt it at v1.filekey.app."
- Accept: "Not decrypted: newer.filekey is damaged, or needs a newer version of FileKey." (also for a .filekey cut short in its first bytes, which isn't taken for an original FileKey file)
- Accept: "Not decrypted: other-site.filekey was encrypted for a different FileKey site."
- Accept: Each shows in the progress window and the Logs window, and nothing is written or changed.
- Tests: services: "Unlock refuses, before the key step, a file that isn't locked, a Vault package, an original FileKey file, one that needs a newer FileKey and one for another site, each with its reason, changing nothing" | interop: "FKSP .filekey -> Vault package" | interop: ".filekey without magic -> original FileKey (v1)" | interop: "anything else -> plain" | interop: "a .filekey with FKEY's magic but cut short -> damaged (unsupported), not an original FileKey file; named otherwise -> plain"
- Gaps: A .filekey cut short is sorted only in fkcli (and in Tests/Unit's G-06 checks); add one to the app check's set of files (needs the app).

### AP-72 Another passkey's file, or a changed one
As someone who unlocks a file locked with a different passkey, or one that was changed, I can find out after my touch, since only the key can tell, so that I know to try another passkey.
- Accept: One touch for the request, then each file fails with "Couldn't decrypt theirs.txt.filekey: it was encrypted with a different passkey, or it has been changed." in both windows; nothing is written.
- Tests: services: "a file locked with another passkey and one changed since it was locked: one key step, then each fails with its reason, and nothing is written" | unit
- Gaps: none

### AP-73 Refusals don't stop the rest
As someone who selects a mix of items FileKey can and can't handle, I can still get the good ones done, and read about the rest at the right moment, so that one bad item doesn't block the others.
- Accept: With some items refused, the rest go on to one sheet, which comes up on its own; one that fails after the sheet doesn't stop those after it, and the refusals and failures show once it's done.
- Accept: With every item refused, there's no sheet, and the progress window comes forward at once with the refusals and OK.
- Tests: services: "...and in a mixed selection the other files still lock, after one key step, and the progress window then says what was refused" | services: "Lock on an already-locked file is refused without asking for the key, and the progress window says so until OK" | services: "Unlock refuses, before the key step, a file that isn't locked, a Vault package, an original FileKey file, one that needs a newer FileKey and one for another site, each with its reason, changing nothing" | services: "a mixed unlock (a file that isn't locked, one locked with another passkey, then a good one): one key step, the one that fails doesn't stop the good one after it, and the progress window gives the other two their reasons" | unit
- Gaps: none

## Passkey and recovery codes: A sheet for every request

### PK-01 Every lock and unlock asks for the passkey
As someone who locks and unlocks files from Finder, I can answer a passkey sheet for each request so that nothing locks or unlocks on an earlier touch.
- Accept: Encrypt with FileKey brings up a passkey sheet, and the locked copy appears only after the sheet is answered.
- Accept: Decrypt with FileKey right after asks again, and the file comes back identical to the original.
- Accept: When a request is done its key is freed, so no later request can use it.
- Tests: services: "Lock from Finder asks for the key (the test key here), locks, and frees the key when it's done" | services: "Unlock right after asks again (nothing stays unlocked), comes back identical, and frees its key" | checklist: 7 | checklist: 8 | unit
- Gaps: Checklist 7 hasn't been run again from Finder's menu on the current build (README says checks 7, 12 and 13 want a run on it); rerun check 7 with the real sheet on the current signed build.

### PK-02 Opening a locked file asks too
As someone who double-clicks a .filekey file, or whose other program opens one, I can answer a passkey sheet for it so that no program can unlock my files through FileKey without my touch.
- Accept: A double-click on a .filekey file, or `open` run by any program, brings up a passkey sheet before anything is written.
- Accept: FileKey asks to come to the front as each opened file arrives.
- Accept: The unlocked file appears only after the sheet is answered, and its key is freed after.
- Accept: A file that launches FileKey by being opened gets its sheet the same way.
- Tests: services: "open events (a double-click, or any program running open) ask too, ask to bring FileKey to the front as they arrive, and free the key" | services: "a first launch that opens a locked file shows no welcome window: the file just opens (" | checklist: 8
- Gaps: README still lists open events that arrive while FileKey is starting as not tested; one file at a first launch is covered now, but not several files opened at once as FileKey starts; a services check that opens two .filekey files in one `open` at launch and counts the sheets.

### PK-03 One sheet covers all of a request's files
As someone who selects several files and locks or unlocks them together, I can answer one sheet so that I don't touch once per file.
- Accept: A request with several files shows exactly one passkey sheet.
- Accept: In a mixed selection, files refused before the sheet don't stop the rest: after the one sheet the others still lock, and the progress window says what was refused.
- Accept: When files fail after the sheet (another passkey, a changed file), there's still one sheet, and each failure gets its own line.
- Tests: services: "...and in a mixed selection the other files still lock, after one key step, and the progress window then says what was refused" | services: "a file locked with another passkey and one changed since it was locked: one key step, then each fails with its reason, and nothing is written"
- Gaps: No check counts the sheets for several files that all go through (both checks above include a refused or failing file); a services check that locks three files in one request and expects one key step and three locked copies.

### PK-04 Requests take turns at the sheet
As someone who starts a second lock or unlock while a sheet is open, I can answer each request's own sheet in turn so that each touch answers exactly one request.
- Accept: Two requests at once bring up two sheets, one after the other, never two at once.
- Accept: Each request's key is freed when it's done.
- Tests: services: "two requests at once each get their own key step, one after the other, and both keys are freed"
- Gaps: none

### PK-05 Requests keep the order they came in
As someone who starts several requests in a row, I can answer their sheets in the order I started them so that I know which sheet is for which request.
- Accept: A request takes its place in line as it arrives, before its files are checked.
- Accept: A later request whose files check faster still waits for the earlier one's sheet.
- Accept: A request that ends before its turn (its files refused, or stopped) gives up its place, and the next one moves up.
- Tests: services: "a request that comes while an earlier one is still checking its files waits for that one's sheet, though its own checks finish first"
- Gaps: Giving up a place when a request's files are all refused isn't checked with another request behind it; a services check where the first of two requests is refused in full and the second gets its sheet right away.

### PK-06 Other passkey requests wait in the same line
As someone who picks Check Passkey Match…, Show Recovery Code… or Create Passkey… while a lock waits, I can expect them to queue with locks and unlocks so that only one sheet is ever up.
- Accept: A match check, Show Recovery Code… or Create Passkey… takes its turn at the sheet like a lock or unlock.
- Accept: A request waiting behind a match check gets its own turn once the match check ends, even when it ran out of time.
- Accept: Stop drops a match check still waiting in line: its sheet never opens.
- Tests: services: "a passkey match check nobody answers ends at the time limit too, and the request waiting behind it then gets its own turn (the progress window reports both)" | services: "Stop ends every request waiting for the key at once (the one at the sheet and those in line): nothing is written, and the queued match check never opens" | services: "Create Passkey… picked twice while another request has the passkey: it waits its turn, the second pick adds nothing, and one setup window comes after that request (Cancel closes it, and no other follows)"
- Gaps: Show Recovery Code… waiting behind a lock isn't checked (Create Passkey… and the match check are); a services check that asks for the recovery code while a held lock's sheet is up and sees its sheet come second.

### PK-07 Cancel on the sheet writes and reports nothing
As someone who changes my mind at the passkey sheet, I can press Cancel so that nothing is written and no window comes up to tell me what I just did.
- Accept: Cancel on the sheet for a lock or unlock writes no file.
- Accept: No report comes up afterwards (whoever pressed Cancel knows).
- Accept: The Logs window keeps one line, such as "Didn't decrypt “a.txt.filekey” because the passkey prompt was cancelled."
- Tests: services: "declining the key step writes nothing" | checklist: 8 | unit
- Gaps: The check reads only that nothing was written: that no report comes up, and the Logs line, aren't read back; add both to that check, and a plain unit test of `Wording.keyFailure` for a cancelled sheet.

### PK-08 An unanswered sheet closes after a minute
As someone who walks away from a passkey sheet, I can leave it unanswered so that it closes by itself after a minute and the request never stays open waiting for a touch.
- Accept: A sheet with no answer closes 60 seconds after its request's turn began, and nothing is written.
- Accept: The progress window then comes up saying so, such as "Didn't encrypt “a.txt” because the passkey prompt closed after a minute with no answer.", with OK in place of Stop, until OK closes it.
- Accept: When it's the sheet right after Create Passkey in the setup window, that window says so instead, and nothing goes to the progress window (PK-25).
- Accept: The same limit holds for the match check's sheet, Show Recovery Code…'s and the setup window's sheets, but not while the setup window waits for a press.
- Tests: services: "a key step nobody answers ends at the time limit and writes nothing" | services: "...and the progress window says so, with OK in place of Stop, until OK closes it" | services: "a passkey match check nobody answers ends at the time limit too, and the request waiting behind it then gets its own turn (the progress window reports both)" | services: "no time limit while the setup window waits for a press; the save sheet has the usual one, and running out ends the request: nothing is written, and the progress window says so" | services: "...and one whose sheet for the lock goes unanswered: the same screen, saying the passkey prompt closed with no answer (nothing for the progress window)" | checklist: 8 | unit
- Gaps: The suite shortens the limit (FKTestKeyTimeoutMs), so the 60 seconds are checked by hand only (checklist 8), with the wording for a minute in the unit tests; the progress window's line isn't read back, and Show Recovery Code…'s sheet running out isn't checked.

### PK-09 A late answer never counts for another request
As someone who had a request stopped just as its sheet was answered, I can rely on the late answer being thrown away so that the next request waits for its own touch.
- Accept: An answer that comes after its request was stopped or ran out of time is dropped.
- Accept: The next request keeps waiting for its own sheet and is answered once.
- Tests: services: "a late passkey answer for a stopped request is dropped: the next request keeps waiting for its own and gets it once ("
- Gaps: The check drives FileKey's passkey client with no sheet (`Passkey.testLateAnswers`); a late answer from Apple's real sheet isn't tried, which needs a real passkey.

## Passkey and recovery codes: In front of other apps

### PK-10 The sheet comes up in front, with the keyboard
As someone who is working in another app when I lock a file from Finder or pick a FileKey menu item, I can answer the passkey sheet right away so that I don't have to hunt for it behind my windows.
- Accept: A request from Finder, an opened file, or a menu item that opens a window asks to bring FileKey to the front as it arrives.
- Accept: The sheet opens only once FileKey is in front (it waits up to a second), with no Continue when FileKey gets there in time.
- Accept: Create Passkey…, Check Passkey Match… and the Recovery items bring FileKey to the front when picked.
- Tests: services: "a request from Finder asks to bring FileKey to the front as it arrives, and its sheet opens once FileKey is in front, with no Continue (in front: " | services: "open events (a double-click, or any program running open) ask too, ask to bring FileKey to the front as they arrive, and free the key" | services: "the items that open a window (Encrypt Files…, Decrypt Files…, Create Passkey…, Logs, Check Passkey Match…, the four Recovery items and Check for Updates…) bring FileKey to the front when picked; Open filekey.app, Contact Us, Open at Login and Quit don't" | checklist: 7
- Gaps: macOS turning down the activation call isn't tested (README), and elsewhere in the suite the test build goes on as if FileKey were in front when macOS keeps another app there; checklist 7 on the current build, from Finder's menu with another app in front, covers it with the real sheet.

### PK-11 Only the sheet appears for quick work
As someone who locks a small file, I can answer Apple's passkey sheet with nothing else from FileKey on screen so that there's no extra window to deal with.
- Accept: For a quick lock the only thing that comes up is the sheet, hanging from a clear window that shows nothing.
- Accept: That clear window goes once the sheet has, never with the sheet still on it.
- Accept: No progress window or Logs window comes up before the sheet, while it's up, or after.
- Tests: services: "a quick lock: only its sheet comes up (its window shows nothing, and goes once the sheet has); no other window comes up, before the sheet or after" | services: "while a request waits for its key, only its sheet is up (from a window that shows nothing: not the progress window, not the Logs window), and the menu leads with Show Passkey Prompt, which brings FileKey and the sheet forward, and Stop" | services: "locking and unlocking never opened the Logs window" | checklist: 7
- Gaps: Apple's real sheet hanging from the clear window, and how that looks, was checked only by hand (the bare-sheet run of 2026-11-24, not started from Finder); checklist 7 on the current build.

### PK-12 Continue when macOS keeps FileKey behind
As someone who has another app that stays in front even after FileKey asks to come forward, I can click Continue in FileKey's window so that the sheet opens in front of me instead of hidden behind that app.
- Accept: If FileKey still isn't in front a second after the request's turn begins, the progress window goes on top of the other app with Continue and Stop, titled for the request (such as Decrypt “a.txt.filekey”), and FileKey stays out of the Dock.
- Accept: FileKey coming forward some other way (a click elsewhere in the window) doesn't open the sheet; only a go-ahead does: Continue, the Dock icon, or Show Passkey Prompt in the menu.
- Accept: After Continue, the sheet comes down from the progress window once macOS has FileKey in front.
- Tests: services: "if macOS keeps another app in front anyway, the sheet doesn't open behind it: the progress window goes on top with Continue and Stop, FileKey stays out of the Dock, FileKey coming forward some other way doesn't open the sheet, and Continue does" | services: "...and with FileKey's own test of being in front: after Continue, the sheet opens once macOS has FileKey in front" | unit
- Gaps: The Dock icon and Show Passkey Prompt as the go-ahead (events `continue-pressed by=dock` and `by=menu`) aren't checked, nor a real click on Continue (README); a services check that sends a reopen, and one that picks Show Passkey Prompt, while Continue waits.

### PK-13 Nobody clicks Continue
As someone who never clicks Continue, I can leave the request alone so that the wait ends by itself and nothing hangs.
- Accept: The time limit ends the Continue wait as it ends a sheet: nothing is written.
- Accept: The progress window then says "Didn't decrypt “a.txt.filekey” because the Continue button wasn't clicked within a minute.", with OK.
- Accept: If Continue was clicked but FileKey still couldn't get in front in time, it says "… because the passkey prompt couldn't open within a minute." instead.
- Accept: The wait and the sheet after it share one minute, counted from the request's turn.
- Tests: services: "...and if nobody presses Continue, the time limit ends the wait: nothing is written, and the progress window says Continue wasn't clicked, until OK" | unit
- Gaps: The "couldn't open within" line (Continue clicked, FileKey never in front) isn't checked, nor how long a sheet has after a late Continue, nor the "a minute" wording (the suite's limit is 1.5 seconds); plain unit tests of `Wording.keyFailure` for both timeout messages with a limit of 60.

### PK-14 The keyboard goes back to the app before
As someone who was typing in another app when a request came, I can go on typing there once the sheet is done so that FileKey never keeps my keyboard.
- Accept: Once the sheet is gone and the file is written, the app that was in front before gets the keyboard back: the app in front when FileKey last brought itself forward, not whichever app came forward last (another app's own comings and goings meanwhile don't count), or failing that the last app in front.
- Accept: If slow work's progress window is closed while the work goes on, the keyboard goes back right away, and the window doesn't come back when the work finishes.
- Accept: If another request is still on its way to its sheet, FileKey keeps the front for that one and gives it back once that one is done.
- Tests: services: "...and once it's done (its sheet gone, the file written), the app that was in front before gets the keyboard back" | services: "...and so does the progress window of slow work, closed while the work goes on: right away; the work finishes without it, and the window doesn't come back" | services: "closing the recovery code's window while a lock still checks its files keeps the keyboard for that lock's sheet, and the lock gives it back once it's done" | checklist: 7
- Gaps: none (when the Mac is in use during a run, these checks fall back to checking only that FileKey let the keyboard go, and say so in their skip lines)

### PK-15 A sheet left behind puts FileKey in the Dock
As someone who clicks away from an open sheet into another app, I can find FileKey in the Dock and in Command-Tab so that I can get back to the sheet.
- Accept: When the sheet goes out of sight behind another app, FileKey shows in the Dock and in Command-Tab and bounces once.
- Accept: It stays there even if it goes to the background again, and leaves the Dock once the request is done.
- Accept: With an app that has no Dock icon in front (like Spotlight), FileKey stays in the Dock instead of bringing another app forward, and leaves once an ordinary app is in front.
- Accept: A Continue window covered by other windows puts FileKey in the Dock too.
- Tests: services: "a key step left behind puts FileKey in the Dock and Command-Tab and bounces it once, even if it goes to the background again; it leaves the Dock once the request is done" | services: "with an app that has no Dock icon in front (like Spotlight), FileKey stays in the Dock instead of bringing another app forward; it leaves once an ordinary app is in front" | checklist: 13
- Gaps: A covered Continue window going to the Dock isn't checked, nor another Space or an app in full screen (README); a services check that covers the Continue window with the cover app and expects the Dock icon.

### PK-16 The Dock icon and Show Passkey Prompt bring the sheet back
As someone who lost the sheet behind other windows, I can click FileKey's Dock icon or choose Show Passkey Prompt in its menu so that the sheet comes back in front.
- Accept: While a sheet waits, the menu leads with Show Passkey Prompt (Show Passkey Setup while the setup window has the turn), which brings FileKey and the sheet forward.
- Accept: While a lock or unlock waits, the menu also has Working… and Stop.
- Accept: A click on FileKey's Dock icon brings the sheet back in front.
- Accept: While Continue waits, either one counts as the go-ahead, as Continue does.
- Tests: services: "while a request waits for its key, only its sheet is up (from a window that shows nothing: not the progress window, not the Logs window), and the menu leads with Show Passkey Prompt, which brings FileKey and the sheet forward, and Stop" | services: "the first lock on a Mac opens the setup window before any passkey sheet (the menu leads with Show Passkey Setup); Cancel closes it, writes nothing and reports nothing" | checklist: 13
- Gaps: The Dock click itself was never made in checklist 13 and no check sends one; neither counting as Continue's go-ahead is checked; while only a Show Recovery Code…, Check Passkey Match… or Create Passkey… sheet waits, the menu has no Working… or Stop (they aren't jobs), which no check reads; a services check that sends a reopen while a held sheet is hidden.

### PK-17 The menu bar icon shows a passkey is wanted
As someone who glances at the menu bar, I can see a fingerprint in place of FileKey's lock while a passkey is wanted so that I know FileKey is waiting for me.
- Accept: While a request has its turn (its sheet open, Continue waiting, or the setup window up for it), the menu bar icon is a fingerprint, labelled "FileKey, waiting for your passkey" for Accessibility.
- Accept: Otherwise it's the lock, labelled "FileKey, working" while work goes on and "FileKey" when idle.
- Tests: services: "the menu bar icon is a fingerprint while a request has its turn at the sheet (for Accessibility, “FileKey, waiting for your passkey”), and the lock otherwise: “FileKey, working” while work goes on, “FileKey” once nothing is" | unit
- Gaps: The icon isn't read while Continue waits or while the setup window waits for a press.

### PK-18 A badge says a sheet ran out of time in the background
As someone who left a sheet behind and came back later, I can see a "!" badge on FileKey's Dock icon so that I know something didn't happen.
- Accept: A sheet that runs out of time while FileKey is in the background keeps FileKey in the Dock with a "!" badge.
- Accept: When FileKey comes forward, the progress window says the request didn't finish, and the badge and the Dock icon go.
- Tests: services: "a key step that runs out of time in the background keeps FileKey in the Dock with a badge until it comes forward; then the progress window says so and the badge goes, and the Dock icon goes once FileKey is in the background again" | checklist: 13
- Gaps: The badge for a sleep or a screen lock that stopped a sheet in the background isn't checked (README says it takes the time-out's path); a services check that posts the test screen lock during a held sheet with FileKey in the background.

### PK-19 The sheet comes down on the screen in use
As someone who has more than one screen, I can answer the sheet on the screen I'm working on so that I don't have to look for it.
- Accept: Each request's sheet comes down on the screen in use: the one with the pointer.
- Accept: With one screen, it comes down on that screen.
- Accept: Its clear window is centered across that screen, with its top a quarter of the way down.
- Tests: services: "each request's sheet comes down on the screen in use (" | services: "with no test setting, a request's sheet comes down on the screen with the pointer (screen " | services: "with one screen, the sheet comes down on it (only one screen here, so moving between screens wasn't checked)"
- Gaps: Where on the screen it comes down isn't checked, nor which screen the setup window and the recovery windows come up on (they use the same screen in use), nor another Space; a services readback of the clear window's frame against its screen's visible frame. Its one-screen check runs only on a Mac with one screen, so on this Mac (three screens) a run lists it as not run.

### PK-20 The progress window says what a sheet is for
As someone who sees a sheet come down from FileKey's progress window, I can read what it's for so that I don't approve a request I didn't make.
- Accept: When a sheet comes down from the progress window (after Continue, or with work already showing), the window's title names the request, such as Encrypt “a.txt”, Show Recovery Code or Check Passkey Match.
- Accept: Its bottom line says what the sheet is for and how it was asked, such as "This passkey prompt is for encrypting “a.txt”, started through the right-click menu." ("from the FileKey menu", "by opening the file"); while Continue waits it starts "Click Continue to open the passkey prompt for".
- Accept: It adds " Another one is waiting." or " 2 others are waiting." when requests wait behind it.
- Accept: A sheet that appears on its own says none of this; the Logs window keeps a line for each lock or unlock as it arrives, naming its files (up to three, then how many more) and the way in, such as "Finder: encrypt “a.txt”".
- Tests: services: "if macOS keeps another app in front anyway, the sheet doesn't open behind it: the progress window goes on top with Continue and Stop, FileKey stays out of the Dock, FileKey coming forward some other way doesn't open the sheet, and Continue does" | unit
- Gaps: Only the title's shape and that the bottom line shows are read (in the Continue check): the line's words, the waiting count and the Logs window's arrival line never are; move the line into Wording (say `Wording.requestLine`) for a plain unit test, and read the arrival line back with logs-contain.

## Passkey and recovery codes: Stopping

### PK-21 Stop ends the sheet and every request in line
As someone who wants everything to stop, I can choose Stop so that the open sheet closes and nothing waiting for a passkey goes ahead.
- Accept: Stop (in the menu while a lock or unlock is under way, or in the progress window) closes the open sheet and drops every request waiting in line for one: nothing is written.
- Accept: A queued match check never opens its sheet, and every key handed out is freed.
- Accept: A request still checking its files is stopped there: no sheet, nothing written, and the menu soon no longer says Working….
- Accept: The Logs window says what stopped, such as "Stopped 1 job in progress and 2 waiting for your passkey."; nothing comes up to report it.
- Tests: services: "Stop ends every request waiting for the key at once (the one at the sheet and those in line): nothing is written, and the queued match check never opens" | services: "...and no key is left over: every one handed out was freed" | services: "Stop while a request is still checking its files ends it there, with the rest unchecked: no sheet, nothing written, the menu soon no longer says Working…, and the stop counts it as in progress" | unit
- Gaps: The Logs line for a stop with requests waiting isn't read back in the app (only "Stopped 1 job in progress." is); the unit tests check its counts (Wording.stopLine).

### PK-22 Sleep, a screen lock or quitting close an open sheet
As someone who lets the Mac sleep or lock while a sheet is up, I can count on FileKey closing it so that nobody can answer it later for a request I walked away from.
- Accept: Sleep or a screen lock closes the open sheet (or the setup window) and ends every request waiting for a passkey: nothing is written.
- Accept: The progress window then says so, with OK, such as "The screen locked, so FileKey stopped 1 job waiting for your passkey." or "The Mac went to sleep, so FileKey stopped 1 job waiting for your passkey."
- Accept: For a match check, Show Recovery Code…, Create Passkey… or Set Up a Backup Key…, the line names that one instead, such as "The screen locked, so the passkey match check stopped." or "The Mac went to sleep, so creating a passkey stopped."
- Accept: Quitting closes the sheet and the setup window too, writing nothing.
- Tests: services: "a screen lock closes the setup window and ends its request: nothing is written, and the progress window says what the lock stopped" | services: "a screen lock while the passkey sheet is up closes it and writes nothing, and the progress window and the Logs window say it stopped a job waiting for the passkey" | services: "...and so does sleep, saying the Mac went to sleep" | services: "a screen lock while Show Recovery Code…'s sheet is up ends it with nothing shown, and the progress window and the Logs window say the recovery code wasn't shown"
- Gaps: Not checked: a match check's sheet ended by sleep, Create Passkey…'s ended by either before anything is saved, quitting with a sheet open, and the real system notices (README).

## Passkey and recovery codes: The first lock on a Mac

### PK-23 The first lock opens the setup window
As someone who just installed FileKey and locks a file for the first time, I can set up a passkey first so that the lock has a passkey to use.
- Accept: Without the FKPasskeyReady note, a lock (from Finder, Encrypt Files… or another program) opens the Set Up FileKey window before any passkey sheet; an unlock never does.
- Accept: The window says "Create a passkey to encrypt files" and offers Use Existing Passkey, Cancel and Create Passkey (the default).
- Accept: While it's up, the menu leads with Show Passkey Setup, then Working… and Stop.
- Accept: Cancel, or closing the window, writes nothing and reports nothing.
- Tests: services: "the first lock on a Mac opens the setup window before any passkey sheet (the menu leads with Show Passkey Setup); Cancel closes it, writes nothing and reports nothing" | services: "closing the setup window is Cancel: nothing is written"
- Gaps: The headline, detail and note aren't read back (the check reads the window's state, buttons and default), nor Return and Escape (README); a plain unit test of the screen's text, once `chooseScreen` moves out of AppController into Wording.

### PK-24 Create Passkey saves a passkey, then locks with it alone
As someone who is new to FileKey, I can press Create Passkey and save a new passkey so that my first file locks with that passkey.
- Accept: Create Passkey brings down Apple's sheet for saving a new filekey.app passkey, under the name in the name box, with a random account ID so it never replaces another.
- Accept: While that sheet is up the window says "Save your new passkey", its buttons are off, it can't be closed, and the name can't be changed.
- Accept: Then it says "Passkey created", and a second sheet that offers only the new passkey gives the key that locks the file.
- Accept: The locked copy opens with the new passkey's key and not with any other.
- Accept: With a security key plugged in, a touch on it while the save sheet is up saves the passkey on the key instead (SK-12). A passkey saved on one is then asked for on that security key alone, in FileKey's window, and FileKey notes that the person's passkey isn't on this Mac (FKPasskeyElsewhere), so later locks go to the usual sheet.
- Tests: services: "Create Passkey: the save sheet, then the new passkey's own sheet locks the file (" | services: "...with the new passkey's own key: the locked copy opens with that key and not with the usual one" | unit
- Gaps: Apple's real save sheet was tried once by hand (2026-11-26, prf=yes); a passkey saved on a phone through the QR code isn't tried; a hand run that saves one on an iPhone by QR. A main passkey saved on a real security key isn't tried yet (with the YubiKey test).

### PK-25 The setup window says how the first lock went
As someone who just created a passkey for my first lock, I can read in the setup window whether my files locked so that I know what to do next.
- Accept: All locked: "Encrypted with your new passkey" and, for one file, "“a.txt.filekey” is next to the original."
- Accept: Some locked: "Your passkey is ready" and "Encrypted 1 of 2 items. The other FileKey window says why the rest weren't.", with nothing about deleting originals.
- Accept: Cancel on the new passkey's sheet: "Your passkey is ready", saying the new passkey is saved but the file wasn't locked, and nothing for the progress window.
- Accept: Any other way that sheet ends without a key (it runs out of time, the passkey can't give FileKey its key, an error) shows on the same screen, saying why, again with nothing for the progress window.
- Accept: Each of these has one short note, "If you lose this passkey, you'll need a backup key or its recovery code to open your files.", which names no button (a sentence never names one with its "…"), then Set Up a Backup Key…, Show Recovery Code… and Done; Done closes the window and gives the keyboard back to the app that was in front when the lock came.
- Accept: Sleep or a screen lock closes this window even while the lock itself goes on (LK-49). Once the new passkey is made (one saved just as the window closed too, or as its time ran out), the progress window then says "If you lose your new passkey, you'll need a backup key or its recovery code to open your files. Both are under Recovery in the FileKey menu.", with OK, and stays until that's pressed.
- Tests: services: "Create Passkey: the save sheet, then the new passkey's own sheet locks the file (" | services: "a first lock where only some items lock (one changed while it was being locked): the setup window says how many and nothing about deleting originals, and the progress window says why the other didn't" | services: "a passkey made, then Cancel on its sheet for the lock: nothing is written, and the setup window says the passkey is ready but the file wasn't encrypted (nothing for the progress window)" | services: "...and Done gives the keyboard back to the app that was in front when the lock came" | services: "...and one whose sheet for the lock goes unanswered: the same screen, saying the passkey prompt closed with no answer (nothing for the progress window)" | services: "...and a screen lock during the first lock itself closes the window while the lock goes on, and the progress window says what losing the new passkey means and where the backup key and the recovery code are, naming no file" | services: "...and so does sleep with the window's last screen up, FileKey keeping the keyboard until that's been seen" | services: "...and a passkey saved just as the screen locks, with the window still on its save: nothing is encrypted, and the progress window says what losing it means then too"
- Gaps: The wording for several files all locked, and for none locked, isn't read, nor the recovery code note; the Cancel screen is read only for the file's name; a plain unit test of the last screen's four outcomes, once `readyScreen` moves into Wording.

### PK-26 Cancel on a setup sheet comes back to the first screen
As someone who cancels Apple's sheet during setup, I can go back to the setup window's first screen so that I can try again or pick the other way.
- Accept: Cancel on the save sheet brings back the first screen (Use Existing Passkey, Cancel, Create Passkey), with nothing written.
- Accept: Cancel on the Use Existing Passkey sheet brings back the first screen too.
- Accept: No time limit runs while the setup window waits for a press; each sheet from it gets a whole minute of its own.
- Tests: services: "Cancel on the save sheet comes back to the first screen; a passkey saved where it can't make FileKey's key isn't used (the window says why, with Try Again, and the name box moves on to FileKey 2); Try Again saves one and locks with it, and Done closes the window" | services: "Use Existing Passkey: the usual passkey sheet, from the setup window (Cancel on it comes back to the first screen); its key locks the file and the window goes" | services: "no time limit while the setup window waits for a press; the save sheet has the usual one, and running out ends the request: nothing is written, and the progress window says so" | unit
- Gaps: none

### PK-27 A new passkey saved without PRF can't be used
As someone who saved the new passkey where it can't work with FileKey, I can read why and try again so that I end up with a passkey that works.
- Accept: A passkey saved without PRF isn't used: the window says "This passkey can't be used" and "Your passkey was saved, but it doesn't work with FileKey. Try again and save it in Apple's Passwords app. You can delete the one you just saved."
- Accept: Saved on a phone or tablet by QR, it starts "Your passkey was saved on that phone or tablet, but it doesn't work with FileKey."
- Accept: The window offers Use Existing Passkey (first lock only), Cancel and Try Again (the default), and FKPasskeyReady stays unset.
- Accept: Any other failure to save says "Couldn't create a passkey" and "The passkey wasn't saved. …", with Try Again.
- Tests: services: "Cancel on the save sheet comes back to the first screen; a passkey saved where it can't make FileKey's key isn't used (the window says why, with Try Again, and the name box moves on to FileKey 2); Try Again saves one and locks with it, and Done closes the window"
- Gaps: The wording isn't read back (the check reads the failed state and its buttons); the phone wording, the "Couldn't create a passkey" screen (the test setting FKTestCreateResult=fail is never used) and a real password manager without PRF aren't tried; a services pass with FKTestCreateResult=fail, and a hand run with such a password manager.

### PK-28 Use Existing Passkey
As someone who already uses FileKey on filekey.app or another device, I can choose Use Existing Passkey so that my first lock on this Mac uses the passkey I already have.
- Accept: Use Existing Passkey shows "Use your passkey" ("Choose it in the passkey window. One on your phone works too.") and brings down the usual sheet from the setup window.
- Accept: That passkey's key locks the file, and the setup window goes.
- Accept: Cancel on that sheet comes back to the first screen; any other failure closes the setup window, and the progress window says why.
- Tests: services: "Use Existing Passkey: the usual passkey sheet, from the setup window (Cancel on it comes back to the first screen); its key locks the file and the window goes"
- Gaps: A failure other than Cancel from that sheet (a passkey without PRF, Apple's errors) isn't checked; a services check with a test setting that fails the sheet.

### PK-29 FileKey remembers it has a passkey
As someone who has used a passkey with FileKey on this Mac, I can lock without seeing the setup window again so that every lock goes straight to its sheet.
- Accept: Once a passkey has answered a sheet here (a lock, an unlock, a match check, Show Recovery Code…) or the setup window has saved one with PRF, FileKey keeps the FKPasskeyReady note.
- Accept: With the note, a lock goes straight to its sheet: no setup window, unless no passkey turns up on this Mac (PK-37).
- Accept: An unlock never opens the setup window, note or not.
- Accept: A passkey saved without PRF doesn't set the note.
- Accept: A lock waiting behind the setup goes straight to its sheet if the setup made a passkey, and opens the setup window itself if not.
- Tests: services: "once FileKey has a passkey, a lock goes straight to its sheet: no setup window" | services: "Create Passkey: the save sheet, then the new passkey's own sheet locks the file (" | services: "Cancel on the save sheet comes back to the first screen; a passkey saved where it can't make FileKey's key isn't used (the window says why, with Try Again, and the name box moves on to FileKey 2); Try Again saves one and locks with it, and Done closes the window"
- Gaps: The note set by an unlock, a match check or Show Recovery Code… isn't checked, nor an unlock without the note, nor a lock waiting behind the setup; a services pass that clears FKPasskeyReady, unlocks a file, and checks that its sheet came with no setup window and the note is set after.

### PK-37 No passkey on this Mac: a lock opens the setup window
As someone whose FileKey passkey is gone from this Mac (I deleted it, say), I can encrypt and be taken to the setup window so that I can create a passkey, instead of facing Apple's passkey window with nothing to pick.
- Accept: With the FKPasskeyReady note, a lock first looks for a passkey on this Mac alone (its Passwords, and password managers that list their passkeys with macOS), with no phone or security key. When there's one, that is the lock's sheet, and one touch locks as before.
- Accept: When there's none, no sheet comes down: the Set Up FileKey window opens as for a first lock (PK-23), with Use Existing Passkey, Cancel and Create Passkey. Cancel writes nothing and reports nothing. macOS answers "canceled" both for none there and for a no on the look's sheet; only with no sheet seen does it count as none.
- Accept: A stop, the time limit, sleep or a screen lock that crosses the look's finding none wins: the setup window doesn't open.
- Accept: A no on the look's sheet ends that lock as any no does, and the next lock gets the usual sheet (a phone or a security key too); the one after looks first again.
- Accept: Use Existing Passkey there brings down the usual sheet, and FileKey then keeps the FKPasskeyElsewhere note. So it does whenever the person's own passkey answers from a phone or a security key, whatever it was asked for (a file request, Show Recovery Code…, the match check, a backup key setup's first touch), or a passkey is saved on a phone; a backup key's own answers don't count. With the note, a lock goes straight to the usual sheet, with no look first. The note is never cleared.
- Accept: An unlock never looks first, and never opens the setup window.
- Tests: services: "a lock's look for a passkey on this Mac tells none there (no sheet came down) from a no on its sheet" | services: "with no passkey on this Mac, a lock opens the setup window instead of an empty passkey sheet" | services: "...Create Passkey there saves one and locks with it, as on a first lock" | services: "...Use Existing Passkey there locks with the usual sheet, and later locks go straight to that sheet" | services: "...an unlock never looks first nor opens the setup window" | services: "...and once a passkey has answered a file request from a security key, locks go straight to the usual sheet too" | services: "...a stop that crosses the look's finding none wins" | services: "...a no on the look's sheet writes and reports nothing, and the next lock gets the usual sheet" | services: "...and so does Show Recovery Code… answered from a phone" | services: "a security key is taken as the backup key, its check asks that security key alone" | unit
- Gaps: Apple's real look is only tried by hand: with no passkey on this Mac, and with one (whether its sheet still offers a phone or a security key). Someone whose own passkey is on a phone or a security key and who also has one on this Mac, on a Mac where FileKey hasn't yet seen theirs answer from elsewhere, is offered this Mac's at first; a no there brings the usual sheet next time.

### PK-30 The passkey name box
As someone who is creating a passkey, I can name it in the setup window so that I can tell it apart from others in my passkey list.
- Accept: Each setup starts the box with the usual name: "FileKey" for the first passkey FileKey saves on this Mac, then "FileKey 2", "FileKey 3" and so on (the first is "FileKey 2" when a passkey from filekey.app or another Mac already works here), with no date (a name shows in passkey lists and on security keys). A save FileKey can't use still takes its number, so the box moves on to the next, unless the person typed a name of their own, which stays. The box doesn't have the keyboard until it's clicked.
- Accept: What's typed stays on one line of at most 40 characters: a line break becomes a space, and a full box takes no more.
- Accept: The passkey gets the name without spaces at the ends, and an emptied box gives the usual name.
- Accept: Create Passkey… from the menu ends with "It's called “Work laptop”."
- Tests: services: "the name box: each setup starts it with the usual name (FileKey for the first passkey, FileKey 2 for the next, then FileKey 3), without the keyboard; typing keeps it on one line of at most 40 characters and keeps the keyboard; the passkey gets the name without spaces at the ends, and an emptied box gives the usual name" | services: "...a name of the person's own stays through a save FileKey can't use, and that save still takes its number, so the next suggestion goes on from both" | unit
- Gaps: Typing in the box by hand, and Return and Escape there, aren't tried (README); a plain unit test of `PasskeySetupWindow.cleanName` for line breaks, control characters and the 40-character cut.

## Passkey and recovery codes: Menu items and keys

### PK-31 Create Passkey… in the menu
As someone who wants a passkey before locking anything, or another one, I can choose Create Passkey… so that FileKey saves one without locking a file.
- Accept: Without a passkey it offers "Create a passkey" with Cancel and Create Passkey; with one it asks "Create another passkey?" ("Most people need just one. A new passkey won't open files you've already encrypted.").
- Accept: Create Passkey saves one from the save sheet alone (nothing is locked), then says "Your passkey is ready", with Show Recovery Code… and Done.
- Accept: Picking it again while the window is open only brings the window forward, and picking it again while its request waits for its turn adds nothing: one setup window comes.
- Accept: If it doesn't finish, the progress window says so ("Didn't create a passkey …"), except after Cancel.
- Tests: services: "Create Passkey… in the menu: with a passkey already, it asks whether another is wanted (Cancel closes it); without one, it offers one, saves it from the save sheet alone (nothing is locked), says it's ready, and Done closes it" | services: "the menu: Encrypt Files… and Decrypt Files…, then Create Passkey…, Logs and Recovery (a submenu with Set Up a Backup Key…, Show Recovery Code…, Decrypt with Recovery Code… and Decrypt with Backup Key…), then Open filekey.app, Check for Updates… and Contact Us, then Open at Login and Quit, with no line above them; Option-click adds Check Passkey Match… after Logs" | services: "Create Passkey… picked twice while another request has the passkey: it waits its turn, the second pick adds nothing, and one setup window comes after that request (Cancel closes it, and no other follows)" | unit
- Gaps: A save that fails or runs out of time from the menu isn't checked.

### PK-32 Check Passkey Match…
As someone who wants to check that a passkey gives the same key here as on filekey.app, I can hold Option, click the menu bar icon and choose Check Passkey Match… so that I can compare before trusting the app with files.
- Accept: The item shows only with Option held, after Logs.
- Accept: It asks for the passkey like any request (its turn at the sheet, the time limit), and nothing is locked or unlocked.
- Accept: The Logs window comes forward with the passkey's code on the raw line ("raw salt (browsers):", the code and its six words), a different code on the pre-hashed control line, and "Compare with filekey.app > Your FileKey. The raw line should match; the control must not."
- Accept: A passkey that gives no second answer leaves the control line saying "none returned", and the check still finishes.
- Accept: If it doesn't finish, the progress window says "The passkey match check didn't finish because …", except after Cancel.
- Tests: services: "the menu: Encrypt Files… and Decrypt Files…, then Create Passkey…, Logs and Recovery (a submenu with Set Up a Backup Key…, Show Recovery Code…, Decrypt with Recovery Code… and Decrypt with Backup Key…), then Open filekey.app, Check for Updates… and Contact Us, then Open at Login and Quit, with no line above them; Option-click adds Check Passkey Match… after Logs" | services: "a passkey match check nobody answers ends at the time limit too, and the request waiting behind it then gets its own turn (the progress window reports both)" | services: "a passkey match check answered: the Logs window comes forward with the passkey's code and six words on the raw line, the control's own, different code below it, and what to compare them with; nothing is locked or unlocked" | checklist: 1 | checklist: 2 | checklist: 5
- Gaps: A real passkey's lines are checked by hand (checklist 1, 2 and 5; 3, a security key, and 4, 1Password, were never tried); the test build's stand-in answers both inputs, so the "none returned" line isn't read back.

### PK-33 The same key as filekey.app
As someone who uses the same passkey on filekey.app and in FileKey for Mac, I can open files from either one in the other so that I'm not tied to one of them.
- Accept: FileKey asks the passkey with filekey.app's PRF input and the rpId filekey.app, so the same passkey gives the same key in both.
- Accept: The passkey code (four bytes as "XXXX XXXX", and six words) matches what filekey.app shows for that passkey.
- Accept: A file FileKey locks opens on filekey.app, and one filekey.app locks opens in FileKey, identical both ways.
- Tests: interop: "Swift core matches vectors.json (" | interop: "Swift encryption == TS encryption (fixed salt, 200,000 bytes)" | interop: "suite 0x01 shared file from Alice opens for Bob, sender verified as Alice (b29f9a14)" | checklist: 1 | checklist: 2 | checklist: 5 | checklist: 10 | unit
- Gaps: The PRF input FileKey sends with a real passkey is checked by hand (checklist 1, 2 and 5, 2026-11-12); the unit tests pin that input and the request it goes in.

### PK-34 A wrong passkey on unlock
As someone who picks the wrong passkey at the sheet, I can see that the file wasn't unlocked and why so that I can try again with the right one.
- Accept: An unlock answered by a passkey that didn't lock the file writes nothing.
- Accept: The progress window and the Logs window say "Couldn't decrypt theirs.txt.filekey: it was encrypted with a different passkey, or it has been changed."
- Accept: With several files there's still one sheet, and each file that fails gets its own line.
- Tests: services: "a file locked with another passkey and one changed since it was locked: one key step, then each fails with its reason, and nothing is written" | interop: "wrong passkey -> " | unit
- Gaps: none

### PK-35 A passkey that signs in without PRF is refused
As someone who keeps a passkey in a password manager that can't give FileKey its key, I can see that it can't be used so that I know to pick another.
- Accept: A sheet answered by a passkey that gives no PRF output locks or unlocks nothing.
- Accept: The progress window says, for example, "Didn't encrypt “a.txt”. This passkey doesn't work with FileKey. Try one saved in Apple's Passwords app."
- Accept: From Use Existing Passkey in the setup window, the window closes and the progress window says the same.
- Tests: services: "a passkey that can't give FileKey its key (no PRF) writes nothing, and the progress window and the Logs window say so, and where to keep one that can" | unit
- Gaps: Use Existing Passkey in the setup window isn't tried with such a passkey, and no real password manager without PRF has been tried (checklist 4 not tried).

### PK-36 Plain words when the sheet fails
As someone who sees a passkey sheet fail for a reason other than Cancel or the time limit, I can read what went wrong in plain words so that I know whether to try again.
- Accept: An error from Apple's sheet reads "The passkey prompt couldn't finish (error N). Try again." after what didn't happen, such as "Didn't encrypt “a.txt”."
- Accept: A copy of FileKey that isn't linked to filekey.app says "This copy of FileKey isn't linked to filekey.app yet (error N)."
- Accept: An answer FileKey can't use says "The passkey prompt gave an answer FileKey can't use. Try again."
- Accept: These come up in the progress window; Cancel doesn't.
- Tests: services: "...an error from Apple's sheet writes nothing, and both say the prompt couldn't finish, with the error's number, and to try again" | services: "...and so does an answer FileKey can't use" | unit
- Gaps: The not-linked message is checked by the unit tests only (a test build is never linked to filekey.app).

## Passkey and recovery codes: Show Recovery Code…

### RC-01 Show Recovery Code… asks for the passkey first
As someone who wants my recovery code, I can choose Recovery > Show Recovery Code… and answer a passkey sheet so that only someone with my passkey sees the code.
- Accept: Show Recovery Code… asks for the passkey like any request: its turn at the sheet and the time limit.
- Accept: After the touch, its window opens at a warning, not at the words.
- Accept: Asking again while the window is open only brings it forward: no second sheet.
- Accept: Picking it brings FileKey to the front.
- Tests: services: "Show Recovery Code… asks for the key like any request (the test key here), then opens at a warning: no words yet, the passkey code, Cancel and Show Recovery Code (" | services: "...and asking again while it's open only brings it forward: no second key step" | services: "the items that open a window (Encrypt Files…, Decrypt Files…, Create Passkey…, Logs, Check Passkey Match…, the four Recovery items and Check for Updates…) bring FileKey to the front when picked; Open filekey.app, Contact Us, Open at Login and Quit don't" | services: "the menu: Encrypt Files… and Decrypt Files…, then Create Passkey…, Logs and Recovery (a submenu with Set Up a Backup Key…, Show Recovery Code…, Decrypt with Recovery Code… and Decrypt with Backup Key…), then Open filekey.app, Check for Updates… and Contact Us, then Open at Login and Quit, with no line above them; Option-click adds Check Passkey Match… after Logs"
- Gaps: Asking again while its sheet is still waiting (it brings the sheet or the progress window forward) isn't checked; the real sheet was tried by hand once (2026-11-19).

### RC-02 A warning comes before the words
As someone who is about to show my recovery code, I can read a warning first so that I don't reveal it with someone watching.
- Accept: The window, titled Recovery Code, first says "Show your recovery code?" and "Anyone with it can open everything encrypted with this passkey. Make sure no one can see or record your screen."
- Accept: It shows no words yet, but its note names the passkey code: "For passkey code XXXX XXXX. If you lose that passkey, choose Recovery > Decrypt with Recovery Code in the FileKey menu, or use the offline recovery tool on filekey.app."
- Accept: Its buttons are Cancel (Escape) and Show Recovery Code.
- Tests: services: "Show Recovery Code… asks for the key like any request (the test key here), then opens at a warning: no words yet, the passkey code, Cancel and Show Recovery Code (" | services: "Cancel at the warning closes it without showing the words"
- Gaps: The warning's and the note's wording aren't read back (the check reads the state, the passkey code and the buttons), nor Escape (README); the link to the offline tool isn't tried (README).

### RC-03 The 24 words
As someone who is writing down my recovery code, I can see 24 numbered words so that I can recover my files without the passkey.
- Accept: Show Recovery Code shows "Your recovery code" and "Write down these 24 words in order and keep them safe. FileKey doesn't keep a copy."
- Accept: The 24 words are in numbered cells, 6 rows of 4 numbered across the rows, each word fitting its cell, with Copy and Done.
- Accept: They are the same 24 words filekey.app gives for that passkey.
- Tests: services: "Show Recovery Code shows the 24 words (the test key's, checked by hash) with Copy and Done, each word fitting its cell, and the 20-point margin under the buttons (" | interop: "Swift core matches vectors.json (" | interop: "20 random keys: the same 24 words and the same fkeyrec1… code from both cores" | unit
- Gaps: The headline and detail aren't read back; no check compares the app's words with filekey.app's for one real passkey (checklist 11 used filekey.app's code, not the app's); a hand run comparing both for the throwaway passkey.

### RC-04 Copy keeps the words on the clipboard for 30 seconds, on this Mac only
As someone who wants to paste my code into a password manager, I can press Copy so that the words are on the clipboard briefly and don't linger.
- Accept: Copy puts the 24 words on this Mac's clipboard only (not Universal Clipboard), marked as concealed so clipboard managers leave them alone.
- Accept: The window says "Copied. Cleared from the clipboard in 30 seconds.", then "No longer on the clipboard." once FileKey has taken them off, or something else was copied over them.
- Accept: If something else was copied meanwhile, FileKey leaves the clipboard alone.
- Accept: If the words couldn't be put on the clipboard, it says "Couldn't copy. Try again."
- Tests: services: "Copy puts the words on the clipboard marked as a secret, so clipboard managers leave them alone, and FileKey takes them off when their time is up" | services: "...but leaves the clipboard alone when something else has been copied since" | unit
- Gaps: The test build's Copy uses a clipboard of its own and a shorter time (FKTestClipboardSecs), so the real clipboard, the 30 seconds, Universal Clipboard staying off, a clipboard manager skipping the words and the label's wording aren't checked (README); a hand run with a clipboard manager and a second Mac on the same account.

### RC-05 Done, Cancel and closing empty the window and give the keyboard back
As someone who is done with my recovery code, I can press Done (or Cancel at the warning, or close the window) so that the words leave the screen and I'm back where I was.
- Accept: Done (Return) closes the window and empties it: no word and no passkey code is left in it.
- Accept: Cancel (Escape) at the warning closes it without showing the words.
- Accept: Closing it gives the keyboard back to the app that was in front before, unless a lock is still on its way to its sheet, which keeps the front and gives it back once done.
- Tests: services: "Done closes the window and empties it: no word and no passkey code is left in it" | services: "Cancel at the warning closes it without showing the words" | services: "closing the recovery code's window while a lock still checks its files keeps the keyboard for that lock's sheet, and the lock gives it back once it's done" | services: "...and closing the recovery code's window gives the keyboard back to the app that was in front when the lock came"
- Gaps: The close button, Return and Escape aren't tried (the suite presses the buttons as a click would); a services check that closes it with its close button and reads the window back empty.

### RC-06 Saying no at the sheet shows nothing
As someone who cancels Show Recovery Code…'s passkey sheet, I can say no so that nothing comes up and the code stays hidden.
- Accept: Cancel on its sheet opens no window, and the words aren't shown.
- Accept: Nothing is reported (whoever said no knows); the Logs window says "Didn't show the recovery code because the passkey prompt was cancelled."
- Accept: A sheet that runs out of time is reported: "Didn't show the recovery code because the passkey prompt closed after a minute with no answer."
- Tests: services: "saying no at the key step shows nothing: no window comes up, and there's nothing to report (whoever said no knows)"
- Gaps: Its sheet running out of time, and the Logs line, aren't checked; a services check with FKTestKeyTimeoutMs for Show Recovery Code….

### RC-07 The words stay out of Accessibility and screenshots
As someone who shows or types my recovery code, I can rely on other apps being unable to read it off the window so that only my eyes see it.
- Accept: The recovery code's window and the code entry window ask macOS to leave them out of screenshots and screen sharing, which macOS doesn't promise for every way of capturing the screen (README known gap).
- Accept: Accessibility gets a dot for each character in place of a code's words, so apps allowed to read windows can't read the code.
- Accept: With VoiceOver on, Accessibility gets the words, so VoiceOver can read them out.
- Tests: services: "Show Recovery Code shows the 24 words (the test key's, checked by hash) with Copy and Done, each word fitting its cell, and the 20-point margin under the buttons (" | services: "23 words leave Decrypt off; another passkey's code (whole and valid) is tried on the file and leaves it off; the right code turns it on, and Accessibility gets dots, not the words (ax=" | unit
- Gaps: Whether a screenshot or screen sharing really leaves them out isn't tested, nor another app reading the windows through Accessibility, nor VoiceOver reading the words (README).

### RC-08 A screen lock, sleep or quitting close the window and clear the clipboard
As someone who walks away with my recovery code on screen, I can count on a screen lock taking it away so that nobody finds it on my unattended Mac.
- Accept: A screen lock or sleep closes the recovery code's window and takes the words off the clipboard, before anything else stops.
- Accept: Quitting FileKey does the same.
- Accept: A stop or screen lock while its sheet is up ends it with nothing shown; after a screen lock the progress window says "The screen locked, so the recovery code wasn't shown." (after sleep, "The Mac went to sleep, so the recovery code wasn't shown."), and after Stop only the Logs window says "Stopped, so the recovery code wasn't shown."
- Accept: A stop that comes after the touch but before the window opens shows nothing either.
- Accept: Stop leaves a recovery code already on screen, and words already copied, as they are: whoever pressed Stop is at the Mac.
- Tests: services: "a screen lock closes the recovery code's window and takes the words off the clipboard (and the progress window hadn't come up for the key step, though a request was waiting for a code)" | services: "Stop leaves a recovery code already shown and copied as it is: the window stays open with the words, and they stay on the clipboard (whoever pressed Stop is at the Mac)"
- Gaps: Sleep and quitting with the window open aren't checked, nor a stop or sleep while its sheet is up, nor the real system notices (README). Its screen lock at the sheet is checked under PK-22.

### RC-09 The new passkey's code right after making it
As someone who just created a passkey in the setup window, I can press Show Recovery Code… there so that I get that passkey's code and not another's.
- Accept: Show Recovery Code… on the setup window's last screen closes it and asks with a sheet that offers just the new passkey, then shows its code behind the usual warning.
- Accept: If the recovery code's window is open for another passkey, that window closes first, then the new passkey's sheet and code follow.
- Accept: If a Show Recovery Code… from the menu is still waiting for its passkey, the new one isn't asked for, and the progress window says "Didn't show the new passkey's recovery code, since another was waiting. Once that one's closed, choose Recovery > Show Recovery Code in the FileKey menu."
- Tests: services: "...and Show Recovery Code… there closes it and shows the new passkey's recovery code (its sheet offers just that passkey), behind the usual warning" | services: "Show Recovery Code… for a passkey just made, while the recovery code's window is open for another: that window goes first, then the new passkey's own sheet and its own code (not the usual passkey's)" | services: "...but not while a Show Recovery Code… from the menu still waits for its passkey: the new passkey's code isn't asked for behind it, and the progress window says to close the other's window and ask again"
- Gaps: The refusal's wording isn't read back (the check sees only that the progress window reports it); a report-contain read of that line in the same check.

### RC-10 Recovery codes never reach the logs
As someone who uses recovery codes, I can share FileKey's logs for help so that nobody gets a code that opens my files from them.
- Accept: The Logs window never shows the words or the fkeyrec1 code, only which passkey code a recovery code was for ("Recovery code for passkey code XXXX XXXX.", "Opened the recovery code window for passkey code XXXX XXXX.").
- Accept: The system log gets only event codes, at debug level: no words, no code, no file names.
- Tests: services: "the words and the code never reach the Logs window (it says only which passkey code a recovery code was for) or the system log" | services: "the system log has the event codes and nothing else: no file names, and none of the Logs window's lines (" | unit
- Gaps: none

## Passkey and recovery codes: Decrypt with Recovery Code…

### RC-11 Choose the locked files first
As someone who lost my passkey, I can choose Recovery > Decrypt with Recovery Code… and pick the locked files so that FileKey knows what the code should open.
- Accept: Picking it brings FileKey to the front and opens a chooser of .filekey files that says "Choose .filekey files to decrypt with your recovery code. Decrypted copies are saved next to them.", with Continue.
- Accept: The Logs window notes the request, such as "Menu: decrypt “a.txt.filekey” with a recovery code".
- Tests: services: "Decrypt with Recovery Code…, picked from the menu, asks to bring FileKey to the front and opens a chooser for the locked files first (active=" | services: "the items that open a window (Encrypt Files…, Decrypt Files…, Create Passkey…, Logs, Check Passkey Match…, the four Recovery items and Check for Updates…) bring FileKey to the front when picked; Open filekey.app, Contact Us, Open at Login and Quit don't"
- Gaps: The chooser's message and button, and the Logs line, aren't read back; picking it again while its chooser is open isn't checked; a services readback of the chooser's prompt and message.

### RC-12 A code window instead of a passkey sheet
As someone who can't use my passkey, I can type my recovery code in a window of its own so that I can unlock without a passkey sheet.
- Accept: After the chooser, a window titled Decrypt with Recovery Code opens ("Enter your recovery code", "Type or paste the 24 words, or the code that starts with fkeyrec1, to decrypt “a.txt.filekey”."), and no passkey sheet comes.
- Accept: Decrypt (Return) stays off until a code opens the files; Cancel (Escape) is there.
- Accept: The progress window stays out of the way, and the menu leads with Enter Recovery Code, which brings the window forward, and has Stop.
- Accept: No time limit: the window waits as long as typing takes.
- Tests: services: "...then a window for the code instead of a key step, Decrypt off until a code opens the files, other apps unable to watch the typing while it has the keyboard (as macOS itself reports), and the progress window out of the way (key=" | services: "while it waits for the code, the menu leads with Enter Recovery Code (which brings FileKey to the front) and Stop"
- Gaps: That it has no time limit isn't checked, nor its headline and detail; a services check that leaves it open past a short FKTestKeyTimeoutMs and finds it still waiting.

### RC-13 The window says how the code stands as it's typed
As someone who is typing 24 words, I can see how far I've got and what's wrong so that I can fix a typo before trying.
- Accept: Words so far read "3 of 24 words."; a word not in the list, "Word 5 isn't a recovery code word. Check its spelling."; too many, "That's 25 words. A recovery code has 24."
- Accept: 24 words that don't check out read "These 24 words don't match a recovery code. Check each word and the order.", or, while the last word may still be typed, "These 24 words don't match a recovery code yet. If you're still typing the last one, keep going."
- Accept: The other form reads "20 of 74 characters.", "This code doesn't check out. A character may be mistyped.", "This recovery code isn't for filekey.app." or "This code needs a newer FileKey. Update FileKey and try again."
- Accept: Mistakes show in red, and Decrypt stays off.
- Tests: services: "23 words leave Decrypt off; another passkey's code (whole and valid) is tried on the file and leaves it off; the right code turns it on, and Accessibility gets dots, not the words (ax=" | interop: "one word -> " | interop: "word 5 not in the list -> " | interop: "25 words -> " | interop: "the code, typed partly -> " | interop: "one character of the code changed -> " | interop: "a code for another site -> " | interop: "a code from a newer FileKey (version 2) -> " | interop: "23 words, then "act" (which starts longer words) still being typed, not fitting -> " | unit
- Gaps: The sentences' colour isn't read back.

### RC-14 Any way of writing the code is read
As someone who pastes a code I wrote down my own way, I can use capitals, numbers, commas or line breaks so that FileKey still reads it.
- Accept: 24 words in capitals, numbered one per line, or with commas between them are read as the code.
- Accept: The fkeyrec1 code in capitals, or split over lines, is read too.
- Accept: Full-width letters and digits, a byte order mark in front, and a zero-width space inside are read past.
- Tests: services: "the code that starts with fkeyrec1 works too, typed in capitals and split over lines; with a file it doesn't open in the mix, it unlocks the rest, and the progress window says which it couldn't, until OK" | interop: "24 words in capitals -> " | interop: "24 words numbered, one per line -> " | interop: "24 words with commas -> " | interop: "the code in capitals -> " | interop: "the code split over lines -> " | interop: "24 words in full-width letters -> " | interop: "the code in full-width letters and digits -> " | interop: "the code after a byte order mark -> " | interop: "the code with a zero-width space in it -> " | unit
- Gaps: none

### RC-15 A whole code is tried on the files before Decrypt
As someone who has typed a whole code, I can see whether it opens my files before I press Decrypt so that I don't decrypt with the wrong code.
- Accept: A whole, valid code reads "Recovery code for passkey code XXXX XXXX. Checking it against the file…", and is then tried on the chosen files without writing anything.
- Accept: If it opens them it reads "Recovery code for passkey code XXXX XXXX. It opens this file." (or "It opens all 3 files.", "It opens 2 of the 3 files."), in green, and Decrypt comes on.
- Accept: Another passkey's code reads "This is the recovery code for passkey code XXXX XXXX, but it doesn't open this file. It may have been encrypted with a different passkey.", in red, and Decrypt stays off.
- Accept: A file shared with someone opens with their recovery code, not the sender's.
- Tests: services: "23 words leave Decrypt off; another passkey's code (whole and valid) is tried on the file and leaves it off; the right code turns it on, and Accessibility gets dots, not the words (ax=" | services: "the code that starts with fkeyrec1 works too, typed in capitals and split over lines; with a file it doesn't open in the mix, it unlocks the rest, and the progress window says which it couldn't, until OK" | interop: "the check against a file before Decrypt: the right code opens it (either form), another key's code doesn't (auth_failed), and nothing is written" | interop: "...a file shared with someone (suite 0x01): their recovery code opens it, the sender's doesn't"
- Gaps: The sentences and their colour aren't read back (the checks read Decrypt and the trial's counts); a plain unit test of the trial's sentences, once they move out of `RecoveryEntryWindow.tried` into Wording.

### RC-16 A file that can't be read is called out
As someone who chose a file that has since moved or got damaged, I can see that it couldn't be checked so that I don't think my code is wrong.
- Accept: If none of the chosen files can be read, the window says "This file couldn't be checked. It may have been moved, or be damaged." (or "These files couldn't be checked. They may have been moved, or be damaged."), not that the code doesn't open them.
- Accept: Decrypt stays off.
- Accept: A file damaged past its start still passes the check (only its start is read), so Decrypt comes on, but decrypting then fails and writes nothing.
- Tests: services: "a file moved after it was chosen can't be checked: the window says so, not that the code doesn't open it, and Decrypt stays off" | interop: "...a file damaged past its start (a byte changed, or the end cut off) passes the check, so Decrypt comes on; the unlock then fails (auth_failed) and writes nothing" | services: "...and with several files, none of them readable, it says these files couldn't be checked"
- Gaps: none

### RC-17 Decrypt decrypts with the code
As someone who has a code that opens my files, I can press Decrypt so that decrypted copies are saved next to them.
- Accept: Decrypt decrypts the files with the code, and each comes back identical, next to its encrypted copy.
- Accept: The key is freed when the work is done, no window is left up, and secure typing is back as it was.
- Accept: With a file the code doesn't open in the mix, the rest unlock, and the progress window says which couldn't, such as "Couldn't decrypt other.txt.filekey: this recovery code is for a different passkey, or the file has been changed.", until OK.
- Tests: services: "Decrypt decrypts with the code (the file comes back identical), the key is freed when the work is done, no window is left up, and secure typing is back as it was" | services: "the code that starts with fkeyrec1 works too, typed in capitals and split over lines; with a file it doesn't open in the mix, it unlocks the rest, and the progress window says which it couldn't, until OK"
- Gaps: Return for Decrypt isn't tried, nor slow work's progress window after Decrypt; a services check that unlocks a large file with the code and sees its progress row.

### RC-18 Cancel writes nothing
As someone who decides not to unlock, I can press Cancel in the code window so that nothing is written.
- Accept: Cancel (or Escape, or the close button) closes the window and ends the request: nothing is written.
- Accept: Nothing is reported; the Logs window says "Didn't decrypt “a.txt.filekey” because the recovery code window was closed."
- Tests: services: "Cancel writes nothing, and nothing is reported (whoever pressed it knows)"
- Gaps: Escape and the close button aren't tried, nor is the Logs line read back; a services check that closes the window with its close button and reads the line with logs-contain.

### RC-19 One code window at a time
As someone who picks Decrypt with Recovery Code… again while its window waits, I can get that same window back so that I finish one code at a time.
- Accept: Picking Decrypt with Recovery Code… again while its window waits for a code brings that window forward; no second chooser opens.
- Accept: A second request for a code that still comes while the window waits (one chosen while the first waited behind another request's sheet) is refused, and the progress window says "Didn't decrypt “b.txt.filekey” because the recovery code window is open for other files. Finish or cancel it first.", until OK.
- Accept: The first window and its request carry on.
- Tests: services: "Decrypt with Recovery Code… picked again while its window waits only brings the window forward; a second request for a code that comes then is turned away (the progress window says why, until OK), and Stop closes the window and ends the waiting request: nothing is written"
- Gaps: none

### RC-20 Stop, a screen lock, sleep or quitting close the code window
As someone who leaves the code window open, I can choose Stop, or rely on a screen lock, so that a half-typed code doesn't stay on screen.
- Accept: Stop closes the window and ends the waiting request: nothing is written.
- Accept: A screen lock or sleep closes it too, and the progress window says what stopped, such as "The screen locked, so FileKey stopped 1 job waiting for a recovery code."
- Accept: Quitting closes it with nothing written.
- Tests: services: "Decrypt with Recovery Code… picked again while its window waits only brings the window forward; a second request for a code that comes then is turned away (the progress window says why, until OK), and Stop closes the window and ends the waiting request: nothing is written" | services: "...and closes the window waiting for a code, ending its request without writing anything, which the progress window then says"
- Gaps: Sleep and quitting with it open aren't checked, nor the real system notices (README); a services check that posts the test sleep with the window open.

### RC-21 What's typed can't leave the box, and other apps can't watch
As someone who is typing my recovery code, I can type it in a box that keeps it so that it doesn't end up on the clipboard, in another app or with a spelling service.
- Accept: While the window has the keyboard, secure typing is on, so other apps can't watch the keys; it's back as it was once the window closes.
- Accept: Copy, Cut and dragging out of the box do nothing, and its right-click menu has only Paste and Select All.
- Accept: Spelling, completion, substitutions, inline predictions and Writing Tools are off in the box.
- Tests: services: "...then a window for the code instead of a key step, Decrypt off until a code opens the files, other apps unable to watch the typing while it has the keyboard (as macOS itself reports), and the progress window out of the way (key=" | services: "Decrypt decrypts with the code (the file comes back identical), the key is freed when the work is done, no window is left up, and secure typing is back as it was" | unit
- Gaps: Another app's actual view of the typing, and dragging out of the box by hand, aren't tested (README); the unit tests check the box's menu, what it gives to copy, drag or Services, and its text settings.

### RC-22 A late check result changes nothing
As someone who keeps typing after a code was whole, I can trust Decrypt to match what's in the box now so that an older code's result can't turn it on.
- Accept: A trial that finishes after the code was changed is ignored: Decrypt stays off for what's typed since.
- Accept: A trial still for the code typed turns Decrypt on.
- Accept: A trial that finishes after its window closed changes nothing in the window opened next.
- Tests: services: "a code's trial that finishes after the code was changed is ignored (Decrypt stays off for the 23 words typed since), and one still for the code typed turns Decrypt on" | services: "...and one that finishes after its window was closed changes nothing in the window opened next"
- Gaps: none

### RC-23 filekey.app's codes work here and the other way round
As someone who made my recovery code on filekey.app, I can use it in FileKey for Mac (and the app's code on filekey.app) so that either one recovers my files.
- Accept: For the same key both give the same 24 words and the same fkeyrec1 code, which names filekey.app.
- Accept: Each reads the other's codes, both forms, back to the key.
- Accept: Both refuse the same bad codes the same way: a word not in the list, two words swapped, a code for another site, a changed character, a newer version.
- Tests: interop: "20 random keys: the same 24 words and the same fkeyrec1… code from both cores" | interop: "...and each core reads the other's codes, both forms, back to the key" | interop: "...which names filekey.app in both" | interop: "Swift core matches vectors.json (" | interop: "the vectors' 24 words: both read it" | interop: "a word that isn't in the list -> " | interop: "the first two words swapped (the checksum catches it) -> " | interop: "a code for another site -> " | interop: "one character of the fkeyrec1… code changed -> " | interop: "recovery code version 2 -> " | unit
- Gaps: none

### RC-24 filekey.app's offline tool recovers files FileKey locked
As someone who has only a recovery code and a browser, I can open a file FileKey for Mac locked with filekey.app's offline recovery tool so that I'm not tied to the app.
- Accept: A file the app locked opens with recover.html and that passkey's recovery code, with no passkey, and comes back identical.
- Accept: The recovery code window's note points to the tool ("…or use the offline recovery tool on filekey.app.", linking to https://filekey.app/recover.html).
- Tests: checklist: 11
- Gaps: Checked once by hand (2026-11-15) with a file, not a locked folder, and the note's link isn't tried (README). No suite runs recover.html: a browser harness that loads it with files and codes made by the Swift core would.

## Passkey and recovery codes: A backup key

### BK-01 Set Up a Backup Key… from the menu
As someone who worries about losing my passkey, I can choose Recovery > Set Up a Backup Key… and have FileKey make a second passkey so that a file only that second passkey opens keeps my recovery code.
- Accept: Set Up a Backup Key… is the first item under Recovery, and picking it brings FileKey to the front.
- Accept: The first screen, laid out as the welcome window is, says "Set up a backup" and "If you lose your passkey, these two get you back in.", then a row each for the backup key (a second passkey, saved somewhere other than the main one) and the encrypted recovery file (keep a copy somewhere you can always reach; it holds the recovery code, encrypted with the backup key), with Cancel and Continue. While it's underway, the menu offers Stop.
- Accept: A press on the first screen counts even the moment it comes up: Continue goes on, and Cancel or the close button ends it.
- Accept: Each passkey sheet comes after a window of its own saying what it's for, with Cancel and a button that brings it down: "First, your passkey" (Continue), "Next, create your backup key" (a name box, then Create Backup Key, or Use Existing Passkey), "Now use your backup key" when its save gave no key, and "Last, check your backup key" (Continue).
- Accept: After the folder, the passkey to back up, the backup key's save and the backup key once more, FileKey recovery code.txt.filekey is in the folder chosen and nothing else is; the last screen names the file and says to keep a copy somewhere you can always access (and, only when the folder had one already, to keep the older one too), with Show in Finder and Done.
- Tests: services: "Set Up a Backup Key… (Recovery) says what it does" | services: "...while it's underway the menu offers Stop" | services: "each passkey sheet of Set Up a Backup Key… has a window of its own first" | services: "a press on Set Up a Backup Key…'s first screen before its steps ask for it still counts" | services: "the menu: Encrypt Files… and Decrypt Files…" | services: "the items that open a window"
- Gaps: The screens' text isn't read back; Show in Finder isn't pressed; the setup window's Set Up a Backup Key… after a first lock isn't driven.

### BK-02 The passkey to back up
As someone setting up a backup key, I can just use the passkey I want to back up so that there's nothing to pick but the passkey itself.
- Accept: From the menu FileKey asks for no file: the passkey touched first ("Use the passkey you encrypt your files with.") is the one backed up. A backup key FileKey made on this Mac, also one saved just as its setup was stopped, is refused there ("That's a backup key", Cancel and Try Again), and where it answered from isn't noted as the person's own passkey. A save that answers as the passkey being backed up is never remembered as a backup key.
- Accept: After a first lock, the setup window's Set Up a Backup Key… offers just the new passkey, which must open the file just encrypted, or the setup stops at "That passkey doesn't open …" with Cancel and Try Again. If that file can't be read any more (it was moved, say), it says nothing about the passkey, and the setup goes on as from the menu.
- Tests: services: "the passkey to back up is never a backup key FileKey made" | services: "...and one saved just as it's stopped is remembered as a backup key" | services: "a backup key's save that answers as the passkey being backed up is refused" | services: "a passkey that doesn't open the file given (after a first lock) is refused as the one to back up" | services: "...a second recovery file in the same folder takes the next free name"
- Gaps: With several passkeys of their own, someone can back up one their files don't use (nothing checks it from the menu); the setup window's path is driven through FKTestBackupFile, not a real first lock; FileKey knows only the backup keys it made on this Mac (the last 50, while its settings last), so the guard is a convenience, not a proof.

### BK-03 The backup key is a new passkey
As someone setting up a backup key, I can have FileKey make the backup key for me so that I never need a second passkey ready beforehand, and it's never the passkey I already have.
- Accept: FileKey saves a new passkey, under the name in the window's name box (it starts as "FileKey Backup · <day and minute>"), wherever the person picks in the passkey window ("Save your backup key"), never a passkey already there. Its key comes from the save when the save gives one; otherwise from a sheet that offers just it ("Now use your backup key").
- Accept: A no on the save sheet says "Your backup key wasn't saved", with Cancel and Try Again. One saved where FileKey gets no key from it is refused ("That passkey can't be a backup key", naming it and saying it can be deleted). Try Again saves another.
- Accept: Once saved, Try Again after a later refusal uses it again rather than saving another, and its key from the save serves the first try only.
- Accept: Use Existing Passkey on that window takes a passkey that's already there instead: the usual sheet (this Mac, a phone, another password manager, or a security key where they're allowed), never the main passkey, with no save and nothing left behind, then the same check. It's remembered as a backup key (so never backed up as the main passkey) only once its recovery file is saved.
- Accept: A backup key whose key is the main passkey's, or that comes back with its credential ID (a password manager answering with another passkey), is refused with "That's the same passkey", Cancel and Try Again, and Try Again saves a new one. Keys are compared in full, never by passkey code.
- Accept: Nothing about the backup key is noted as the person's own passkey (FKPasskeyReady, FKPasskeyElsewhere).
- Tests: services: "Set Up a Backup Key… (Recovery) says what it does" | services: "...one whose save gives no key (a phone may not) gets it from a sheet that offers just it" | services: "a no on the backup key's save sheet asks whether to try again" | services: "a backup key saved where FileKey gets no key from it is refused" | services: "the same passkey twice is refused as a backup key" | services: "Try Again once the backup key is saved uses it again" | services: "...but Try Again after one that turned out to be the main passkey saves a new one" | services: "Use Existing Passkey on the backup key's window takes a passkey already there" | services: "...and a passkey already there, taken with Use Existing Passkey and then refused" | unit
- Gaps: Apple's real save sheet for a backup key isn't tried yet (whether Passwords gives the key in the save, a phone by QR, another password manager); a backup key saved and then left stays in the password manager (BK-08: the Logs say so); the same credential answering with another key isn't driven.

### BK-04 A security key as the backup key
As someone whose backup is a security key, I can save my backup key on it so that my backup works wherever I need it.
- Accept: With a security key plugged in, a touch on it while the backup key's save sheet is up saves the backup key on the key instead (SK-12): a passkey kept on the key (discoverable), ES256, verified, with hmac-secret. Its key comes from a sign-in on that key alone, then the check, both in FileKey's window. The first screens mention security keys.
- Accept: Use Existing Passkey and Decrypt with Backup Key… take a security key touched while the usual sheet is up.
- Tests: services: "a security key is taken as the backup key, its check asks that security key alone" | services: "...and a security key whose save gives no key gets it from a sheet for that security key alone" | unit
- Gaps: The test build stands in for the key (FKTestBackupVia); a real YubiKey Bio backup, Decrypt with Backup Key… with it later, and the recovery file opened with it on filekey.app in Chrome are hand checks.

### BK-05 What a recovery file holds
As someone who keeps a recovery file, I can open it anywhere FileKey runs so that my code is never stuck in one app.
- Accept: It's an ordinary suite 0x02 file for the backup key, stored as FileKey recovery code.txt (text/plain), with the filekey.recovery-code extra holding the main passkey's fkeyrec1 code. Its text has the 24 words on one line of their own, LF line endings, and says how to use them and to delete it after.
- Accept: filekey.app opens it with the backup key as text, its words work in the offline recovery tool, and the main passkey can't open it.
- Accept: The fixed recovery file the first version wrote is still recognized.
- Tests: unit | interop: "a Swift-made recovery file opens in TS" | interop: "...its filekey.recovery-code extra, as TS reads it" | interop: "...and the words from its text work in filekey.app's offline recovery tool" | interop: "...the main passkey (Alice) can't open it"
- Gaps: none

### BK-06 Saved only where nothing can be replaced
As someone saving a recovery file, I can count on FileKey never writing over a file so that an older recovery file is never lost.
- Accept: The folder is checked before any passkey: one on a disk where FileKey can't write with no name and name it in one step that never replaces a file is refused ("Choose a folder on this Mac").
- Accept: The file is written with no name and named FileKey recovery code.txt.filekey, or the next free numbered name; an existing one stays exactly as it was.
- Tests: unit | services: "a folder on a disk where FileKey can't write with no name" | services: "...a second recovery file in the same folder takes the next free name"
- Gaps: A real exFAT or network folder isn't tried (FKTestNoClone stands in).

### BK-07 Checked with a fresh touch before it's saved
As someone setting up a backup key, I can have FileKey ask for the backup key once more and open the file as written so that I know it opens before I rely on it.
- Accept: The second answer comes from a sheet that offers just the backup key, must come from it (credential ID) and must open the file read back from disk, holding the main passkey's code; otherwise "Your backup key answered differently" or "That was a different passkey", and nothing is saved. A disk that can't read the file back is said as that, not as the key's doing. The sign-in that gets its key when the save gave none must answer as it too.
- Tests: unit | services: "a backup key that answers differently the second time is refused" | services: "...as is a second answer from a different passkey" | services: "...and so is the backup key's own sign-in answering as another passkey"
- Gaps: none

### BK-08 Cancel and a stop leave nothing
As someone who changes my mind halfway, I can cancel or stop so that no half-made recovery file is left.
- Accept: Cancel on any screen, or a stop, sleep or screen lock, closes the window; before the file is named nothing of it is left. A stop that comes as it's named is too late, and FileKey says the file was saved anyway.
- Accept: When sleep or a screen lock ended it, the progress window says so: "The screen locked, so setting up a backup key stopped." or "The Mac went to sleep, so setting up a backup key stopped." After Stop, only the Logs do.
- Accept: One that ends after its backup key's save sheet came up, before the file is named, or that saves another backup key in its place, says in the Logs that “FileKey Backup · …” may be left in the password manager, isn't a backup key and can be deleted. A no on the save sheet saves nothing and says nothing.
- Tests: unit | services: "Stop in the menu while Set Up a Backup Key… waits for a touch" | services: "...and so does a screen lock there, saying so in the progress window and the Logs window" | services: "Stop while the backup key's save sheet waits"
- Gaps: A stop during naming isn't driven in the app.

### BK-09 Decrypting a recovery file shows its code
As someone who lost my passkey, I can decrypt my recovery file with my backup key so that I get my code without it being saved anywhere.
- Accept: Decrypting a recovery file (with the backup key, or with that key's recovery code) writes nothing and shows the recovery code window: "This file holds a recovery code", its passkey code, behind the usual warning, with Decrypt Files with This Code…. Show Recovery Code shows the 24 words.
- Accept: fkcli's plain unlock refuses it (recovery_file), and a file someone shared with you (suite 0x01) with the same extra isn't taken for one.
- Tests: unit | services: "decrypting a recovery file with the backup key shows the code it holds" | services: "...Show Recovery Code shows the main passkey's 24 words" | interop: "decrypting it as the app does gives Alice's code" | interop: "...a plain unlock refuses it" | interop: "a TS-made recovery file" | interop: "a file shared with Bob"
- Gaps: none

### BK-10 Decrypt Files with This Code…
As someone who opened my recovery file, I can decrypt my files with its code straight away so that I don't have to type 24 words.
- Accept: A chooser, then the files, decrypted with the code once it's checked against them, with no passkey sheet. Closing the window lets go of the code and cancels its chooser; a decrypt already started finishes.
- Accept: Sleep or a screen lock while the files are still being checked stops it, and the progress window says so.
- Accept: When none of the files can be read to check the code against (moved since, or damaged), that's what the progress window says, not that the code doesn't open them.
- Tests: unit | services: "...Decrypt Files with This Code… decrypts files" | services: "...closing the window lets go of the code" | services: "...a screen lock while Decrypt Files with This Code… is still checking its files stops it"
- Gaps: Closing the window during the check, or while its chooser is open, isn't driven.

### BK-11 A damaged recovery file
As someone whose recovery file got damaged, I can see that it's damaged so that I don't trust a wrong code.
- Accept: A recovery file whose extra isn't a strict code for this site, whose text lacks the words line (or has it twice, another passkey's words, CRLF line endings, text that isn't UTF-8), that's over 4 KiB or cut short is refused as damaged, and nothing is written. One its disk can't read is said as that instead.
- Tests: unit | interop: "a TS-made one whose text lacks the words line"
- Gaps: none

### BK-12 Decrypt with Backup Key…
As someone who lost my passkey but has my backup key, I can choose Recovery > Decrypt with Backup Key… so that my files open with the backup key without my seeing or typing the recovery code.
- Accept: It asks for the .filekey files, then the recovery file (its chooser starts in the folder where FileKey last saved one, if it did), then shows the usual passkey sheet. Cancel at either chooser asks for no passkey.
- Accept: The backup key's answer opens the recovery file in memory, writing nothing; the code in it, the main passkey's, must open at least one of the files, and then decrypts them. A passkey that opens the files itself (the main one, picked after all) decrypts them as it is.
- Accept: A passkey that opens neither is refused: "that passkey doesn't open “FileKey recovery code.txt.filekey”. Use your backup key", and nothing is written. When none of the files can be read to tell, it says that instead. Nothing about where the backup key answered from is noted as the person's own passkey.
- Accept: Only the recovery file chooser opened for those files uses them: a late answer from an earlier one changes nothing. A stop ends its checks at the next file. It keeps its place in line for the passkey sheet, and a file that then fails is worded for the key actually used.
- Tests: services: "Decrypt with Backup Key… (Recovery) asks for the files" | services: "...a passkey that opens neither the files nor the recovery file is refused" | services: "...and the main passkey, picked there after all, decrypts them itself" | services: "...and with no recovery file chosen there's no request and no passkey sheet" | unit
- Gaps: A recovery file whose code opens none of the chosen files isn't driven (recovery_no_match); the late-answer race, a real Cancel (the test hook answers with nothing instead) and a stop during its checks aren't driven; the real passkey sheet for it isn't tried by hand yet.

## Passkey and recovery codes: Security keys

FileKey asks a USB security key itself, over CTAP2 (Sources/SecurityKey), the way Chrome does: macOS's own passkey
sheet can't get a fingerprint key's PRF (WebKit bug 314934), so it offers no security keys.

### SK-01 FileKey reads and writes what security keys speak
As someone with a security key, I can count on FileKey's requests being ones my key accepts so that it never refuses FileKey for a malformed request.
- Accept: CTAP2 CBOR is written canonically (shortest forms, map keys by encoded length, then byte by byte) and read strictly (no tags, floats or indefinite lengths, no key twice, a depth limit, nothing left over), except that text with broken UTF-8 is read with replacements (keys cut long names short).
- Tests: unit
- Gaps: none

### SK-02 The PIN and fingerprint secrets travel encrypted
As someone typing my security key's PIN into FileKey, I can count on it reaching only my key so that nothing listening on USB learns it or the key it gives back.
- Accept: PIN/UV auth protocol 2 (HKDF keys, a random IV, full HMAC) when the key lists it, else protocol 1 (SHA-256, zero IV, HMAC cut to 16 bytes), each checked against LibreSSL; the key's agreement point must be on P-256. The PIN goes only as the first 16 bytes of its SHA-256, encrypted.
- Tests: unit
- Gaps: none

### SK-03 The same key as Chrome on filekey.app
As someone who uses my security key on filekey.app too, I can open in FileKey for Mac what I encrypted there, and the other way round, so that one passkey works everywhere.
- Accept: FileKey's PRF input becomes the hmac-secret salt WebAuthn's PRF extension gives (SHA-256 of "WebAuthn PRF", a zero byte and the input), and the decrypted output is the key as is; every sign-in verifies the person, since a key's hmac-secret differs without that.
- Tests: unit | checklist: 17
- Gaps: The same passkey code in Chrome and in FileKey is checked by hand only.

### SK-04 Save a passkey on a security key
As someone who wants my passkey on a security key, I can save one there from FileKey so that it lives only on that key.
- Accept: filekey.app, ES256, kept on the key, a random user ID (so it never replaces another passkey on the key), hmac-secret, and credProtect level 2 where the key has it (as Chrome asks). Verified by fingerprint or PIN; refused if the answer isn't verified.
- Tests: unit
- Gaps: The app's windows for it aren't built yet.

### SK-05 Sign in with a fingerprint security key
As someone with a fingerprint security key, I can touch it once so that FileKey gets its key with no PIN.
- Accept: A token for filekey.app by fingerprint, then the sign-in with hmac-secret over a fresh key agreement; "Touch your security key" isn't shown over the fingerprint step.
- Tests: unit
- Gaps: The app's windows for it aren't built yet.

### SK-06 Sign in with a PIN
As someone whose security key has a PIN, I can type it in FileKey's window so that the key lets FileKey in.
- Accept: CTAP 2.1 keys get a token for filekey.app by PIN, CTAP 2.0 keys getPinToken. A wrong PIN says so with the tries left; one shorter than the key's least is asked again without being sent. On the key's last try, both say so, also when another app held the key a moment as FileKey asked. After the PIN, the key's "touch needed" shows as "Touch your security key".
- Tests: unit
- Gaps: The app's windows for it aren't built yet.

### SK-07 A fingerprint the key doesn't know
As someone whose finger didn't read, I can try again or use the PIN so that one bad read doesn't stop me.
- Accept: A miss says so with the tries left and waits for another; once the key stops taking fingerprints, its PIN works instead, giving the same key.
- Tests: unit
- Gaps: none

### SK-08 Several FileKey passkeys on one key
As someone with more than one FileKey passkey on my security key, I can pick the one I want by name so that FileKey uses the right one.
- Accept: A sign-in with no list gets every filekey.app passkey on the key in one touch (getNextAssertion), newest first, each with its own key; with more than one, the person picks by name or cancels. One that answers without FileKey's key is left out.
- Tests: unit
- Gaps: The picker window isn't built yet.

### SK-09 Keys and passkeys FileKey can't use
As someone whose key can't work with FileKey, I can see why so that I know what to do.
- Accept: No PIN set and no fingerprint: "Set a PIN on this security key first". A key that can't verify anyone, or has no hmac-secret, is refused before any touch. No FileKey passkey on the key, a passkey without hmac-secret, an unverified answer and a locked PIN each say so. A PIN that was locked before isn't asked for, nor one the key won't take, right or wrong, until it's unplugged, which FileKey says to do.
- Tests: unit
- Gaps: none

### SK-10 Cancel while the key waits
As someone who changes my mind while my key blinks, I can cancel so that the key stops waiting.
- Accept: Cancel sends CTAPHID CANCEL; the request ends as cancelled and the key is let go. Nothing of it shows after that.
- Accept: A touch can cross the Cancel (or a stop). A sign-in it answers then isn't used, but a passkey it saved is on the key, so FileKey takes it as saved.
- Tests: unit
- Gaps: none

### SK-11 Plug in one security key
As someone with no key in, or several, I can plug in or take out keys while FileKey waits so that it goes on with the one I mean.
- Accept: With none, FileKey asks for one; with more than one, it asks for just one; it goes on as soon as there's one, and Cancel ends the wait.
- Tests: unit
- Gaps: Unplugging mid-request is only covered by the real HID link's unplugged error.

### SK-12 Touch the key instead of Apple's window
As someone whose passkey is on a security key, I can just touch the key while Apple's passkey window is up so that FileKey uses the key instead.
- Accept: While Apple's window is up and one security key is plugged in, FileKey watches it, showing nothing: a fingerprint key waits for a finger, a PIN key for a touch (authenticatorSelection, or CTAP 2.0's zero-length request, which keys with a PIN answer to a touch as a PIN that's wrong or not valid). Once the key is used, FileKey hears it first (Apple's window goes) and the rest shows in FileKey's window; a fingerprint key needs no more.
- Accept: With no key, several, or one FileKey can't use, it ends at once and silently; nobody touching it ends it after the key's own number of asks (some keys call that a no, such as Google's Titan v2, so a no only ends it when it comes within 20 seconds); Apple's window answering first tells the key to stop waiting.
- Tests: unit
- Gaps: The app's own windows for it aren't built yet; a real key alongside Apple's window is checked by hand.

### SK-13 Told to touch the key
As someone with a security key plugged in, I can see that touching it works while Apple's passkey window is up so that I don't have to know it beforehand.
- Accept: While FileKey watches the one key plugged in alongside Apple's sheet, "Or touch your security key." shows just under the sheet (over it when the screen has no room under), follows it, and goes when the sheet goes, when the key is touched, or when the watch ends (a key FileKey can't use, or nobody touching it in its time). Clicks go through it. AppKit's attached sheet is a 1 by 0 placeholder for Apple's sheet, so FileKey finds the sheet itself in the window server's list (one of its own windows, centered on the window it hangs from, its top under that window's title bar).
- Accept: With one key plugged in, the setup window's Use Existing Passkey and Create Passkey screens, and the backup key's save and Use Existing Passkey screens, say the key can be touched instead. With none, they read as before.
- Tests: services: "with a security key plugged in, " | services: "...and with none plugged in, no line" | services: "...and the setup window's Use Existing Passkey says "
- Gaps: The test build's stand-in sheet is the attached sheet itself, so finding Apple's real sheet through the window server was checked by hand (2026-12-13, build 20261213.2035, the Sign In sheet: just under it). The backup windows' lines aren't driven.
