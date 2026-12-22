//! What FileKey asks Windows for, and what it makes of the answers, with a library of the tests' own. The last one asks Windows
//! itself, and stops.

use super::*;
use std::cell::RefCell;
use std::sync::Mutex;
use std::time::Instant;
use windows_sys::Win32::UI::WindowsAndMessaging::*;

const SITE: &str = "filekey.app";

/// How the library answers, and what it was asked. The tests' requests stay on their own thread.
#[derive(Default)]
struct Play {
    result: HRESULT,
    flags: u8,
    key: Option<Vec<u8>>,
    transport: u32,
    prf_enabled: bool,
    /// Waits until it's stopped.
    waits: bool,
    asked: String,
    /// Whether the key was wiped in the answer when it was let go.
    wiped: bool,
}

thread_local! {
    static PLAY: RefCell<Play> = RefCell::default();
}
/// The requests that were stopped, by ID.
static STOPPED: Mutex<Vec<u128>> = Mutex::new(Vec::new());

fn number(id: &GUID) -> u128 {
    u128::from(id.data1) << 96 | u128::from(u64::from_be_bytes(id.data4))
}

unsafe fn text(at: PCWSTR) -> String {
    unsafe {
        let len = (0..).take_while(|&i| *at.add(i) != 0).count();
        String::from_utf16(slice::from_raw_parts(at, len)).unwrap()
    }
}

unsafe fn wait_until_stopped(id: *const GUID) -> HRESULT {
    let id = number(unsafe { &*id });
    while !STOPPED.lock().unwrap().contains(&id) {
        thread::sleep(Duration::from_millis(5));
    }
    NTE_USER_CANCELLED
}

fn leak(bytes: &[u8]) -> (u32, *mut u8) {
    (bytes.len() as u32, Box::leak(bytes.to_vec().into_boxed_slice()).as_mut_ptr())
}

unsafe extern "system" fn get_assertion(
    window: HWND,
    rp_id: PCWSTR,
    client: *const WEBAUTHN_CLIENT_DATA,
    options: *const WEBAUTHN_AUTHENTICATOR_GET_ASSERTION_OPTIONS,
    answer: *mut *mut WEBAUTHN_ASSERTION,
) -> HRESULT {
    unsafe {
        let (client, options) = (&*client, &*options);
        let salt = &*(*options.pHmacSecretSaltValues).pGlobalHmacSalt;
        let json = std::str::from_utf8(bytes(client.pbClientDataJSON, client.cbClientDataJSON)).unwrap();
        let mut allowed = Vec::new();
        if let Some(list) = options.pAllowCredentialList.as_ref() {
            for passkey in slice::from_raw_parts(list.ppCredentials, list.cCredentials as usize) {
                allowed.push(bytes((**passkey).pbId, (**passkey).cbId).to_vec());
            }
        }
        let result = PLAY.with_borrow_mut(|play| {
            play.asked = format!(
                "window={} site={} v{} verify={} allow={allowed:?} input={} json={}",
                window as isize,
                text(rp_id),
                options.dwVersion,
                options.dwUserVerificationRequirement,
                filekey_core::hex(bytes(salt.pbFirst, salt.cbFirst)),
                json.replace(json.split('"').nth(7).unwrap(), "…"),
            );
            play.result
        });
        if PLAY.with_borrow(|play| play.waits) {
            return wait_until_stopped(options.pCancellationId);
        }
        if result >= 0 {
            let given = PLAY.with_borrow(|play| {
                let mut given = WEBAUTHN_ASSERTION { dwVersion: WEBAUTHN_ASSERTION_VERSION_4, ..Default::default() };
                (given.cbAuthenticatorData, given.pbAuthenticatorData) = leak(&[&[0; 32][..], &[play.flags, 0, 0, 0, 1]].concat());
                (given.Credential.cbId, given.Credential.pbId) = leak(&[1, 2, 3]);
                given.dwUsedTransport = play.transport;
                if let Some(key) = &play.key {
                    let (len, at) = leak(key);
                    let salt = WEBAUTHN_HMAC_SECRET_SALT { cbFirst: len, pbFirst: at, cbSecond: 0, pbSecond: null_mut() };
                    given.pHmacSecret = Box::into_raw(Box::new(salt));
                }
                given
            });
            *answer = Box::into_raw(Box::new(given));
        }
        result
    }
}

unsafe extern "system" fn free_assertion(answer: *const WEBAUTHN_ASSERTION) {
    unsafe {
        let secret = (*answer).pHmacSecret.as_ref();
        PLAY.with_borrow_mut(|play| play.wiped = secret.is_none_or(|s| bytes(s.pbFirst, s.cbFirst).iter().all(|b| *b == 0)));
    }
}

unsafe extern "system" fn make_credential(
    _window: HWND,
    rp: *const WEBAUTHN_RP_ENTITY_INFORMATION,
    user: *const WEBAUTHN_USER_ENTITY_INFORMATION,
    kinds: *const WEBAUTHN_COSE_CREDENTIAL_PARAMETERS,
    client: *const WEBAUTHN_CLIENT_DATA,
    options: *const WEBAUTHN_AUTHENTICATOR_MAKE_CREDENTIAL_OPTIONS,
    answer: *mut *mut WEBAUTHN_CREDENTIAL_ATTESTATION,
) -> HRESULT {
    unsafe {
        let (rp, user, kinds, client, options) = (&*rp, &*user, &*kinds, &*client, &*options);
        let kinds: Vec<i32> =
            slice::from_raw_parts(kinds.pCredentialParameters, kinds.cCredentialParameters as usize).iter().map(|k| k.lAlg).collect();
        let extension = &*options.Extensions.pExtensions;
        let made = PLAY.with_borrow_mut(|play| {
            play.asked = format!(
                "site={}/{} user={}/{} id={} kinds={kinds:?} v{} kept={} verify={} prf={} {}={} {}",
                text(rp.pwszId),
                text(rp.pwszName),
                text(user.pwszName),
                text(user.pwszDisplayName),
                user.cbId,
                options.dwVersion,
                options.bRequireResidentKey,
                options.dwUserVerificationRequirement,
                options.bEnablePrf,
                text(extension.pwszExtensionIdentifier),
                *extension.pvExtension.cast::<i32>(),
                &std::str::from_utf8(bytes(client.pbClientDataJSON, client.cbClientDataJSON)).unwrap()[..25],
            );
            let (len, id) = leak(&[4, 5, 6]);
            WEBAUTHN_CREDENTIAL_ATTESTATION {
                dwVersion: WEBAUTHN_CREDENTIAL_ATTESTATION_VERSION_5,
                cbCredentialId: len,
                pbCredentialId: id,
                dwUsedTransport: play.transport,
                bPrfEnabled: play.prf_enabled.into(),
                ..Default::default()
            }
        });
        *answer = Box::into_raw(Box::new(made));
        PLAY.with_borrow(|play| play.result)
    }
}

unsafe extern "system" fn free_attestation(_: *const WEBAUTHN_CREDENTIAL_ATTESTATION) {}

unsafe extern "system" fn cancellation_id(id: *mut GUID) -> HRESULT {
    unsafe { *id = GUID::from_u128(u128::from_be_bytes(random().unwrap())) };
    0
}

unsafe extern "system" fn cancel(id: *const GUID) -> HRESULT {
    STOPPED.lock().unwrap().push(number(unsafe { &*id }));
    0
}

const LIBRARY: Library = Library { version: 7, get_assertion, free_assertion, make_credential, free_attestation, cancellation_id, cancel };

fn play(play: Play) {
    PLAY.set(play);
}

fn answers(key: Option<Vec<u8>>, flags: u8) -> Play {
    Play { key, flags, transport: WEBAUTHN_CTAP_TRANSPORT_INTERNAL, ..Play::default() }
}

fn sign_in(library: &Library, allow: &[&[u8]]) -> Result<Answer> {
    Asking { rp_id: SITE, window: 77, cancel: &CancelFlag::new() }.sign_in_with(library, &[0xAB; 32], allow)
}

fn code<T>(result: Result<T>) -> &'static str {
    result.err().map_or("ok", |e| e.code)
}

#[test]
fn a_sign_in_asks_for_the_key_and_verification() {
    play(answers(Some(vec![5; 32]), 0x05));
    let answer = sign_in(&LIBRARY, &[]).unwrap();
    assert_eq!((&answer.credential_id[..], &answer.key[..], answer.via), (&[1, 2, 3][..], &[5; 32][..], Via::ThisComputer));
    let input = "ab".repeat(32);
    let json = r#"{"type":"webauthn.get","challenge":"…","origin":"https://filekey.app","crossOrigin":false}"#;
    PLAY.with_borrow(|play| {
        assert_eq!(play.asked, format!("window=77 site=filekey.app v6 verify=1 allow=[] input={input} json={json}"));
        assert!(play.wiped, "Windows' copy of the key");
    });
    play(answers(Some(vec![5; 32]), 0x05));
    sign_in(&LIBRARY, &[&[1, 2, 3], &[9]]).unwrap();
    PLAY.with_borrow(|play| assert!(play.asked.contains("allow=[[1, 2, 3], [9]]"), "{}", play.asked));
}

#[test]
fn an_answer_that_isnt_right_gives_no_key() {
    for (key, flags, expected) in [
        (None, 0x05, "no_prf"),
        (Some(vec![5; 16]), 0x05, "no_prf"),
        (Some(vec![5; 32]), 0x01, "not_verified"),
        (Some(vec![5; 32]), 0x04, "not_verified"),
    ] {
        play(answers(key, flags));
        assert_eq!(code(sign_in(&LIBRARY, &[])), expected);
    }
    play(answers(Some(vec![5; 32]), 0x01));
    assert_eq!(code(sign_in(&LIBRARY, &[])), "not_verified");
    PLAY.with_borrow(|play| assert!(play.wiped));
}

#[test]
fn saving_asks_for_a_passkey_thats_kept_and_gives_keys() {
    let create = |library: &Library| Asking { rp_id: SITE, window: 0, cancel: &CancelFlag::new() }.create_with(library, "My key");
    play(Play { transport: WEBAUTHN_CTAP_TRANSPORT_USB, prf_enabled: true, ..Play::default() });
    let made = create(&LIBRARY).unwrap();
    assert_eq!((&made.credential_id[..], made.via, made.prf, made.key.is_none()), (&[4, 5, 6][..], Via::SecurityKey, true, true));
    PLAY.with_borrow(|play| {
        assert_eq!(
            play.asked,
            "site=filekey.app/FileKey user=My key/My key id=16 kinds=[-7, -257] v6 kept=1 verify=1 prf=1 hmac-secret=1 {\"type\":\"webauthn.create\"",
        );
    });
    play(Play { transport: WEBAUTHN_CTAP_TRANSPORT_HYBRID, ..Play::default() });
    let made = create(&LIBRARY).unwrap();
    assert_eq!((made.via, made.prf), (Via::Phone, false));
    // An older library isn't asked for what it doesn't know.
    create(&Library { version: 5, ..LIBRARY }).unwrap();
    PLAY.with_borrow(|play| assert!(play.asked.contains(" v5 ") && play.asked.contains(" prf=0 "), "{}", play.asked));
}

#[test]
fn a_no_is_told_from_a_failure() {
    let fails = |result| {
        play(Play { result, ..Play::default() });
        code(sign_in(&LIBRARY, &[]))
    };
    assert_eq!(fails(NTE_USER_CANCELLED), "declined");
    assert_eq!(fails(hresult(ERROR_CANCELLED)), "declined");
    assert_eq!(fails(hresult(ERROR_TIMEOUT)), "passkey_timeout");
    assert_eq!(fails(NTE_NOT_FOUND), "no_passkey");
    assert_eq!(fails(-1), "passkey_failed");
    assert_eq!(code(sign_in(&Library { version: 3, ..LIBRARY }, &[])), "windows_too_old");
}

#[test]
fn a_stop_closes_windows_window() {
    play(Play { waits: true, ..Play::default() });
    let cancel = CancelFlag::new();
    let stop = cancel.clone();
    let stopper = thread::spawn(move || {
        thread::sleep(Duration::from_millis(200));
        stop.cancel();
    });
    let asking = Asking { rp_id: SITE, window: 0, cancel: &cancel };
    assert_eq!(code(asking.sign_in_with(&LIBRARY, &[1; 32], &[])), "cancelled");
    stopper.join().unwrap();
}

#[test]
fn a_challenge_is_base64_for_urls() {
    assert_eq!(base64_url(b""), "");
    assert_eq!(base64_url(b"f"), "Zg");
    assert_eq!(base64_url(b"fo"), "Zm8");
    assert_eq!(base64_url(b"foo"), "Zm9v");
    assert_eq!(base64_url(&[0xFB, 0xFF, 0xFE]), "-__-");
}

/// A window like FileKey's own. It stays until the tests end.
fn open_window(shown: bool) -> isize {
    let (tell, told) = std::sync::mpsc::channel();
    thread::spawn(move || {
        let style = WS_OVERLAPPEDWINDOW | if shown { WS_VISIBLE } else { 0 };
        // SAFETY: the names are C strings, and the window's messages are read on the thread that made it.
        unsafe {
            let class = w!("STATIC");
            let window = CreateWindowExW(0, class, w!("FileKey"), style, 200, 200, 480, 320, null_mut(), null_mut(), null_mut(), null());
            tell.send(window as isize).unwrap();
            let mut message = MSG::default();
            while GetMessageW(&mut message, null_mut(), 0, 0) > 0 {
                TranslateMessage(&message);
                DispatchMessageW(&message);
            }
        }
    });
    told.recv().unwrap()
}

/// Real Windows takes the requests, and a stop ends them. (`--ignored`, as Windows' passkey window comes up for a moment.)
#[test]
#[ignore = "brings up Windows' passkey window"]
fn windows_takes_the_requests() {
    let library = Library::windows().expect("this Windows has webauthn.dll");
    println!("webauthn.dll version {}", library.version);
    let mut turned_down = Vec::new();
    for (kind, window) in [("no", 0), ("a hidden", open_window(false)), ("a shown", open_window(true))] {
        for saves in [false, true] {
            let cancel = CancelFlag::new();
            let stop = cancel.clone();
            let stopper = thread::spawn(move || {
                thread::sleep(Duration::from_secs(4));
                stop.cancel();
            });
            let asking = Asking { rp_id: SITE, window, cancel: &cancel };
            let started = Instant::now();
            let ended = if saves { asking.create("FileKey test").map(drop) } else { asking.sign_in(&[1; 32], &[]).map(drop) };
            println!("over {kind} window, saves={saves}: {ended:?} after {:?}", started.elapsed());
            let early = started.elapsed() < Duration::from_secs(4);
            stopper.join().unwrap();
            if early || code(ended) != "cancelled" {
                turned_down.push((kind, saves));
            }
        }
    }
    assert_eq!(turned_down, []);
}
