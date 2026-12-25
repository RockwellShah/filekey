//! What a large file takes.

/// Encrypting takes about ten times as long without it.
#[test]
fn the_processor_helps_where_it_can() {
    #[cfg(target_arch = "aarch64")]
    let can = std::arch::is_aarch64_feature_detected!("aes");
    #[cfg(target_arch = "x86_64")]
    let can = std::arch::is_x86_feature_detected!("aes");
    assert_eq!(aes_gcm::aes::hardware_accelerated(), can);
}
