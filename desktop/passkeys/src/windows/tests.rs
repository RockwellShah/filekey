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
    /// What a new passkey says itself about PRF.
    hmac_secret: Option<BOOL>,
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
    unsafe { was_wiped((*answer).pHmacSecret) }
}

unsafe extern "system" fn make_credential(
    _window: HWND,
    rp: *const WEBAUTHN_RP_ENTITY_INFORMATION,
    user: *const WEBAUTHN_USER_ENTITY_INFORMATION,
    kinds: *const WEBAUTHN_COSE_CREDENTIAL_PARAMETERS,
    client: *const WEBAUTHN_CLIENT_DATA,
    asked: *const WEBAUTHN_AUTHENTICATOR_MAKE_CREDENTIAL_OPTIONS,
    answer: *mut *mut WEBAUTHN_CREDENTIAL_ATTESTATION,
) -> HRESULT {
    unsafe {
        let (rp, user, kinds, client, options) = (&*rp, &*user, &*kinds, &*client, &*asked);
        let input = if options.dwVersion >= 8 { (*asked.cast::<MakeOptions>()).prf_input.as_ref() } else { None };
        let input = input.map_or("none".to_owned(), |input| filekey_core::hex(bytes(input.pbFirst, input.cbFirst)));
        let kinds: Vec<i32> =
            slice::from_raw_parts(kinds.pCredentialParameters, kinds.cCredentialParameters as usize).iter().map(|k| k.lAlg).collect();
        let extension = &*options.Extensions.pExtensions;
        let made = PLAY.with_borrow_mut(|play| {
            play.asked = format!(
                "site={}/{} user={}/{} id={} kinds={kinds:?} v{} kept={} verify={} prf={} {}={} input={input} {}",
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
            let (id_len, id) = leak(&[4, 5, 6]);
            let (auth_len, auth) = leak(&[&[0; 32][..], &[play.flags, 0, 0, 0, 1]].concat());
            let secret = play.key.as_deref().map_or(null_mut(), |key| {
                let (len, first) = leak(key);
                Box::into_raw(Box::new(WEBAUTHN_HMAC_SECRET_SALT { cbFirst: len, pbFirst: first, cbSecond: 0, pbSecond: null_mut() }))
            });
            let said = play.hmac_secret.map_or(WEBAUTHN_EXTENSIONS::default(), |yes| {
                let other = WEBAUTHN_EXTENSION { pwszExtensionIdentifier: w!("hmac"), cbExtension: 0, pvExtension: null_mut() };
                let yes = Box::into_raw(Box::new(yes)).cast();
                let one = WEBAUTHN_EXTENSION { pwszExtensionIdentifier: w!("hmac-secret"), cbExtension: 4, pvExtension: yes };
                WEBAUTHN_EXTENSIONS { cExtensions: 2, pExtensions: Box::leak(Box::new([other, one])).as_mut_ptr() }
            });
            Made {
                up_to_6: WEBAUTHN_CREDENTIAL_ATTESTATION {
                    dwVersion: if options.dwVersion >= 8 { MADE_WITH_KEY } else { WEBAUTHN_CREDENTIAL_ATTESTATION_VERSION_5 },
                    cbAuthenticatorData: auth_len,
                    pbAuthenticatorData: auth,
                    cbCredentialId: id_len,
                    pbCredentialId: id,
                    Extensions: said,
                    dwUsedTransport: play.transport,
                    bPrfEnabled: play.prf_enabled.into(),
                    ..Default::default()
                },
                hmac_secret: secret,
                third_party_payment: 0,
            }
        });
        *answer = Box::into_raw(Box::new(made)).cast();
        PLAY.with_borrow(|play| play.result)
    }
}

unsafe extern "system" fn free_attestation(made: *const WEBAUTHN_CREDENTIAL_ATTESTATION) {
    unsafe { was_wiped((*made.cast::<Made>()).hmac_secret) }
}

/// Whether the key is gone from an answer that's let go.
unsafe fn was_wiped(secret: *const WEBAUTHN_HMAC_SECRET_SALT) {
    let wiped = unsafe { secret.as_ref().is_none_or(|s| bytes(s.pbFirst, s.cbFirst).iter().all(|b| *b == 0)) };
    PLAY.with_borrow_mut(|play| play.wiped = wiped);
}

unsafe extern "system" fn cancellation_id(id: *mut GUID) -> HRESULT {
    unsafe { *id = GUID::from_u128(u128::from_be_bytes(random().unwrap())) };
    0
}

unsafe extern "system" fn cancel(id: *const GUID) -> HRESULT {
    STOPPED.lock().unwrap().push(number(unsafe { &*id }));
    0
}

const LIBRARY: Library = Library { version: 9, get_assertion, free_assertion, make_credential, free_attestation, cancellation_id, cancel };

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

fn create(library: &Library) -> Created {
    Asking { rp_id: SITE, window: 0, cancel: &CancelFlag::new() }.create_with(library, "My key", &[0xAB; 32]).unwrap()
}

/// Windows Hello says that a new passkey gives no key, unless it's asked for the key at once.
#[test]
fn saving_asks_for_a_passkey_thats_kept_and_for_its_key() {
    play(Play { prf_enabled: true, ..answers(Some(vec![5; 32]), 0x45) });
    let made = create(&LIBRARY);
    assert_eq!((&made.credential_id[..], made.via, made.prf), (&[4, 5, 6][..], Via::ThisComputer, true));
    assert_eq!(made.key.as_deref(), Some(&[5; 32]));
    let input = "ab".repeat(32);
    PLAY.with_borrow(|play| {
        let options = format!("kinds=[-7, -257] v8 kept=1 verify=1 prf=1 hmac-secret=1 input={input}");
        assert_eq!(play.asked, format!("site=filekey.app/FileKey user=My key/My key id=16 {options} {{\"type\":\"webauthn.create\""));
        assert!(play.wiped, "Windows' copy of the key");
    });
    // A key that came without verification is another one. The sign-in afterwards gives the right one.
    play(Play { prf_enabled: true, ..answers(Some(vec![5; 32]), 0x41) });
    let made = create(&LIBRARY);
    assert!(made.prf && made.key.is_none());
    PLAY.with_borrow(|play| assert!(play.wiped));
}

/// Some only say that they can give one.
#[test]
fn a_passkey_that_gives_its_key_later_says_so() {
    play(Play { transport: WEBAUTHN_CTAP_TRANSPORT_USB, prf_enabled: true, ..Play::default() });
    let made = create(&LIBRARY);
    assert_eq!((made.via, made.prf, made.key.is_none()), (Via::SecurityKey, true, true));
    play(Play { transport: WEBAUTHN_CTAP_TRANSPORT_HYBRID, ..Play::default() });
    let made = create(&LIBRARY);
    assert_eq!((made.via, made.prf, made.key.is_none()), (Via::Phone, false, true));
}

/// Windows says for a security key that it can't give one, unless it was touched a second time.
#[test]
fn a_security_key_may_say_itself_that_it_gives_keys() {
    for version in [7, 9] {
        for (hmac_secret, prf) in [(Some(1), true), (Some(0), false), (None, false)] {
            play(Play { transport: WEBAUTHN_CTAP_TRANSPORT_USB, hmac_secret, ..Play::default() });
            assert_eq!(create(&Library { version, ..LIBRARY }).prf, prf, "{version} {hmac_secret:?}");
        }
    }
}

#[test]
fn an_older_library_isnt_asked_for_what_it_doesnt_know() {
    for (version, asked) in [(7, " v6 kept=1 verify=1 prf=1 "), (6, " v6 kept=1 verify=1 prf=1 "), (5, " v5 kept=1 verify=1 prf=0 ")] {
        play(Play { prf_enabled: true, ..Play::default() });
        let made = create(&Library { version, ..LIBRARY });
        assert!(made.prf && made.key.is_none());
        PLAY.with_borrow(|play| assert!(play.asked.contains(asked) && play.asked.contains(" input=none "), "{}", play.asked));
    }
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
    for (kind, window) in [("a hidden", open_window(false)), ("a shown", open_window(true))] {
        for saves in [false, true] {
            let cancel = CancelFlag::new();
            let stop = cancel.clone();
            let stopper = thread::spawn(move || {
                thread::sleep(Duration::from_secs(4));
                stop.cancel();
            });
            let asking = Asking { rp_id: SITE, window, cancel: &cancel };
            let started = Instant::now();
            let ended = if saves { asking.create("FileKey test", &[1; 32]).map(drop) } else { asking.sign_in(&[1; 32], &[]).map(drop) };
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
