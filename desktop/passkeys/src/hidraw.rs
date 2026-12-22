//! The security keys that Linux has plugged in, through its hidraw devices.
//!
//! Which ones they are is told by the kernel's folders (`/sys/class/hidraw`), which anyone can read. The devices themselves
//! (`/dev/hidraw…`) are opened by the person who's signed in at the computer: systemd's own rules see to that for security keys.

use crate::ctaphid::{REPORT_SIZE, Report, ReportLink, unplugged};
use crate::security_key::Finder;
use filekey_core::{Error, Result, os_message};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use rustix::fs::{Mode, OFlags, open};
use rustix::io::{Errno, read, write};
use std::fs;
use std::os::fd::OwnedFd;
use std::path::Path;
use std::time::Instant;

pub struct HidRaw;

const DEVICES: &str = "/sys/class/hidraw";

impl Finder for HidRaw {
    fn plugged_in(&self) -> Vec<String> {
        security_keys(Path::new(DEVICES)).into_iter().map(|key| key.plugged_as).collect()
    }

    fn open(&self, key: &str) -> Result<Box<dyn ReportLink>> {
        let Some(key) = security_keys(Path::new(DEVICES)).into_iter().find(|k| k.plugged_as == key) else {
            return Err(unplugged());
        };
        let device = open(format!("/dev/{}", key.device), OFlags::RDWR | OFlags::NONBLOCK | OFlags::CLOEXEC, Mode::empty());
        match device {
            Ok(device) => Ok(Box::new(Link { device, product: key.product })),
            Err(Errno::NOENT | Errno::NODEV | Errno::NXIO) => Err(unplugged()),
            Err(Errno::ACCESS | Errno::PERM) => Err(Error::new(
                "security_key_open",
                "Linux doesn't let FileKey use this security key. Your system may need the udev rules for security keys",
            )),
            Err(e) => Err(Error::new("security_key_open", format!("FileKey couldn't open the security key ({})", os_message(&e.into())))),
        }
    }
}

struct Plugged {
    /// `hidraw3`
    device: String,
    /// The kernel's name for it, which ends in a number that no other device gets, nor this one when it's plugged in again.
    plugged_as: String,
    product: String,
}

fn security_keys(devices: &Path) -> Vec<Plugged> {
    let mut found = Vec::new();
    for entry in fs::read_dir(devices).into_iter().flatten().flatten() {
        let item = entry.path().join("device");
        let Ok(descriptor) = fs::read(item.join("report_descriptor")) else { continue };
        if !is_security_key(&descriptor) {
            continue;
        }
        let Some(plugged_as) = fs::read_link(&item).ok().and_then(|to| Some(to.file_name()?.to_string_lossy().into_owned())) else {
            continue;
        };
        let about = fs::read(item.join("uevent")).unwrap_or_default();
        let about = String::from_utf8_lossy(&about);
        let product = about.lines().find_map(|line| line.strip_prefix("HID_NAME=")).unwrap_or("security key").to_owned();
        found.push(Plugged { device: entry.file_name().to_string_lossy().into_owned(), plugged_as, product });
    }
    found.sort_by(|a, b| a.plugged_as.cmp(&b.plugged_as));
    found
}

/// Whether a HID report descriptor is a FIDO security key's (usage page 0xF1D0, usage 1), with reports of 64 bytes both ways.
fn is_security_key(descriptor: &[u8]) -> bool {
    let (mut rest, mut page, mut usage) = (descriptor, 0, None);
    let (mut size, mut count, mut fido) = (0, 0, false);
    let (mut input, mut output) = (0, 0);
    while let Some((&prefix, after)) = rest.split_first() {
        // A long item (which nothing uses) says its length in the next byte. Another one's is in its first.
        let (data, skip) = if prefix == 0xFE {
            (0, 2 + usize::from(after.first().copied().unwrap_or(0)))
        } else {
            let len = [0, 1, 2, 4][usize::from(prefix & 3)];
            let Some(bytes) = after.get(..len) else { return false };
            (bytes.iter().rev().fold(0u32, |n, b| n << 8 | u32::from(*b)), len)
        };
        match prefix & 0xFC {
            0x04 => page = data,
            0x08 => usage = usage.or(Some(data)),
            0x74 => size = data,
            0x94 => count = data,
            // A collection has the usage before it. The first is the device's own.
            0xA0 => {
                fido |= page == 0xF1D0 && usage == Some(1);
                usage = None;
            }
            0x80 if fido => (input, usage) = (input + size * count, None),
            0x90 if fido => (output, usage) = (output + size * count, None),
            _ => {}
        }
        rest = after.get(skip..).unwrap_or_default();
    }
    let report = REPORT_SIZE as u32 * 8;
    fido && input == report && output == report
}

struct Link {
    device: OwnedFd,
    product: String,
}

fn failed(e: Errno) -> Error {
    match e {
        Errno::NODEV | Errno::IO | Errno::NXIO | Errno::SHUTDOWN => unplugged(),
        e => Error::new("security_key_io", format!("FileKey couldn't talk to the security key ({})", os_message(&e.into()))),
    }
}

impl ReportLink for Link {
    fn product(&self) -> &str {
        &self.product
    }

    fn send(&mut self, report: &Report) -> Result<()> {
        // The report's number goes first: 0, as a security key has just one.
        let mut numbered = [0; REPORT_SIZE + 1];
        numbered[1..].copy_from_slice(report);
        loop {
            match write(&self.device, &numbered) {
                Ok(_) => return Ok(()),
                Err(Errno::INTR) => {}
                Err(e) => return Err(failed(e)),
            }
        }
    }

    fn receive(&mut self, until: Instant) -> Result<Option<Report>> {
        loop {
            let left = Timespec::try_from(until.saturating_duration_since(Instant::now())).ok();
            let mut waiting = [PollFd::new(&self.device, PollFlags::IN)];
            match poll(&mut waiting, left.as_ref()) {
                Ok(0) => return Ok(None),
                Ok(_) => {}
                Err(Errno::INTR) => continue,
                Err(e) => return Err(failed(e)),
            }
            let gone = waiting[0].revents().intersects(PollFlags::ERR | PollFlags::HUP | PollFlags::NVAL);
            let mut report = [0; REPORT_SIZE];
            match read(&self.device, &mut report) {
                Ok(REPORT_SIZE) => return Ok(Some(report)),
                Ok(0) => return Err(unplugged()),
                Err(Errno::AGAIN) if gone => return Err(unplugged()),
                Ok(_) | Err(Errno::AGAIN | Errno::INTR) => {}
                Err(e) => return Err(failed(e)),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use filekey_core::from_hex;

    /// A security key's, as the FIDO specification gives it. YubiKeys and others have the same one.
    const FIDO: &str = "06d0f10901a1010920150026ff0075089540810209211500 26ff00750895409102c0";

    fn is_key(hex: &str) -> bool {
        is_security_key(&from_hex(&hex.replace(' ', "")).unwrap())
    }

    #[test]
    fn security_keys_are_told_from_other_devices() {
        assert!(is_key(FIDO));
        assert!(!is_key(&FIDO.replace("9540", "9520")), "reports of 32 bytes");
        assert!(!is_key(&FIDO.replace("06d0f1", "06a0ff")), "another maker's own page");
        assert!(!is_key(&FIDO.replacen("0901", "0902", 1)), "another usage");
        assert!(!is_key(""));
        assert!(!is_key("06d0f1"));
        assert!(!is_key("06d0"));
        // A keyboard's, from the HID specification.
        assert!(!is_key(
            "05010906a1010507 19e029e71500250175019508810295017508810195057501050819012905910295017503910195067508150025650507190029658100c0"
        ));
    }

    #[test]
    fn a_key_is_named_as_it_was_plugged_in() {
        let dir = std::env::temp_dir().join(format!("filekey-hidraw-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let device = |n: &str, plugged_as: &str, descriptor: &str, name: &str| {
            let item = dir.join("devices").join(plugged_as);
            fs::create_dir_all(&item).unwrap();
            fs::write(item.join("report_descriptor"), from_hex(&descriptor.replace(' ', "")).unwrap()).unwrap();
            fs::write(item.join("uevent"), format!("DRIVER=hid-generic\n{name}HID_UNIQ=\n")).unwrap();
            fs::create_dir_all(dir.join("class").join(n)).unwrap();
            std::os::unix::fs::symlink(&item, dir.join("class").join(n).join("device")).unwrap();
        };
        device("hidraw0", "0003:046D:C52B.0003", "05010902a101c0", "HID_NAME=A mouse\n");
        device("hidraw7", "0003:1050:0407.0012", FIDO, "HID_NAME=Yubico YubiKey OTP+FIDO+CCID\n");
        device("hidraw2", "0003:20A0:4287.0013", FIDO, "");
        let keys = security_keys(&dir.join("class"));
        let keys: Vec<_> = keys.iter().map(|k| (&k.device[..], &k.plugged_as[..], &k.product[..])).collect();
        assert_eq!(
            keys,
            [("hidraw7", "0003:1050:0407.0012", "Yubico YubiKey OTP+FIDO+CCID"), ("hidraw2", "0003:20A0:4287.0013", "security key")]
        );
        fs::remove_dir_all(&dir).unwrap();
        assert!(security_keys(&dir).is_empty(), "with no such folder");
    }
}
