//! Asks for a filekey.app passkey in a terminal, the way FileKey's window does on Linux, and shows its passkey code. That's the
//! code filekey.app shows for the same passkey under Your FileKey.
//!
//!     cargo run -p filekey-passkeys --example ask                 sign in
//!     cargo run -p filekey-passkeys --example ask -- create       save a new passkey, then sign in with it
//!     ... phone | key                                             only by phone, or only by security key
//!     ... --code FILE                                             write the text of the QR code to a file too

#[cfg(target_os = "linux")]
fn main() {
    terminal::main();
}

#[cfg(not(target_os = "linux"))]
fn main() {
    eprintln!("This is for Linux.");
}

#[cfg(target_os = "linux")]
mod terminal {
    use filekey_core::files::CancelFlag;
    use filekey_core::format::{Identity, Namespace, prf_input};
    use filekey_passkeys::security_key::{PinAsk, Prompter, Reply, Step, plugged_in};
    use filekey_passkeys::{Answer, Asking, Via, Window, phone};
    use qrcodegen::{QrCode, QrCodeEcc};
    use std::io::{BufRead, stdin};
    use zeroize::Zeroizing;

    struct Terminal {
        code_file: Option<String>,
    }

    impl Prompter for Terminal {
        fn show(&self, step: Step) {
            println!("security key: {step:?}");
        }

        fn ask_pin(&self, ask: PinAsk, reply: Reply<Zeroizing<String>>) {
            println!("security key's PIN ({ask:?}), then Enter:");
            answer(move |line| reply.send(Zeroizing::new(line)).is_ok());
        }

        fn pick(&self, passkeys: Vec<String>, reply: Reply<usize>) {
            for (i, name) in passkeys.iter().enumerate() {
                println!("  {}. {name}", i + 1);
            }
            println!("Which one? Its number, then Enter:");
            answer(move |line| line.parse::<usize>().is_ok_and(|n| reply.send(n.wrapping_sub(1)).is_ok()));
        }

        fn log(&self, line: &str) {
            println!("  ({line})");
        }
    }

    impl Window for Terminal {
        fn show_phone(&self, step: phone::Step) {
            let phone::Step::Scan(text) = &step else { return println!("phone: {step:?}") };
            println!("Scan this with your phone:");
            show_code(text);
            if let Some(file) = &self.code_file {
                std::fs::write(file, text).unwrap();
            }
        }

        fn using(&self, via: Via) {
            println!("using: {via:?}");
        }
    }

    /// The next line that's typed. The window mustn't wait for it.
    fn answer(give: impl FnOnce(String) -> bool + Send + 'static) {
        std::thread::spawn(move || {
            if let Some(Ok(line)) = stdin().lock().lines().next() {
                give(line.trim().to_owned());
            }
        });
    }

    fn show_code(text: &str) {
        let code = QrCode::encode_text(text, QrCodeEcc::Low).unwrap();
        for y in (-2..code.size() + 2).step_by(2) {
            let row = (-2..code.size() + 2).map(|x| match (code.get_module(x, y), code.get_module(x, y + 1)) {
                (true, true) => ' ',
                (true, false) => '▄',
                (false, true) => '▀',
                (false, false) => '█',
            });
            println!("{}", row.collect::<String>());
        }
    }

    pub fn main() {
        let args: Vec<String> = std::env::args().skip(1).collect();
        let has = |word: &str| args.iter().any(|arg| arg == word);
        let site = Namespace::filekey_app();
        let window = Terminal { code_file: args.iter().skip_while(|arg| *arg != "--code").nth(1).cloned() };
        let only = if has("phone") { Some(Via::Phone) } else { has("key").then_some(Via::SecurityKey) };
        let cancel = CancelFlag::new();
        let mut asking = Asking { rp_id: site.rp_id(), only, finder: plugged_in(), window: &window, cancel: &cancel };
        let code = |key: &[u8; 32]| Identity::from_prf(key, &site).map(|identity| identity.fingerprint().code());
        let mut allow = Vec::new();
        if has("create") {
            match asking.create("FileKey test", Some(&prf_input())) {
                Ok(made) => {
                    println!("saved by {:?}, able to give a key: {}", made.via, made.prf);
                    println!("its key came with it: {}", made.key.map_or("no".to_owned(), |key| code(&key).unwrap()));
                    asking.only = Some(made.via);
                    allow.push(made.credential_id);
                }
                Err(e) => return println!("{e}"),
            }
        }
        let allow: Vec<_> = allow.iter().map(|id| &id[..]).collect();
        let describe = |answer: &Answer| format!("{} · {}", answer.name.as_deref().unwrap_or("Passkey"), code(&answer.key).unwrap());
        match asking.sign_in(&prf_input(), &allow, None, &describe) {
            Ok(answer) => println!("signed in by {:?}, passkey code {}", answer.via, code(&answer.key).unwrap()),
            Err(e) => println!("{e}"),
        }
    }
}
