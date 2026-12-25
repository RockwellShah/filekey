//! "Encrypt with FileKey" and "Decrypt with FileKey" in the right-click menu of Windows' File Explorer, which loads this library.
//! Choosing one starts FileKey.exe, next to this library, with everything that's selected at once.
//!
//! It runs inside of Explorer. So it does as little as it can there, and no panic ever leaves it: that would end Explorer.
#![cfg(windows)]

use std::cell::RefCell;
use std::ffi::{OsString, c_void};
use std::os::windows::ffi::OsStringExt;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use windows::Win32::Foundation::{
    CLASS_E_CLASSNOTAVAILABLE, CLASS_E_NOAGGREGATION, CloseHandle, E_NOTIMPL, E_POINTER, E_UNEXPECTED, HANDLE, HANDLE_FLAG_INHERIT,
    HMODULE, POINT, S_FALSE, S_OK, SetHandleInformation,
};
use windows::Win32::Storage::FileSystem::WriteFile;
use windows::Win32::System::Com::{CoTaskMemFree, IBindCtx, IClassFactory, IClassFactory_Impl};
use windows::Win32::System::LibraryLoader::{
    GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS, GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, GetModuleFileNameW, GetModuleHandleExW,
};
use windows::Win32::System::Pipes::CreatePipe;
use windows::Win32::System::SystemServices::{SFGAO_FILESYSTEM, SFGAO_FOLDER};
use windows::Win32::System::Threading::{
    CREATE_DEFAULT_ERROR_MODE, CreateProcessW, DeleteProcThreadAttributeList, EXTENDED_STARTUPINFO_PRESENT,
    InitializeProcThreadAttributeList, LPPROC_THREAD_ATTRIBUTE_LIST, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, PROCESS_INFORMATION,
    STARTF_USESTDHANDLES, STARTUPINFOEXW, STARTUPINFOW, UpdateProcThreadAttribute,
};
use windows::Win32::UI::Shell::{
    ECF_DEFAULT, ECS_ENABLED, ECS_HIDDEN, IEnumExplorerCommand, IExecuteCommand, IExecuteCommand_Impl, IExplorerCommand,
    IExplorerCommand_Impl, IObjectWithSelection, IObjectWithSelection_Impl, IShellItem, IShellItemArray, SHStrDupW, SIATTRIBFLAGS_AND,
    SIGDN, SIGDN_FILESYSPATH, SIGDN_PARENTRELATIVEPARSING,
};
use windows::Win32::UI::WindowsAndMessaging::{MB_ICONERROR, MB_SETFOREGROUND, MessageBoxW};
use windows::core::{BOOL, Error, GUID, HRESULT, HSTRING, IUnknown, Interface, PCWSTR, PWSTR, Ref, Result, implement, w};

#[derive(Clone, Copy)]
enum What {
    Encrypt,
    Decrypt,
}

impl What {
    /// Nothing but encrypted files is decrypted, and any other selection encrypted.
    fn fits(items: &IShellItemArray) -> Result<Self> {
        for item in all(items)? {
            let item = item?;
            let name = text(&item, SIGDN_PARENTRELATIVEPARSING)?.to_string_lossy().to_lowercase();
            // A folder can be called that too.
            // SAFETY: It only asks about the item.
            if !name.ends_with(".filekey") || unsafe { item.GetAttributes(SFGAO_FOLDER) }?.contains(SFGAO_FOLDER) {
                return Ok(Self::Encrypt);
            }
        }
        Ok(Self::Decrypt)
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
}

/// What Explorer asks for, by class. FileKey's package (windows/AppxManifest.xml) tells it of the first, and the installer of the others.
#[derive(Clone, Copy)]
enum Class {
    Item,
    Command(What),
}

impl Class {
    fn of(id: GUID) -> Option<Self> {
        match id.to_u128() {
            0x19e61a0d_f9c5_403e_879a_578d1f3b4f21 => Some(Self::Item),
            0xe7fa040e_48e8_4f06_bcd5_15fda973ba97 => Some(Self::Command(What::Encrypt)),
            0x42b65e5a_1e46_4e3a_983b_ff641985f2d6 => Some(Self::Command(What::Decrypt)),
            _ => None,
        }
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

/// Whether all of it is on disks. What Explorer shows of a phone isn't, and neither is what it shows of a zip.
fn is_on_disks(items: &IShellItemArray) -> Result<bool> {
    // SAFETY: It only asks about the selection.
    Ok(unsafe { items.GetAttributes(SIATTRIBFLAGS_AND, SFGAO_FILESYSTEM) }?.contains(SFGAO_FILESYSTEM))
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

/// Do what was chosen, or say why it can't be done.
fn run(errand: impl FnOnce() -> Result<Vec<u8>>) -> Result<()> {
    let (words, why) = match guard(errand).map(|errand| guard(|| start(&errand))) {
        Ok(Ok(())) => return Ok(()),
        Ok(Err(why)) => (w!("FileKey couldn't start. Install it again from filekey.app."), why),
        // Something has no path.
        Err(why) => (w!("FileKey can't reach this where it is. Copy it to a folder on this computer first."), why),
    };
    // SAFETY: The words are part of the library.
    unsafe { MessageBoxW(None, words, w!("FileKey"), MB_ICONERROR | MB_SETFOREGROUND) };
    Err(why)
}

/// FileKey's one item in Windows 11's own menu, which has room only for apps that come as packages. It asks the item everything, and
/// the item is Encrypt or Decrypt, by what's selected. A package with two would get a menu of its own for them.
#[implement(IExplorerCommand)]
struct Item {
    _in_use: InUse,
}

impl IExplorerCommand_Impl for Item_Impl {
    fn GetTitle(&self, items: Ref<IShellItemArray>) -> Result<PWSTR> {
        let what = guard(|| What::fits(items.ok()?)).unwrap_or(What::Encrypt);
        // SAFETY: The title is part of the library.
        unsafe { SHStrDupW(what.title()) }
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
        Err(E_NOTIMPL.into())
    }

    fn GetState(&self, items: Ref<IShellItemArray>, _: BOOL) -> Result<u32> {
        let is_for_it = guard(|| is_on_disks(items.ok()?)).unwrap_or(true);
        Ok(if is_for_it { ECS_ENABLED } else { ECS_HIDDEN }.0 as u32)
    }

    fn Invoke(&self, items: Ref<IShellItemArray>, _: Ref<IBindCtx>) -> Result<()> {
        run(|| {
            let items = items.ok()?;
            errand(What::fits(items)?, items)
        })
    }

    fn GetFlags(&self) -> Result<u32> {
        Ok(ECF_DEFAULT.0 as u32)
    }

    fn EnumSubCommands(&self) -> Result<IEnumExplorerCommand> {
        Err(E_NOTIMPL.into())
    }
}

/// Encrypt or Decrypt in the older menu. That knows the item from the registry: its text, and for which files it is. It makes this once
/// the item is chosen, tells it what's selected, and has it run, all on one thread.
#[implement(IExecuteCommand, IObjectWithSelection, Agile = false)]
struct Command {
    what: What,
    selection: RefCell<Option<IShellItemArray>>,
    _in_use: InUse,
}

impl IObjectWithSelection_Impl for Command_Impl {
    fn SetSelection(&self, items: Ref<IShellItemArray>) -> Result<()> {
        self.selection.replace(items.cloned());
        Ok(())
    }

    fn GetSelection(&self, interface: *const GUID, object: *mut *mut c_void) -> Result<()> {
        if object.is_null() || interface.is_null() {
            return Err(E_POINTER.into());
        }
        // SAFETY: Explorer gives a place for the selection, and gets nothing there if there's none.
        unsafe {
            *object = std::ptr::null_mut();
            self.selection.borrow().as_ref().ok_or(E_UNEXPECTED)?.query(interface, object).ok()
        }
    }
}

impl IExecuteCommand_Impl for Command_Impl {
    fn Execute(&self) -> Result<()> {
        // It's taken out, since Explorer goes on with other things while a message shows.
        let items = self.selection.take();
        run(|| errand(self.what, items.as_ref().ok_or(E_UNEXPECTED)?))
    }

    // Which keys were down, where the mouse was and the like make no difference.
    fn SetKeyState(&self, _: u32) -> Result<()> {
        Ok(())
    }

    fn SetParameters(&self, _: &PCWSTR) -> Result<()> {
        Ok(())
    }

    fn SetPosition(&self, _: &POINT) -> Result<()> {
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
}

/// Makes either for Explorer.
#[implement(IClassFactory)]
struct Factory {
    class: Class,
    _in_use: InUse,
}

impl IClassFactory_Impl for Factory_Impl {
    fn CreateInstance(&self, outer: Ref<IUnknown>, interface: *const GUID, object: *mut *mut c_void) -> Result<()> {
        if object.is_null() || interface.is_null() {
            return Err(E_POINTER.into());
        }
        // SAFETY: Explorer gives a place for what's made, and gets nothing there if this fails.
        unsafe { *object = std::ptr::null_mut() };
        if outer.is_some() {
            return Err(CLASS_E_NOAGGREGATION.into());
        }
        let _in_use = InUse::new();
        let made: IUnknown = match self.class {
            Class::Item => Item { _in_use }.into(),
            Class::Command(what) => Command { what, selection: RefCell::default(), _in_use }.into(),
        };
        // SAFETY: As above.
        unsafe { made.query(interface, object).ok() }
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

/// Explorer asks for what makes the things of a class.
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
        let Some(class) = Class::of(*class) else { return CLASS_E_CLASSNOTAVAILABLE };
        let factory: IClassFactory = Factory { class, _in_use: InUse::new() }.into();
        factory.query(interface, object)
    }
}

/// Whether Explorer can let go of this library.
#[unsafe(no_mangle)]
pub extern "system" fn DllCanUnloadNow() -> HRESULT {
    if IN_USE.load(Ordering::Relaxed) == 0 { S_OK } else { S_FALSE }
}
