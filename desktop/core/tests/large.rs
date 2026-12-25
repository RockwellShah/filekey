//! What a large file takes: little memory, as only a piece of it is ever there at a time, and the processor's own help.

use filekey_core::files::{CancelFlag, Decrypted, Files, Job};
use filekey_core::format::{Identity, Namespace};
use std::fs::{self, File};
use std::{env, process};

const MB: u64 = 1 << 20;

/// The most that this program ever had in memory, in MB.
#[cfg(target_os = "linux")]
fn most_memory() -> u64 {
    let status = fs::read_to_string("/proc/self/status").unwrap();
    let most = status.lines().find_map(|line| line.strip_prefix("VmHWM:")).unwrap();
    most.trim().strip_suffix(" kB").unwrap().parse::<u64>().unwrap() / 1024
}

#[cfg(windows)]
fn most_memory() -> u64 {
    use windows_sys::Win32::System::ProcessStatus::{K32GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS};
    use windows_sys::Win32::System::Threading::GetCurrentProcess;
    let mut memory = PROCESS_MEMORY_COUNTERS { cb: size_of::<PROCESS_MEMORY_COUNTERS>() as u32, ..Default::default() };
    // SAFETY: `memory` is as large as it says.
    assert_ne!(unsafe { K32GetProcessMemoryInfo(GetCurrentProcess(), &mut memory, memory.cb) }, 0);
    memory.PeakWorkingSetSize as u64 / MB
}

/// The Mac app once took more memory than the file is large, and kept it.
#[test]
fn a_large_file_takes_little_memory() {
    let folder = env::temp_dir().join(format!("filekey-test-{}-large", process::id()));
    fs::create_dir(&folder).unwrap();
    let large = folder.join("large.bin");
    File::create(&large).unwrap().set_len(32 * MB).unwrap();

    let (files, site, cancel) = (Files::new(None), Namespace::filekey_app(), CancelFlag::new());
    let who = Identity::from_prf(&[7; 32], &site).unwrap();
    let job = &mut Job { cancel: &cancel, progress: &mut |_| {} };
    let locked = files.lock(&large, &who, job).unwrap();
    fs::remove_file(&large).unwrap();
    assert!(matches!(files.decrypt(&locked, &[site], &mut |_| Ok(&who), job), Ok(Decrypted::File(_))));
    let length = fs::metadata(&large).unwrap().len();
    fs::remove_dir_all(&folder).unwrap();
    assert_eq!(length, 32 * MB);
    assert!(most_memory() < 16, "it took {} MB", most_memory());
}

/// Encrypting takes about ten times as long without it.
#[test]
fn the_processor_helps_where_it_can() {
    #[cfg(target_arch = "aarch64")]
    let can = std::arch::is_aarch64_feature_detected!("aes");
    #[cfg(target_arch = "x86_64")]
    let can = std::arch::is_x86_feature_detected!("aes");
    assert_eq!(aes_gcm::aes::hardware_accelerated(), can);
}
