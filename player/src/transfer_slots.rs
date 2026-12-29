//! Live media connection slots shared with Fastio's download queue. Kernel
//! locks disappear when either process exits, including after a crash.
use crate::metrics::{self, OriginWait};
use crate::transport::Priority;
use std::collections::{HashMap, VecDeque};
use std::fs::{File, OpenOptions};
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{FileExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::{mpsc, Arc, Condvar, Mutex, OnceLock, Weak};
use std::time::{Duration, Instant};

// Match the interruption grace in MediaConnectionSlot.swift.
const RETIREMENT_GRACE: Duration = Duration::from_millis(90);
const SLOTS: [&str; 4] = ["slot-0", "slot-1", "slot-2", "slot-3"];
const FOREGROUND_POLL: Duration = Duration::from_millis(1);
const BACKGROUND_POLL: Duration = Duration::from_millis(40);
const SLOT_TIMEOUT: Duration = Duration::from_secs(8);

pub fn directory() -> Option<PathBuf> { std::env::var_os("NVP_TRANSFER_SLOT_DIR").map(PathBuf::from) }

fn open_lock(root: &Path, name: &str) -> io::Result<File> {
    OpenOptions::new().read(true).write(true).create(true).mode(0o600)
        .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW).open(root.join(name))
}

fn try_lock(file: &File, mode: libc::c_int) -> io::Result<bool> {
    loop {
        if unsafe { libc::flock(file.as_raw_fd(), mode | libc::LOCK_NB) } == 0 { return Ok(true); }
        let err = io::Error::last_os_error();
        match err.kind() {
            io::ErrorKind::Interrupted => continue,
            io::ErrorKind::WouldBlock => return Ok(false),
            _ => return Err(err),
        }
    }
}

pub(crate) fn acquire(priority: Priority, cancelled: impl Fn() -> bool) -> io::Result<Option<File>> {
    if cancelled() { return Err(cancelled_error()); }
    let Some(root) = directory() else { return Ok(None) };
    acquire_for(&root, priority, cancelled).map(Some)
}

fn acquire_for(root: &Path, priority: Priority, cancelled: impl Fn() -> bool) -> io::Result<File> {
    let mut wait = BlockedTime::new(OriginWait::HostSlot);
    priority.admit(|level, changed|
        acquire_timed(root, level >= 2, || cancelled() || changed(), &mut wait))
}

// Account only time actually parked, once per operation, even when a
// promotion requeues a request or cancellation exits through an error.
struct BlockedTime {
    kind: OriginWait,
    elapsed: Duration,
}

impl BlockedTime {
    fn new(kind: OriginWait) -> Self { Self { kind, elapsed: Duration::ZERO } }

    fn measure<T>(&mut self, wait: impl FnOnce() -> T) -> T {
        let start = Instant::now();
        let result = wait();
        self.elapsed = self.elapsed.saturating_add(start.elapsed());
        result
    }
}

impl Drop for BlockedTime {
    fn drop(&mut self) {
        if !self.elapsed.is_zero() { metrics::origin_wait(self.kind, self.elapsed); }
    }
}

/// Keep the shared lock briefly after a local abort. A peer can continue to
/// count a request while it discovers the close and unwinds its handler.
pub fn retire_interrupted(lease: File) {
    retire_in(lease, directory().map(|root| Queue::for_directory(&root)));
}

fn retire_in(lease: File, queue: Option<Arc<Queue>>) {
    type Retirement = (Instant, File, Option<Arc<Queue>>);
    fn finish((until, lease, queue): Retirement) {
        std::thread::sleep(until.saturating_duration_since(Instant::now()));
        drop(lease);
        if let Some(queue) = queue {
            let mut line = queue.line.lock().expect("transfer queue");
            line.retiring -= 1;
            queue.changed.notify_all();
        }
    }

    static RETIREMENTS: OnceLock<Option<mpsc::Sender<Retirement>>> = OnceLock::new();
    if let Some(queue) = &queue {
        queue.line.lock().expect("transfer queue").retiring += 1;
    }
    let retirement = (Instant::now() + RETIREMENT_GRACE, lease, queue);
    let worker = RETIREMENTS.get_or_init(|| {
        let (send, receive) = mpsc::channel::<Retirement>();
        std::thread::Builder::new().name("media-slot-retirement".into()).spawn(move || {
            while let Ok(retirement) = receive.recv() { finish(retirement); }
        }).ok().map(|_| send)
    });
    let retirement = if let Some(worker) = worker {
        match worker.send(retirement) {
            Ok(()) => return,
            Err(error) => error.0,
        }
    } else {
        retirement
    };
    finish(retirement);
}

/// Advisory only: leave at least one slot for a new foreground demand. The
/// socket itself still obtains its own kernel lease at connect time.
pub fn room_for_assist() -> bool {
    room_with_idle(false)
}

pub fn room_for_assist_for(uri: &ureq::http::Uri) -> bool {
    room_for_assist_for_scope(crate::transport::scope(), uri)
}

pub fn room_for_assist_for_scope(scope: u64, uri: &ureq::http::Uri) -> bool {
    // Warming a different cache (unscoped) cannot borrow the active
    // seek agent's pool, even when both URLs share an authority.
    if scope == 0 { return room_for_assist(); }
    room_with_idle(crate::origin::policy_for(scope).has_idle_socket(scope, uri))
}

pub(crate) fn room_with_idle(idle: bool) -> bool {
    directory().is_none_or(|root| room_in(&root, idle))
}

fn room_in(root: &Path, idle: bool) -> bool {
    let Ok(waiter) = open_lock(root, "playback-waiting") else { return false; };
    // Reuse already owns a kernel lease. A queueing player still wins.
    // If checkout loses a race, Scan::try_acquire rechecks all fresh dials.
    matches!(try_lock(&waiter, libc::LOCK_SH), Ok(true))
        && (idle || available_slots(root).nth(1).is_some())
}

fn available_slots(root: &Path) -> impl Iterator<Item = &'static str> + '_ {
    SLOTS.into_iter().filter(|name| {
        open_lock(root, name).is_ok_and(|file|
            matches!(try_lock(&file, libc::LOCK_EX), Ok(true)))
    })
}

#[cfg(test)]
fn spare_slots(root: &Path) -> usize { available_slots(root).count() }

fn request_download_yield(root: &Path, signalled: u8) -> io::Result<Option<usize>> {
    for index in (0..SLOTS.len()).rev() {
        if signalled & (1 << index) != 0 { continue; }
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
            return Ok(Some(index));
        }
    }
    Ok(None)
}

// Only the first local waiter probes the kernel. Keep Swift's exclusive
// playback-waiting marker across handoffs so a download cannot slip between
// two foreground ranges. FIFO within each class also prevents barging.
#[derive(Default)]
struct Line {
    next: u64,
    pending: VecDeque<(u64, bool)>,
    playback: Option<File>,
    retiring: usize,
}

#[derive(Default)]
struct Queue {
    line: Mutex<Line>,
    changed: Condvar,
}

impl Queue {
    fn for_directory(root: &Path) -> Arc<Self> {
        static QUEUES: OnceLock<Mutex<HashMap<PathBuf, Weak<Queue>>>> = OnceLock::new();
        let mut queues = QUEUES.get_or_init(Mutex::default).lock().expect("transfer queues");
        if let Some(queue) = queues.get(root).and_then(Weak::upgrade) { return queue; }
        queues.retain(|_, queue| queue.strong_count() != 0);
        let queue = Arc::new(Self::default());
        queues.insert(root.to_owned(), Arc::downgrade(&queue));
        queue
    }

    fn join(&self, foreground: bool) -> Ticket<'_> {
        let mut line = self.line.lock().expect("transfer queue");
        line.next += 1;
        let id = line.next;
        let index = if foreground {
            line.pending.iter().position(|&(_, fg)| !fg).unwrap_or(line.pending.len())
        } else { line.pending.len() };
        line.pending.insert(index, (id, foreground));
        Ticket { queue: self, id }
    }
}

struct Ticket<'a> {
    queue: &'a Queue,
    id: u64,
}

impl Drop for Ticket<'_> {
    fn drop(&mut self) {
        let mut line = self.queue.line.lock().expect("transfer queue");
        line.pending.retain(|&(id, _)| id != self.id);
        if !matches!(line.pending.front(), Some((_, true))) { line.playback = None; }
        self.queue.changed.notify_all();
    }
}

// Keep descriptors for occupied slots across polls. An unlocked descriptor
// never reserves a slot. Only the returned File owns a lease after this call.
#[derive(Default)]
struct Scan {
    files: [Option<File>; SLOTS.len()],
    signalled: u8,
    retry_yield: Option<Instant>,
}

impl Scan {
    fn try_acquire(&mut self, root: &Path, foreground: bool, line: &mut Line) -> io::Result<Option<File>> {
        let _background_guard;
        if line.playback.is_none() {
            let marker = open_lock(root, "playback-waiting")?;
            if !try_lock(&marker, if foreground { libc::LOCK_EX } else { libc::LOCK_SH })? {
                return Ok(None);
            }
            if foreground { line.playback = Some(marker); } else { _background_guard = marker; }
        }
        let mut candidate = None;
        for (entry, name) in self.files.iter_mut().zip(SLOTS) {
            if entry.is_none() { *entry = Some(open_lock(root, name)?); }
            if try_lock(entry.as_ref().unwrap(), libc::LOCK_EX)? {
                let slot = entry.take().unwrap();
                if foreground { return Ok(Some(slot)); }
                // Recheck headroom at admission, even if an earlier advisory
                // check raced with a download. Leave the last lease free.
                if candidate.is_some() { return Ok(candidate); }
                candidate = Some(slot);
            }
        }
        // A locally interrupted socket will release its lease after the
        // same grace as a download. Don't interrupt both for a single seek.
        if foreground && line.retiring == 0 && self.retry_yield.is_none_or(|at| Instant::now() >= at) {
            // Normally only one download yields. If its watcher has stalled
            // well past the retirement grace, another can make progress.
            if let Some(index) = request_download_yield(root, self.signalled)? {
                self.signalled |= 1 << index;
                self.retry_yield = Some(Instant::now() + Duration::from_millis(250));
            } else {
                self.retry_yield = Some(Instant::now() + Duration::from_millis(10));
            }
        }
        Ok(None)
    }
}

fn cancelled_error() -> io::Error {
    io::Error::new(io::ErrorKind::Interrupted, "media connection cancelled")
}

#[cfg(test)]
fn acquire_in(root: &Path, foreground: bool, cancelled: impl Fn() -> bool) -> io::Result<File> {
    acquire_timed(root, foreground, cancelled, &mut BlockedTime::new(OriginWait::HostSlot))
}

fn acquire_timed(root: &Path, foreground: bool, cancelled: impl Fn() -> bool,
    wait: &mut BlockedTime) -> io::Result<File> {
    let deadline = Instant::now() + SLOT_TIMEOUT;
    let queue = Queue::for_directory(root);
    let ticket = queue.join(foreground);
    let mut scan = Scan::default();
    loop {
        if cancelled() { return Err(cancelled_error()); }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(io::Error::new(io::ErrorKind::TimedOut, "shared media slots busy"));
        }
        let mut line = queue.line.lock().expect("transfer queue");
        let first = line.pending.front() == Some(&(ticket.id, foreground));
        if first {
            if let Some(lease) = scan.try_acquire(root, foreground, &mut line)? {
                drop(line);
                return if cancelled() { Err(cancelled_error()) } else { Ok(lease) };
            }
        }
        // A local handoff wakes immediately. Kernel locks held by other
        // processes have no condvar, so only the head polls at high priority.
        let poll = if !first || !foreground { BACKGROUND_POLL }
            else if remaining > SLOT_TIMEOUT - Duration::from_millis(250) { FOREGROUND_POLL }
            else { Duration::from_millis(4) };
        let (_line, _) = wait.measure(|| queue.changed.wait_timeout(line, remaining.min(poll)))
            .expect("transfer queue");
    }
}

// FNV-1a matches MediaCooldown.hostKey in the Swift download transport.
pub fn host_key(host: &str) -> String {
    let hash = host.to_ascii_lowercase().bytes().fold(14695981039346656037_u64,
        |hash, byte| (hash ^ u64::from(byte)).wrapping_mul(1099511628211));
    format!("retry-{hash:x}")
}

fn epoch_time() -> Duration {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default()
}

// Swift reads epoch seconds as a Double and writes whole seconds. Accept
// both formats. Keep our own fractional seconds so a two-second delay
// cannot become three by rounding up or one by rounding down.
fn read_deadline(file: &File) -> Duration {
    let mut bytes = [0u8; 24];
    let Some(value) = file.read_at(&mut bytes, 0).ok()
        .and_then(|n| std::str::from_utf8(&bytes[..n]).ok()) else { return Duration::ZERO; };
    let (whole, fraction) = value.split_once('.').unwrap_or((value, ""));
    let Ok(seconds) = whole.parse::<u64>() else { return Duration::ZERO; };
    if fraction.len() > 9 || !fraction.bytes().all(|c| c.is_ascii_digit()) { return Duration::ZERO; }
    let nanos = fraction.parse::<u32>().unwrap_or(0) * 10u32.pow(9 - fraction.len() as u32);
    Duration::new(seconds, nanos)
}

pub(crate) fn record_backoff_for(host: &str, remaining: Duration) {
    let deadline = epoch_time().saturating_add(remaining);
    let Some(root) = directory() else { return };
    record_deadline(&root, host, deadline);
}

fn record_deadline(root: &Path, host: &str, deadline: Duration) {
    let Ok(file) = open_lock(root, &host_key(host)) else { return };
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) } != 0 { return; }
    if deadline > read_deadline(&file) {
        let text = format!("{}.{:09}", deadline.as_secs(), deadline.subsec_nanos());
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
    !matches!(try_lock(&file, libc::LOCK_SH), Ok(true)) || read_deadline(&file) > epoch_time()
}

pub fn respect_backoff(host: &str, cancelled: impl Fn() -> bool) -> io::Result<()> {
    let Some(root) = directory() else { return Ok(()) };
    wait_backoff(&root.join(host_key(host)), cancelled)
}

fn wait_backoff(path: &Path, cancelled: impl Fn() -> bool) -> io::Result<()> {
    let mut wait = BlockedTime::new(OriginWait::Cooldown);
    loop {
        if cancelled() { return Err(cancelled_error()); }
        let file = match OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW).open(path) {
            Ok(f) => f,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e),
        };
        // A suspended download writer must not make cancellation block in
        // flock. Never send until the completed deadline can be read.
        if !try_lock(&file, libc::LOCK_SH)? {
            drop(file);
            wait.measure(|| std::thread::sleep(Duration::from_millis(2)));
            continue;
        }
        let remaining = read_deadline(&file).saturating_sub(epoch_time());
        if remaining.is_zero() { return Ok(()); }
        drop(file);
        wait.measure(|| std::thread::sleep(remaining.min(Duration::from_millis(100))));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(name: &str) -> PathBuf {
        let path = std::env::temp_dir().join(format!("nvp-slots-{name}-{}", std::process::id()));
        std::fs::create_dir_all(&path).unwrap();
        path
    }

    #[test]
    fn shared_deadlines_keep_the_fractional_second_and_read_legacy_swift_values() {
        let root = fixture("precise-deadline");
        let host = "Media.Test";
        let path = root.join(host_key(host));
        std::fs::write(&path, "1700000000").unwrap();
        let file = File::open(&path).unwrap();
        assert_eq!(read_deadline(&file), Duration::from_secs(1_700_000_000));
        let policy = crate::origin::real_test_policy();
        let start = Duration::new(1_700_000_000, 378_123_456);
        for (key, retry) in [(7, Some(2)), (8, None)] {
            let until = policy.throttle(key, retry);
            record_deadline(&root, host, start + Duration::from_millis(until));
            let deadline = read_deadline(&file);
            assert_eq!(deadline - start, Duration::from_secs(2));
            let swift_seconds: f64 = std::fs::read_to_string(&path).unwrap().parse().unwrap();
            assert!((swift_seconds - deadline.as_secs_f64()).abs() < 0.000_001);
        }
        record_deadline(&root, "media.test", start + Duration::from_secs(1));
        assert_eq!(read_deadline(&file), start + Duration::from_secs(2));
        record_deadline(&root, host, start + Duration::from_secs(5));
        assert_eq!(read_deadline(&file), start + Duration::from_secs(5));
        drop(file);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn idle_reuse_can_pass_with_one_free_lease_but_never_bypasses_a_playback_waiter() {
        let root = fixture("idle-reuse");
        let held: Vec<_> = (0..3).map(|_| acquire_in(&root, true, || false).unwrap()).collect();
        assert_eq!(spare_slots(&root), 1);
        assert!(!room_in(&root, false));
        assert!(room_in(&root, true), "reusing a lease does not require a second spare");
        assert!(Scan::default().try_acquire(&root, false, &mut Line::default()).unwrap().is_none(),
            "a missed checkout cannot turn into a fresh dial on the last lease");
        let marker = open_lock(&root, "playback-waiting").unwrap();
        assert!(try_lock(&marker, libc::LOCK_EX).unwrap());
        assert!(!room_in(&root, true));
        drop(marker);
        assert_eq!(spare_slots(&root), 1);
        drop(held);
        assert_eq!(spare_slots(&root), 4);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn only_a_contended_transfer_slot_charges_blocked_time() {
        let root = fixture("blocked-time");
        let mut wait = BlockedTime::new(OriginWait::HostSlot);
        let held: Vec<_> = (0..4).map(|_| acquire_timed(&root, true, || false, &mut wait).unwrap()).collect();
        assert!(wait.elapsed.is_zero());
        let attempted = std::cell::Cell::new(false);
        let error = acquire_timed(&root, true, || attempted.replace(true), &mut wait).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::Interrupted);
        assert!(!wait.elapsed.is_zero());
        drop(held);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn suspended_cooldown_writer_cannot_strand_a_cancelled_open() {
        let path = fixture("backoff");
        let key = host_key("media.test");
        let writer = open_lock(&path, &key).unwrap();
        assert!(try_lock(&writer, libc::LOCK_EX).unwrap());
        let checked = std::cell::Cell::new(false);
        let result = wait_backoff(&path.join(&key), || checked.replace(true));
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::Interrupted);
        drop(writer);
        wait_backoff(&path.join(&key), || false).unwrap();
        std::fs::remove_dir_all(path).unwrap();
    }

    #[test]
    fn slot_open_error_returns_the_exclusive_waiter_to_the_queue() {
        let path = fixture("open-error");
        std::fs::create_dir(path.join(SLOTS[0])).unwrap();
        let queue = Queue::for_directory(&path);
        assert!(acquire_in(&path, true, || false).is_err());
        assert!(queue.line.lock().unwrap().pending.is_empty());
        let marker = open_lock(&path, "playback-waiting").unwrap();
        assert!(try_lock(&marker, libc::LOCK_EX).unwrap());
        drop(marker);
        std::fs::remove_dir(path.join(SLOTS[0])).unwrap();
        drop(acquire_in(&path, true, || false).unwrap());
        assert_eq!(spare_slots(&path), 4);
        std::fs::remove_dir_all(path).unwrap();
    }

    #[test]
    fn unresponsive_download_can_yield_to_another_watcher_without_double_signalling() {
        let path = fixture("second-watcher");
        let held: Vec<_> = (0..4).map(|_| acquire_in(&path, true, || false).unwrap()).collect();
        let watches: Vec<_> = (2..4).map(|index| {
            let watch = open_lock(&path, &format!("preempt-{index}")).unwrap();
            assert!(try_lock(&watch, libc::LOCK_SH).unwrap());
            watch
        }).collect();
        let mut line = Line::default();
        let mut scan = Scan::default();
        assert!(scan.try_acquire(&path, true, &mut line).unwrap().is_none());
        assert_eq!(scan.signalled, 1 << 3);
        assert_eq!(watches[0].metadata().unwrap().len(), 0);
        scan.retry_yield = Some(Instant::now());
        assert!(scan.try_acquire(&path, true, &mut line).unwrap().is_none());
        assert_eq!(scan.signalled, (1 << 3) | (1 << 2));
        assert_eq!(watches[0].metadata().unwrap().len(), 1);
        assert_eq!(spare_slots(&path), 0);
        drop((held, line, scan, watches));
        std::fs::remove_dir_all(path).unwrap();
    }

    #[test]
    fn startup_then_seek_take_the_next_leases_ahead_of_queued_hover() {
        let path = fixture("order");
        let mut held: Vec<_> = (0..4).map(|_| acquire_in(&path, true, || false).unwrap()).collect();
        let watcher = open_lock(&path, "preempt-3").unwrap();
        assert!(try_lock(&watcher, libc::LOCK_SH).unwrap());
        let marker = open_lock(&path, "playback-waiting").unwrap();
        let queue = Queue::for_directory(&path);
        let hover = queue.join(false);
        let startup = queue.join(true);
        let seek = queue.join(true);
        let mut scan = Scan::default();
        let take = |scan: &mut Scan, ticket: &Ticket<'_>, foreground| {
            let mut line = queue.line.lock().unwrap();
            assert_eq!(line.pending.front(), Some(&(ticket.id, foreground)));
            scan.try_acquire(&path, foreground, &mut line).unwrap()
        };
        assert!(take(&mut scan, &startup, true).is_none());
        assert_eq!(watcher.metadata().unwrap().len(), 1, "signal on the first scan");
        assert!(!try_lock(&marker, libc::LOCK_SH).unwrap());
        drop(watcher);
        held.pop();
        let first = take(&mut scan, &startup, true).unwrap();
        drop(startup);
        assert!(!try_lock(&marker, libc::LOCK_SH).unwrap(), "no download gap between waiters");
        held.pop();
        let second = take(&mut Scan::default(), &seek, true).unwrap();
        assert_eq!(spare_slots(&path), 0);
        drop(seek);
        assert!(try_lock(&marker, libc::LOCK_SH).unwrap());
        drop(marker);
        drop(first);
        assert!(take(&mut Scan::default(), &hover, false).is_none(), "last slot stays free");
        drop(second);
        let background = take(&mut Scan::default(), &hover, false).unwrap();
        assert_eq!(spare_slots(&path), 1);
        drop((hover, background, held, scan));
        assert_eq!(spare_slots(&path), 4);
        std::fs::remove_dir_all(path).unwrap();
    }

    #[test]
    fn play_promotes_a_waiting_warm_into_the_reserved_slot() {
        let path = fixture("warm-promotion");
        let held: Vec<_> = (0..3).map(|_| acquire_in(&path, true, || false).unwrap()).collect();
        let queue = Queue::for_directory(&path);
        let warm = Priority::warm();
        let scanned = std::cell::Cell::new(false);
        let lease = acquire_for(&path, warm.clone(), || {
            // The second check follows a complete scan with one slot free.
            if scanned.replace(true) && !warm.foreground() {
                assert_eq!(spare_slots(&path), 1);
                assert!(matches!(queue.line.lock().unwrap().pending.front(), Some((_, false))));
                warm.promote();
            }
            false
        }).unwrap();
        assert!(warm.foreground());
        assert_eq!(spare_slots(&path), 0);
        assert!(queue.line.lock().unwrap().pending.is_empty());
        drop((held, lease));
        assert_eq!(spare_slots(&path), 4);
        std::fs::remove_dir_all(path).unwrap();
    }

    #[test]
    fn cancellation_before_and_after_grant_releases_marker_and_slot() {
        let path = fixture("cancel");
        for occupied in [4, 0] {
            let held: Vec<_> = (0..occupied).map(|_| acquire_in(&path, true, || false).unwrap()).collect();
            let attempted = std::cell::Cell::new(false);
            let error = acquire_in(&path, true, || attempted.replace(true)).unwrap_err();
            assert_eq!(error.kind(), io::ErrorKind::Interrupted);
            let marker = open_lock(&path, "playback-waiting").unwrap();
            assert!(try_lock(&marker, libc::LOCK_EX).unwrap());
            assert!(!room_in(&path, false));
            assert!(!room_in(&path, true));
            assert_eq!(spare_slots(&path), 4 - occupied);
            drop(held);
        }
        assert!(room_in(&path, false));
        std::fs::remove_dir_all(path).unwrap();
    }

    #[test]
    fn concurrent_foreground_handoffs_never_issue_a_fifth_lease() {
        let path = fixture("contention");
        let held: Vec<_> = (0..3).map(|_| acquire_in(&path, true, || false).unwrap()).collect();
        let (send, receive) = mpsc::channel();
        let mut workers = Vec::new();
        for _ in 0..6 {
            let (send, path) = (send.clone(), path.clone());
            workers.push(std::thread::spawn(move || {
                send.send(acquire_in(&path, true, || false).unwrap()).unwrap();
            }));
        }
        drop(send);
        for _ in 0..workers.len() {
            let lease = receive.recv_timeout(Duration::from_secs(2)).unwrap();
            assert_eq!(spare_slots(&path), 0);
            assert!(receive.try_recv().is_err(), "only one contender can own the fourth slot");
            drop(lease);
        }
        for worker in workers { worker.join().unwrap(); }
        drop(held);
        assert_eq!(spare_slots(&path), 4);
        std::fs::remove_dir_all(path).unwrap();
    }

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
        let watcher = open_lock(&path, "preempt-0").unwrap();
        assert!(try_lock(&watcher, libc::LOCK_SH).unwrap());
        let started = Instant::now();
        retire_in(held.pop().unwrap(), Some(Queue::for_directory(&path)));
        let replacement = acquire_in(&path, true, || started.elapsed() >= Duration::from_secs(2));
        assert!(replacement.is_ok(), "the retiring slot should become available");
        assert!(started.elapsed() >= RETIREMENT_GRACE);
        assert_eq!(watcher.metadata().unwrap().len(), 0, "local retirement already makes room");
        drop(watcher);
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
