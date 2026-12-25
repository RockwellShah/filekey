//! The software key, plugged into this computer like a real one, by way of USB/IP: that gives a computer the USB devices of another
//! one, or here its own. Windows' passkey window finds it then, and so do browsers, and FileKey on Linux.
//!
//!     cargo run -p filekey-passkeys --features soft-key --example usb_key [pin | fingerprint | old | no-prf]
//!
//! To plug it in, once it says that it's there:
//!
//!     usbip.exe attach -r 127.0.0.1 -b 1-1                                 Windows, with the drivers of usbip-win2
//!     sudo modprobe vhci-hcd && sudo usbip attach -r 127.0.0.1 -b 1-1      Linux
//!
//! Its PIN is 1234, and it's touched as soon as it asks. It says what it's asked for, and gives the passkey code of each passkey
//! that's saved on it: the code that FileKey and filekey.app must come to.

use filekey_core::format::{Identity, Namespace, prf_input};
use filekey_core::from_hex;
use filekey_passkeys::soft_key::{Report, ReportLink, Settings, SoftKey};
use std::collections::VecDeque;
use std::io::{Read, Result, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::mpsc::{TryRecvError, channel};
use std::thread::{sleep, spawn};
use std::time::{Duration, Instant};

const DEVICE: &str = "12010002 00000040 0912d0f1 00010102 0001";
/// One interface: a HID device, with an endpoint for reports each way.
const CONFIGURATION: &str = "0902290001010080 32 0904000002030000 00 0921110100012222 00 07058103400005 07050103400005";
/// Reports of 64 bytes each way, as the FIDO specification describes them.
const REPORTS: &str = "06d0f1 0901 a101 0920 1500 26ff00 7508 9540 8102 0921 1500 26ff00 7508 9540 9102 c0";
const NAMES: [&str; 2] = ["FileKey", "FileKey test key"];

/// Linux's numbers for these, which USB/IP uses everywhere.
const STALLED: i32 = -32;
const DROPPED: i32 = -104;

fn main() {
    let settings = match std::env::args().nth(1).as_deref() {
        None | Some("pin") => Settings::pin_only(),
        Some("fingerprint") => Settings::default(),
        Some("old") => Settings::old(),
        Some("no-prf") => Settings { hmac_secret: false, ..Settings::pin_only() },
        Some(other) => return eprintln!("There's no key called {other}."),
    };
    let key = SoftKey::new(settings);
    let listener = TcpListener::bind(("127.0.0.1", 3240)).expect("USB/IP's port is free");
    println!("the key is there");
    let mut said = Said::default();
    for computer in listener.incoming() {
        if let Err(e) = computer.and_then(|computer| serve(computer, &key, &mut said)) {
            println!("{e}");
        }
    }
}

/// What it has said about itself.
#[derive(Default)]
struct Said {
    requests: usize,
    passkeys: Vec<Vec<u8>>,
}

impl Said {
    fn what_is_new(&mut self, key: &SoftKey) {
        let state = key.state();
        for request in &state.log[self.requests..] {
            println!("{request}");
        }
        self.requests = state.log.len();
        let new: Vec<_> = state.passkeys.iter().filter(|passkey| !self.passkeys.contains(&passkey.id)).cloned().collect();
        drop(state);
        for passkey in new {
            let secret = key.expected(&passkey.id, &prf_input()).try_into().expect("32 bytes");
            let code = Identity::from_prf(&secret, &Namespace::filekey_app()).expect("any 32 bytes make one").fingerprint().code();
            println!("saved “{}” for {}, passkey code {code}", passkey.name, passkey.rp_id);
            self.passkeys.push(passkey.id);
        }
    }
}

fn bytes(hex: &str) -> Vec<u8> {
    from_hex(&hex.replace(' ', "")).expect("it's hex")
}

fn number(bytes: &[u8]) -> u32 {
    u32::from_be_bytes(bytes.try_into().expect("4 bytes"))
}

fn serve(mut computer: TcpStream, key: &SoftKey, said: &mut Said) -> Result<()> {
    computer.set_nodelay(true)?;
    let mut asked = [0; 8];
    computer.read_exact(&mut asked)?;
    match asked[2..4] {
        // What's here?
        [0x80, 0x05] => computer.write_all(&[&[1, 0x11, 0, 5, 0, 0, 0, 0, 0, 0, 0, 1][..], &listed(), &[3, 0, 0, 0]].concat()),
        // Plug this one in.
        [0x80, 0x03] => {
            let mut which = [0; 32];
            computer.read_exact(&mut which)?;
            if !which.starts_with(b"1-1\0") {
                return computer.write_all(&[1, 0x11, 0, 3, 0, 0, 0, 1]);
            }
            computer.write_all(&[&[1, 0x11, 0, 3, 0, 0, 0, 0][..], &listed()].concat())?;
            println!("plugged in");
            let ended = plugged_in(computer, key, said);
            println!("unplugged");
            ended
        }
        _ => Ok(()),
    }
}

/// The key, as USB/IP lists it.
fn listed() -> Vec<u8> {
    let mut out = vec![0; 312];
    out[..4].copy_from_slice(b"/key");
    out[256..259].copy_from_slice(b"1-1");
    out[291] = 1; // the bus
    out[295] = 2; // its number there
    out[299] = 2; // full speed
    out[300..312].copy_from_slice(&[0x12, 0x09, 0xF1, 0xD0, 1, 0, 0, 0, 0, 1, 1, 1]);
    out
}

/// What the computer sends: a transfer to do, or the number of one that it wants no more.
enum Asked {
    Transfer(Transfer),
    Drop { number: [u8; 4], which: [u8; 4] },
}

struct Transfer {
    number: [u8; 4],
    endpoint: u32,
    /// To the computer.
    reads: bool,
    len: usize,
    packets: [u8; 4],
    setup: [u8; 8],
    data: Vec<u8>,
}

fn read(computer: &mut TcpStream) -> Result<Asked> {
    let mut head = [0; 48];
    computer.read_exact(&mut head)?;
    let part = |at: usize| <[u8; 4]>::try_from(&head[at..at + 4]).expect("4 bytes");
    if number(&head[..4]) == 2 {
        return Ok(Asked::Drop { number: part(4), which: part(20) });
    }
    let (reads, len) = (number(&head[12..16]) == 1, number(&head[24..28]) as usize);
    let mut data = vec![0; if reads { 0 } else { len }];
    computer.read_exact(&mut data)?;
    let setup = head[40..].try_into().expect("8 bytes");
    Ok(Asked::Transfer(Transfer { number: part(4), endpoint: number(&head[16..20]), reads, len, packets: part(32), setup, data }))
}

impl Transfer {
    /// `None` says that the key can't do that.
    fn done(&self, computer: &mut TcpStream, answer: Option<&[u8]>) -> Result<()> {
        let data = answer.unwrap_or_default();
        let data = &data[..data.len().min(self.len)];
        let status = if answer.is_some() { 0 } else { STALLED };
        let len = if self.reads { data.len() } else { self.data.len() };
        let mut out = head(3, self.number, status);
        out[24..28].copy_from_slice(&(len as u32).to_be_bytes());
        out[32..36].copy_from_slice(&self.packets);
        out.extend_from_slice(data);
        computer.write_all(&out)
    }
}

fn head(kind: u8, number: [u8; 4], status: i32) -> Vec<u8> {
    let mut out = vec![0; 48];
    out[3] = kind;
    out[4..8].copy_from_slice(&number);
    out[20..24].copy_from_slice(&status.to_be_bytes());
    out
}

/// For as long as it's plugged in.
fn plugged_in(mut computer: TcpStream, key: &SoftKey, said: &mut Said) -> Result<()> {
    let (tell, told) = channel();
    let mut from = computer.try_clone()?;
    spawn(move || {
        while let Ok(asked) = read(&mut from) {
            if tell.send(asked).is_err() {
                break;
            }
        }
    });
    let mut link = key.link();
    // Reads of the reports that are still to come.
    let mut waiting: VecDeque<Transfer> = VecDeque::new();
    loop {
        match told.try_recv() {
            Ok(Asked::Transfer(transfer)) => match transfer.endpoint {
                0 => {
                    let answer = control(&transfer, &mut *link);
                    transfer.done(&mut computer, answer.as_deref())?;
                }
                _ if transfer.reads => waiting.push_back(transfer),
                _ => {
                    say(&mut *link, &transfer.data);
                    transfer.done(&mut computer, Some(&[]))?;
                }
            },
            Ok(Asked::Drop { number, which }) => {
                let there = waiting.iter().position(|transfer| transfer.number == which).and_then(|at| waiting.remove(at)).is_some();
                computer.write_all(&head(4, number, if there { DROPPED } else { 0 }))?;
            }
            Err(TryRecvError::Empty) if waiting.is_empty() => sleep(Duration::from_millis(1)),
            Err(TryRecvError::Empty) => {
                if let Some(report) = link.receive(Instant::now()).expect("the software key is never unplugged") {
                    let transfer = waiting.pop_front().expect("there's one");
                    transfer.done(&mut computer, Some(&report))?;
                }
            }
            Err(TryRecvError::Disconnected) => return Ok(()),
        }
        said.what_is_new(key);
    }
}

fn say(link: &mut dyn ReportLink, data: &[u8]) {
    if let Ok(report) = Report::try_from(data) {
        link.send(&report).expect("the software key is never unplugged");
    }
}

/// USB's own requests: what the device is, and how it's set up.
fn control(transfer: &Transfer, link: &mut dyn ReportLink) -> Option<Vec<u8>> {
    let [kind, request, low, high, ..] = transfer.setup;
    match (kind, request, high, low) {
        (0x80, 6, 1, _) => Some(bytes(DEVICE)),
        (0x80, 6, 2, _) => Some(bytes(CONFIGURATION)),
        (0x80, 6, 3, 0) => Some(vec![4, 3, 9, 4]), // names are in English
        (0x80, 6, 3, n) => {
            let name: Vec<u8> = NAMES.get(usize::from(n) - 1)?.encode_utf16().flat_map(u16::to_le_bytes).collect();
            Some([&[name.len() as u8 + 2, 3], &name[..]].concat())
        }
        (0x81, 6, 0x21, _) => Some(bytes(CONFIGURATION)[18..27].to_vec()),
        (0x81, 6, 0x22, _) => Some(bytes(REPORTS)),
        (0x80, 8, ..) => Some(vec![1]), // the configuration that's set
        (0x81, 10, ..) => Some(vec![0]),
        (0x80..=0x82, 0, ..) => Some(vec![0, 0]), // its state
        (0x21, 9, ..) => {
            say(link, &transfer.data);
            Some(Vec::new())
        }
        // Being set up in the only way there is.
        (0x00, 9, ..) | (0x01, 11, ..) | (0x00..=0x02, 1 | 3, ..) | (0x21, 10 | 11, ..) => Some(Vec::new()),
        _ => None,
    }
}
