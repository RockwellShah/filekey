//! FileKey's items in Explorer's menu, used as Explorer uses them: from the library, by their classes, with a selection. What they
//! start is a stand-in for FileKey.exe, which is this same program.

#[cfg(not(windows))]
fn main() {}

#[cfg(windows)]
fn main() {
    menu::main();
}

#[cfg(windows)]
mod menu {
    use std::ffi::{OsStr, OsString, c_void};
    use std::io::Read;
    use std::os::windows::ffi::{OsStrExt, OsStringExt};
    use std::path::{Path, PathBuf};
    use std::time::{Duration, Instant};
    use std::{env, fs, io, process, thread};
    use windows::Win32::Foundation::{E_NOTIMPL, FreeLibrary, HMODULE, LPARAM, S_FALSE, S_OK, WPARAM};
    use windows::Win32::System::Com::{COINIT_APARTMENTTHREADED, CoInitializeEx, CoTaskMemFree, IClassFactory};
    use windows::Win32::System::LibraryLoader::{GetProcAddress, LoadLibraryW};
    use windows::Win32::UI::Shell::Common::ITEMIDLIST;
    use windows::Win32::UI::Shell::{
        ECS_ENABLED, ECS_HIDDEN, IExplorerCommand, IShellItemArray, SHCreateShellItemArrayFromIDLists, SHParseDisplayName,
    };
    use windows::Win32::UI::WindowsAndMessaging::{FindWindowW, PostMessageW, WM_CLOSE};
    use windows::core::{GUID, HRESULT, HSTRING, Interface, PWSTR, s, w};

    const ENCRYPT: GUID = GUID::from_u128(0xe7fa040e_48e8_4f06_bcd5_15fda973ba97);
    const DECRYPT: GUID = GUID::from_u128(0x42b65e5a_1e46_4e3a_983b_ff641985f2d6);

    type GetClassObject = unsafe extern "system" fn(*const GUID, *const GUID, *mut *mut c_void) -> HRESULT;
    type CanUnloadNow = unsafe extern "system" fn() -> HRESULT;

    pub fn main() {
        if env::args_os().skip(1).eq(["--stdin"]) {
            return stand_in();
        }
        // A message that nothing closes would wait forever.
        thread::spawn(|| {
            thread::sleep(Duration::from_secs(180));
            eprintln!("it's still not done");
            process::exit(1);
        });
        // SAFETY: It's this thread's first use of COM.
        unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) }.unwrap();
        let scenarios: [(&str, fn()); 5] = [
            ("one_item_shows_for_a_selection", one_item_shows_for_a_selection),
            ("filekey_gets_the_whole_selection", filekey_gets_the_whole_selection),
            ("a_large_selection_arrives_too", a_large_selection_arrives_too),
            ("a_missing_filekey_is_reported", a_missing_filekey_is_reported),
            ("explorer_can_let_go_of_it", explorer_can_let_go_of_it),
        ];
        for (name, scenario) in scenarios {
            scenario();
            println!("PASS {name}");
        }
    }

    /// Be FileKey.exe, and write down what came.
    fn stand_in() {
        let here = env::current_exe().unwrap();
        let mut given = Vec::new();
        io::stdin().read_to_end(&mut given).unwrap();
        fs::write(here.with_file_name("part"), given).unwrap();
        fs::rename(here.with_file_name("part"), here.with_file_name("given")).unwrap();
    }

    /// The library as it was just built, which is somewhere near this program.
    fn built() -> PathBuf {
        fn look(folder: &Path, found: &mut Vec<PathBuf>) {
            for item in fs::read_dir(folder).unwrap().flatten() {
                if item.file_type().unwrap().is_dir() {
                    look(&item.path(), found);
                } else if item.file_name() == "filekey_explorer.dll" {
                    found.push(item.path());
                }
            }
        }
        let here = env::current_exe().unwrap();
        let mut found = Vec::new();
        look(here.ancestors().find(|folder| folder.ends_with("debug") || folder.ends_with("release")).unwrap(), &mut found);
        found.into_iter().max_by_key(|library| library.metadata().unwrap().modified().unwrap()).unwrap()
    }

    /// The library, in a folder as FileKey is installed in, and another folder with something to select.
    struct Installed {
        library: HMODULE,
        program: tempfile::TempDir,
        files: tempfile::TempDir,
    }

    impl Installed {
        fn new() -> Self {
            let (program, files) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
            let library = program.path().join("filekey_explorer.dll");
            fs::copy(built(), &library).unwrap();
            fs::copy(env::current_exe().unwrap(), program.path().join("FileKey.exe")).unwrap();
            // SAFETY: It's FileKey's own library.
            let library = unsafe { LoadLibraryW(&HSTRING::from(library.as_path())) }.unwrap();
            Self { library, program, files }
        }

        fn command(&self, class: &GUID) -> IExplorerCommand {
            // SAFETY: That's what the library calls it, and what it is.
            unsafe {
                let get = GetProcAddress(self.library, s!("DllGetClassObject")).unwrap();
                let get: GetClassObject = std::mem::transmute(get);
                let mut factory = std::ptr::null_mut();
                get(class, &IClassFactory::IID, &mut factory).unwrap();
                IClassFactory::from_raw(factory).CreateInstance(None).unwrap()
            }
        }

        fn is_let_go(&self) -> bool {
            // SAFETY: As above.
            let answer = unsafe {
                let ask: CanUnloadNow = std::mem::transmute(GetProcAddress(self.library, s!("DllCanUnloadNow")).unwrap());
                ask()
            };
            assert!([S_OK, S_FALSE].contains(&answer));
            answer == S_OK
        }

        fn file(&self, name: impl AsRef<OsStr>) -> PathBuf {
            let path = self.files.path().join(name.as_ref());
            fs::write(&path, "").unwrap();
            path
        }

        /// What the stand-in for FileKey got: the errand's name, and the paths.
        fn given(&self) -> (String, Vec<PathBuf>) {
            let (given, ends) = (self.program.path().join("given"), Instant::now() + Duration::from_secs(20));
            while !given.exists() {
                assert!(Instant::now() < ends, "FileKey was never started");
                thread::sleep(Duration::from_millis(20));
            }
            let words: Vec<_> = fs::read(&given).unwrap().chunks(2).map(|word| u16::from_le_bytes([word[0], word[1]])).collect();
            fs::remove_file(given).unwrap();
            let mut parts: Vec<_> = words.split(|word| *word == 0).map(OsString::from_wide).collect();
            assert_eq!(parts.pop(), Some("".into()), "there's a zero after the last one");
            (parts.remove(0).into_string().unwrap(), parts.into_iter().map(PathBuf::from).collect())
        }
    }

    impl Drop for Installed {
        fn drop(&mut self) {
            // SAFETY: Nothing of it is in use any more.
            unsafe { FreeLibrary(self.library) }.unwrap();
        }
    }

    fn select(paths: &[PathBuf]) -> IShellItemArray {
        let find = |path: &PathBuf| {
            let mut found: *mut ITEMIDLIST = std::ptr::null_mut();
            // SAFETY: It writes where it's told to.
            unsafe { SHParseDisplayName(&HSTRING::from(path.as_path()), None, &mut found, 0, None) }.unwrap();
            found.cast_const()
        };
        let found: Vec<_> = paths.iter().map(find).collect();
        // SAFETY: Windows makes its own copy of the list.
        unsafe {
            let selection = SHCreateShellItemArrayFromIDLists(&found).unwrap();
            found.iter().for_each(|item| CoTaskMemFree(Some(item.cast())));
            selection
        }
    }

    fn taken(text: PWSTR) -> String {
        // SAFETY: Whoever asked for it lets go of it.
        unsafe {
            let taken = text.to_string().unwrap();
            CoTaskMemFree(Some(text.0.cast()));
            taken
        }
    }

    /// The path as Windows has it, since a temp folder can go by a short name.
    fn whole(path: &Path) -> PathBuf {
        fs::canonicalize(path).unwrap()
    }

    fn one_item_shows_for_a_selection() {
        let there = Installed::new();
        let [text, umlaut, locked, loud] = ["a.txt", "Übung 100%.txt", "a.txt.filekey", "B.FILEKEY"].map(|name| there.file(name));
        let folder = there.files.path().join("Folder");
        fs::create_dir(&folder).unwrap();
        for (selected, is_locked) in [
            (vec![text.clone()], false),
            (vec![folder.clone()], false),
            (vec![umlaut, folder, text.clone()], false),
            (vec![locked.clone()], true),
            (vec![locked.clone(), loud.clone()], true),
            (vec![locked, text, loud], false),
        ] {
            let selection = select(&selected);
            for (class, title, shows) in [(ENCRYPT, "Encrypt with FileKey", !is_locked), (DECRYPT, "Decrypt with FileKey", is_locked)] {
                let item = there.command(&class);
                // SAFETY: The selection is there throughout.
                unsafe {
                    let state = if shows { ECS_ENABLED } else { ECS_HIDDEN };
                    assert_eq!(item.GetState(&selection, false).unwrap(), state.0 as u32, "{title} for {selected:?}");
                    assert_eq!(taken(item.GetTitle(&selection).unwrap()), title);
                    assert_eq!(item.GetToolTip(&selection).unwrap_err().code(), E_NOTIMPL);
                    let icon = taken(item.GetIcon(&selection).unwrap());
                    let program = there.program.path().join("FileKey.exe");
                    assert_eq!(whole(Path::new(icon.strip_suffix(",0").unwrap())), whole(&program));
                }
            }
        }
    }

    fn filekey_gets_the_whole_selection() {
        let there = Installed::new();
        let mut odd: Vec<_> = ["Übung 100%.txt", "two  spaces & more.txt", "--quit"].map(|name| there.file(name)).into();
        // Windows' names can have half a letter in them, but not Wine's.
        let half = there.files.path().join(OsString::from_wide(&"half ".encode_utf16().chain([0xD83D]).collect::<Vec<_>>()));
        odd.extend(fs::write(&half, "").is_ok().then_some(half));
        for (class, errand, files) in [(ENCRYPT, "encrypt", odd), (DECRYPT, "decrypt", vec![there.file("a.txt.filekey")])] {
            // SAFETY: The selection is there until the call returns.
            unsafe { there.command(&class).Invoke(&select(&files), None) }.unwrap();
            let (name, paths) = there.given();
            assert_eq!(name, errand);
            assert_eq!(paths.iter().map(|path| whole(path)).collect::<Vec<_>>(), files.iter().map(|path| whole(path)).collect::<Vec<_>>());
        }
    }

    fn a_large_selection_arrives_too() {
        let there = Installed::new();
        let files: Vec<_> = (0..2_000).map(|n| there.file(format!("{n:04} {}.txt", "long ".repeat(20).trim_end()))).collect();
        let started = Instant::now();
        // SAFETY: As above.
        unsafe { there.command(&ENCRYPT).Invoke(&select(&files), None) }.unwrap();
        println!("     (2,000 files took Explorer {:?})", started.elapsed());
        let (_, paths) = there.given();
        let length: usize = paths.iter().map(|path| path.as_os_str().encode_wide().count()).sum();
        assert!(paths.len() == 2_000 && length > 200_000, "{} files, {length}", paths.len());
    }

    fn a_missing_filekey_is_reported() {
        let there = Installed::new();
        fs::remove_file(there.program.path().join("FileKey.exe")).unwrap();
        // Someone reads what it says, and closes it.
        let reader = thread::spawn(|| {
            for _ in 0..1_000 {
                // SAFETY: It closes a message, if there's one.
                unsafe {
                    if let Ok(message) = FindWindowW(w!("#32770"), w!("FileKey")) {
                        PostMessageW(Some(message), WM_CLOSE, WPARAM(0), LPARAM(0)).unwrap();
                        return true;
                    }
                }
                thread::sleep(Duration::from_millis(20));
            }
            false
        });
        // SAFETY: As above.
        assert!(unsafe { there.command(&ENCRYPT).Invoke(&select(&[there.file("a.txt")]), None) }.is_err());
        assert!(reader.join().unwrap(), "there was no message");
    }

    fn explorer_can_let_go_of_it() {
        let there = Installed::new();
        assert!(there.is_let_go());
        let item = there.command(&ENCRYPT);
        assert!(!there.is_let_go());
        drop(item);
        assert!(there.is_let_go());
    }
}
