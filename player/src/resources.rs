pub fn configure() {
    #[cfg(target_os = "linux")]
    unsafe {
        libc::mallopt(libc::M_ARENA_MAX, 2);
        libc::mallopt(libc::M_MMAP_THRESHOLD, 256 * 1024);
        libc::mallopt(libc::M_TRIM_THRESHOLD, 128 * 1024);
    }
}

pub fn cache_dir() -> String {
    std::env::var("NVP_CACHE_DIR").unwrap_or_else(|_| {
        #[cfg(target_os = "macos")]
        if let Some(home) = std::env::var_os("HOME") {
            return std::path::PathBuf::from(home).join("Library/Caches/nvp")
                .to_string_lossy().into_owned();
        }
        std::env::temp_dir().join("nvp-cache").to_string_lossy().into_owned()
    })
}

pub fn utility() { qos(0x11); }
pub fn background() { qos(0x09); }
pub fn interactive() { qos(0x21); }

fn qos(class: u32) {
    #[cfg(target_os = "macos")]
    unsafe {
        extern "C" { fn pthread_set_qos_class_self_np(class: u32, priority: i32) -> i32; }
        pthread_set_qos_class_self_np(class, 0);
    }
    #[cfg(not(target_os = "macos"))]
    let _ = class;
}
