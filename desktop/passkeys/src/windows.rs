//! Windows' own passkey window (webauthn.dll), asked the way Chrome and Firefox ask. The person is always verified, and the PRF
//! input goes in as it is, since Windows does the hashing that WebAuthn wants. Windows Hello, phones, security keys and apps that
//! keep passkeys all answer there.
//!
//! The library is loaded when it's needed, so a Windows that's too old for it gets words instead of an app that won't start.

use crate::{Answer, Created, Key, Via, random};
use filekey_core::files::CancelFlag;
use filekey_core::{Error, Result};
use std::ffi::c_void;
use std::ptr::{null, null_mut};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;
use std::{slice, thread};
use windows_sys::Win32::Foundation::{ERROR_CANCELLED, ERROR_TIMEOUT, HWND, NTE_NOT_FOUND, NTE_USER_CANCELLED};
use windows_sys::Win32::Networking::WindowsWebServices::*;
use windows_sys::Win32::System::LibraryLoader::{GetProcAddress, LOAD_LIBRARY_SEARCH_SYSTEM32, LoadLibraryExW};
use windows_sys::core::{BOOL, GUID, HRESULT, PCWSTR, w};
use zeroize::Zeroize;

/// The first version that takes PRF inputs when signing in: Windows 11, version 22H2.
const FIRST_WITH_PRF: u32 = WEBAUTHN_API_VERSION_4;
/// The first that can ask for a passkey with PRF, and says whether it got one.
const FIRST_WITH_ENABLE_PRF: u32 = WEBAUTHN_API_VERSION_6;
/// The first that takes a PRF input when saving a passkey. windows-sys doesn't know it yet.
const FIRST_WITH_PRF_AT_ONCE: u32 = 8;
/// The first form of a saved passkey that has its key.
const MADE_WITH_KEY: u32 = 7;
/// How long Windows is told to wait, which its window needn't keep to. Where FileKey has a time limit of its own, that comes long before.
const TIMEOUT_MS: u32 = 600_000;

type GetVersion = unsafe extern "system" fn() -> u32;
type GetAssertion = unsafe extern "system" fn(
    HWND,
    PCWSTR,
    *const WEBAUTHN_CLIENT_DATA,
    *const WEBAUTHN_AUTHENTICATOR_GET_ASSERTION_OPTIONS,
    *mut *mut WEBAUTHN_ASSERTION,
) -> HRESULT;
type FreeAssertion = unsafe extern "system" fn(*const WEBAUTHN_ASSERTION);
type MakeCredential = unsafe extern "system" fn(
    HWND,
    *const WEBAUTHN_RP_ENTITY_INFORMATION,
    *const WEBAUTHN_USER_ENTITY_INFORMATION,
    *const WEBAUTHN_COSE_CREDENTIAL_PARAMETERS,
    *const WEBAUTHN_CLIENT_DATA,
    *const WEBAUTHN_AUTHENTICATOR_MAKE_CREDENTIAL_OPTIONS,
    *mut *mut WEBAUTHN_CREDENTIAL_ATTESTATION,
) -> HRESULT;
type FreeAttestation = unsafe extern "system" fn(*const WEBAUTHN_CREDENTIAL_ATTESTATION);
type GetCancellationId = unsafe extern "system" fn(*mut GUID) -> HRESULT;
type Cancel = unsafe extern "system" fn(*const GUID) -> HRESULT;

/// What's asked for when saving a passkey, with what version 8 added to it.
#[repr(C)]
struct MakeOptions {
    up_to_7: WEBAUTHN_AUTHENTICATOR_MAKE_CREDENTIAL_OPTIONS,
    prf_input: *mut WEBAUTHN_HMAC_SECRET_SALT,
    hint_count: u32,
    hints: *mut PCWSTR,
    third_party_payment: BOOL,
}

/// A passkey that was saved, with what version 7 added to it.
#[repr(C)]
struct Made {
    up_to_6: WEBAUTHN_CREDENTIAL_ATTESTATION,
    hmac_secret: *mut WEBAUTHN_HMAC_SECRET_SALT,
    third_party_payment: BOOL,
}

/// The library's functions that FileKey calls. The tests have others.
struct Library {
    version: u32,
    get_assertion: GetAssertion,
    free_assertion: FreeAssertion,
    make_credential: MakeCredential,
    free_attestation: FreeAttestation,
    cancellation_id: GetCancellationId,
    cancel: Cancel,
}

impl Library {
    /// Windows' own. `None` on one with no passkeys at all. It stays loaded.
    fn windows() -> Option<&'static Self> {
        static LIBRARY: OnceLock<Option<Library>> = OnceLock::new();
        LIBRARY.get_or_init(Self::load).as_ref()
    }

    fn load() -> Option<Self> {
        // SAFETY: the name is a C string, and it's looked for only in Windows' own folder.
        let library = unsafe { LoadLibraryExW(w!("webauthn.dll"), null_mut(), LOAD_LIBRARY_SEARCH_SYSTEM32) };
        if library.is_null() {
            return None;
        }
        macro_rules! find {
            ($name:literal as $function:ty) => {{
                // SAFETY: the name is a C string.
                let found = unsafe { GetProcAddress(library, concat!($name, "\0").as_ptr()) }?;
                // SAFETY: this is the type that Windows' headers give it.
                unsafe { std::mem::transmute::<unsafe extern "system" fn() -> isize, $function>(found) }
            }};
        }
        let version = find!("WebAuthNGetApiVersionNumber" as GetVersion);
        Some(Self {
            // SAFETY: it takes nothing.
            version: unsafe { version() },
            get_assertion: find!("WebAuthNAuthenticatorGetAssertion" as GetAssertion),
            free_assertion: find!("WebAuthNFreeAssertion" as FreeAssertion),
            make_credential: find!("WebAuthNAuthenticatorMakeCredential" as MakeCredential),
            free_attestation: find!("WebAuthNFreeCredentialAttestation" as FreeAttestation),
            cancellation_id: find!("WebAuthNGetCancellationId" as GetCancellationId),
            cancel: find!("WebAuthNCancelCurrentOperation" as Cancel),
        })
    }

    /// Make a request that `cancel` can stop: it's told Windows by the ID that the request has.
    fn stoppable(&self, cancel: &CancelFlag, request: impl FnOnce(*mut GUID) -> HRESULT) -> HRESULT {
        let mut id = GUID::from_u128(0);
        // SAFETY: it writes the ID.
        let has_id = unsafe { (self.cancellation_id)(&mut id) } >= 0;
        let id_for_windows = if has_id { &raw mut id } else { null_mut() };
        let ended = AtomicBool::new(false);
        thread::scope(|threads| {
            let stopper = threads.spawn(|| {
                let mut pause = Duration::from_millis(50);
                while !ended.load(Ordering::Acquire) {
                    if has_id && cancel.is_cancelled() {
                        // SAFETY: it only reads the ID. One that comes before Windows' window does nothing, so it's sent again
                        // until the request ends. That gets rarer: the first pages for a new passkey take no notice of it, and
                        // can stay open for hours.
                        unsafe { (self.cancel)(&id) };
                        pause = (pause * 11 / 10).min(Duration::from_secs(1));
                    }
                    thread::park_timeout(pause);
                }
            });
            let result = request(id_for_windows);
            ended.store(true, Ordering::Release);
            stopper.thread().unpark();
            result
        })
    }
}

fn too_old() -> Error {
    let message = "This version of Windows can't use passkeys with FileKey. It needs Windows 11, version 22H2 or later";
    Error::new("windows_too_old", message)
}

/// Why Windows' window ended without a passkey.
fn refused(code: HRESULT, cancel: &CancelFlag) -> Error {
    const CANCELLED: HRESULT = hresult(ERROR_CANCELLED);
    const TIMEOUT: HRESULT = hresult(ERROR_TIMEOUT);
    match code {
        _ if cancel.is_cancelled() => Error::new("cancelled", "Cancelled"),
        NTE_USER_CANCELLED | CANCELLED => Error::new("declined", "Cancelled"),
        NTE_NOT_FOUND => Error::new("no_passkey", "There's no FileKey passkey there"),
        TIMEOUT => Error::new("passkey_timeout", "The passkey wasn't used in time"),
        _ => Error::new("passkey_failed", format!("Windows' passkey window couldn't finish (error 0x{code:08X}). Try again")),
    }
}

/// A Win32 error as an HRESULT.
const fn hresult(error: u32) -> HRESULT {
    (error | 0x8007_0000) as HRESULT
}

/// One time that the person is asked for a passkey.
pub struct Asking<'a> {
    pub rp_id: &'a str,
    /// FileKey's window (an `HWND`), which Windows' goes over. Windows turns the request down without one, but a hidden one will do.
    pub window: isize,
    pub cancel: &'a CancelFlag,
}

impl Asking<'_> {
    /// Save a new passkey called `name`. A new enough Windows gives its key at once, where the passkey can do that. Else a sign-in does.
    pub fn create(&self, name: &str, prf_input: &[u8; 32]) -> Result<Created> {
        self.create_with(Library::windows().ok_or_else(too_old)?, name, prf_input)
    }

    /// Sign in with one of the passkeys `allow`, or with any of the site's when that's empty. The person picks it in Windows'
    /// window.
    pub fn sign_in(&self, prf_input: &[u8; 32], allow: &[&[u8]]) -> Result<Answer> {
        self.sign_in_with(Library::windows().ok_or_else(too_old)?, prf_input, allow)
    }

    fn sign_in_with(&self, library: &Library, prf_input: &[u8; 32], allow: &[&[u8]]) -> Result<Answer> {
        if library.version < FIRST_WITH_PRF {
            return Err(too_old());
        }
        let mut json = self.client_data("webauthn.get")?;
        let client = client_data(&mut json);
        let mut input = *prf_input;
        let mut salt = WEBAUTHN_HMAC_SECRET_SALT { cbFirst: 32, pbFirst: input.as_mut_ptr(), cbSecond: 0, pbSecond: null_mut() };
        let mut salts = WEBAUTHN_HMAC_SECRET_SALT_VALUES {
            pGlobalHmacSalt: &mut salt,
            cCredWithHmacSecretSaltList: 0,
            pCredWithHmacSecretSaltList: null_mut(),
        };
        let mut ids: Vec<Vec<u8>> = allow.iter().map(|id| id.to_vec()).collect();
        let mut listed: Vec<_> = ids
            .iter_mut()
            .map(|id| WEBAUTHN_CREDENTIAL_EX {
                dwVersion: WEBAUTHN_CREDENTIAL_EX_CURRENT_VERSION,
                cbId: id.len() as u32,
                pbId: id.as_mut_ptr(),
                pwszCredentialType: w!("public-key"),
                dwTransports: 0, // wherever it is
            })
            .collect();
        let mut listed: Vec<_> = listed.iter_mut().map(|passkey| &raw mut *passkey).collect();
        let mut list = WEBAUTHN_CREDENTIAL_LIST { cCredentials: listed.len() as u32, ppCredentials: listed.as_mut_ptr() };
        let mut options = WEBAUTHN_AUTHENTICATOR_GET_ASSERTION_OPTIONS {
            dwVersion: WEBAUTHN_AUTHENTICATOR_GET_ASSERTION_OPTIONS_VERSION_6,
            dwTimeoutMilliseconds: TIMEOUT_MS,
            dwUserVerificationRequirement: WEBAUTHN_USER_VERIFICATION_REQUIREMENT_REQUIRED,
            pAllowCredentialList: if allow.is_empty() { null_mut() } else { &mut list },
            pHmacSecretSaltValues: &mut salts,
            ..Default::default()
        };
        let rp_id = wide(self.rp_id);
        let mut found = null_mut();
        let result = library.stoppable(self.cancel, |id| {
            options.pCancellationId = id;
            // SAFETY: everything it's given is there until it's done, and has the form that its version says.
            unsafe { (library.get_assertion)(self.window as HWND, rp_id.as_ptr(), &client, &options, &mut found) }
        });
        if result < 0 || found.is_null() {
            return Err(refused(result, self.cancel));
        }
        // SAFETY: Windows gave the answer, and it's let go only after it's read.
        let answer = unsafe { read_assertion(found) };
        // SAFETY: it's Windows' own, and nothing points into it any more.
        unsafe { (library.free_assertion)(found) };
        let answer = answer?;
        if self.cancel.is_cancelled() { Err(refused(0, self.cancel)) } else { Ok(answer) }
    }

    fn create_with(&self, library: &Library, name: &str, prf_input: &[u8; 32]) -> Result<Created> {
        if library.version < FIRST_WITH_PRF {
            return Err(too_old());
        }
        let mut json = self.client_data("webauthn.create")?;
        let client = client_data(&mut json);
        let (rp_id, rp_name, name) = (wide(self.rp_id), wide("FileKey"), wide(name));
        let rp = WEBAUTHN_RP_ENTITY_INFORMATION {
            dwVersion: WEBAUTHN_RP_ENTITY_INFORMATION_CURRENT_VERSION,
            pwszId: rp_id.as_ptr(),
            pwszName: rp_name.as_ptr(),
            pwszIcon: null(),
        };
        // A random user ID, so it never replaces another passkey.
        let mut user_id = random::<16>()?;
        let user = WEBAUTHN_USER_ENTITY_INFORMATION {
            dwVersion: WEBAUTHN_USER_ENTITY_INFORMATION_CURRENT_VERSION,
            cbId: user_id.len() as u32,
            pbId: user_id.as_mut_ptr(),
            pwszName: name.as_ptr(),
            pwszIcon: null(),
            pwszDisplayName: name.as_ptr(),
        };
        // ES256 and RS256, as filekey.app asks for.
        let mut kinds = [-7, -257].map(|algorithm| WEBAUTHN_COSE_CREDENTIAL_PARAMETER {
            dwVersion: WEBAUTHN_COSE_CREDENTIAL_PARAMETER_CURRENT_VERSION,
            pwszCredentialType: w!("public-key"),
            lAlg: algorithm,
        });
        let kinds =
            WEBAUTHN_COSE_CREDENTIAL_PARAMETERS { cCredentialParameters: kinds.len() as u32, pCredentialParameters: kinds.as_mut_ptr() };
        let mut yes: i32 = 1;
        let mut hmac_secret = WEBAUTHN_EXTENSION {
            pwszExtensionIdentifier: WEBAUTHN_EXTENSIONS_IDENTIFIER_HMAC_SECRET,
            cbExtension: size_of::<i32>() as u32,
            pvExtension: (&raw mut yes).cast::<c_void>(),
        };
        let mut input = *prf_input;
        let mut salt = WEBAUTHN_HMAC_SECRET_SALT { cbFirst: 32, pbFirst: input.as_mut_ptr(), cbSecond: 0, pbSecond: null_mut() };
        // Without an input for it, Windows Hello says that its new passkey can't do PRF, whatever else it's asked, although it can. (Seen
        // on Windows 11 25H2 and 26H2, with version 9 of the library.)
        let version = match library.version {
            FIRST_WITH_PRF_AT_ONCE.. => FIRST_WITH_PRF_AT_ONCE,
            FIRST_WITH_ENABLE_PRF.. => WEBAUTHN_AUTHENTICATOR_MAKE_CREDENTIAL_OPTIONS_VERSION_6,
            _ => WEBAUTHN_AUTHENTICATOR_MAKE_CREDENTIAL_OPTIONS_VERSION_5,
        };
        let mut options = MakeOptions {
            up_to_7: WEBAUTHN_AUTHENTICATOR_MAKE_CREDENTIAL_OPTIONS {
                dwVersion: version,
                dwTimeoutMilliseconds: TIMEOUT_MS,
                Extensions: WEBAUTHN_EXTENSIONS { cExtensions: 1, pExtensions: &mut hmac_secret },
                bRequireResidentKey: 1,
                dwUserVerificationRequirement: WEBAUTHN_USER_VERIFICATION_REQUIREMENT_REQUIRED,
                dwAttestationConveyancePreference: WEBAUTHN_ATTESTATION_CONVEYANCE_PREFERENCE_NONE,
                bEnablePrf: (library.version >= FIRST_WITH_ENABLE_PRF).into(),
                ..Default::default()
            },
            prf_input: &mut salt,
            hint_count: 0,
            hints: null_mut(),
            third_party_payment: 0,
        };
        let mut made = null_mut();
        let result = library.stoppable(self.cancel, |id| {
            options.up_to_7.pCancellationId = id;
            // SAFETY: everything it's given is there until it's done, and has the form that its version says.
            unsafe { (library.make_credential)(self.window as HWND, &rp, &user, &kinds, &client, (&raw const options).cast(), &mut made) }
        });
        if result < 0 || made.is_null() {
            return Err(refused(result, self.cancel));
        }
        // SAFETY: Windows gave the answer, and it's let go only after it's read.
        let created = unsafe { read_made(made) };
        // SAFETY: it's Windows' own, and nothing points into it any more.
        unsafe { (library.free_attestation)(made) };
        Ok(created)
    }

    /// The client data that WebAuthn signs. Nobody checks it, as on filekey.app: there's no server.
    fn client_data(&self, kind: &str) -> Result<Vec<u8>> {
        let challenge = base64_url(&random::<32>()?);
        let site = self.rp_id;
        Ok(format!(r#"{{"type":"{kind}","challenge":"{challenge}","origin":"https://{site}","crossOrigin":false}}"#).into_bytes())
    }
}

fn client_data(json: &mut [u8]) -> WEBAUTHN_CLIENT_DATA {
    WEBAUTHN_CLIENT_DATA {
        dwVersion: WEBAUTHN_CLIENT_DATA_CURRENT_VERSION,
        cbClientDataJSON: json.len() as u32,
        pbClientDataJSON: json.as_mut_ptr(),
        pwszHashAlgId: w!("SHA-256"),
    }
}

/// Read only what the answer's version has, and wipe Windows' copy of the key. An older version's is shorter, so nothing here refers to
/// the whole of it.
///
/// # Safety
/// It's an answer that Windows gave and hasn't let go of.
unsafe fn read_assertion(answer: *const WEBAUTHN_ASSERTION) -> Result<Answer> {
    // SAFETY: every version has these, and Windows gives each part's length with it.
    let (version, auth, id) = unsafe {
        let (auth, id) = ((*answer).pbAuthenticatorData, (*answer).Credential.pbId);
        ((*answer).dwVersion, bytes(auth, (*answer).cbAuthenticatorData), bytes(id, (*answer).Credential.cbId))
    };
    // SAFETY: this version has it, and nobody else reads it.
    let key = if version >= WEBAUTHN_ASSERTION_VERSION_3 { unsafe { take_key((*answer).pHmacSecret) } } else { None };
    if !is_verified(auth) {
        return Err(Error::new("not_verified", "The passkey didn't check that it's you"));
    }
    let key = key.ok_or_else(|| Error::new("no_prf", "This passkey doesn't work with FileKey. Try one saved with Windows Hello"))?;
    // SAFETY: this version has it.
    let via = if version >= WEBAUTHN_ASSERTION_VERSION_4 { via(unsafe { (*answer).dwUsedTransport }) } else { Via::ThisComputer };
    Ok(Answer { credential_id: id.to_vec(), key, name: None, via })
}

/// The same for a passkey that was saved.
///
/// # Safety
/// It's an answer that Windows gave and hasn't let go of.
unsafe fn read_made(made: *const WEBAUTHN_CREDENTIAL_ATTESTATION) -> Created {
    // SAFETY: every version has these, and Windows gives each part's length with it.
    let (version, auth, id) = unsafe {
        let (auth, id) = ((*made).pbAuthenticatorData, (*made).pbCredentialId);
        ((*made).dwVersion, bytes(auth, (*made).cbAuthenticatorData), bytes(id, (*made).cbCredentialId))
    };
    // SAFETY: this version has it, and nobody else reads it.
    let key = if version >= MADE_WITH_KEY { unsafe { take_key((*made.cast::<Made>()).hmac_secret) } } else { None };
    // SAFETY: this version has it.
    let via =
        if version >= WEBAUTHN_CREDENTIAL_ATTESTATION_VERSION_3 { via(unsafe { (*made).dwUsedTransport }) } else { Via::ThisComputer };
    // SAFETY: this version has them, and the list is as long as it says.
    let says_so = version >= WEBAUTHN_CREDENTIAL_ATTESTATION_VERSION_2 && unsafe { has_hmac_secret((*made).Extensions) };
    // An older Windows doesn't say. The sign-in afterwards does. A newer one says no for a security key that didn't give one right away,
    // and only the key itself says yes. (Seen with versions 7 and 9 of the library.)
    // SAFETY: this version has it.
    let prf = key.is_some() || says_so || version < WEBAUTHN_CREDENTIAL_ATTESTATION_VERSION_5 || unsafe { (*made).bPrfEnabled } != 0;
    Created { credential_id: id.to_vec(), via, prf, key: key.filter(|_| is_verified(auth)) }
}

/// Whether a new passkey says that it can do PRF, which security keys and phones call hmac-secret.
///
/// # Safety
/// It's an answer's own list, or an empty one.
unsafe fn has_hmac_secret(said: WEBAUTHN_EXTENSIONS) -> bool {
    let wanted = wide("hmac-secret");
    let count = if said.pExtensions.is_null() { 0 } else { said.cExtensions as usize };
    (0..count).any(|n| {
        // SAFETY: the list is that long.
        let one = unsafe { &*said.pExtensions.add(n) };
        let name = one.pwszExtensionIdentifier;
        // SAFETY: a name ends with a zero, and nothing is read after the first letter that's another one.
        let is_it = !name.is_null() && wanted.iter().enumerate().all(|(at, letter)| unsafe { *name.add(at) } == *letter);
        // SAFETY: it's a BOOL.
        is_it && one.cbExtension == 4 && !one.pvExtension.is_null() && unsafe { one.pvExtension.cast::<BOOL>().read_unaligned() } != 0
    })
}

/// The key in an answer, whose own copy is wiped.
///
/// # Safety
/// `secret` is null, or an answer's own, which nobody else reads.
unsafe fn take_key(secret: *mut WEBAUTHN_HMAC_SECRET_SALT) -> Option<Key> {
    // SAFETY: it's there, and the same in every version.
    let secret = unsafe { secret.as_ref() }.filter(|secret| secret.cbFirst == 32 && !secret.pbFirst.is_null())?;
    // SAFETY: it's 32 bytes long, and nobody else reads it.
    let theirs = unsafe { slice::from_raw_parts_mut(secret.pbFirst, 32) };
    let mut ours = Key::default();
    ours.copy_from_slice(theirs);
    theirs.zeroize();
    Some(ours)
}

/// After the site's hash come the flags: the person was there, and was verified. Without that the key is another one.
fn is_verified(auth: &[u8]) -> bool {
    auth.get(32).is_some_and(|flags| flags & 0x05 == 0x05)
}

/// # Safety
/// `at` is null, or points to `len` bytes that stay as they are for as long as they're used.
unsafe fn bytes<'a>(at: *const u8, len: u32) -> &'a [u8] {
    // SAFETY: the caller sees to it.
    if at.is_null() { &[] } else { unsafe { slice::from_raw_parts(at, len as usize) } }
}

fn via(transport: u32) -> Via {
    const KEYS: u32 = WEBAUTHN_CTAP_TRANSPORT_USB | WEBAUTHN_CTAP_TRANSPORT_NFC | WEBAUTHN_CTAP_TRANSPORT_BLE;
    if transport & WEBAUTHN_CTAP_TRANSPORT_HYBRID != 0 {
        Via::Phone
    } else if transport & KEYS != 0 {
        Via::SecurityKey
    } else {
        Via::ThisComputer
    }
}

fn wide(text: &str) -> Vec<u16> {
    text.encode_utf16().chain([0]).collect()
}

fn base64_url(bytes: &[u8]) -> String {
    const LETTERS: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::new();
    for part in bytes.chunks(3) {
        let n = (0..3).fold(0, |n, i| n << 8 | usize::from(part.get(i).copied().unwrap_or(0)));
        out.extend((0..=part.len()).map(|i| char::from(LETTERS[n >> (18 - 6 * i) & 63])));
    }
    out
}

#[cfg(test)]
mod tests;
