//! "Encrypt with FileKey" and "Decrypt with FileKey" in the right-click menu of Windows' File Explorer, which loads this library.
//! Choosing one starts FileKey.exe, next to this library, with everything that's selected at once.
//!
//! It runs inside of Explorer. So it does as little as it can there, and no panic ever leaves it: that would end Explorer.
#![cfg(windows)]

use std::ffi::{OsString, c_void};
use std::os::windows::ffi::OsStringExt;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use windows::Win32::Foundation::{
    CLASS_E_CLASSNOTAVAILABLE, CLASS_E_NOAGGREGATION, CloseHandle, E_NOTIMPL, E_POINTER, E_UNEXPECTED, HANDLE, HANDLE_FLAG_INHERIT,
    HMODULE, S_FALSE, S_OK, SetHandleInformation,
};
use windows::Win32::Storage::FileSystem::WriteFile;
use windows::Win32::System::Com::{CoTaskMemFree, IBindCtx, IClassFactory, IClassFactory_Impl};
use windows::Win32::System::LibraryLoader::{
    GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS, GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, GetModuleFileNameW, GetModuleHandleExW,
};
use windows::Win32::System::Pipes::CreatePipe;
use windows::Win32::System::Threading::{
    CREATE_DEFAULT_ERROR_MODE, CreateProcessW, DeleteProcThreadAttributeList, EXTENDED_STARTUPINFO_PRESENT,
    InitializeProcThreadAttributeList, LPPROC_THREAD_ATTRIBUTE_LIST, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, PROCESS_INFORMATION,
    STARTF_USESTDHANDLES, STARTUPINFOEXW, STARTUPINFOW, UpdateProcThreadAttribute,
};
use windows::Win32::UI::Shell::{
    IExecuteCommand, IExecuteCommand_Impl, IObjectWithSelection, IObjectWithSelection_Impl, ECF_DEFAULT, ECS_ENABLED, ECS_HIDDEN, IEnumExplorerCommand, IExplorerCommand, IExplorerCommand_Impl, IShellItem, IShellItemArray,
    SHStrDupW, SIGDN, SIGDN_FILESYSPATH, SIGDN_PARENTRELATIVEPARSING,
};
use windows::Win32::UI::WindowsAndMessaging::{MB_ICONERROR, MB_SETFOREGROUND, MessageBoxW};
use windows::core::{BOOL, Error, GUID, HRESULT, HSTRING, IUnknown, Interface, PCWSTR, PWSTR, Ref, Result, implement, w};

#[derive(Clone, Copy, PartialEq, Eq)]
enum What {
    Encrypt,
    Decrypt,
}

impl What {
    /// By the class that Explorer asks for. The installer tells it of these.
    fn of(class: GUID) -> Option<Self> {
        [Self::Encrypt, Self::Decrypt].into_iter().find(|what| what.class() == class)
    }

    const fn class(self) -> GUID {
        match self {
            Self::Encrypt => GUID::from_u128(0xe7fa040e_48e8_4f06_bcd5_15fda973ba97),
            Self::Decrypt => GUID::from_u128(0x42b65e5a_1e46_4e3a_983b_ff641985f2d6),
        }
    }

    const fn title(self) -> PCWSTR {
        match self {
            Self::Encrypt => w!("Encrypt with FileKey"),
            Self::Decrypt => w!("Decrypt with FileKey"),
        }
    }

    /// What FileKey calls it when one copy of it hands it to another.
    const fn errand(self) -> &'static str {
        match self {
            Self::Encrypt => "encrypt",
            Self::Decrypt => "decrypt",
        }
    }

    /// Only one of the two shows: a selection of nothing but encrypted files can be decrypted, and any other encrypted.
    fn fits(self, items: &IShellItemArray) -> Result<bool> {
        for item in all(items)? {
            let name = text(&item?, SIGDN_PARENTRELATIVEPARSING)?.to_string_lossy().to_lowercase();
            if !name.ends_with(".filekey") {
                return Ok(self == Self::Encrypt);
            }
        }
        Ok(self == Self::Decrypt)
    }
}

/// How many things of this library's are in use. Explorer lets go of it once there are none.
static IN_USE: AtomicUsize = AtomicUsize::new(0);

struct InUse;

impl InUse {
    fn new() -> Self {
        IN_USE.fetch_add(1, Ordering::Relaxed);
        Self
    }
}

impl Drop for InUse {
    fn drop(&mut self) {
        IN_USE.fetch_sub(1, Ordering::Relaxed);
    }
}

fn guard<T>(work: impl FnOnce() -> Result<T>) -> Result<T> {
    catch_unwind(AssertUnwindSafe(work)).unwrap_or_else(|_| Err(E_UNEXPECTED.into()))
}

fn all(items: &IShellItemArray) -> Result<impl Iterator<Item = Result<IShellItem>>> {
    // SAFETY: These only ask about the selection.
    unsafe {
        let count = items.GetCount()?;
        Ok((0..count).map(|i| items.GetItemAt(i)))
    }
}

fn text(item: &IShellItem, form: SIGDN) -> Result<OsString> {
    // SAFETY: Windows makes the string for whoever asks.
    unsafe {
        let made = item.GetDisplayName(form)?;
        let text = OsString::from_wide(made.as_wide());
        CoTaskMemFree(Some(made.0.cast()));
        Ok(text)
    }
}

/// FileKey.exe, in the folder that this library was loaded from.
fn program() -> Result<PathBuf> {
    let mut library = HMODULE::default();
    let mut path = vec![0; 32_768];
    // SAFETY: The address is one in this library, and there's room for the longest path there is.
    let len = unsafe {
        let how = GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT;
        GetModuleHandleExW(how, PCWSTR((&raw const IN_USE).cast()), &mut library)?;
        GetModuleFileNameW(Some(library), &mut path) as usize
    };
    let path = path.get(..len).filter(|path| !path.is_empty()).ok_or_else(Error::from_thread)?;
    Ok(PathBuf::from(OsString::from_wide(path)).with_file_name("FileKey.exe"))
}

/// What's handed to FileKey: the errand's name, and then every path, with a zero after each.
fn errand(what: What, items: &IShellItemArray) -> Result<Vec<u8>> {
    use std::os::windows::ffi::OsStrExt;
    let mut words: Vec<u16> = what.errand().encode_utf16().chain([0]).collect();
    for item in all(items)? {
        words.extend(text(&item?, SIGDN_FILESYSPATH)?.encode_wide().chain([0]));
    }
    Ok(words.into_iter().flat_map(u16::to_le_bytes).collect())
}

struct Closing(HANDLE);

impl Drop for Closing {
    fn drop(&mut self) {
        // SAFETY: Nobody else has it.
        let _ = unsafe { CloseHandle(self.0) };
    }
}

/// Start FileKey, and hand it `errand` where it reads. A command line has no room for a large selection.
fn start(errand: &[u8]) -> Result<()> {
    let program = program()?;
    let folder = HSTRING::from(program.parent().unwrap_or(&program).as_os_str());
    let mut line: Vec<u16> = format!("\"{}\" --stdin", program.display()).encode_utf16().chain([0]).collect();
    let program = HSTRING::from(program.as_os_str());
    let (mut reads, mut writes) = (HANDLE::default(), HANDLE::default());
    let mut room = 0;
    // SAFETY: Everything that's given is there until its call returns, and what the list holds is until the list is gone.
    unsafe {
        // With room for all of it, so Explorer doesn't wait for FileKey.
        CreatePipe(&mut reads, &mut writes, None, errand.len() as u32 + 1)?;
        let (reads, writes) = (Closing(reads), Closing(writes));
        SetHandleInformation(reads.0, HANDLE_FLAG_INHERIT.0, HANDLE_FLAG_INHERIT)?;
        // FileKey gets this one handle of Explorer's, and no other.
        let _ = InitializeProcThreadAttributeList(None, 1, None, &mut room);
        let mut list = vec![0_usize; room.div_ceil(size_of::<usize>())];
        let list = LPPROC_THREAD_ATTRIBUTE_LIST(list.as_mut_ptr().cast());
        InitializeProcThreadAttributeList(Some(list), 1, None, &mut room)?;
        let given = [reads.0];
        let mut about = PROCESS_INFORMATION::default();
        let started = UpdateProcThreadAttribute(
            list,
            0,
            PROC_THREAD_ATTRIBUTE_HANDLE_LIST as usize,
            Some(given.as_ptr().cast()),
            size_of_val(&given),
            None,
            None,
        )
        .and_then(|()| {
            let how = STARTUPINFOEXW {
                StartupInfo: STARTUPINFOW {
                    cb: size_of::<STARTUPINFOEXW>() as u32,
                    dwFlags: STARTF_USESTDHANDLES,
                    hStdInput: reads.0,
                    ..Default::default()
                },
                lpAttributeList: list,
            };
            let flags = EXTENDED_STARTUPINFO_PRESENT | CREATE_DEFAULT_ERROR_MODE;
            let line = Some(PWSTR(line.as_mut_ptr()));
            CreateProcessW(&program, line, None, None, true, flags, None, &folder, (&raw const how).cast(), &mut about)
        });
        DeleteProcThreadAttributeList(list);
        started?;
        drop((Closing(about.hThread), Closing(about.hProcess), reads));
        let mut left = errand;
        while !left.is_empty() {
            let mut written = 0;
            WriteFile(writes.0, Some(left), Some(&mut written), None)?;
            left = left.get(written as usize..).unwrap_or_default();
        }
    }
    Ok(())
}

/// One of the two items.
#[implement(IExplorerCommand, IExecuteCommand, IObjectWithSelection)]
struct Command {
    what: What,
    selection: std::sync::Mutex<Option<IShellItemArray>>,
    _in_use: InUse,
}

impl IExplorerCommand_Impl for Command_Impl {
    fn GetTitle(&self, _: Ref<IShellItemArray>) -> Result<PWSTR> {
        // SAFETY: The title is part of the library.
        unsafe { SHStrDupW(self.what.title()) }
    }

    fn GetIcon(&self, _: Ref<IShellItemArray>) -> Result<PWSTR> {
        guard(|| {
            let mut icon = program()?.into_os_string();
            icon.push(",0");
            // SAFETY: The text is there until the call returns.
            unsafe { SHStrDupW(&HSTRING::from(icon)) }
        })
    }

    fn GetToolTip(&self, _: Ref<IShellItemArray>) -> Result<PWSTR> {
        Err(E_NOTIMPL.into())
    }

    fn GetCanonicalName(&self) -> Result<GUID> {
        Ok(self.what.class())
    }

    fn GetState(&self, items: Ref<IShellItemArray>, _: BOOL) -> Result<u32> {
        let fits = guard(|| self.what.fits(items.ok()?)).unwrap_or(false);
        Ok(if fits { ECS_ENABLED.0 } else { ECS_HIDDEN.0 } as u32)
    }

    fn Invoke(&self, items: Ref<IShellItemArray>, _: Ref<IBindCtx>) -> Result<()> {
        let started = guard(|| start(&errand(self.what, items.ok()?)?));
        if started.is_err() {
            // SAFETY: The words are part of the library.
            unsafe {
                let words = w!("FileKey couldn't start. Install it again from filekey.app.");
                MessageBoxW(None, words, w!("FileKey"), MB_ICONERROR | MB_SETFOREGROUND)
            };
        }
        started
    }

    fn GetFlags(&self) -> Result<u32> {
        Ok(ECF_DEFAULT.0 as u32)
    }

    fn EnumSubCommands(&self) -> Result<IEnumExplorerCommand> {
        Err(E_NOTIMPL.into())
    }
}

impl IExecuteCommand_Impl for Command_Impl {
    fn SetKeyState(&self, _: u32) -> Result<()> {
        Ok(())
    }
    fn SetParameters(&self, _: &PCWSTR) -> Result<()> {
        Ok(())
    }
    fn SetPosition(&self, _: &windows::Win32::Foundation::POINT) -> Result<()> {
        Ok(())
    }
    fn SetShowWindow(&self, _: i32) -> Result<()> {
        Ok(())
    }
    fn SetNoShowUI(&self, _: BOOL) -> Result<()> {
        Ok(())
    }
    fn SetDirectory(&self, _: &PCWSTR) -> Result<()> {
        Ok(())
    }
    fn Execute(&self) -> Result<()> {
        let items = self.selection.lock().unwrap().clone().ok_or(E_UNEXPECTED)?;
        guard(|| start(&errand(self.what, &items)?))
    }
}

impl IObjectWithSelection_Impl for Command_Impl {
    fn SetSelection(&self, items: Ref<IShellItemArray>) -> Result<()> {
        *self.selection.lock().unwrap() = items.cloned();
        Ok(())
    }
    fn GetSelection(&self, interface: *const GUID, object: *mut *mut c_void) -> Result<()> {
        let items = self.selection.lock().unwrap().clone().ok_or(E_UNEXPECTED)?;
        unsafe { items.query(interface, object).ok() }
    }
}

/// Makes the items for Explorer.
#[implement(IClassFactory)]
struct Factory {
    what: What,
    _in_use: InUse,
}

impl IClassFactory_Impl for Factory_Impl {
    fn CreateInstance(&self, outer: Ref<IUnknown>, interface: *const GUID, object: *mut *mut c_void) -> Result<()> {
        if object.is_null() || interface.is_null() {
            return Err(E_POINTER.into());
        }
        // SAFETY: Explorer gives a place for the item, and gets nothing there if this fails.
        unsafe { *object = std::ptr::null_mut() };
        if outer.is_some() {
            return Err(CLASS_E_NOAGGREGATION.into());
        }
        let command: IExplorerCommand = Command { what: self.what, selection: Default::default(), _in_use: InUse::new() }.into();
        // SAFETY: As above.
        unsafe { command.query(interface, object).ok() }
    }

    fn LockServer(&self, lock: BOOL) -> Result<()> {
        // Each lock counts as one more until it's undone.
        if lock.as_bool() {
            std::mem::forget(InUse::new())
        } else {
            drop(InUse)
        }
        Ok(())
    }
}

/// Explorer asks for what makes the items of a class.
///
/// # Safety
/// The first two point to a class and an interface, and the last to a place for what's made.
#[unsafe(no_mangle)]
pub unsafe extern "system" fn DllGetClassObject(class: *const GUID, interface: *const GUID, object: *mut *mut c_void) -> HRESULT {
    if class.is_null() || interface.is_null() || object.is_null() {
        return E_POINTER;
    }
    // SAFETY: The caller sees to it.
    unsafe {
        *object = std::ptr::null_mut();
        let Some(what) = What::of(*class) else { return CLASS_E_CLASSNOTAVAILABLE };
        let factory: IClassFactory = Factory { what, _in_use: InUse::new() }.into();
        factory.query(interface, object)
    }
}

/// Whether Explorer can let go of this library.
#[unsafe(no_mangle)]
pub extern "system" fn DllCanUnloadNow() -> HRESULT {
    if IN_USE.load(Ordering::Relaxed) == 0 { S_OK } else { S_FALSE }
}
