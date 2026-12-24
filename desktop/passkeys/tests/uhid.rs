//! A security key in software, plugged into this computer: Linux's uhid shows it as a USB device, and FileKey finds it and talks
//! to it through hidraw, as it does with a real one. It needs uhid (`sudo modprobe uhid`) and root:
//!
//!     CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUNNER=sudo \
//!         cargo test -p filekey-passkeys --features soft-key --test uhid -- --ignored --test-threads=1

#![cfg(target_os = "linux")]

use filekey_core::files::CancelFlag;
use filekey_core::format::prf_input;
use filekey_core::{Result, from_hex};
use filekey_passkeys::security_key::{PinAsk, Prompter, Reply, Report, Step, plugged_in};
use filekey_passkeys::soft_key::{Settings, SoftKey};
use filekey_passkeys::{Answer, Asking, Via, Window, phone};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use rustix::fs::{Mode, OFlags, open};
use rustix::io::{read, write};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{JoinHandle, sleep, spawn};
use std::time::{Duration, Instant};
use zeroize::Zeroizing;

const SITE: &str = "filekey.app";
/// A security key's reports, as the FIDO specification describes them.
const DESCRIPTOR: &str = "06d0f10901a1010920150026ff007508954081020921150026ff00750895409102c0";
const EVENT_SIZE: usize = 4376;

/// The key, for as long as it's plugged in.
struct PluggedIn {
    unplug: Arc<AtomicBool>,
    running: Option<JoinHandle<()>>,
}

impl PluggedIn {
    fn new(key: &SoftKey, name: &str) -> Self {
        let uhid = open("/dev/uhid", OFlags::RDWR | OFlags::CLOEXEC, Mode::empty()).expect("uhid, and root");
        let descriptor = from_hex(DESCRIPTOR).unwrap();
        let mut create = event(11);
        create[4..4 + name.len()].copy_from_slice(name.as_bytes());
        create[260..262].copy_from_slice(&(descriptor.len() as u16).to_ne_bytes());
        create[262..264].copy_from_slice(&3u16.to_ne_bytes()); // USB
        create[264..268].copy_from_slice(&0x1209u32.to_ne_bytes());
        create[268..272].copy_from_slice(&0xF1D0u32.to_ne_bytes());
        create[280..280 + descriptor.len()].copy_from_slice(&descriptor);
        write(&uhid, &create).unwrap();

        let (mut link, unplug) = (key.link(), Arc::new(AtomicBool::new(false)));
        let unplugged = unplug.clone();
        let running = spawn(move || {
            while !unplugged.load(Ordering::Relaxed) {
                // What the key says.
                while let Some(report) = link.receive(Instant::now()).unwrap() {
                    let mut input = event(12);
                    input[4..6].copy_from_slice(&(report.len() as u16).to_ne_bytes());
                    input[6..6 + report.len()].copy_from_slice(&report);
                    write(&uhid, &input).unwrap();
                }
                // What it's told.
                let wait = Timespec { tv_sec: 0, tv_nsec: 1_000_000 };
                if poll(&mut [PollFd::new(&uhid, PollFlags::IN)], Some(&wait)).unwrap() == 0 {
                    continue;
                }
                let mut told = event(0);
                read(&uhid, &mut told[..]).unwrap();
                match told[0] {
                    6 => {
                        let len = usize::from(u16::from_ne_bytes([told[4100], told[4101]]));
                        assert_eq!((len, told[4]), (65, 0), "a report's number, then the report");
                        let report: Report = told[5..69].try_into().unwrap();
                        link.send(&report).unwrap();
                    }
                    9 | 13 => {
                        let mut no = event(told[0] + 1);
                        no[4..8].copy_from_slice(&told[4..8]);
                        no[8..10].copy_from_slice(&5u16.to_ne_bytes()); // EIO
                        write(&uhid, &no).unwrap();
                    }
                    _ => {}
                }
            }
        });
        Self { unplug, running: Some(running) }
    }
}

impl Drop for PluggedIn {
    fn drop(&mut self) {
        self.unplug.store(true, Ordering::Relaxed);
        self.running.take().unwrap().join().unwrap();
    }
}

fn event(kind: u8) -> [u8; EVENT_SIZE] {
    let mut event = [0; EVENT_SIZE];
    event[..4].copy_from_slice(&u32::from(kind).to_ne_bytes());
    event
}

#[derive(Default)]
struct Person {
    steps: Mutex<Vec<Step>>,
}

impl Prompter for Person {
    fn show(&self, step: Step) {
        println!("{step:?}");
        self.steps.lock().unwrap().push(step);
    }

    fn ask_pin(&self, _ask: PinAsk, reply: Reply<Zeroizing<String>>) {
        reply.send(Zeroizing::new("1234".into())).unwrap();
    }

    fn pick(&self, _passkeys: Vec<String>, reply: Reply<usize>) {
        reply.send(0).unwrap();
    }

    fn log(&self, line: &str) {
        println!("  {line}");
    }
}

impl Window for Person {
    fn show_phone(&self, _step: phone::Step) {}
    fn using(&self, _via: Via) {}
}

fn asking<'a>(person: &'a Person, cancel: &'a CancelFlag) -> Asking<'a> {
    Asking { rp_id: SITE, only: Some(Via::SecurityKey), finder: plugged_in(), window: person, cancel }
}

fn sign_in(asking: &Asking, id: &[u8]) -> Result<Answer> {
    asking.sign_in(&prf_input(), &[id], None, &|_| String::new())
}

#[test]
#[ignore = "needs uhid and root"]
fn a_key_thats_plugged_in_saves_a_passkey_and_signs_in() {
    for settings in [Settings::default(), Settings::pin_only(), Settings::old()] {
        let (key, person, cancel) = (SoftKey::new(settings), Person::default(), CancelFlag::new());
        let _in = PluggedIn::new(&key, "FileKey test key");
        let asking = asking(&person, &cancel);
        let made = asking.create("A passkey name that needs several packets", None).unwrap();
        let answer = sign_in(&asking, &made.credential_id).unwrap();
        assert_eq!(answer.key[..], key.expected(&made.credential_id, &prf_input()));
    }
}

#[test]
#[ignore = "needs uhid and root"]
fn a_key_can_be_plugged_in_later() {
    let (key, person, cancel) = (SoftKey::new(Settings::default()), Person::default(), CancelFlag::new());
    let id = key.add_passkey(SITE, "x", true);
    let plugging = key.clone();
    let plug = spawn(move || {
        sleep(Duration::from_millis(700));
        PluggedIn::new(&plugging, "FileKey test key")
    });
    let answer = sign_in(&asking(&person, &cancel), &id).unwrap();
    assert_eq!(answer.key[..], key.expected(&id, &prf_input()));
    assert_eq!(person.steps.lock().unwrap()[0], Step::PlugIn);
    drop(plug.join().unwrap());
}

#[test]
#[ignore = "needs uhid and root"]
fn a_key_thats_pulled_out_says_so() {
    let (key, person, cancel) =
        (SoftKey::new(Settings { never_touched: true, ..Settings::default() }), Person::default(), CancelFlag::new());
    let id = key.add_passkey(SITE, "x", true);
    let plugged = PluggedIn::new(&key, "FileKey test key");
    let waiting = key.clone();
    let pull = spawn(move || {
        while waiting.count("clientPIN 6") == 0 {
            sleep(Duration::from_millis(5));
        }
        drop(plugged);
    });
    let started = Instant::now();
    let ended = sign_in(&asking(&person, &cancel), &id).err().unwrap();
    assert_eq!(ended.code, "security_key_unplugged");
    assert!(started.elapsed() < Duration::from_secs(5));
    pull.join().unwrap();
}
