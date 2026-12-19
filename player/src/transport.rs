use std::io::{Read, Write};
use std::net::{Shutdown, TcpStream};
use std::os::fd::AsRawFd;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, Weak};
use ureq::unversioned::transport::{
    Buffers, ConnectionDetails, Connector, Either, LazyBuffers, NextTimeout, Transport,
};

pub const SOCKET_CAP: usize = 3;

fn socket_cap(priority: u8) -> usize {
    if priority == 0 { SOCKET_CAP.saturating_sub(1).max(1) } else { SOCKET_CAP }
}

fn can_preempt(priority: u8, request_scope: u64, generation: u64,
    held_priority: u8, held_scope: u64, held_generation: u64, busy: bool) -> bool {
    (priority > 0 && held_scope == request_scope && held_generation < generation)
        || (!busy && priority >= held_priority) || priority > held_priority
}

thread_local! {
    static PREVIEW: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    static PRIORITY: std::cell::Cell<u8> = const { std::cell::Cell::new(2) };
    static SPECULATIVE: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    static OWNER: std::cell::RefCell<Option<Arc<Cancellation>>> = const { std::cell::RefCell::new(None) };
    static GENERATION: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    static SCOPE: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    static PAUSABLE: std::cell::Cell<bool> = const { std::cell::Cell::new(true) };
    static ADMIT_CONN: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    static ADMIT_REQ: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

#[derive(Debug, Default)]
pub struct Cancellation { cancelled: AtomicBool, sockets: Mutex<Vec<Weak<Socket>>> }

impl Cancellation {
    pub fn cancelled(&self) -> bool { self.cancelled.load(Ordering::Acquire) }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
        let sockets = self.sockets.lock().expect("owned sockets").clone();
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
        *owner = Some(Arc::downgrade(self));
        let mut sockets = self.sockets.lock().expect("owned sockets");
        sockets.retain(|socket| socket.strong_count() > 0);
        if !sockets.iter().any(|entry| entry.ptr_eq(&Arc::downgrade(socket))) {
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
        let result = operation();
        flag.set(old);
        result
    })
}

pub fn background<T>(operation: impl FnOnce() -> T) -> T {
    PRIORITY.with(|priority| {
        let old = priority.replace(0);
        let was_speculative = SPECULATIVE.with(|speculative| speculative.replace(true));
        let result = operation();
        SPECULATIVE.with(|speculative| speculative.set(was_speculative));
        priority.set(old);
        result
    })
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

/// The caller already charged the one connection and one request gate for the
/// next send, before it took a lock that the origin budget wait must not hold.
/// Only that first send is exempt: redirect hops are still charged normally.
pub fn preadmitted<T>(operation: impl FnOnce() -> T) -> T {
    ADMIT_CONN.with(|admitted| {
        let old_conn = admitted.replace(true);
        let old_req = ADMIT_REQ.with(|admitted| admitted.replace(true));
        let result = operation();
        admitted.set(old_conn);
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

fn pausable() -> bool { PAUSABLE.with(std::cell::Cell::get) }

fn scope() -> u64 { SCOPE.with(std::cell::Cell::get) }

fn generation() -> u64 { GENERATION.with(std::cell::Cell::get) }

pub(crate) fn priority() -> u8 { PRIORITY.with(std::cell::Cell::get) }

pub fn scoped_priority<T>(level: u8, operation: impl FnOnce() -> T) -> T {
    PRIORITY.with(|priority| {
        let old = priority.replace(level);
        let result = operation();
        priority.set(old);
        result
    })
}

#[derive(Debug, Default)]
struct BudgetState {
    sequence: usize,
    sockets: Vec<(usize, Weak<Socket>)>,
}

#[derive(Debug, Default)]
pub struct Budget {
    state: Mutex<BudgetState>,
    changed: Condvar,
    peak: AtomicUsize,
}

impl Budget {
    fn acquire(&self, priority: u8, generation: u64) -> Result<usize, ureq::Error> {
        let mut state = self.state.lock().expect("socket budget");
        let waiting_since = std::time::Instant::now();
        let mut logged_at = waiting_since;
        loop {
            if cancelled() { return Err(ureq::Error::ConnectionFailed); }
            let cap = if PREVIEW.with(|flag| flag.get()) {
                SOCKET_CAP
            } else { socket_cap(priority) };
            if state.sockets.len() < cap {
                state.sequence += 1;
                let id = state.sequence;
                state.sockets.push((id, Weak::new()));
                self.peak.fetch_max(state.sockets.len(), Ordering::Relaxed);
                return Ok(id);
            }
            let victim = state.sockets.iter().rev().filter_map(|(_, socket)| socket.upgrade())
                .find(|socket| {
                    can_preempt(priority, scope(), generation,
                        socket.priority.load(Ordering::Relaxed), socket.scope,
                        socket.generation.load(Ordering::Relaxed), socket.busy.load(Ordering::Acquire))
                });
            if let Some(socket) = victim {
                drop(state);
                socket.close();
                state = self.state.lock().expect("socket budget");
            } else {
                let (next, _) = self.changed.wait_timeout(state, std::time::Duration::from_millis(100))
                    .expect("socket budget");
                state = next;
                if logged_at.elapsed() >= std::time::Duration::from_secs(5) {
                    logged_at = std::time::Instant::now();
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
struct Socket {
    transport: Mutex<Option<TcpStream>>,
    shutdown: Mutex<Option<TcpStream>>,
    busy: AtomicBool,
    priority: AtomicU8,
    generation: AtomicU64,
    scope: u64,
    closed: AtomicBool,
    id: usize,
    node: u64,
    permit: Mutex<Option<OriginLease>>,
    owner: Mutex<Option<Weak<Cancellation>>>,
    budget: Arc<Budget>,
}

impl Socket {
    fn close(&self) {
        if self.closed.swap(true, Ordering::AcqRel) {
            return;
        }
        eprintln!("nvp: tcp-close id={} live_before={}", self.id, self.budget.live());
        let mut interrupted = self.busy.load(Ordering::Acquire);
        if let Some(stream) = self.shutdown.lock().expect("socket shutdown").take() {
            if interrupted {
                let mut byte = 0u8;
                let pending = unsafe {
                    libc::recv(stream.as_raw_fd(), (&mut byte as *mut u8).cast(), 1,
                        libc::MSG_PEEK | libc::MSG_DONTWAIT)
                };
                // EOF from the peer already ended this stream.
                interrupted = pending != 0;
            }
            let _ = stream.shutdown(Shutdown::Both);
        }
        self.transport.lock().expect("socket transport").take();
        let permit = self.permit.lock().expect("origin permit").take();
        self.budget.release(self.id);
        // Pooled sockets keep their lease. An interrupted socket keeps just
        // the shared slot past local shutdown, without blocking the caller.
        if let Some(OriginLease { _shared: Some(lease), .. }) = permit {
            if interrupted { crate::transfer_slots::retire_interrupted(lease); }
        }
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

fn connect(details: &ConnectionDetails) -> Result<(TcpStream, OriginLease), ureq::Error> {
    connect_with(&crate::origin::policy_for(scope()), details)
}

fn connect_with(policy: &Arc<crate::origin::Policy>, details: &ConnectionDetails)
    -> Result<(TcpStream, OriginLease), ureq::Error> {
    let proxy = details.config.proxy().filter(|proxy| {
        matches!(proxy.protocol(), ureq::ProxyProtocol::Socks5 | ureq::ProxyProtocol::Socks5h)
            && !proxy.is_no_proxy(details.uri)
    });
    let addresses = match proxy {
        Some(proxy) => details.resolver.resolve(proxy.uri(), details.config, details.timeout)?,
        None => details.addrs.clone(),
    };
    // One admission per socket, however many addresses the resolver returned.
    // A dual-stack host whose first address fails must not spend two of its
    // six per-minute connections on one request.
    let priority = PRIORITY.with(|priority| priority.get());
    if !ADMIT_CONN.with(|admitted| admitted.replace(false)) {
        policy.acquire_with_pacing(scope(), crate::origin::key(details.uri),
            crate::origin::file_identity(&details.uri.to_string()), true,
            priority == 0, pausable(), generation(),
            crate::origin::is_torbox_media_host(details.uri.host().unwrap_or("")), cancelled)?;
    }
    let mut failure = std::io::Error::from(std::io::ErrorKind::ConnectionRefused);
    for address in &addresses {
        let permit = policy.acquire_connection(scope(),
            crate::origin::key(details.uri), priority, generation(), cancelled)?;
        // A speculative metadata request may inherit priority 2 for origin
        // pacing, but it must not cancel a download to get a shared slot.
        let can_yield_download = priority == 2 && !SPECULATIVE.with(std::cell::Cell::get);
        let shared = crate::transfer_slots::acquire(can_yield_download, cancelled)?;
        // The connect clock starts after any throttle cooldown; otherwise a
        // long wait would consume the five-second connect budget and turn the
        // cooldown into a timeout.
        let deadline = std::time::Instant::now()
            + std::time::Duration::from_secs(5).min(*details.timeout.after);
        let timeout = deadline.saturating_duration_since(std::time::Instant::now());
        if timeout.is_zero() {
            return Err(ureq::Error::Timeout(details.timeout.reason));
        }
        let started = std::time::Instant::now();
        match TcpStream::connect_timeout(address, timeout) {
            Ok(mut stream) => {
                eprintln!("nvp: tcp-connect addr={address} host={} ms={:.0} live={}",
                    details.uri.host().unwrap_or("?"), started.elapsed().as_secs_f64() * 1000.0,
                    budget().live());
                stream.set_nodelay(true)?;
                stream.set_read_timeout(Some(timeout))?;
                stream.set_write_timeout(Some(timeout))?;
                if let Some(proxy) = proxy {
                    socks5(&mut stream, details.uri, proxy)?;
                }
                return Ok((stream, OriginLease { _host: permit, _shared: shared }));
            }
            Err(error) => {
                eprintln!("nvp: tcp-connect-failed addr={address} host={} ms={:.0} err={error}",
                    details.uri.host().unwrap_or("?"), started.elapsed().as_secs_f64() * 1000.0);
                if !cancelled() && matches!(error.kind(), std::io::ErrorKind::ConnectionRefused
                    | std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock) {
                    policy.block(crate::origin::key(details.uri),
                        if error.kind() == std::io::ErrorKind::ConnectionRefused {
                            "connection refused" } else { "network timeout" });
                    return Err(error.into());
                }
                failure = error;
            }
        }
    }
    Err(failure.into())
}

fn socks5(stream: &mut TcpStream, uri: &ureq::http::Uri, proxy: &ureq::Proxy) -> std::io::Result<()> {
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
        let priority = PRIORITY.with(|priority| priority.get());
        let id = self.budget.acquire(priority, generation())?;
        let (stream, permit) = match connect(details) {
            Ok(stream) => stream,
            Err(error) => { self.budget.release(id); return Err(error); }
        };
        let shutdown = match stream.try_clone() {
            Ok(shutdown) => shutdown,
            Err(error) => { drop(stream); self.budget.release(id); return Err(error.into()); }
        };
        let socket = Arc::new(Socket {
            transport: Mutex::new(Some(stream)),
            shutdown: Mutex::new(Some(shutdown)),
            busy: AtomicBool::new(true), priority: AtomicU8::new(priority),
            generation: AtomicU64::new(generation()),
            scope: scope(),
            closed: AtomicBool::new(false), id, node: crate::origin::key(details.uri),
            permit: Mutex::new(Some(permit)), owner: Mutex::new(None), budget: self.budget.clone(),
        });
        if let Some((_, entry)) = self.budget.state.lock().expect("socket budget")
            .sockets.iter_mut().find(|(entry, _)| *entry == id) {
            *entry = Arc::downgrade(&socket);
        }
        OWNER.with(|owner| { if let Some(owner) = owner.borrow().as_ref() { owner.attach(&socket); } });
        Ok(Some(Either::B(SocketTransport { socket, buffers: LazyBuffers::new(65536, 16384) })))
    }
}

impl Socket {
    fn note_error(&self, error: &std::io::Error) {
        if self.closed.load(Ordering::Acquire) { return; }
        if !matches!(error.kind(), std::io::ErrorKind::ConnectionReset
            | std::io::ErrorKind::ConnectionAborted | std::io::ErrorKind::BrokenPipe
            | std::io::ErrorKind::ConnectionRefused) { return; }
        crate::origin::policy().block(self.node, "connection reset");
    }
}

#[derive(Debug)]
pub struct SocketTransport {
    socket: Arc<Socket>,
    buffers: LazyBuffers,
}

impl Drop for SocketTransport {
    fn drop(&mut self) { self.socket.close(); }
}

impl Transport for SocketTransport {
    fn buffers(&mut self) -> &mut dyn Buffers { &mut self.buffers }

    fn transmit_output(&mut self, amount: usize, timeout: NextTimeout) -> Result<(), ureq::Error> {
        OWNER.with(|owner| { if let Some(owner) = owner.borrow().as_ref() { owner.attach(&self.socket); } });
        if cancelled() { return Err(ureq::Error::ConnectionFailed); }
        self.socket.busy.store(true, Ordering::Release);
        self.socket.priority.store(PRIORITY.with(|priority| priority.get()), Ordering::Relaxed);
        self.socket.generation.store(generation(), Ordering::Relaxed);
        let mut guard = self.socket.transport.lock().expect("socket transport");
        let transport = guard.as_mut().ok_or(ureq::Error::ConnectionFailed)?;
        transport.set_write_timeout(timeout.not_zero().map(|duration| *duration))?;
        transport.write_all(&self.buffers.output()[..amount]).map_err(|error| {
            if matches!(error.kind(), std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock) {
                ureq::Error::Timeout(timeout.reason)
            } else { self.socket.note_error(&error); error.into() }
        })
    }

    fn await_input(&mut self, timeout: NextTimeout) -> Result<bool, ureq::Error> {
        OWNER.with(|owner| { if let Some(owner) = owner.borrow().as_ref() { owner.attach(&self.socket); } });
        if cancelled() { return Err(ureq::Error::ConnectionFailed); }
        let mut guard = self.socket.transport.lock().expect("socket transport");
        let transport = guard.as_mut().ok_or(ureq::Error::ConnectionFailed)?;
        transport.set_read_timeout(timeout.not_zero().map(|duration| *duration))?;
        let amount = transport.read(self.buffers.input_append_buf()).map_err(|error| {
            if matches!(error.kind(), std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock) {
                ureq::Error::Timeout(timeout.reason)
            } else { self.socket.note_error(&error); ureq::Error::from(error) }
        })?;
        self.buffers.input_appended(amount);
        Ok(amount > 0)
    }

    fn is_open(&mut self) -> bool {
        let open = self.socket.transport.lock().expect("socket transport")
            .as_mut().is_some_and(|stream| {
                if stream.set_nonblocking(true).is_err() { return false; }
                let result = matches!(stream.peek(&mut [0u8; 1]),
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock);
                result && stream.set_nonblocking(false).is_ok()
            });
        if open { self.socket.owner.lock().expect("socket owner").take(); }
        self.socket.busy.store(false, Ordering::Release);
        self.socket.budget.changed.notify_all();
        open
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
            crate::transfer_slots::respect_backoff(&self.host, cancelled)?;
            if !ADMIT_REQ.with(|admitted| admitted.replace(false)) {
                crate::origin::policy_for(scope()).acquire_with_pacing(scope(), self.node, self.file, false,
                    PRIORITY.with(|priority| priority.get() == 0), pausable(), generation(),
                    crate::origin::is_torbox_media_host(&self.host), cancelled)?;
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

    #[test]
    fn read_ahead_cannot_evict_warm_seek_socket_or_take_last_live_slot() {
        assert_eq!(socket_cap(0), SOCKET_CAP - 1);
        assert_eq!(socket_cap(2), SOCKET_CAP);
        assert!(!can_preempt(0, 7, 3, 2, 7, 1, false));
        assert!(!can_preempt(0, 7, 3, 2, 7, 1, true));
        assert!(can_preempt(2, 7, 3, 0, 8, 1, true));
        assert!(can_preempt(2, 7, 3, 2, 7, 2, true));
        assert!(!can_preempt(2, 7, 3, 2, 8, 2, true));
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
            for _ in 0..2 {
                let mut request = String::new();
                loop {
                    let mut line = String::new();
                    assert!(std::io::BufRead::read_line(&mut reader, &mut line).unwrap() > 0);
                    request.push_str(&line);
                    if line == "\r\n" { break; }
                }
                requests.push(request);
                reader.get_mut().write_all(b"HTTP/1.1 206 Partial Content\r\nContent-Length: 1\r\n\r\nx").unwrap();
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
            let mut response = scoped_scope(scope, || scoped_generation(generation,
                || owned(owner.clone(), || agent.get(uri.to_string())
                    .header("Range", if generation == 1 { "bytes=0-0" } else { "bytes=104857600-104857600" })
                    .call()))).unwrap();
            let socket = budget.state.lock().unwrap().sockets[0].1.upgrade().unwrap();
            assert_eq!(socket.generation.load(Ordering::Relaxed), generation);
            if generation == 2 {
                first.cancel();
                assert!(!socket.closed.load(Ordering::Acquire), "old owner cannot cancel a reused socket");
            }
            let bytes = owned(owner.clone(), || response.body_mut().read_to_vec()).unwrap();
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

    fn fail(_: &ConnectionDetails) -> Result<Box<dyn Transport>, ureq::Error> {
        Err(ureq::Error::ConnectionFailed)
    }

    #[test]
    fn one_connection_is_charged_per_socket_not_per_address() {
        let policy = crate::origin::test_policy_with_cap(4);
        let uri: ureq::http::Uri = "http://origin.test/media".parse().unwrap();
        let config = ureq::Agent::config_builder().build();
        let resolver = ureq::unversioned::resolver::DefaultResolver::default();
        let addrs = ureq::unversioned::resolver::ResolvedSocketAddrs::from_fn(|_| {
            std::net::SocketAddr::from(([127, 0, 0, 1], 9))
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
        assert!(connect_with(&policy, &details).is_err());
        assert_eq!(policy.charged_connections(crate::origin::key(&uri)), 1,
            "one request must not spend a connection per resolved address");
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
            busy: AtomicBool::new(true), priority: AtomicU8::new(0),
            generation: AtomicU64::new(0),
            scope: 0, closed: AtomicBool::new(false), id, node: 7, budget: budget.clone(),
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

    #[test]
    fn urgent_closes_newest_background_socket_before_reusing_its_slot() {
        let budget = Arc::new(Budget::default());
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut sockets = Vec::new();
        for _ in 0..SOCKET_CAP {
            let stream = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
            let id = budget.acquire(2, 0).unwrap();
            let socket = Arc::new(Socket {
                permit: Mutex::new(None), owner: Mutex::new(None),
                shutdown: Mutex::new(Some(stream.try_clone().unwrap())),
                transport: Mutex::new(Some(stream)),
                busy: AtomicBool::new(true), priority: AtomicU8::new(0),
                generation: AtomicU64::new(0),
                scope: 0, closed: AtomicBool::new(false), id, node: 0, budget: budget.clone(),
            });
            budget.state.lock().unwrap().sockets.last_mut().unwrap().1 = Arc::downgrade(&socket);
            sockets.push(socket);
        }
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
        let mut sockets = Vec::new();
        for index in 0..SOCKET_CAP {
            let stream = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
            let id = budget.acquire(2, 0).unwrap();
            let socket = Arc::new(Socket {
                permit: Mutex::new(None), owner: Mutex::new(None),
                shutdown: Mutex::new(Some(stream.try_clone().unwrap())),
                transport: Mutex::new(Some(stream)),
                busy: AtomicBool::new(true), priority: AtomicU8::new(2),
                generation: AtomicU64::new(1), scope: if index == 0 { 7 } else { 8 },
                closed: AtomicBool::new(false), id, node: 0, budget: budget.clone(),
            });
            budget.state.lock().unwrap().sockets.last_mut().unwrap().1 = Arc::downgrade(&socket);
            sockets.push(socket);
        }
        let replacement = scoped_scope(7, || budget.acquire(2, 2)).unwrap();
        assert!(sockets[0].closed.load(Ordering::Acquire));
        assert!(sockets[1..].iter().all(|socket| !socket.closed.load(Ordering::Acquire)));
        assert_eq!(budget.live(), SOCKET_CAP);
        budget.release(replacement);
        for socket in sockets { socket.close(); }
        assert_eq!(budget.live(), 0);
    }
}
