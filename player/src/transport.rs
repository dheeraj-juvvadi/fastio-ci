use std::hash::{Hash, Hasher};
use std::io::{self, Read, Write};
use std::net::{Shutdown, SocketAddr, TcpStream};
use std::os::fd::AsRawFd;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, Weak};
use std::time::{Duration, Instant};
use ureq::unversioned::transport::{
    Buffers, ConnectionDetails, Connector, Either, LazyBuffers, NextTimeout, Transport,
};

pub const SOCKET_CAP: usize = 3;

fn socket_cap(priority: u8) -> usize {
    if priority >= 2 { SOCKET_CAP } else { SOCKET_CAP - 1 }
}

fn can_preempt(priority: u8, request_scope: u64, generation: u64,
    held_priority: u8, held_scope: u64, held_generation: u64, busy: bool) -> bool {
    priority > held_priority || (priority == held_priority && (!busy ||
        (priority >= 2 && held_scope == request_scope && held_generation != 0 && held_generation < generation)))
}

thread_local! {
    static PREVIEW: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    // A hover admitted against a checked-in socket has no permission to
    // open a new one if playback wins checkout before ureq gets there.
    static REUSE_ONLY: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    static PRIORITY: std::cell::RefCell<Priority> =
        const { std::cell::RefCell::new(Priority::PLAYBACK) };
    static SPECULATIVE: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    static OWNER: std::cell::RefCell<Option<Arc<Cancellation>>> = const { std::cell::RefCell::new(None) };
    static GENERATION: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    static SCOPE: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    static PAUSABLE: std::cell::Cell<bool> = const { std::cell::Cell::new(true) };
    static ADMIT_CONN: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    static ADMIT_REQ: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

// A click can adopt a queued warm, an in-flight redirect walk, or a cache
// whose head is still waiting for a socket. Share that one-way promotion
// with the head thread without changing the priority of later prefetches.
#[derive(Clone, Debug)]
pub(crate) enum Priority {
    Fixed(u8),
    Warm(Arc<AtomicBool>),
}

impl Priority {
    pub(crate) const PLAYBACK: Self = Self::Fixed(2);
    pub(crate) fn warm() -> Self { Self::Warm(Arc::new(AtomicBool::new(false))) }

    pub(crate) fn promote(&self) {
        if let Self::Warm(promoted) = self {
            promoted.store(true, Ordering::Release);
            budget().changed.notify_all();
            crate::origin::policy().wake();
        }
    }

    pub(crate) fn level(&self) -> u8 {
        match self {
            Self::Fixed(level) => *level,
            Self::Warm(promoted) => if promoted.load(Ordering::Acquire) { 2 } else { 0 },
        }
    }

    pub(crate) fn foreground(&self) -> bool { self.level() >= 2 }

    // The opening head normally asks for playback pacing. A speculative
    // title gets it only when Play adopts that very preparation.
    pub(crate) fn for_request(level: u8) -> Self {
        match Self::current() {
            warm @ Self::Warm(_) if level == 2 => warm,
            _ => Self::Fixed(level),
        }
    }

    // Other speculative metadata can use foreground pacing to skip the
    // seek pause, but its socket must still yield to startup and seeks.
    fn for_socket() -> Self {
        if SPECULATIVE.with(std::cell::Cell::get) { Self::Fixed(priority().min(1)) }
        else { Self::current() }
    }

    pub(crate) fn current() -> Self { PRIORITY.with(|p| p.borrow().clone()) }

    pub(crate) fn run<T>(&self, operation: impl FnOnce() -> T) -> T {
        PRIORITY.with(|p| {
            let previous = p.replace(self.clone());
            let result = operation();
            p.replace(previous);
            result
        })
    }

    // Each gate queues by a fixed priority. On promotion, leave just the
    // pending queue and rejoin it once as playback. Never repeat a grant,
    // a dial, or a request that has already gone on the wire.
    pub(crate) fn admit<T, E>(&self, mut wait: impl FnMut(u8, &dyn Fn() -> bool) -> Result<T, E>)
        -> Result<T, E> {
        let initial = self.level();
        if matches!(self, Self::Fixed(_)) || initial >= 2 { return wait(initial, &|| false); }
        let requeue = std::cell::Cell::new(false);
        let changed = || {
            if self.foreground() { requeue.set(true); }
            requeue.get()
        };
        match wait(initial, &changed) {
            Err(_) if requeue.get() => wait(self.level(), &|| false),
            result => result,
        }
    }
}

#[derive(Debug, Default)]
pub struct Cancellation { cancelled: AtomicBool, sockets: Mutex<Vec<Weak<Socket>>> }

impl Cancellation {
    pub fn cancelled(&self) -> bool { self.cancelled.load(Ordering::Acquire) }

    pub fn cancel(&self) {
        if self.cancelled.swap(true, Ordering::AcqRel) { return; }
        let sockets = std::mem::take(&mut *self.sockets.lock().expect("owned sockets"));
        for socket in sockets.into_iter().filter_map(|socket| socket.upgrade()) {
            let owner = socket.owner.lock().expect("socket owner");
            if owner.as_ref().is_some_and(|owner| std::ptr::eq(owner.as_ptr(), self)) {
                socket.close();
            }
        }
        budget().changed.notify_all();
        crate::origin::policy().wake();
    }

    fn attach(self: &Arc<Self>, socket: &Arc<Socket>) {
        let mut owner = socket.owner.lock().expect("socket owner");
        // The same body reader can arrive here thousands of times. Register
        // only on ownership changes, including reuse of a pooled connection.
        if owner.as_ref().is_some_and(|entry| std::ptr::eq(entry.as_ptr(), self.as_ref())) { return; }
        *owner = Some(Arc::downgrade(self));
        let mut sockets = self.sockets.lock().expect("owned sockets");
        sockets.retain(|socket| socket.strong_count() > 0);
        if !sockets.iter().any(|entry| std::ptr::eq(entry.as_ptr(), socket.as_ref())) {
            sockets.push(Arc::downgrade(socket));
        }
        if self.cancelled() { drop(sockets); socket.close(); }
    }
}

pub fn owned<T>(owner: Arc<Cancellation>, operation: impl FnOnce() -> T) -> T {
    OWNER.with(|current| {
        let old = current.replace(Some(owner));
        let result = operation();
        current.replace(old);
        result
    })
}

fn cancelled() -> bool { OWNER.with(|owner| owner.borrow().as_ref().is_some_and(|owner| owner.cancelled())) }

pub(crate) fn current_cancellation() -> Option<Arc<Cancellation>> {
    OWNER.with(|owner| owner.borrow().clone())
}

/// User-directed reads can use up to three sockets, including the
/// playback connection. They stay preemptible at background priority.
/// The fourth shared transfer slot remains reserved for the player.
pub fn preview<T>(enabled: bool, operation: impl FnOnce() -> T) -> T {
    PREVIEW.with(|flag| {
        let old = flag.replace(enabled);
        let previous = REUSE_ONLY.with(|reuse| reuse.replace(false));
        let result = operation();
        REUSE_ONLY.with(|reuse| reuse.set(previous));
        flag.set(old);
        result
    })
}

pub(crate) fn preview_reuse_only(idle: bool) {
    REUSE_ONLY.with(|flag| flag.set(idle));
}

pub fn background<T>(operation: impl FnOnce() -> T) -> T {
    let was_speculative = SPECULATIVE.with(|speculative| speculative.replace(true));
    let result = Priority::Fixed(0).run(operation);
    SPECULATIVE.with(|speculative| speculative.set(was_speculative));
    result
}

pub fn scoped_generation<T>(generation: u64, operation: impl FnOnce() -> T) -> T {
    GENERATION.with(|current| {
        let old = current.replace(generation);
        let result = operation();
        current.set(old);
        result
    })
}

pub fn scoped_scope<T>(scope: u64, operation: impl FnOnce() -> T) -> T {
    SCOPE.with(|current| {
        let old = current.replace(scope);
        let result = operation();
        current.set(old);
        result
    })
}

/// The 30 s stand-down after a seek is for grid and prefetch probes. Metadata
/// (the head, the Cues/tail probe) and scrub-back reads are things mpv is
/// waiting on, so they skip that pause.
pub fn without_seek_pause<T>(operation: impl FnOnce() -> T) -> T {
    PAUSABLE.with(|pausable| {
        let old = pausable.replace(false);
        let result = operation();
        pausable.set(old);
        result
    })
}

/// The caller charged the request and either paid for a new connection or
/// restricted this send to pool reuse. Redirect hops pay their own gates.
pub fn preadmitted<T>(operation: impl FnOnce() -> T) -> T {
    ADMIT_CONN.with(|admitted| {
        let old_conn = admitted.replace(true);
        let old_req = ADMIT_REQ.with(|admitted| admitted.replace(true));
        let result = operation();
        admitted.set(old_conn);
        REUSE_ONLY.with(|reuse| reuse.set(false));
        ADMIT_REQ.with(|admitted| admitted.set(old_req));
        result
    })
}

pub fn preadmitted_request<T>(operation: impl FnOnce() -> T) -> T {
    ADMIT_REQ.with(|admitted| {
        let previous = admitted.replace(true);
        let result = operation();
        admitted.set(previous);
        result
    })
}

fn take_request_admission() -> bool {
    // A pooled first hop did not run SocketConnector. Its unused connection
    // exemption must not carry over to a redirect on another authority.
    ADMIT_CONN.with(|admitted| admitted.set(false));
    REUSE_ONLY.with(|reuse| reuse.set(false));
    ADMIT_REQ.with(|admitted| admitted.replace(false))
}

fn pausable() -> bool { PAUSABLE.with(std::cell::Cell::get) }

pub(crate) fn scope() -> u64 { SCOPE.with(std::cell::Cell::get) }

fn generation() -> u64 { GENERATION.with(std::cell::Cell::get) }

pub(crate) fn priority() -> u8 {
    PRIORITY.with(|p| p.borrow().level())
}

// A head can inherit playback pacing and a warm can be promoted. Neither
// makes a speculative operation a user-directed seek.
pub(crate) fn playhead_priority() -> bool {
    matches!(Priority::current(), Priority::Fixed(2))
        && !SPECULATIVE.with(std::cell::Cell::get) && !PREVIEW.with(std::cell::Cell::get)
}

pub fn scoped_priority<T>(level: u8, operation: impl FnOnce() -> T) -> T {
    Priority::for_request(level).run(operation)
}

#[derive(Debug, Default)]
struct BudgetState {
    sequence: usize,
    sockets: Vec<(usize, Weak<Socket>)>,
    waiting: Vec<(usize, u8)>,
}

impl BudgetState {
    fn cap(&self, priority: u8, preview: bool) -> usize {
        // A pending dial has no socket to interrupt yet. Allow an assist or
        // an interactive preview into the third position only when playback
        // can already reclaim a connected socket. Three cold background
        // requests must never sit in the kernel lease queue ahead of play.
        if (priority == 1 || preview) && self.sockets.iter().any(|(_, entry)| {
            entry.upgrade().is_some_and(|socket| !socket.closed.load(Ordering::Acquire)
                && (!socket.busy.load(Ordering::Acquire)
                    || !socket.priority.lock().expect("socket priority").foreground()))
        }) { SOCKET_CAP } else { socket_cap(priority) }
    }
}

#[derive(Debug, Default)]
pub struct Budget {
    state: Mutex<BudgetState>,
    changed: Condvar,
    peak: AtomicUsize,
}

impl Budget {
    #[cfg(test)]
    fn acquire(&self, priority: u8, generation: u64) -> Result<usize, ureq::Error> {
        self.acquire_unless(priority, generation, cancelled)
    }

    fn acquire_unless(&self, priority: u8, generation: u64, obsolete: impl Fn() -> bool)
        -> Result<usize, ureq::Error> {
        let mut state = self.state.lock().expect("socket budget");
        let waiting_since = Instant::now();
        let mut logged_at = waiting_since;
        let preview = PREVIEW.with(std::cell::Cell::get);
        // A hover may be eligible for a spare socket that ordinary prefetch
        // cannot use. Both still rank below assist and user playback.
        let rank = if priority == 0 { u8::from(preview) } else { priority.saturating_add(1) };
        state.sequence += 1;
        let id = state.sequence;
        let position = state.waiting.partition_point(|&(_, level)| level >= rank);
        state.waiting.insert(position, (id, rank));
        if generation != 0 && state.waiting.len() > 1 { self.changed.notify_all(); }
        loop {
            if obsolete() {
                state.waiting.retain(|&(entry, _)| entry != id);
                self.changed.notify_all();
                return Err(ureq::Error::ConnectionFailed);
            }
            let cap = state.cap(priority, preview);
            let first = state.waiting.first() == Some(&(id, rank));
            if first && state.sockets.len() < cap {
                state.waiting.remove(0);
                state.sockets.push((id, Weak::new()));
                self.peak.fetch_max(state.sockets.len(), Ordering::Relaxed);
                if !state.waiting.is_empty() { self.changed.notify_all(); }
                return Ok(id);
            }
            // Close an idle lease before interrupting an active body. Within
            // each tier reclaim the lowest priority, newest socket first.
            // A seek in a different scope can be the only waiter eligible
            // to supersede its own previous generation.
            let victim = state.sockets.iter().rev()
                .filter_map(|(_, socket)| socket.upgrade())
                .filter_map(|socket| {
                    if socket.closed.load(Ordering::Acquire) { return None; }
                    let busy = socket.busy.load(Ordering::Acquire);
                    let held = socket.priority.lock().expect("socket priority").level();
                    // Only a scope-specific generation replacement may jump
                    // an equal-priority waiter. Ordinary reclamation is FIFO.
                    let replacement = priority >= 2 && held == priority && busy && state.sockets.len() >= cap;
                    if !(first || replacement) { return None; }
                    can_preempt(priority, scope(), generation, held, socket.scope.load(Ordering::Relaxed),
                        socket.generation.load(Ordering::Relaxed), busy).then_some(((busy, held), socket))
                }).min_by_key(|(rank, _)| *rank);
            if let Some((_, socket)) = victim {
                if socket.closed.swap(true, Ordering::AcqRel) { continue; }
                if !first {
                    // This waiter superseded its own scope. An unrelated
                    // earlier opener cannot take the reclaimed position.
                    state.waiting.retain(|&(entry, _)| entry != id);
                    state.waiting.insert(0, (id, rank));
                }
                drop(state);
                socket.finish_close();
                state = self.state.lock().expect("socket budget");
            } else {
                let (next, _) = self.changed.wait_timeout(state, Duration::from_millis(100))
                    .expect("socket budget");
                state = next;
                if logged_at.elapsed() >= Duration::from_secs(5) {
                    logged_at = Instant::now();
                    let wait_ms = waiting_since.elapsed().as_millis() as u64;
                    eprintln!("nvp: socket-wait gen={generation} wait_ms={wait_ms} live={}",
                        state.sockets.len());
                }
            }
        }
    }

    fn release(&self, id: usize) {
        self.state.lock().expect("socket budget").sockets.retain(|(entry, _)| *entry != id);
        self.changed.notify_all();
    }

    pub fn live(&self) -> usize {
        self.state.lock().expect("socket budget").sockets.len()
    }

    pub fn peak(&self) -> usize {
        self.peak.load(Ordering::Relaxed)
    }
}

pub fn budget() -> &'static Arc<Budget> {
    static BUDGET: OnceLock<Arc<Budget>> = OnceLock::new();
    BUDGET.get_or_init(|| Arc::new(Budget::default()))
}

#[derive(Debug)]
pub(crate) struct Socket {
    transport: Mutex<Option<TcpStream>>,
    shutdown: Mutex<Option<TcpStream>>,
    busy: AtomicBool,
    // Retain a warm's promotion through a pending response. Checkout
    // replaces the entire priority so a pooled socket cannot inherit it.
    priority: Mutex<Priority>,
    generation: AtomicU64,
    scope: AtomicU64,
    closed: AtomicBool,
    id: usize,
    node: u64,
    pool: u64,
    idle_since_ms: AtomicU64,
    permit: Mutex<Option<OriginLease>>,
    owner: Mutex<Option<Weak<Cancellation>>>,
    budget: Arc<Budget>,
}

// ureq pools by scheme and authority within one agent. A playback scope
// has its own seek agent. Do not retain URL paths, queries or user info.
pub(crate) fn pool_key(uri: &ureq::http::Uri) -> u64 {
    let mut hash = std::collections::hash_map::DefaultHasher::new();
    uri.scheme().hash(&mut hash);
    uri.authority().hash(&mut hash);
    hash.finish()
}

impl Socket {
    pub(crate) fn is_busy(&self) -> bool { self.busy.load(Ordering::Acquire) }

    pub(crate) fn idle_for(&self, requested_scope: u64, pool: u64) -> bool {
        if self.pool != pool || self.is_busy() || self.closed.load(Ordering::Acquire)
            || self.scope.load(Ordering::Relaxed) != requested_scope
            || crate::origin::now_ms().saturating_sub(self.idle_since_ms.load(Ordering::Relaxed)) >= 60_000 {
            return false;
        }
        // A peer may have closed a checked-in socket. Never block on a
        // concurrent checkout, and leave the final decision to ureq.
        self.transport.try_lock().is_ok_and(|stream| stream.as_ref().is_some_and(|stream|
            matches!(peek_now(stream), Err(error) if error.kind() == io::ErrorKind::WouldBlock)))
            && !self.is_busy() && !self.closed.load(Ordering::Acquire)
    }

    fn close(&self) {
        if !self.closed.swap(true, Ordering::AcqRel) { self.finish_close(); }
    }

    fn finish_close(&self) {
        eprintln!("nvp: tcp-close id={} live_before={}", self.id, self.budget.live());
        let mut interrupted = self.busy.load(Ordering::Acquire);
        if let Some(stream) = self.shutdown.lock().expect("socket shutdown").take() {
            if interrupted {
                // EOF from the peer already ended this stream.
                interrupted = !matches!(peek_now(&stream), Ok(0));
            }
            let _ = stream.shutdown(Shutdown::Both);
        }
        self.transport.lock().expect("socket transport").take();
        let permit = self.permit.lock().expect("origin permit").take();
        // Pooled sockets keep their lease. An interrupted socket keeps just
        // the shared slot past local shutdown, without blocking the caller.
        if let Some(OriginLease { _host, _shared }) = permit {
            drop(_host);
            if let Some(lease) = _shared {
                if interrupted { crate::transfer_slots::retire_interrupted(lease); }
            }
        }
        self.budget.release(self.id);
    }
}

#[derive(Debug)]
pub struct SocketConnector {
    pub budget: Arc<Budget>,
}

impl Default for SocketConnector {
    fn default() -> Self {
        Self { budget: budget().clone() }
    }
}

#[derive(Debug)]
struct OriginLease {
    _host: crate::origin::ConnectionPermit,
    _shared: Option<std::fs::File>,
}

// A per-call nonblocking peek does not change O_NONBLOCK on the duplicate
// descriptor used to interrupt a concurrent read. An idle HTTP socket must
// have neither a queued byte nor EOF.
fn peek_now(stream: &TcpStream) -> io::Result<usize> {
    let mut byte = 0u8;
    loop {
        // SAFETY: stream owns a valid fd and byte is writable for one byte.
        let result = unsafe {
            libc::recv(stream.as_raw_fd(), (&mut byte as *mut u8).cast(), 1,
                libc::MSG_PEEK | libc::MSG_DONTWAIT)
        };
        if result >= 0 { return Ok(result as usize); }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted { return Err(error); }
    }
}

fn configure_tcp(stream: &TcpStream) -> io::Result<()> {
    stream.set_nodelay(true)?;
    // Idle seek sockets are pooled for 60 s. Keep their NAT mapping warm
    // without an HTTP ping or another request admission. Kernel keepalive is
    // best effort: an unsupported option must not tear down a good socket.
    let set = |level, option, value: libc::c_int| {
        // SAFETY: the fd is live and both integer options take a c_int.
        unsafe {
            libc::setsockopt(stream.as_raw_fd(), level, option,
                (&value as *const libc::c_int).cast(), std::mem::size_of_val(&value) as libc::socklen_t)
        };
    };
    set(libc::SOL_SOCKET, libc::SO_KEEPALIVE, 1);
    #[cfg(target_os = "linux")]
    set(libc::IPPROTO_TCP, libc::TCP_KEEPIDLE, 30);
    #[cfg(target_os = "macos")]
    set(libc::IPPROTO_TCP, libc::TCP_KEEPALIVE, 30);
    Ok(())
}

fn obsolete(policy: &crate::origin::Policy) -> bool {
    let generation = generation();
    cancelled() || (generation != 0 && policy.is_superseded(scope(), generation))
}

fn before_send_error(policy: &crate::origin::Policy, error: impl Into<ureq::Error>) -> ureq::Error {
    if obsolete(policy) { crate::origin::cancelled_before_send() } else { error.into() }
}

fn note_network_error(policy: &crate::origin::Policy, node: u64, error: &io::Error) {
    let reason = match error.kind() {
        io::ErrorKind::ConnectionRefused => "connection refused",
        io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock => "network timeout",
        io::ErrorKind::ConnectionReset | io::ErrorKind::ConnectionAborted
            | io::ErrorKind::BrokenPipe => "connection reset",
        _ => return,
    };
    policy.block(node, reason);
}

/// Validate the final response of a ranged media GET before promoting its
/// authority. A partial JSON/error page or a range at the wrong offset
/// must never qualify an API or a redirector for playback pacing.
pub(crate) fn valid_media_range(headers: &ureq::http::HeaderMap, offset: u64) -> bool {
    if headers.get_all("content-range").iter().count() != 1
        || headers.get_all("content-length").iter().count() > 1
        || headers.get_all("content-type").iter().count() > 1
        || headers.contains_key("location")
        || headers.get_all("content-encoding").iter().count() > 1
        || headers.get_all("transfer-encoding").iter().count() > 1
        || headers.get_all("content-encoding").iter().any(|v| !v.as_bytes().eq_ignore_ascii_case(b"identity"))
        || headers.get("transfer-encoding").is_some_and(|v|
            headers.contains_key("content-length") || !v.as_bytes().eq_ignore_ascii_case(b"chunked")) {
        return false;
    }
    if let Some(value) = headers.get("content-type") {
        let Ok(value) = value.to_str() else { return false; };
        let kind = value.split(';').next().unwrap_or("").trim();
        let Some((family, subtype)) = kind.split_once('/') else { return false; };
        if subtype.is_empty() || !(family.eq_ignore_ascii_case("video") || family.eq_ignore_ascii_case("audio")
            || ["application/octet-stream", "binary/octet-stream", "application/x-matroska",
                "application/mp4", "application/ogg", "application/force-download"]
                .iter().any(|allowed| kind.eq_ignore_ascii_case(allowed))) { return false; }
    }
    let Some(value) = headers.get("content-range").and_then(|v| v.to_str().ok()) else { return false; };
    let Some((unit, range)) = value.trim().split_once(' ') else { return false; };
    let Some((span, total)) = range.trim().split_once('/') else { return false; };
    let Some((first, last)) = span.split_once('-') else { return false; };
    let number = |field: &str| field.bytes().all(|c| c.is_ascii_digit())
        .then(|| field.parse::<u64>().ok()).flatten();
    let (Some(first), Some(last), Some(total)) = (number(first), number(last), number(total))
        else { return false; };
    unit.eq_ignore_ascii_case("bytes") && first == offset && first <= last && last < total
        && headers.get("content-length").is_none_or(|v| v.to_str().ok()
            .and_then(|s| number(s.trim())) == Some(last - first + 1))
}

fn respect_backoff(policy: &crate::origin::Policy, host: &str, node: u64) -> Result<(), ureq::Error> {
    // A cooldown observed by a sibling download also ends clean seek pacing.
    // Reading back our own lease must not keep extending the minute
    // of pressure with each attempted retry.
    if crate::transfer_slots::cooling_down(host) && policy.provider_ready(node) {
        policy.note_pressure(node);
    }
    crate::transfer_slots::respect_backoff(host, || obsolete(policy))
        .map_err(|error| before_send_error(policy, error))
}

struct Target<'a> {
    proxy: Option<&'a ureq::Proxy>,
    addresses: Vec<SocketAddr>,
    node: u64,
    // None only when the caller already paid for both starts.
    dial_file: Option<u64>,
}

// Keep the resolver's first choice. If that family is unreachable the
// second attempt should try the other family, even with many AAAA records.
fn ordered_addresses<'a>(addresses: impl IntoIterator<Item = &'a SocketAddr>) -> Vec<SocketAddr> {
    let mut candidates = Vec::new();
    for &address in addresses {
        if !candidates.contains(&address) { candidates.push(address); }
    }
    if let Some(first) = candidates.first() {
        if let Some(other) = candidates.iter().position(|addr| addr.is_ipv4() != first.is_ipv4()) {
            candidates[1..=other].rotate_right(1);
        }
    }
    candidates
}

// DNS, provider cooldowns and rate waits must not occupy a socket
// reservation or evict an active reader.
fn prepare_connection<'a>(policy: &crate::origin::Policy, details: &'a ConnectionDetails)
    -> Result<Target<'a>, ureq::Error> {
    if ADMIT_CONN.with(std::cell::Cell::get) && REUSE_ONLY.with(std::cell::Cell::get) {
        return Err(ureq::Error::ConnectionFailed);
    }
    let host = details.uri.host().unwrap_or("");
    let node = crate::origin::key(details.uri);
    respect_backoff(policy, host, node)?;
    let proxy = details.config.proxy().filter(|proxy| {
        matches!(proxy.protocol(), ureq::ProxyProtocol::Socks5 | ureq::ProxyProtocol::Socks5h)
            && !proxy.is_no_proxy(details.uri)
    });
    let addresses = match proxy {
        Some(proxy) => ordered_addresses(&details.resolver.resolve(proxy.uri(), details.config, details.timeout)?),
        None => ordered_addresses(&details.addrs),
    };
    if obsolete(policy) { return Err(crate::origin::cancelled_before_send()); }
    let dial_file = if ADMIT_CONN.with(|admitted| admitted.replace(false)) {
        if !policy.provider_ready(node) { return Err(ureq::Error::ConnectionFailed); }
        None
    } else {
        let file = crate::origin::file_identity(&details.uri.to_string());
        let start = crate::origin::Start::CheckDial { request: !ADMIT_REQ.with(std::cell::Cell::get) };
        Priority::current().admit(|level, changed| policy.pace(scope(), node, file, start,
            level == 0, pausable(), generation(), crate::origin::is_torbox_media_host(host),
            || cancelled() || changed()))?;
        Some(file)
    };
    Ok(Target { proxy, addresses, node, dial_file })
}

// Try distinct resolver answers serially under one TCP deadline and one
// lease. A bad first address must not block a healthy dual-stack origin.
fn dial_addresses<T>(addresses: &[SocketAddr], deadline: Instant,
    mut dial: impl FnMut(&SocketAddr, Duration) -> io::Result<T>) -> io::Result<T> {
    let mut failure = io::Error::from(io::ErrorKind::ConnectionRefused);
    for (index, address) in addresses.iter().enumerate() {
        if cancelled() { return Err(io::ErrorKind::Interrupted.into()); }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() { return Err(io::ErrorKind::TimedOut.into()); }
        // Give the first SYN one retransmission when an alternative exists.
        // Leave the full remaining budget to a single or final address.
        let timeout = if index + 1 < addresses.len() {
            Duration::from_millis(1250).min(remaining / 2).max(Duration::from_nanos(1))
        } else { remaining };
        match dial(address, timeout) {
            Ok(stream) => return Ok(stream),
            Err(error) => failure = error,
        }
    }
    Err(failure)
}

#[derive(Debug)]
enum DialError {
    Recheck,
    Failed(ureq::Error),
}

impl From<ureq::Error> for DialError {
    fn from(error: ureq::Error) -> Self { Self::Failed(error) }
}

impl From<io::Error> for DialError {
    fn from(error: io::Error) -> Self { Self::Failed(error.into()) }
}

fn connect_with(policy: &Arc<crate::origin::Policy>, details: &ConnectionDetails, target: Target<'_>)
    -> Result<(TcpStream, OriginLease), DialError> {
    let Target { proxy, addresses, node, mut dial_file } = target;
    if addresses.is_empty() { return Err(ureq::Error::ConnectionFailed.into()); }
    let permit = Priority::current().admit(|level, changed| policy.acquire_connection(scope(), node, level,
        generation(), || cancelled() || changed()))?;
    let shared = crate::transfer_slots::acquire(Priority::for_socket(), || obsolete(policy))
        .map_err(|error| before_send_error(policy, error))?;
    if obsolete(policy) { return Err(crate::origin::cancelled_before_send().into()); }
    if !policy.provider_ready(node) { return Err(ureq::Error::ConnectionFailed.into()); }
    // Start the clock after admission, including any interrupted-slot grace.
    let timeout = Duration::from_secs(5).min(*details.timeout.after);
    if timeout.is_zero() { return Err(ureq::Error::Timeout(details.timeout.reason).into()); }
    let host = details.uri.host().unwrap_or("?");
    let deadline = Instant::now() + timeout;
    let result = dial_addresses(&addresses, deadline, |address, timeout| {
        // Only a failed connect may try the next address. A lost admission
        // ends the whole attempt before any SYN, without blocking the node.
        if obsolete(policy) { return Ok(Err(DialError::Failed(crate::origin::cancelled_before_send()))); }
        if let Some(file) = dial_file.take() {
            let start = crate::origin::Start::TryDial { request: !ADMIT_REQ.with(std::cell::Cell::get) };
            match Priority::current().admit(|level, changed| policy.pace(scope(), node, file, start,
                level == 0, pausable(), generation(), crate::origin::is_torbox_media_host(host),
                || cancelled() || changed())) {
                Ok(true) => {}
                Ok(false) => return Ok(Err(DialError::Recheck)),
                Err(error) => return Ok(Err(DialError::Failed(error))),
            }
        }
        let started = Instant::now();
        let result = TcpStream::connect_timeout(address, timeout);
        let ms = started.elapsed().as_secs_f64() * 1000.0;
        match &result {
            Ok(_) => eprintln!("nvp: tcp-connect addr={address} host={host} ms={ms:.0} live={}", budget().live()),
            Err(error) => eprintln!("nvp: tcp-connect-failed addr={address} host={host} ms={ms:.0} err={error}"),
        }
        result.map(Ok)
    });
    let mut stream = result.inspect_err(|error| {
        if !obsolete(policy) { note_network_error(policy, node, error); }
    })??;
    if obsolete(policy) { return Err(crate::origin::cancelled_before_send().into()); }
    configure_tcp(&stream)?;
    if let Some(proxy) = proxy {
        socks5(&mut stream, details.uri, proxy, deadline).map_err(|error| {
            if error.kind() == io::ErrorKind::TimedOut { ureq::Error::Timeout(details.timeout.reason) }
            else { error.into() }
        })?;
        stream.set_read_timeout(None)?;
        stream.set_write_timeout(None)?;
    }
    Ok((stream, OriginLease { _host: permit, _shared: shared }))
}

// SOCKS greeting, optional authentication and CONNECT share the TCP clock.
// In particular, a fragmented proxy reply cannot restart a five-second
// timeout for each byte. No response body uses these handshake limits.
struct Handshake<'a> {
    stream: &'a mut TcpStream,
    deadline: Instant,
}

impl Handshake<'_> {
    fn remaining(&self) -> io::Result<Duration> {
        if cancelled() { return Err(io::ErrorKind::ConnectionAborted.into()); }
        let left = self.deadline.saturating_duration_since(Instant::now());
        if left.is_zero() { return Err(io::ErrorKind::TimedOut.into()); }
        Ok(left)
    }

    fn write_all(&mut self, mut bytes: &[u8]) -> io::Result<()> {
        while !bytes.is_empty() {
            self.stream.set_write_timeout(Some(self.remaining()?))?;
            match self.stream.write(bytes) {
                Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
                Ok(n) => bytes = &bytes[n..],
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(error),
            }
        }
        Ok(())
    }

    fn read_exact(&mut self, mut bytes: &mut [u8]) -> io::Result<()> {
        while !bytes.is_empty() {
            // The socket has not yet been registered with its owner, so a
            // cancelled startup cannot rely on shutdown to interrupt this read.
            self.stream.set_read_timeout(Some(self.remaining()?.min(Duration::from_millis(100))))?;
            match self.stream.read(bytes) {
                Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
                Ok(n) => bytes = &mut bytes[n..],
                Err(error) if matches!(error.kind(), io::ErrorKind::Interrupted |
                    io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock) => continue,
                Err(error) => return Err(error),
            }
        }
        Ok(())
    }
}

fn socks5(stream: &mut TcpStream, uri: &ureq::http::Uri, proxy: &ureq::Proxy,
    deadline: Instant) -> std::io::Result<()> {
    let mut stream = Handshake { stream, deadline };
    let authenticated = proxy.username().is_some();
    stream.write_all(&[5, 1, if authenticated { 2 } else { 0 }])?;
    let mut reply = [0u8; 2];
    stream.read_exact(&mut reply)?;
    if reply != [5, if authenticated { 2 } else { 0 }] {
        return Err(std::io::Error::other("SOCKS authentication rejected"));
    }
    if authenticated {
        let username = proxy.username().unwrap_or("").as_bytes();
        let password = proxy.password().unwrap_or("").as_bytes();
        if username.len() > 255 || password.len() > 255 {
            return Err(std::io::Error::other("SOCKS credentials too long"));
        }
        let mut auth = vec![1, username.len() as u8];
        auth.extend_from_slice(username);
        auth.push(password.len() as u8);
        auth.extend_from_slice(password);
        stream.write_all(&auth)?;
        stream.read_exact(&mut reply)?;
        if reply != [1, 0] {
            return Err(std::io::Error::other("SOCKS authentication rejected"));
        }
    }
    let host = uri.host().ok_or_else(|| std::io::Error::other("missing origin host"))?;
    if host.len() > 255 {
        return Err(std::io::Error::other("SOCKS host too long"));
    }
    let mut request = vec![5, 1, 0, 3, host.len() as u8];
    request.extend_from_slice(host.as_bytes());
    request.extend_from_slice(&uri.port_u16().unwrap_or(if uri.scheme_str() == Some("https") {
        443
    } else { 80 }).to_be_bytes());
    stream.write_all(&request)?;
    let mut header = [0u8; 4];
    stream.read_exact(&mut header)?;
    if header[0] != 5 || header[1] != 0 {
        return Err(std::io::Error::other("SOCKS connection rejected"));
    }
    let address_len = match header[3] {
        1 => 4,
        4 => 16,
        3 => { stream.read_exact(&mut reply[..1])?; reply[0] as usize }
        _ => return Err(std::io::Error::other("invalid SOCKS response")),
    };
    let mut discard = [0u8; 257];
    stream.read_exact(&mut discard[..address_len + 2])
}

impl<In: Transport> Connector<In> for SocketConnector {
    type Out = Either<In, SocketTransport>;

    fn connect(&self, details: &ConnectionDetails, chained: Option<In>)
        -> Result<Option<Self::Out>, ureq::Error> {
        if let Some(transport) = chained {
            return Ok(Some(Either::A(transport)));
        }
        let policy = crate::origin::policy_for(scope());
        let (id, stream, permit) = loop {
            let target = prepare_connection(&policy, details)
                .map_err(|error| before_send_error(&policy, error))?;
            let id = Priority::for_socket().admit(|level, changed|
                self.budget.acquire_unless(level, generation(), || obsolete(&policy) || changed()))
                .map_err(|error| before_send_error(&policy, error))?;
            match connect_with(&policy, details, target) {
                Ok((stream, permit)) => break (id, stream, permit),
                // Another request spent the last start while we queued.
                // Release every lease before returning to the pacing wait.
                Err(DialError::Recheck) => self.budget.release(id),
                Err(DialError::Failed(error)) => {
                    self.budget.release(id);
                    return Err(before_send_error(&policy, error));
                }
            }
        };
        let shutdown = match stream.try_clone() {
            Ok(shutdown) => shutdown,
            Err(error) => { drop(stream); self.budget.release(id); return Err(error.into()); }
        };
        let socket = Arc::new(Socket {
            transport: Mutex::new(Some(stream)),
            shutdown: Mutex::new(Some(shutdown)),
            busy: AtomicBool::new(true), priority: Mutex::new(Priority::for_socket()),
            generation: AtomicU64::new(generation()),
            scope: AtomicU64::new(scope()),
            closed: AtomicBool::new(false), id, node: crate::origin::key(details.uri),
            pool: pool_key(details.uri), idle_since_ms: AtomicU64::new(0),
            permit: Mutex::new(Some(permit)), owner: Mutex::new(None), budget: self.budget.clone(),
        });
        if let Some(lease) = socket.permit.lock().expect("origin permit").as_ref() {
            lease._host.attach_socket(&socket);
        }
        if let Some((_, entry)) = self.budget.state.lock().expect("socket budget")
            .sockets.iter_mut().find(|(entry, _)| *entry == id) {
            *entry = Arc::downgrade(&socket);
            self.budget.changed.notify_all();
        }
        OWNER.with(|owner| { if let Some(owner) = owner.borrow().as_ref() { owner.attach(&socket); } });
        Ok(Some(Either::B(SocketTransport { socket, buffers: LazyBuffers::new(65536, 16384),
            read_timeout: None, write_timeout: None, reused: false })))
    }
}

impl Socket {
    fn note_error(&self, error: &std::io::Error, reused: bool) {
        if self.closed.load(Ordering::Acquire) || cancelled() { return; }
        // A server can close an idle HTTP connection between peek and the
        // next response. Leave that race to the cache's bounded fresh-socket
        // retry. Once a response is in progress, a real mid-body reset
        // counts as one transport failure just like a fresh dial failure.
        if reused && !matches!(error.kind(), io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock) { return; }
        let policy = crate::origin::policy_for(self.scope.load(Ordering::Relaxed));
        note_network_error(&policy, self.node, error);
    }
}

#[derive(Debug)]
pub struct SocketTransport {
    socket: Arc<Socket>,
    buffers: LazyBuffers,
    read_timeout: Option<Duration>,
    write_timeout: Option<Duration>,
    reused: bool,
}

impl Drop for SocketTransport {
    fn drop(&mut self) { self.socket.close(); }
}

impl Transport for SocketTransport {
    fn buffers(&mut self) -> &mut dyn Buffers { &mut self.buffers }

    fn transmit_output(&mut self, amount: usize, timeout: NextTimeout) -> Result<(), ureq::Error> {
        OWNER.with(|owner| { if let Some(owner) = owner.borrow().as_ref() { owner.attach(&self.socket); } });
        if cancelled() || self.socket.closed.load(Ordering::Acquire) { return Err(ureq::Error::ConnectionFailed); }
        if !self.socket.busy.load(Ordering::Acquire) {
            // Serialize pool checkout with victim selection. A socket opened
            // by the initial probe may now belong to a different cache scope.
            let _state = self.socket.budget.state.lock().expect("socket budget");
            if self.socket.closed.load(Ordering::Acquire) { return Err(ureq::Error::ConnectionFailed); }
            *self.socket.priority.lock().expect("socket priority") = Priority::for_socket();
            self.socket.generation.store(generation(), Ordering::Relaxed);
            self.socket.scope.store(scope(), Ordering::Relaxed);
            self.socket.busy.store(true, Ordering::Release);
            self.reused = true;
        }
        let mut guard = self.socket.transport.lock().expect("socket transport");
        let transport = guard.as_mut().ok_or(ureq::Error::ConnectionFailed)?;
        let next = timeout.not_zero().map(|duration| *duration);
        if self.write_timeout != next {
            transport.set_write_timeout(next)?;
            self.write_timeout = next;
        }
        transport.write_all(&self.buffers.output()[..amount]).map_err(|error| {
            self.socket.note_error(&error, self.reused);
            if matches!(error.kind(), std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock) {
                ureq::Error::Timeout(timeout.reason)
            } else { error.into() }
        })
    }

    fn await_input(&mut self, timeout: NextTimeout) -> Result<bool, ureq::Error> {
        OWNER.with(|owner| { if let Some(owner) = owner.borrow().as_ref() { owner.attach(&self.socket); } });
        if cancelled() || self.socket.closed.load(Ordering::Acquire) { return Err(ureq::Error::ConnectionFailed); }
        let mut guard = self.socket.transport.lock().expect("socket transport");
        let transport = guard.as_mut().ok_or(ureq::Error::ConnectionFailed)?;
        let next = timeout.not_zero().map(|duration| *duration);
        if self.read_timeout != next {
            transport.set_read_timeout(next)?;
            self.read_timeout = next;
        }
        let amount = transport.read(self.buffers.input_append_buf()).map_err(|error| {
            self.socket.note_error(&error, self.reused);
            if matches!(error.kind(), std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock) {
                ureq::Error::Timeout(timeout.reason)
            } else { ureq::Error::from(error) }
        })?;
        if amount > 0 { self.reused = false; }
        self.buffers.input_appended(amount);
        Ok(amount > 0)
    }

    fn is_open(&mut self) -> bool {
        let open = self.socket.transport.lock().expect("socket transport")
            .as_ref().is_some_and(|stream| matches!(peek_now(stream),
                Err(error) if error.kind() == io::ErrorKind::WouldBlock));
        if open { self.socket.owner.lock().expect("socket owner").take(); }
        let _state = self.socket.budget.state.lock().expect("socket budget");
        if open && self.socket.is_busy() {
            self.socket.idle_since_ms.store(crate::origin::now_ms(), Ordering::Relaxed);
            self.socket.busy.store(false, Ordering::Release);
        }
        self.socket.budget.changed.notify_all();
        open && !self.socket.closed.load(Ordering::Acquire)
    }
}

#[derive(Debug, Default)]
pub struct RequestConnector;

impl<In: Transport> Connector<In> for RequestConnector {
    type Out = RequestTransport<In>;

    fn connect(&self, details: &ConnectionDetails, chained: Option<In>)
        -> Result<Option<Self::Out>, ureq::Error> {
        Ok(chained.map(|inner| RequestTransport { inner,
            host: details.uri.host().unwrap_or("").to_owned(), node: crate::origin::key(details.uri),
            file: crate::origin::file_identity(&details.uri.to_string()) }))
    }
}

#[derive(Debug)]
pub struct RequestTransport<In: Transport> { inner: In, host: String, node: u64, file: u64 }

impl<In: Transport> Transport for RequestTransport<In> {
    fn buffers(&mut self) -> &mut dyn Buffers { self.inner.buffers() }

    fn transmit_output(&mut self, amount: usize, timeout: NextTimeout) -> Result<(), ureq::Error> {
        let output = &self.inner.buffers().output()[..amount];
        if output.starts_with(b"GET ") || output.starts_with(b"HEAD ") {
            let policy = crate::origin::policy_for(scope());
            respect_backoff(&policy, &self.host, self.node)?;
            if obsolete(&policy) { return Err(crate::origin::cancelled_before_send()); }
            if ADMIT_REQ.with(std::cell::Cell::get) && REUSE_ONLY.with(std::cell::Cell::get)
                && (policy.foreground_waiting(scope(), 0) || !crate::transfer_slots::room_with_idle(true)) {
                return Err(ureq::Error::ConnectionFailed);
            }
            if !take_request_admission() {
                Priority::current().admit(|level, changed| policy.acquire_with_pacing(scope(), self.node,
                    self.file, false, level == 0, pausable(), generation(),
                    crate::origin::is_torbox_media_host(&self.host), || cancelled() || changed()))?;
            } else if !policy.provider_ready(self.node) {
                return Err(ureq::Error::ConnectionFailed);
            }
            crate::metrics::issued();
        }
        self.inner.transmit_output(amount, timeout)
    }

    fn await_input(&mut self, timeout: NextTimeout) -> Result<bool, ureq::Error> {
        self.inner.await_input(timeout)
    }

    fn is_open(&mut self) -> bool { self.inner.is_open() }

    fn is_tls(&self) -> bool { self.inner.is_tls() }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn socket_priority() -> u8 { Priority::for_socket().level() }

    #[test]
    fn only_a_single_aligned_media_range_is_proof_of_a_playback_host() {
        let mut headers = ureq::http::HeaderMap::new();
        assert!(!valid_media_range(&headers, 0));
        headers.insert("content-range", "bytes 7-10/100".parse().unwrap());
        assert!(valid_media_range(&headers, 7), "a chunked response need not declare its length");
        headers.insert("content-length", "4".parse().unwrap());
        headers.insert("content-type", "Video/MP4; profile=main".parse().unwrap());
        assert!(valid_media_range(&headers, 7));
        assert!(!valid_media_range(&headers, 0));
        for (name, value) in [
            ("content-type", "application/json"), ("content-type", "text/html"),
            ("content-type", "multipart/byteranges"), ("content-range", "bytes 7-100/100"),
            ("content-range", "bytes 7-6/100"), ("content-range", "bytes 7-10/*"),
            ("content-range", "bytes 7-18446744073709551615/100"), ("content-range", "pages 7-10/100"),
            ("content-length", "5"), ("content-encoding", "gzip"), ("transfer-encoding", "chunked"),
            ("location", "https://redirect.invalid/"),
        ] {
            let mut invalid = headers.clone();
            invalid.insert(name, value.parse().unwrap());
            assert!(!valid_media_range(&invalid, 7), "{name} {value}");
        }
        headers.append("content-range", "bytes 7-10/100".parse().unwrap());
        assert!(!valid_media_range(&headers, 7));
    }

    #[test]
    fn a_seek_fenced_while_waiting_for_http_never_dials_or_loses_the_sentinel() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let address = listener.local_addr().unwrap();
        let uri: ureq::http::Uri = format!("http://{address}/media").parse().unwrap();
        let scope = 11_000_000 + u64::from(address.port());
        let host = crate::origin::key(&uri);
        let file = crate::origin::file_identity(&uri.to_string());
        let policy = crate::origin::real_test_policy();
        crate::origin::install_test_policy(scope, policy.clone());
        for _ in 0..4 {
            policy.acquire(scope, host, file, false, false, false, 1, || false).unwrap();
        }
        let budget = Arc::new(Budget::default());
        let agent = ureq::Agent::with_parts(
            ureq::Agent::config_builder().proxy(None).timeout_global(Some(Duration::from_secs(2))).build(),
            SocketConnector { budget: budget.clone() }.chain(RequestConnector),
            ureq::unversioned::resolver::DefaultResolver::default(),
        );
        let waiter = std::thread::spawn(move || {
            scoped_scope(scope, || scoped_generation(1, || {
                let request = agent.get(uri.to_string()).header("Range", "bytes=10-11");
                crate::metrics::request(request, 10, 2).err()
            }))
        });
        let until = Instant::now() + Duration::from_secs(2);
        while policy.wait_remaining(scope, None).0.is_none() {
            assert!(Instant::now() < until, "never reached the HTTP gate");
            std::thread::yield_now();
        }
        policy.commit_seek(scope, crate::origin::new_seek_fence());
        let error = waiter.join().unwrap().unwrap();
        assert!(matches!(error, ureq::Error::Io(ref e)
            if e.kind() == io::ErrorKind::Interrupted && e.to_string() == "cancelled-before-send"));
        assert_eq!(listener.accept().unwrap_err().kind(), io::ErrorKind::WouldBlock);
        assert_eq!(budget.peak(), 0);
        assert_eq!(policy.held_connections(), 0);
        assert_eq!(policy.charged_connections(host), 0);
        assert_eq!(policy.wait_remaining(scope, None), (None, None));
        crate::origin::remove_test_policy(scope);
    }

    #[test]
    fn a_cancelled_preadmitted_get_preserves_the_terminal_error() {
        let mut transport = RequestTransport {
            inner: TlsInner { buffers: LazyBuffers::new(1024, 1024) },
            host: "fixture.invalid".into(), node: 73, file: 41,
        };
        transport.buffers().output()[..4].copy_from_slice(b"GET ");
        let timeout = NextTimeout {
            after: ureq::unversioned::transport::time::Duration::from_secs(1),
            reason: ureq::Timeout::Connect,
        };
        let owner = Arc::new(Cancellation::default());
        owner.cancel();
        let result = owned(owner, || preadmitted(|| transport.transmit_output(4, timeout)));
        assert!(matches!(result, Err(ureq::Error::Io(ref e))
            if e.kind() == io::ErrorKind::Interrupted && e.to_string() == "cancelled-before-send"));
    }

    #[test]
    fn read_ahead_cannot_evict_warm_seek_socket_or_take_last_live_slot() {
        assert_eq!(socket_cap(0), SOCKET_CAP - 1);
        assert_eq!(socket_cap(2), SOCKET_CAP);
        assert!(!can_preempt(0, 7, 3, 2, 7, 1, false));
        assert!(!can_preempt(0, 7, 3, 2, 7, 1, true));
        assert!(can_preempt(2, 7, 3, 0, 8, 1, true));
        assert!(can_preempt(2, 7, 3, 2, 7, 2, true));
        assert!(!can_preempt(2, 7, 3, 2, 8, 2, true));
        assert!(!can_preempt(1, 7, 3, 2, 7, 2, true), "assist cannot replace playback");
        assert!(!can_preempt(2, 7, 3, 2, 7, 0, true), "generation zero is the opening header");
    }

    #[test]
    fn speculative_metadata_keeps_its_pacing_but_yields_the_socket() {
        assert_eq!(socket_priority(), 2);
        background(|| {
            assert_eq!(socket_priority(), 0);
            scoped_priority(2, || {
                assert_eq!(priority(), 2);
                assert_eq!(socket_priority(), 1);
                assert!(can_preempt(2, 12, 0, socket_priority(), 9, 0, true));
            });
        });
        assert_eq!(socket_priority(), 2);
    }

    #[test]
    fn warming_head_cannot_claim_the_last_slot_until_play_promotes_its_wait() {
        let warm = Priority::warm();
        let head = warm.run(Priority::current);
        let mut levels = Vec::new();
        head.run(|| scoped_priority(2, || {
            let held = Priority::for_socket();
            assert_eq!(socket_priority(), 0);
            assert!(!held.foreground());
            held.admit(|level, changed| {
                levels.push(level);
                assert!(!changed());
                if level < 2 {
                    warm.promote();
                    assert!(changed());
                    return Err(());
                }
                Ok(())
            }).unwrap();
            assert_eq!(socket_priority(), 2);
            assert!(held.foreground(), "an admitted head inherits the click too");
        }));
        assert_eq!(levels, [0, 2]);
        assert_eq!(socket_priority(), 2);
        // Prefetch on the same cache remains speculative after Play.
        background(|| assert_eq!(socket_priority(), 0));
    }

    #[test]
    fn a_pooled_first_hop_cannot_donate_its_admission_to_a_redirect() {
        preadmitted(|| {
            assert!(ADMIT_CONN.with(std::cell::Cell::get));
            assert!(take_request_admission());
            assert!(!ADMIT_CONN.with(std::cell::Cell::get));
            assert!(!take_request_admission());
        });
    }

    #[test]
    fn dual_stack_fallback_uses_one_deadline_and_stops_on_success() {
        let addresses = [
            SocketAddr::from(([0, 0, 0, 0, 0, 0, 0, 1], 443)),
            SocketAddr::from(([127, 0, 0, 1], 443)),
            SocketAddr::from(([127, 0, 0, 2], 443)),
        ];
        let mut attempts = Vec::new();
        let result = dial_addresses(&addresses, Instant::now() + Duration::from_secs(5), |addr, timeout| {
            attempts.push(*addr);
            assert!(timeout <= Duration::from_millis(1250));
            if addr.is_ipv6() { return Err(io::ErrorKind::ConnectionRefused.into()); }
            Ok(*addr)
        }).unwrap();
        assert_eq!(result, addresses[1]);
        assert_eq!(attempts, &addresses[..2]);
        let expired = dial_addresses(&addresses, Instant::now(), |_, _| -> io::Result<()> {
            panic!("deadline expired before dialing");
        });
        assert_eq!(expired.unwrap_err().kind(), io::ErrorKind::TimedOut);
    }

    #[test]
    fn resolver_duplicates_do_not_delay_the_alternate_address_family() {
        let primary: SocketAddr = "[::1]:443".parse().unwrap();
        let backup: SocketAddr = "[::2]:443".parse().unwrap();
        let alternate: SocketAddr = "127.0.0.1:443".parse().unwrap();
        let addresses = [primary, primary, backup, alternate, backup];
        assert_eq!(ordered_addresses(&addresses), [primary, alternate, backup]);
        assert_eq!(ordered_addresses(&[alternate, alternate]), [alternate]);
    }

    #[test]
    fn cancelled_fallback_never_dials_the_next_address() {
        let owner = Arc::new(Cancellation::default());
        let mut attempts = 0;
        let addresses = [SocketAddr::from(([127, 0, 0, 1], 443)), SocketAddr::from(([127, 0, 0, 2], 443))];
        let result = owned(owner.clone(), || dial_addresses(&addresses, Instant::now() + Duration::from_secs(5),
            |_, _| -> io::Result<()> {
                attempts += 1;
                owner.cancel();
                Err(io::ErrorKind::TimedOut.into())
            }));
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::Interrupted);
        assert_eq!(attempts, 1);
    }

    #[test]
    fn pool_peek_preserves_blocking_mode_and_pending_bytes() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut stream = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let (mut peer, _) = listener.accept().unwrap();
        configure_tcp(&stream).unwrap();
        assert!(stream.nodelay().unwrap());
        stream.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        assert_eq!(peek_now(&stream).unwrap_err().kind(), io::ErrorKind::WouldBlock);
        peer.write_all(b"m").unwrap();
        peer.shutdown(Shutdown::Write).unwrap();
        let mut byte = [0];
        assert_eq!(stream.peek(&mut byte).unwrap(), 1);
        assert_eq!(peek_now(&stream).unwrap(), 1);
        stream.read_exact(&mut byte).unwrap();
        assert_eq!(byte, *b"m");
        assert_eq!(stream.read(&mut byte).unwrap(), 0);
        assert_eq!(peek_now(&stream).unwrap(), 0);
        assert_eq!(unsafe { libc::fcntl(stream.as_raw_fd(), libc::F_GETFL) } & libc::O_NONBLOCK, 0);
    }

    #[test]
    fn handshake_deadline_and_cancel_apply_before_the_next_proxy_exchange() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut stream = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let (mut peer, _) = listener.accept().unwrap();
        peer.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let mut handshake = Handshake { stream: &mut stream, deadline: Instant::now() + Duration::from_secs(2) };
        handshake.write_all(&[5, 1, 0]).unwrap();
        let mut greeting = [0; 3];
        peer.read_exact(&mut greeting).unwrap();
        assert_eq!(greeting, [5, 1, 0]);
        peer.write_all(&[5, 0]).unwrap();
        let mut reply = [0; 2];
        handshake.read_exact(&mut reply).unwrap();
        assert_eq!(reply, [5, 0]);
        handshake.deadline = Instant::now();
        assert_eq!(handshake.write_all(&[1]).unwrap_err().kind(), io::ErrorKind::TimedOut);
        let owner = Arc::new(Cancellation::default());
        owner.cancel();
        handshake.deadline = Instant::now() + Duration::from_secs(2);
        let error = owned(owner, || handshake.read_exact(&mut reply)).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::ConnectionAborted);
    }

    #[test]
    fn background_live_budget_leaves_an_immediate_foreground_slot() {
        let budget = Budget::default();
        let first = budget.acquire(0, 0).unwrap();
        let second = budget.acquire(0, 0).unwrap();
        assert_eq!(budget.live(), socket_cap(0));
        let foreground = budget.acquire(2, 1).unwrap();
        assert_eq!(budget.live(), SOCKET_CAP);
        for id in [first, second, foreground] { budget.release(id); }
    }

    #[test]
    fn pending_hover_dials_cannot_consume_the_last_startup_reservation() {
        let budget = Budget::default();
        let a = preview(true, || budget.acquire(0, 0)).unwrap();
        let b = preview(true, || budget.acquire(0, 0)).unwrap();
        {
            let state = budget.state.lock().unwrap();
            assert_eq!(state.cap(0, true), 2);
            assert_eq!(state.cap(1, false), 2);
            assert_eq!(state.cap(2, false), 3);
        }
        let play = budget.acquire(2, 0).unwrap();
        assert_eq!(budget.live(), SOCKET_CAP);
        for id in [a, b, play] { budget.release(id); }
    }

    #[test]
    fn queued_seek_wins_a_release_before_an_older_background_waiter() {
        let budget = Arc::new(Budget::default());
        let held: Vec<_> = (0..SOCKET_CAP).map(|_| budget.acquire(2, 0).unwrap()).collect();
        let (send, receive) = std::sync::mpsc::channel();
        let mut workers = Vec::new();
        for level in [0, 2] {
            let (waiting, send) = (budget.clone(), send.clone());
            workers.push(std::thread::spawn(move || {
                let id = waiting.acquire(level, 1).unwrap();
                send.send((level, id)).unwrap();
            }));
            let until = Instant::now() + Duration::from_secs(2);
            while budget.state.lock().unwrap().waiting.len() != workers.len() {
                assert!(Instant::now() < until, "waiter never queued");
                std::thread::yield_now();
            }
        }
        budget.release(held[1]);
        budget.release(held[2]);
        let (level, seek) = receive.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_eq!(level, 2);
        assert!(receive.try_recv().is_err(), "background must leave the last socket free");
        budget.release(seek);
        let (level, background) = receive.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_eq!(level, 0);
        budget.release(background);
        budget.release(held[0]);
        for worker in workers { worker.join().unwrap(); }
        assert_eq!(budget.live(), 0);
        assert!(budget.state.lock().unwrap().waiting.is_empty());
    }

    #[test]
    fn request_only_admission_never_exempts_a_new_connection() {
        assert!(!ADMIT_CONN.with(|admitted| admitted.get()));
        preadmitted_request(|| {
            assert!(!ADMIT_CONN.with(|admitted| admitted.get()));
            assert!(ADMIT_REQ.with(|admitted| admitted.replace(false)));
            assert!(!ADMIT_REQ.with(|admitted| admitted.replace(false)));
        });
        assert!(!ADMIT_REQ.with(|admitted| admitted.get()));
    }

    #[test]
    fn completed_seek_socket_survives_cancellation_and_reuses_without_connection_charge() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let (release, released) = std::sync::mpsc::sync_channel(1);
        let server = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            stream.set_read_timeout(Some(std::time::Duration::from_secs(2))).unwrap();
            let mut reader = std::io::BufReader::new(stream);
            let mut requests = Vec::new();
            for offset in [0, 104857600] {
                let mut request = String::new();
                loop {
                    let mut line = String::new();
                    assert!(std::io::BufRead::read_line(&mut reader, &mut line).unwrap() > 0);
                    request.push_str(&line);
                    if line == "\r\n" { break; }
                }
                requests.push(request);
                write!(reader.get_mut(), "HTTP/1.1 206 Partial Content\r\nContent-Length: 1\r\nContent-Range: bytes {offset}-{offset}/200000000\r\n\r\nx").unwrap();
            }
            released.recv_timeout(std::time::Duration::from_secs(2)).unwrap();
            requests
        });
        let budget = Arc::new(Budget::default());
        let policy = crate::origin::real_test_policy();
        let scope = address.port() as u64 + 1_000_000;
        crate::origin::install_test_policy(scope, policy.clone());
        let agent = ureq::Agent::with_parts(
            ureq::Agent::config_builder().proxy(None).max_idle_connections(1)
                .max_idle_connections_per_host(1).timeout_global(Some(std::time::Duration::from_secs(2))).build(),
            SocketConnector { budget: budget.clone() }.chain(RequestConnector),
            ureq::unversioned::resolver::DefaultResolver::default(),
        );
        let uri: ureq::http::Uri = format!("http://{address}/media").parse().unwrap();
        let first = Arc::new(Cancellation::default());
        let second = Arc::new(Cancellation::default());
        for (generation, owner) in [(1, first.clone()), (2, second.clone())] {
            let offset = if generation == 1 { 0 } else { 104857600 };
            policy.block(crate::origin::key(&uri), "connection reset");
            assert!(policy.provider_ready(crate::origin::key(&uri)), "the previous 206 reset the failure count");
            let mut response = scoped_scope(scope, || scoped_generation(generation,
                || owned(owner.clone(), || crate::metrics::request(agent.get(uri.to_string())
                    .header("Range", &format!("bytes={offset}-{offset}")), offset, 1)))).unwrap();
            let socket = budget.state.lock().unwrap().sockets[0].1.upgrade().unwrap();
            assert_eq!(socket.generation.load(Ordering::Relaxed), generation);
            assert!(policy.is_media_host(&uri));
            assert_eq!(policy.busy_connections(), 1);
            assert!(!policy.has_idle_socket(scope, &uri));
            if generation == 2 {
                first.cancel();
                assert!(!socket.closed.load(Ordering::Acquire), "old owner cannot cancel a reused socket");
            }
            let mut bytes = Vec::new();
            owned(owner.clone(), || response.reader().read_to_end(&mut bytes)).unwrap();
            assert_eq!(bytes, b"x");
            owner.cancel();
            assert!(!socket.closed.load(Ordering::Acquire), "clean EOF detaches the completed owner");
            if generation == 1 {
                for _ in 0..5 {
                    policy.acquire(scope, crate::origin::key(&uri),
                        crate::origin::file_identity(&uri.to_string()), true, false, false, 0, || false).unwrap();
                }
            }
            assert_eq!(policy.charged_connections(crate::origin::key(&uri)), 6,
                "far seek reuses the socket even with the connection-rate window exhausted");
            assert_eq!(policy.held_connections(), 1, "idle socket still holds its permit");
            assert_eq!(policy.busy_connections(), 0, "drained socket is free for checkout");
            assert!(policy.has_idle_socket(scope, &uri));
            assert!(!policy.has_idle_socket(scope + 1, &uri), "other caches have separate agents");
            let different_scheme = format!("https://{address}/media").parse().unwrap();
            assert!(!policy.has_idle_socket(scope, &different_scheme));
        }
        assert_eq!(policy.test_priorities(), vec![2]);
        drop(agent);
        release.send(()).unwrap();
        let requests = server.join().unwrap();
        assert!(requests[0].contains("bytes=0-0"));
        assert!(requests[1].contains("bytes=104857600-104857600"));
        assert_eq!(budget.live(), 0);
        assert_eq!(policy.held_connections(), 0);
        crate::origin::remove_test_policy(scope);
    }

    #[test]
    fn preparation_cancellation_is_inherited_and_restored() {
        let previous = current_cancellation();
        let owner = Arc::new(Cancellation::default());
        owned(owner.clone(), || {
            assert!(Arc::ptr_eq(&current_cancellation().unwrap(), &owner));
            let nested = Arc::new(Cancellation::default());
            owned(nested.clone(), || {
                assert!(Arc::ptr_eq(&current_cancellation().unwrap(), &nested));
            });
            assert!(Arc::ptr_eq(&current_cancellation().unwrap(), &owner));
        });
        match (previous, current_cancellation()) {
            (None, None) => {}
            (Some(first), Some(second)) => assert!(Arc::ptr_eq(&first, &second)),
            _ => panic!("preparation owner leaked"),
        }
    }

    #[test]
    fn background_priority_survives_nested_request_scopes_and_restores() {
        let initial = priority();
        background(|| {
            assert_eq!(priority(), 0);
            scoped_scope(7, || scoped_generation(3, || without_seek_pause(|| {
                assert_eq!(priority(), 0);
                scoped_priority(2, || assert_eq!(priority(), 2));
                assert_eq!(priority(), 0);
            })));
        });
        assert_eq!(priority(), initial);
    }

    #[derive(Debug)]
    struct TlsInner { buffers: LazyBuffers }

    impl Transport for TlsInner {
        fn buffers(&mut self) -> &mut dyn Buffers { &mut self.buffers }
        fn transmit_output(&mut self, _amount: usize, _timeout: NextTimeout) -> Result<(), ureq::Error> { Ok(()) }
        fn await_input(&mut self, _timeout: NextTimeout) -> Result<bool, ureq::Error> { Ok(false) }
        fn is_open(&mut self) -> bool { true }
        fn is_tls(&self) -> bool { true }
    }

    #[test]
    fn request_transport_forwards_tls_from_inner_transport() {
        let wrapper = RequestTransport {
            inner: TlsInner { buffers: LazyBuffers::new(1024, 1024) }, host: String::new(),
            node: 0,
            file: 0,
        };
        assert!(wrapper.is_tls());
    }

    #[test]
    fn a_new_cooldown_blocks_a_preadmitted_pooled_request() {
        let scope = 9_100_000;
        let policy = crate::origin::real_test_policy();
        crate::origin::install_test_policy(scope, policy.clone());
        let mut transport = RequestTransport {
            inner: TlsInner { buffers: LazyBuffers::new(1024, 1024) },
            host: "fixture.invalid".into(), node: 73, file: 41,
        };
        transport.buffers().output()[..4].copy_from_slice(b"GET ");
        let timeout = NextTimeout {
            after: ureq::unversioned::transport::time::Duration::from_secs(1),
            reason: ureq::Timeout::Connect,
        };
        let result = scoped_scope(scope, || preadmitted(|| {
            policy.throttle(73, Some(60));
            transport.transmit_output(4, timeout)
        }));
        assert!(result.is_err());
        assert_eq!(policy.held_connections(), 0);
        crate::origin::remove_test_policy(scope);
    }

    fn fail(_: &ConnectionDetails) -> Result<Box<dyn Transport>, ureq::Error> {
        Err(ureq::Error::ConnectionFailed)
    }

    #[test]
    fn one_connection_is_charged_per_socket_not_per_address() {
        let policy = crate::origin::test_policy_with_cap(4);
        let uri: ureq::http::Uri = "http://origin.test/media".parse().unwrap();
        let config = ureq::Agent::config_builder().proxy(None).build();
        let resolver = ureq::unversioned::resolver::DefaultResolver::default();
        let addrs = ureq::unversioned::resolver::ResolvedSocketAddrs::from_fn(|_| {
            std::net::SocketAddr::from(([127, 0, 0, 1], 0))
        });
        let details = ConnectionDetails {
            uri: &uri,
            addrs,
            config: &config,
            request_level: false,
            resolver: &resolver,
            now: ureq::unversioned::transport::time::Instant::now(),
            timeout: NextTimeout {
                after: ureq::unversioned::transport::time::Duration::from_secs(1),
                reason: ureq::Timeout::Connect,
            },
            current_time: std::sync::Arc::new(
                ureq::unversioned::transport::time::Instant::now),
            run_connector: std::sync::Arc::new(fail),
        };
        preview(true, || {
            preview_reuse_only(true);
            assert!(preadmitted(|| prepare_connection(&policy, &details)).is_err(),
                "a lost pool checkout cannot use a request-only grant to dial");
            assert!(!REUSE_ONLY.with(std::cell::Cell::get));
        });
        assert_eq!(policy.charged_connections(crate::origin::key(&uri)), 0);
        let mut target = prepare_connection(&policy, &details).unwrap();
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        target.addresses = vec![SocketAddr::from(([127, 0, 0, 1], 0)), listener.local_addr().unwrap()];
        let (stream, lease) = connect_with(&policy, &details, target).unwrap();
        assert_eq!(stream.peer_addr().unwrap(), listener.local_addr().unwrap());
        assert!(policy.provider_ready(crate::origin::key(&uri)));
        assert_eq!(policy.held_connections(), 1);
        assert_eq!(policy.test_priorities(), vec![2]);
        drop((stream, lease));
        assert_eq!(policy.charged_connections(crate::origin::key(&uri)), 1,
            "one request must not spend a connection per resolved address");
        assert_eq!(policy.held_connections(), 0);
    }

    #[test]
    fn a_stale_idle_socket_does_not_blacklist_the_node_before_a_fresh_attempt() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let budget = Arc::new(Budget::default());
        let scope = 9_000_000 + u64::from(listener.local_addr().unwrap().port());
        let policy = crate::origin::real_test_policy();
        crate::origin::install_test_policy(scope, policy.clone());
        let socket = test_socket(&budget, &listener, 2, scope, 1);
        let reset = io::Error::from(io::ErrorKind::ConnectionReset);
        socket.note_error(&reset, true);
        assert!(policy.provider_ready(socket.node));
        socket.note_error(&reset, false);
        assert!(policy.provider_ready(socket.node), "the first real reset can retry immediately");
        socket.note_error(&io::ErrorKind::TimedOut.into(), false);
        assert!(!policy.provider_ready(socket.node));
        assert_eq!(policy.status(socket.node), (Some("network timeout"), 1));
        policy.clear_block(socket.node);
        socket.note_error(&io::ErrorKind::Interrupted.into(), false);
        socket.note_error(&io::ErrorKind::ConnectionRefused.into(), false);
        assert!(policy.provider_ready(socket.node), "local cancellation did not count as a strike");
        socket.close();
        socket.note_error(&reset, false);
        assert!(policy.provider_ready(socket.node), "shutdown must not penalize the host");
        crate::origin::remove_test_policy(scope);
    }

    #[test]
    fn socket_budget_includes_idle_drained_and_preempted_connections() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        std::thread::spawn(move || {
            for stream in listener.incoming().take(12) {
                std::thread::spawn(move || {
                    let mut stream = stream.unwrap();
                    let mut request = [0u8; 4096];
                    while stream.read(&mut request).unwrap_or(0) > 0 {
                        if stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nx").is_err() {
                            break;
                        }
                    }
                });
            }
        });
        let budget = Arc::new(Budget::default());
        let mut agents = Vec::new();
        for _ in 0..SOCKET_CAP + 2 {
            let agent = ureq::Agent::with_parts(
                ureq::Agent::config_builder().proxy(None).build(),
                SocketConnector { budget: budget.clone() },
                ureq::unversioned::resolver::DefaultResolver::default(),
            );
            let body = agent.get(format!("http://{address}/")).call().unwrap()
                .body_mut().read_to_vec().unwrap();
            assert_eq!(body, b"x");
            assert!(budget.live() <= SOCKET_CAP);
            agents.push(agent);
        }
        assert_eq!(budget.peak(), SOCKET_CAP);
        assert_eq!(budget.live(), SOCKET_CAP);
        drop(agents);
        assert_eq!(budget.live(), 0);
    }

    #[test]
    fn closing_a_stalled_socket_releases_its_permit_and_budget() {
        let policy = crate::origin::test_policy_with_cap(1);
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let stream = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let permit = policy.acquire_connection(0, 7, 2, 0, || false).unwrap();
        let budget = Arc::new(Budget::default());
        let id = budget.acquire(0, 0).unwrap();
        let socket = Arc::new(Socket {
            permit: Mutex::new(Some(OriginLease { _host: permit, _shared: None })), owner: Mutex::new(None),
            shutdown: Mutex::new(Some(stream.try_clone().unwrap())),
            transport: Mutex::new(Some(stream)),
            busy: AtomicBool::new(true), priority: Mutex::new(Priority::Fixed(0)),
            generation: AtomicU64::new(0),
            scope: AtomicU64::new(0), closed: AtomicBool::new(false), id, node: 7, budget: budget.clone(),
            pool: 0, idle_since_ms: AtomicU64::new(0),
        });
        budget.state.lock().unwrap().sockets.last_mut().unwrap().1 = Arc::downgrade(&socket);
        assert_eq!(policy.held_connections(), 1);
        socket.close();
        assert_eq!(policy.held_connections(), 0, "idle shutdown must drop the permit");
        assert_eq!(budget.live(), 0);
        assert!(policy.acquire_connection(0, 7, 2, 0, || false).is_ok());
    }

    #[test]
    fn cancelled_socket_budget_wait_does_not_need_a_notification() {
        let budget = Arc::new(Budget::default());
        for _ in 0..SOCKET_CAP { budget.acquire(2, 0).unwrap(); }
        let owner = Arc::new(Cancellation::default());
        let waiting = budget.clone();
        let cancel = owner.clone();
        let (sender, receiver) = std::sync::mpsc::sync_channel(1);
        let waiter = std::thread::spawn(move || {
            let result = owned(cancel, || waiting.acquire(2, 0));
            let _ = sender.send(result.is_err());
        });
        owner.cancel();
        assert!(receiver.recv_timeout(std::time::Duration::from_secs(1)).unwrap());
        waiter.join().unwrap();
    }

    fn test_socket(budget: &Arc<Budget>, listener: &std::net::TcpListener, priority: u8,
        scope: u64, generation: u64) -> Arc<Socket> {
        let stream = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let uri = format!("http://localhost:{}/media", listener.local_addr().unwrap().port()).parse().unwrap();
        let id = budget.acquire(2, 0).unwrap();
        let socket = Arc::new(Socket {
            permit: Mutex::new(None), owner: Mutex::new(None),
            shutdown: Mutex::new(Some(stream.try_clone().unwrap())),
            transport: Mutex::new(Some(stream)), busy: AtomicBool::new(true),
            priority: Mutex::new(Priority::Fixed(priority)), generation: AtomicU64::new(generation),
            scope: AtomicU64::new(scope), closed: AtomicBool::new(false), id, node: crate::origin::key(&uri),
            budget: budget.clone(), pool: pool_key(&uri), idle_since_ms: AtomicU64::new(0),
        });
        budget.state.lock().unwrap().sockets.last_mut().unwrap().1 = Arc::downgrade(&socket);
        socket
    }

    #[test]
    fn idle_permits_allow_two_helpers_and_a_warm_hover_without_spending_another_dial() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let scope = 9_200_000 + u64::from(listener.local_addr().unwrap().port());
        let uri = format!("http://localhost:{}/other?mint=2", listener.local_addr().unwrap().port()).parse().unwrap();
        let host = crate::origin::key(&uri);
        let budget = Arc::new(Budget::default());
        let policy = crate::origin::real_test_policy();
        let sockets: Vec<_> = (0..SOCKET_CAP).map(|_| {
            let socket = test_socket(&budget, &listener, 2, scope, 1);
            let permit = policy.acquire_connection(scope, host, 2, 1, || false).unwrap();
            permit.attach_socket(&socket);
            *socket.permit.lock().unwrap() = Some(OriginLease { _host: permit, _shared: None });
            socket
        }).collect();
        assert_eq!(policy.busy_connections(), 3);
        assert!(!policy.media_lane_ready(scope, host));
        assert!(!policy.try_frame(scope, &uri, 9, 1));
        for socket in &sockets[1..] {
            socket.idle_since_ms.store(crate::origin::now_ms(), Ordering::Relaxed);
            socket.busy.store(false, Ordering::Release);
        }
        assert_eq!(policy.held_connections_for(host), 3);
        assert_eq!(policy.busy_connections_for(host), 1);
        assert!(policy.media_lane_ready(scope, host));
        assert!(policy.has_idle_socket(scope, &uri));
        assert!(!policy.has_idle_socket(scope + 1, &uri));
        // Even an ordinary (unverified) host can reuse an existing TCP
        // connection when no new dial can be admitted this minute.
        for _ in 0..6 {
            policy.acquire(scope, host, 9, true, false, false, 1, || false).unwrap();
        }
        preview(true, || {
            assert!(!policy.admit_frame(scope + 1, &uri, 9, 1, || false));
            assert!(policy.admit_frame(scope, &uri, 9, 1, || false));
            assert!(REUSE_ONLY.with(std::cell::Cell::get));
            preadmitted(|| assert!(take_request_admission()));
            assert!(!REUSE_ONLY.with(std::cell::Cell::get));
        });
        assert_eq!(policy.charged_connections(host), 6);
        sockets[1].busy.store(true, Ordering::Release);
        assert!(policy.media_lane_ready(scope, host));
        sockets[2].busy.store(true, Ordering::Release);
        assert_eq!(policy.busy_connections_for(host), 3);
        assert!(!policy.media_lane_ready(scope, host));
        assert_eq!(budget.peak(), SOCKET_CAP);
        for socket in sockets { socket.close(); }
        assert_eq!(policy.held_connections(), 0);
        assert_eq!(budget.live(), 0);
    }

    #[test]
    fn first_frame_reclaims_idle_background_before_interrupting_a_live_body() {
        let budget = Arc::new(Budget::default());
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let idle = test_socket(&budget, &listener, 0, 7, 0);
        idle.busy.store(false, Ordering::Release);
        let playing = test_socket(&budget, &listener, 2, 8, 1);
        let hover = test_socket(&budget, &listener, 0, 7, 0);
        let urgent = budget.acquire(2, 0).unwrap();
        assert!(idle.closed.load(Ordering::Acquire));
        assert!(!hover.closed.load(Ordering::Acquire));
        assert!(!playing.closed.load(Ordering::Acquire));
        budget.release(urgent);
        playing.close();
        hover.close();
        assert_eq!(budget.live(), 0);
    }

    #[test]
    fn urgent_closes_newest_background_socket_before_reusing_its_slot() {
        let budget = Arc::new(Budget::default());
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let sockets: Vec<_> = (0..SOCKET_CAP).map(|_| test_socket(&budget, &listener, 0, 0, 0)).collect();
        let urgent = budget.acquire(2, 0).unwrap();
        assert!(sockets.last().unwrap().transport.lock().unwrap().is_none());
        assert!(sockets.last().unwrap().closed.load(Ordering::Acquire));
        assert!(sockets[..SOCKET_CAP - 1].iter().all(|socket| !socket.closed.load(Ordering::Acquire)));
        assert_eq!(budget.live(), SOCKET_CAP);
        assert_eq!(budget.peak(), SOCKET_CAP);
        budget.release(urgent);
        for socket in sockets { socket.close(); }
        assert_eq!(budget.live(), 0);
    }

    #[test]
    fn newer_generation_preempts_only_its_own_scope() {
        let budget = Arc::new(Budget::default());
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let sockets: Vec<_> = (0..SOCKET_CAP).map(|index|
            test_socket(&budget, &listener, 2, if index == 0 { 7 } else { 8 }, 1)).collect();
        let replacement = scoped_scope(7, || budget.acquire(2, 2)).unwrap();
        assert!(sockets[0].closed.load(Ordering::Acquire));
        assert!(sockets[1..].iter().all(|socket| !socket.closed.load(Ordering::Acquire)));
        assert_eq!(budget.live(), SOCKET_CAP);
        budget.release(replacement);
        for socket in sockets { socket.close(); }
        assert_eq!(budget.live(), 0);
    }
}
