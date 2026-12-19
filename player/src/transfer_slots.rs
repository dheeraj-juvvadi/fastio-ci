//! Live media connection slots shared with Fastio's download queue. Kernel
//! locks disappear when either process exits, including after a crash.
use std::fs::{File, OpenOptions};
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{FileExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::{OnceLock, mpsc};
use std::time::{Duration, Instant};

// Match the interruption grace in MediaConnectionSlot.swift.
const RETIREMENT_GRACE: Duration = Duration::from_millis(90);

pub fn directory() -> Option<PathBuf> { std::env::var_os("NVP_TRANSFER_SLOT_DIR").map(PathBuf::from) }

fn open_lock(root: &Path, name: &str) -> io::Result<File> {
    OpenOptions::new().read(true).write(true).create(true).mode(0o600)
        .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW).open(root.join(name))
}

fn try_lock(file: &File, mode: libc::c_int) -> io::Result<bool> {
    if unsafe { libc::flock(file.as_raw_fd(), mode | libc::LOCK_NB) } == 0 { return Ok(true); }
    let err = io::Error::last_os_error();
    if err.kind() == io::ErrorKind::WouldBlock { Ok(false) } else { Err(err) }
}

pub fn acquire(foreground: bool, cancelled: impl Fn() -> bool) -> io::Result<Option<File>> {
    let Some(root) = directory() else { return Ok(None) };
    acquire_in(&root, foreground, cancelled).map(Some)
}

/// Keep the shared lock briefly after a local abort. A peer can continue to
/// count a request while it discovers the close and unwinds its handler.
pub fn retire_interrupted(lease: File) {
    type Retirement = (Instant, File);
    static RETIREMENTS: OnceLock<Option<mpsc::Sender<Retirement>>> = OnceLock::new();
    let retirement = (Instant::now() + RETIREMENT_GRACE, lease);
    let worker = RETIREMENTS.get_or_init(|| {
        let (send, receive) = mpsc::channel::<Retirement>();
        std::thread::Builder::new().name("media-slot-retirement".into()).spawn(move || {
            while let Ok((until, lease)) = receive.recv() {
                std::thread::sleep(until.saturating_duration_since(Instant::now()));
                drop(lease);
            }
        }).ok().map(|_| send)
    });
    let (until, _lease) = if let Some(worker) = worker {
        match worker.send(retirement) {
            Ok(()) => return,
            Err(error) => error.0,
        }
    } else {
        retirement
    };
    std::thread::sleep(until.saturating_duration_since(Instant::now()));
}

/// Advisory only: leave at least one slot for a new foreground demand. The
/// socket itself still obtains its own kernel lease at connect time.
pub fn room_for_assist() -> bool {
    directory().is_none_or(|root| spare_slots(&root) >= 2)
}

fn spare_slots(root: &Path) -> usize {
    (0..4).filter(|index| {
        open_lock(root, &format!("slot-{index}")).is_ok_and(|file|
            matches!(try_lock(&file, libc::LOCK_EX), Ok(true)))
    }).count()
}

fn request_download_yield(root: &Path) -> io::Result<bool> {
    for index in (0..4).rev() {
        let signal = match OpenOptions::new().read(true).write(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC).open(root.join(format!("preempt-{index}"))) {
            Ok(signal) => signal,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        // Swift holds a shared lock once the vnode watcher is registered.
        if !try_lock(&signal, libc::LOCK_EX)? {
            signal.write_all_at(&[1], 0)?;
            eprintln!("nvp: requesting download yield slot={index}");
            return Ok(true);
        }
    }
    Ok(false)
}

fn acquire_in(root: &Path, foreground: bool, cancelled: impl Fn() -> bool) -> io::Result<File> {
    let deadline = Instant::now() + Duration::from_secs(8);
    let waiter = open_lock(root, "playback-waiting")?;
    let mut owns_waiter = false;
    let mut requested_yield = false;
    loop {
        if cancelled() { return Err(io::Error::new(io::ErrorKind::Interrupted, "media connection cancelled")); }
        if owns_waiter || try_lock(&waiter, libc::LOCK_SH)? {
            for index in 0..4 {
                let file = open_lock(root, &format!("slot-{index}"))?;
                if try_lock(&file, libc::LOCK_EX)? { return Ok(file); }
            }
            if !owns_waiter {
                // Release the shared lock before competing for the sole
                // foreground waiter, which can request one download yield.
                if unsafe { libc::flock(waiter.as_raw_fd(), libc::LOCK_UN) } != 0 {
                    return Err(io::Error::last_os_error());
                }
                owns_waiter = foreground && try_lock(&waiter, libc::LOCK_EX)?;
                if owns_waiter { continue; }
            }
            if owns_waiter && !requested_yield {
                requested_yield = request_download_yield(root)?;
            }
        }
        if Instant::now() >= deadline { return Err(io::Error::new(io::ErrorKind::TimedOut, "shared media slots busy")); }
        std::thread::sleep(Duration::from_millis(if requested_yield { 5 } else if foreground { 10 } else { 40 }));
    }
}

// FNV-1a matches MediaCooldown.hostKey in the Swift download transport.
pub fn host_key(host: &str) -> String {
    let hash = host.to_ascii_lowercase().bytes().fold(14695981039346656037_u64,
        |hash, byte| (hash ^ u64::from(byte)).wrapping_mul(1099511628211));
    format!("retry-{hash:x}")
}

fn epoch() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_secs()
}

fn read_deadline(file: &File) -> u64 {
    use std::os::unix::fs::FileExt;
    let mut bytes = [0u8; 24];
    file.read_at(&mut bytes, 0).ok().and_then(|n| std::str::from_utf8(&bytes[..n]).ok())
        .and_then(|s| s.parse().ok()).unwrap_or(0)
}

pub fn record_backoff(host: &str, seconds: u64) {
    let Some(root) = directory() else { return };
    let Ok(file) = open_lock(&root, &host_key(host)) else { return };
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) } != 0 { return; }
    let deadline = epoch().saturating_add(seconds);
    if deadline > read_deadline(&file) {
        let text = deadline.to_string();
        if file.write_all_at(text.as_bytes(), 0).is_ok() { let _ = file.set_len(text.len() as u64); }
    }
}

/// Fail closed for an optional second playback lane. The actual request
/// still calls respect_backoff, which observes cooldowns set after this check.
pub fn cooling_down(host: &str) -> bool {
    let Some(root) = directory() else { return false };
    let file = match OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW)
        .open(root.join(host_key(host))) {
        Ok(file) => file,
        Err(err) => return err.kind() != io::ErrorKind::NotFound,
    };
    !matches!(try_lock(&file, libc::LOCK_SH), Ok(true)) || read_deadline(&file) > epoch()
}

pub fn respect_backoff(host: &str, cancelled: impl Fn() -> bool) -> io::Result<()> {
    let Some(root) = directory() else { return Ok(()) };
    let path = root.join(host_key(host));
    loop {
        let file = match OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW).open(&path) {
            Ok(f) => f,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e),
        };
        if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_SH) } != 0 { return Err(io::Error::last_os_error()); }
        if read_deadline(&file) <= epoch() { return Ok(()); }
        drop(file);
        if cancelled() { return Err(io::Error::new(io::ErrorKind::Interrupted, "media request cancelled")); }
        std::thread::sleep(Duration::from_millis(100));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn assist_checks_kernel_leases_without_reserving_a_download_slot() {
        let path = std::env::temp_dir().join(format!("nvp-assist-slots-{}", std::process::id()));
        std::fs::create_dir_all(&path).unwrap();
        let mut held: Vec<_> = (0..3).map(|_| acquire_in(&path, true, || false).unwrap()).collect();
        assert_eq!(spare_slots(&path), 1);
        held.pop();
        assert_eq!(spare_slots(&path), 2);
        assert_eq!(spare_slots(&path), 2);
        drop(held);
        std::fs::remove_dir_all(path).unwrap();
    }

    #[test]
    fn interrupted_lease_stays_occupied_after_local_close() {
        let path = std::env::temp_dir().join(format!("nvp-retiring-slot-{}", std::process::id()));
        std::fs::create_dir_all(&path).unwrap();
        let mut held: Vec<_> = (0..4).map(|_| acquire_in(&path, true, || false).unwrap()).collect();
        let started = Instant::now();
        retire_interrupted(held.pop().unwrap());
        let replacement = acquire_in(&path, true, || started.elapsed() >= Duration::from_secs(2));
        assert!(replacement.is_ok(), "the retiring slot should become available");
        assert!(started.elapsed() >= RETIREMENT_GRACE);
        drop(replacement);
        drop(held);
        std::fs::remove_dir_all(path).unwrap();
    }

    #[test]
    fn four_locked_slots_block_and_signal_then_release() {
        let path = std::env::temp_dir().join(format!("nvp-shared-slots-{}", std::process::id()));
        std::fs::create_dir_all(&path).unwrap();
        let mut held: Vec<_> = (0..4).map(|_| acquire_in(&path, true, || false).unwrap()).collect();
        let watches: Vec<_> = (0..4).map(|index| {
            let watch = open_lock(&path, &format!("preempt-{index}")).unwrap();
            assert!(try_lock(&watch, libc::LOCK_SH).unwrap());
            watch
        }).collect();
        let dir = path.clone();
        let worker = std::thread::spawn(move || acquire_in(&dir, true, || false).unwrap());
        let until = Instant::now() + Duration::from_secs(2);
        loop {
            if watches[3].metadata().unwrap().len() > 0 { break; }
            assert!(Instant::now() < until);
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(watches[..3].iter().all(|watch| watch.metadata().unwrap().len() == 0));
        let marker = open_lock(&path, "playback-waiting").unwrap();
        assert!(!try_lock(&marker, libc::LOCK_SH).unwrap());
        held.pop();
        drop(worker.join().unwrap());
        assert!(try_lock(&marker, libc::LOCK_SH).unwrap());
        drop(held);
        std::fs::remove_dir_all(path).unwrap();
    }
}
