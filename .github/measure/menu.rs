//! What FileKey's part of Explorer's menu takes. `menu LIBRARY` loads it as the older menu does, and `menu --package` has Windows run it
//! where Windows 11's own menu has it, in a process of its own, once FileKey's package is installed.

#[cfg(not(windows))]
fn main() {}

#[cfg(windows)]
fn main() {
    menu::main();
}

#[cfg(windows)]
#[allow(non_snake_case)]
mod menu {
    use std::ffi::c_void;
    use std::path::{Path, PathBuf};
    use std::time::{Duration, Instant};
    use std::{env, fs, thread};
    use windows::Win32::Foundation::HMODULE;
    use windows::Win32::System::Com::{
        CLSCTX_ALL, COINIT_APARTMENTTHREADED, CoCreateInstance, CoFreeUnusedLibraries, CoInitializeEx, CoTaskMemFree, IClassFactory,
    };
    use windows::Win32::System::LibraryLoader::{GetProcAddress, LoadLibraryW};
    use windows::Win32::UI::Shell::Common::ITEMIDLIST;
    use windows::Win32::UI::Shell::{IExplorerCommand, IShellItemArray, SHCreateShellItemArrayFromIDLists, SHParseDisplayName};
    use windows::core::{GUID, HRESULT, HSTRING, Interface, s};

    const ITEM: GUID = GUID::from_u128(0x19e61a0d_f9c5_403e_879a_578d1f3b4f21);

    type GetClassObject = unsafe extern "system" fn(*const GUID, *const GUID, *mut *mut c_void) -> HRESULT;

    #[repr(C)]
    #[derive(Default)]
    struct Counters {
        cb: u32,
        faults: u32,
        rest: [usize; 8],
        private: usize,
    }

    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn GetCurrentProcess() -> *mut c_void;
        fn GetProcessHandleCount(process: *mut c_void, count: *mut u32) -> i32;
        fn K32GetProcessMemoryInfo(process: *mut c_void, counters: *mut Counters, size: u32) -> i32;
    }

    fn taken() -> String {
        let (mut counters, mut handles) = (Counters::default(), 0);
        // SAFETY: they fill in what they're given, which is as long as it's said to be.
        unsafe {
            K32GetProcessMemoryInfo(GetCurrentProcess(), &mut counters, size_of::<Counters>() as u32);
            GetProcessHandleCount(GetCurrentProcess(), &mut handles);
        }
        format!("{:.1} MB, {handles} handles", counters.private as f64 / 1048576.0)
    }

    enum From {
        Library(HMODULE),
        Package,
    }

    impl From {
        fn item(&self) -> IExplorerCommand {
            // SAFETY: That's what the library calls it, and what it is.
            unsafe {
                match self {
                    Self::Library(library) => {
                        let get: GetClassObject = std::mem::transmute(GetProcAddress(*library, s!("DllGetClassObject")).unwrap());
                        let mut factory = std::ptr::null_mut();
                        get(&ITEM, &IClassFactory::IID, &mut factory).unwrap();
                        IClassFactory::from_raw(factory).CreateInstance(None).unwrap()
                    }
                    Self::Package => CoCreateInstance(&ITEM, None, CLSCTX_ALL).unwrap(),
                }
            }
        }

        /// What Explorer does each time the menu opens.
        fn open(&self, selection: &IShellItemArray) -> String {
            // SAFETY: The selection is there throughout.
            unsafe {
                let item = self.item();
                let title = item.GetTitle(selection).unwrap();
                let icon = item.GetIcon(selection).unwrap();
                item.GetState(selection, false).unwrap();
                item.GetFlags().unwrap();
                let text = title.to_string().unwrap();
                for text in [title, icon] {
                    CoTaskMemFree(Some(text.0.cast()));
                }
                text
            }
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

    fn files(at: &Path, count: usize, ending: &str) -> Vec<PathBuf> {
        fs::create_dir_all(at).unwrap();
        let paths: Vec<_> = (0..count).map(|n| at.join(format!("A file with a usual name {n:06}.{ending}"))).collect();
        paths.iter().for_each(|path| fs::write(path, "x").unwrap());
        paths
    }

    pub fn main() {
        let which = env::args_os().nth(1).expect("the library, or --package");
        // SAFETY: It's this thread's first use of COM.
        unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) }.unwrap();
        let started = Instant::now();
        let from = if which == "--package" {
            From::Package
        } else {
            // SAFETY: It's FileKey's own library.
            From::Library(unsafe { LoadLibraryW(&HSTRING::from(which.as_os_str())) }.unwrap())
        };
        let first = from.item();
        println!("ready after {:.1?}, this process has {}", started.elapsed(), taken());
        let folder = env::temp_dir().join("filekey menu");
        let _ = fs::remove_dir_all(&folder);
        for count in [1, 100, 1_000, 5_000] {
            for ending in ["txt", "txt.filekey"] {
                let paths = files(&folder.join(format!("{count} {ending}")), count, ending);
                let started = Instant::now();
                let selection = select(&paths);
                let selecting = started.elapsed();
                let started = Instant::now();
                let title = from.open(&selection);
                let once = started.elapsed();
                let started = Instant::now();
                (0..5).for_each(|_| drop(from.open(&selection)));
                println!(
                    "{count:>5} .{ending:<12} the menu took {once:>10.1?}, and {:>10.1?} when opened again. {title:?} (Windows' own list: {selecting:.0?})",
                    started.elapsed() / 5
                );
            }
        }
        let one = select(&files(&folder.join("one"), 1, "txt.filekey"));
        for _ in 0..4 {
            let started = Instant::now();
            (0..1_000).for_each(|_| drop(from.open(&one)));
            println!("1,000 more menus: {:.1?} each, this process has {}", started.elapsed() / 1_000, taken());
        }
        drop(first);
        // SAFETY: Nothing of it is in use here any more.
        unsafe { CoFreeUnusedLibraries() };
        println!("let go of");
        // So that whoever started this can look at what else there is.
        thread::sleep(Duration::from_secs(env::args().nth(2).map_or(0, |seconds| seconds.parse().unwrap())));
        let _ = fs::remove_dir_all(&folder);
    }
}
