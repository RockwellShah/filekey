//! CTAPHID: CTAP2 messages over a USB security key's FIDO HID interface (CTAP 2.1, section 11.2), the way Chrome talks to one.
//!
//! Every program that has the interface open sees every report from the key. That's why CTAPHID gives each a channel of its own
//! (INIT), and why answers on other channels are skipped here.
//!
//! A message goes out as one initialization packet (channel, command, length, up to 57 bytes) and as many continuation packets
//! (channel, sequence number, up to 59 bytes) as it needs, each a 64-byte report. While a key waits for a touch it sends
//! KEEPALIVE packets, which bring up "Touch your security key". CANCEL ends a request that's waiting.

use crate::cbor::{Cbor, malformed};
use crate::random;
use filekey_core::files::CancelFlag;
use filekey_core::{Error, Result};
use std::time::{Duration, Instant};

pub const REPORT_SIZE: usize = 64;
pub type Report = [u8; REPORT_SIZE];

/// Reports to and from one security key. The tests have one in software.
pub trait ReportLink: Send {
    /// The key's name as USB gives it ("YubiKey FIDO"), for the log.
    fn product(&self) -> &str;
    fn send(&mut self, report: &Report) -> Result<()>;
    /// The next report, or `None` when none comes by `until`. It fails once the key is unplugged.
    fn receive(&mut self, until: Instant) -> Result<Option<Report>>;
}

pub(crate) type ChannelId = [u8; 4];
pub(crate) const BROADCAST: ChannelId = [0xFF; 4];
const FIRST_PAYLOAD: usize = REPORT_SIZE - 7;
const NEXT_PAYLOAD: usize = REPORT_SIZE - 5;
const LONGEST: usize = FIRST_PAYLOAD + 128 * NEXT_PAYLOAD;

pub(crate) const INIT: u8 = 0x86;
pub(crate) const CBOR: u8 = 0x90;
pub(crate) const CANCEL: u8 = 0x91;
pub(crate) const KEEPALIVE: u8 = 0xBB;
pub(crate) const ERROR: u8 = 0xBF;

/// KEEPALIVE's status: the key waits for a touch.
pub(crate) const TOUCH_NEEDED: u8 = 2;
/// ERROR's code: another program's request is in progress.
pub(crate) const CHANNEL_BUSY: u8 = 6;

pub fn unplugged() -> Error {
    Error::new("security_key_unplugged", "The security key was unplugged")
}

/// The system has it, and doesn't let FileKey open it.
pub fn not_allowed() -> Error {
    let message = "Linux doesn't let FileKey use this security key. Your system may need the udev rules for security keys";
    Error::new("security_key_open", message)
}

pub fn no_answer() -> Error {
    Error::new("security_key_no_answer", "The security key stopped answering. Unplug it and plug it back in")
}

pub fn busy() -> Error {
    Error::new("security_key_busy", "The security key is busy with another app. Finish there first, then try again")
}

pub fn cancelled() -> Error {
    Error::new("cancelled", "Cancelled")
}

fn failed(code: u8) -> Error {
    let message = format!("The security key couldn't take FileKey's request (HID error {code}). Unplug it and plug it back in");
    Error::new("security_key_hid", message)
}

/// One message as the packets it goes in.
pub(crate) fn packets(channel: ChannelId, command: u8, data: &[u8]) -> Vec<Report> {
    let packet = |head: &[u8], data: &[u8]| {
        let mut packet = [0; REPORT_SIZE];
        packet[..4].copy_from_slice(&channel);
        packet[4..4 + head.len()].copy_from_slice(head);
        packet[4 + head.len()..][..data.len()].copy_from_slice(data);
        packet
    };
    let (first, rest) = data.split_at(data.len().min(FIRST_PAYLOAD));
    let [.., high, low] = data.len().to_be_bytes();
    let mut out = vec![packet(&[command, high, low], first)];
    out.extend(rest.chunks(NEXT_PAYLOAD).zip(0u8..).map(|(part, sequence)| packet(&[sequence], part)));
    out
}

/// FileKey's channel to one security key, for one ceremony.
pub struct Channel {
    link: Box<dyn ReportLink>,
    id: ChannelId,
}

impl Channel {
    pub fn new(link: Box<dyn ReportLink>) -> Self {
        Self { link, id: BROADCAST }
    }

    pub fn product(&self) -> &str {
        self.link.product()
    }

    /// Ask the key for a channel. Other programs' requests for one are answered in the same place, so FileKey's is told by the
    /// random number in it. "Busy" there may be another program's answer too, so it only counts when none of FileKey's own
    /// comes.
    pub fn open(&mut self) -> Result<()> {
        let nonce = random::<8>()?;
        let mut until = Instant::now() + Duration::from_secs(3);
        for packet in packets(BROADCAST, INIT, &nonce) {
            self.link.send(&packet)?;
        }
        let mut busy_seen = false;
        while let Some(r) = self.link.receive(until)? {
            if r[..4] == BROADCAST && r[4] == ERROR && r[7] == CHANNEL_BUSY {
                if !busy_seen {
                    until = until.min(Instant::now() + Duration::from_millis(500)); // a moment more for our own
                }
                busy_seen = true;
            } else if r[..4] == BROADCAST && r[4] == INIT && u16::from_be_bytes([r[5], r[6]]) >= 17 && r[7..15] == nonce {
                self.id = r[15..19].try_into().expect("4 bytes");
                return if [BROADCAST, [0; 4]].contains(&self.id) { Err(failed(0)) } else { Ok(()) };
            }
            if Instant::now() >= until {
                break;
            }
        }
        Err(if busy_seen { busy() } else { no_answer() })
    }

    /// Send a CTAP2 command and give the key's answer: a status, then CBOR. While the key waits for a touch `touch_needed` is
    /// called every so often.
    ///
    /// Once `cancel` is set the key is told, which ends the request soon after. Whatever it answers then, the request ends as
    /// cancelled, so nothing that comes after a cancel is used. Except when the request `saves` something on the key: a touch can
    /// cross the cancel, and what was saved then is there to stay. With no answer at all in time the key is taken to be stuck.
    pub fn cbor(
        &mut self,
        command: u8,
        parameters: Option<&Cbor>,
        timeout: Duration,
        cancel: &CancelFlag,
        saves: bool,
        touch_needed: &dyn Fn(),
    ) -> Result<(u8, Vec<u8>)> {
        if cancel.is_cancelled() {
            return Err(cancelled());
        }
        let mut message = vec![command];
        message.extend(parameters.map(Cbor::encode).unwrap_or_default());
        if message.len() > LONGEST {
            return Err(Error::new("security_key_request", "FileKey's request is too long for the security key"));
        }
        let mut until = Instant::now() + timeout;
        for (i, packet) in packets(self.id, CBOR, &message).iter().enumerate() {
            // A cancel while the request is still going out stops it there: the key drops a message cut short. A packet that
            // fails may still have reached the key, and the whole request with it, so the key is told then too.
            let sent = if cancel.is_cancelled() {
                Err(cancelled())
            } else if Instant::now() >= until {
                Err(no_answer())
            } else {
                self.link.send(packet)
            };
            if let Err(e) = sent {
                if i > 0 || !cancel.is_cancelled() {
                    self.send_cancel();
                }
                return Err(if cancel.is_cancelled() { cancelled() } else { e });
            }
        }
        let mut told = false;
        loop {
            if cancel.is_cancelled() && !told {
                told = true;
                self.send_cancel();
                until = until.min(Instant::now() + Duration::from_secs(3));
            }
            let now = Instant::now();
            if now >= until {
                if !told {
                    self.send_cancel();
                }
                return Err(if told { cancelled() } else { no_answer() });
            }
            let Some((kind, data)) = self.receive(until.min(now + Duration::from_millis(100)), until)? else { continue };
            match kind {
                KEEPALIVE if !told && data.first() == Some(&TOUCH_NEEDED) => touch_needed(),
                CBOR if saves && data.first() == Some(&0) => return Ok((0, data[1..].to_vec())),
                CBOR | ERROR if told || cancel.is_cancelled() => return Err(cancelled()),
                CBOR => {
                    let (status, body) = data.split_first().ok_or_else(malformed)?;
                    return Ok((*status, body.to_vec()));
                }
                ERROR => {
                    let code = data.first().copied().unwrap_or(0);
                    return Err(if code == CHANNEL_BUSY { busy() } else { failed(code) });
                }
                _ => {}
            }
        }
    }

    /// As well as it can: the key may be gone.
    fn send_cancel(&mut self) {
        for packet in packets(self.id, CANCEL, &[]) {
            let _ = self.link.send(&packet);
        }
    }

    /// The next whole message on this channel, or `None` when none starts by `wait`. Other channels' packets are skipped, but
    /// never past that: a flood of them can't keep FileKey here. Once a message has started, the rest must come within two
    /// seconds (and by `limit`, the request's own end), in order.
    fn receive(&mut self, wait: Instant, limit: Instant) -> Result<Option<(u8, Vec<u8>)>> {
        while Instant::now() < wait {
            let Some(r) = self.link.receive(wait)? else { return Ok(None) };
            if r[..4] != self.id || r[4] & 0x80 == 0 {
                continue;
            }
            let len = usize::from(u16::from_be_bytes([r[5], r[6]]));
            if len > LONGEST {
                return Err(malformed());
            }
            let mut data = r[7..][..len.min(FIRST_PAYLOAD)].to_vec();
            let whole = limit.min(Instant::now() + Duration::from_secs(2));
            let mut sequence = 0;
            while data.len() < len {
                let next = if Instant::now() < whole { self.link.receive(whole)? } else { None };
                let next = next.ok_or_else(no_answer)?;
                if next[..4] != self.id {
                    continue;
                }
                if next[4] != sequence {
                    return Err(malformed()); // out of order, or a new message in the middle of this one
                }
                data.extend_from_slice(&next[5..][..(len - data.len()).min(NEXT_PAYLOAD)]);
                sequence += 1;
            }
            return Ok(Some((r[4], data)));
        }
        Ok(None)
    }
}
