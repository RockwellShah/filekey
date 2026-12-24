//! The shared core from a command line, for `tests/exchange.py`: the commands and the answers of the Mac app's `fkcli`
//! (`mac/Sources/CLI`), as far as that needs them. Each PRF is what a passkey would answer, in hex.

use filekey_core::files::{CancelFlag, Decrypted, Files, Job};
use filekey_core::format::{Identity, Namespace};
use filekey_core::{Error, Result, from_hex, hex, sha256};
use serde_json::json;
use std::env;
use std::ffi::OsString;
use std::path::PathBuf;
use std::process::ExitCode;

const USAGE: &str = "\
fk lock PRF PATH                     encrypts a file or a folder, and says where
fk unlock PRF FILE                   decrypts a file, and says what it was
fk recovery-of PRF                   both forms of its recovery code
fk recovery-file-make PRF BACKUP OUT writes PRF's recovery file, for the backup key
fk recovery-file-read BACKUP FILE    whose recovery file it is";

fn main() -> ExitCode {
    let arguments: Vec<OsString> = env::args_os().skip(1).collect();
    match run(&arguments) {
        Some(Ok(answer)) => {
            println!("{answer}");
            ExitCode::SUCCESS
        }
        Some(Err(e)) => {
            eprintln!("error {}: {}", e.code, e.message);
            ExitCode::FAILURE
        }
        None => {
            eprintln!("{USAGE}");
            ExitCode::from(2)
        }
    }
}

fn run(arguments: &[OsString]) -> Option<Result<String>> {
    let namespaces = [Namespace::filekey_app()];
    let [command, prf, rest @ ..] = arguments else { return None };
    let identity = |prf: &OsString| {
        let prf: [u8; 32] = from_hex(prf.to_str()?)?.try_into().ok()?;
        Identity::from_prf(&prf, &namespaces[0]).ok()
    };
    let who = identity(prf)?;
    let files = Files::new(None);
    let cancel = CancelFlag::new();
    let job = &mut Job { cancel: &cancel, progress: &mut |_| {} };
    let answer = match (command.to_str()?, rest) {
        ("lock", [path]) => files.lock(&PathBuf::from(path), &who, job).map(|made| made.display().to_string()),
        ("unlock", [path]) => files.decrypt(&PathBuf::from(path), &namespaces, &mut |_| Ok(&who), job).map(|opened| match opened {
            Decrypted::File(file) => json!({
                "output": file.output,
                "name": file.file.metadata.filename,
                "suite": file.file.suite,
                "folder": file.is_folder,
                "zip_reason": file.zip_reason.map_or("", |reason| reason.code),
            })
            .to_string(),
            Decrypted::RecoveryFile(_) => json!({ "recovery": true }).to_string(),
        }),
        ("recovery-of", []) => {
            Ok(json!({ "bip39": *who.recovery_words(), "bech32m": *who.recovery_code(), "display": who.fingerprint().code() }).to_string())
        }
        ("recovery-file-make", [backup, out]) => {
            let backup = identity(backup)?;
            filekey_core::files::recovery_file_bytes(&who, &backup)
                .and_then(|bytes| std::fs::write(out, bytes).map_err(|e| Error::new("write_failed", e.to_string())))
                .map(|()| out.display().to_string())
        }
        ("recovery-file-read", [path]) => {
            files.decrypt(&PathBuf::from(path), &namespaces, &mut |_| Ok(&who), job).map(|opened| match opened {
                Decrypted::RecoveryFile(contents) => json!({
                    "recovery": true,
                    "display": contents.identity.fingerprint().code(),
                    "words_sha256": hex(&sha256(contents.words.as_bytes())),
                })
                .to_string(),
                Decrypted::File(_) => json!({ "recovery": false }).to_string(),
            })
        }
        _ => return None,
    };
    Some(answer)
}
