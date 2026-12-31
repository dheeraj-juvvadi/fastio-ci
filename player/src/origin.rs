use crate::metrics::{self, OriginWait};
use std::collections::{HashMap, VecDeque};
use std::hash::{Hash, Hasher};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock, Weak};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const MINUTE: u64 = 60_000;
/// Spec O counts per rolling minute as the origin sees arrivals, which can land a
/// few ms closer together than nvp dispatched them (observed 59.9995 s for 60.001 s).
/// An entry leaves nvp's window only after this guard, so the origin never counts
/// one more than the limit. Limits themselves are unchanged.
const WINDOW: u64 = MINUTE + 2_000;
const NETWORK_BACKOFF_S: [u64; 6] = [0, 1, 2, 5, 15, 30];
const BARE_THROTTLE_S: [u64; 4] = [2, 5, 15, 30];
const MAX_RETRY_AFTER_S: u64 = 300;
const THROTTLE_BURST_MS: u64 = 2_000;
const MEDIA_WINDOW: u64 = 5_000;
const SEEK_BURST: usize = 8;

// A request takes one snapshot before DNS / TCP / pooled-GET admission. Only a
// commit in its own cache invalidates that snapshot. A process-wide sequence
// gives new requests a cheap snapshot without looking up their cache here.
static SEEK_FENCE: AtomicU64 = AtomicU64::new(0);

pub(crate) fn seek_fence() -> u64 { SEEK_FENCE.load(Ordering::Acquire) }

pub(crate) fn new_seek_fence() -> u64 { SEEK_FENCE.fetch_add(1, Ordering::AcqRel) + 1 }

thread_local! {
    static PLAYBACK_SCOPE: std::cell::Cell<Option<u64>> = const { std::cell::Cell::new(None) };
}

/// Cache keeps its two scopes private. Its synchronous wait snapshot visits
/// the playhead with a host and the parallel scope without one. Capture just
/// the playhead once per entry, never exposing the scope on the wire and
/// never guessing from a title alias, URL, port, or another cache's activity.
pub(crate) fn playback_scope(snapshot: impl FnOnce()) -> Option<u64> {
    PLAYBACK_SCOPE.with(|capture| {
        let previous = capture.replace(Some(0));
        snapshot();
        capture.replace(previous).filter(|scope| *scope != 0)
    })
}

#[derive(Default)]
struct Demand {
    generation: u64,
    seek_fence: u64,
    seek_until: u64,
    // The last place in each clock belongs to the first start of a
    // newly committed seek. A DNS check never spends either place.
    seek_dial_started: bool,
    seek_request_started: bool,
}

type Demands = HashMap<u64, Demand>;

#[derive(Default)]
struct Gate {
    next_frame: u64,
    frame_debt: u64,
    requests: VecDeque<u64>,
    connections: VecDeque<u64>,
    warned: u8,
}

#[derive(Default)]
struct Node {
    next_frame: u64,
    frame_debt: u64,
    key: u64,
    requests: VecDeque<u64>,
    connections: VecDeque<u64>,
    blocked_until: u64,
    network_failures: usize,
    throttle_until: u64,
    throttle_strikes: usize,
    last_throttle_ms: Option<u64>,
    pressure_until_ms: u64,
    verified_media: bool,
    reason: Option<&'static str>,
    used: u64,
    warned: u8,
}

impl Node {
    fn clear_network_failures(&mut self) {
        self.network_failures = 0;
        self.blocked_until = 0;
        self.reason = None;
    }

    fn verified_at(&self, now: u64) -> bool {
        self.verified_media && self.pressure_until_ms <= now
    }

    fn note_pressure(&mut self, now: u64) {
        if self.pressure_until_ms <= now { self.throttle_strikes = 0; }
        self.pressure_until_ms = now.saturating_add(MINUTE);
    }

    // Measure a wave from its first response. Other lanes in the wave
    // cannot advance the ladder or slide a bare cooldown forward. A real
    // retry at the two-second boundary is a new incident.
    fn throttle(&mut self, now: u64, retry_after_s: Option<u64>) -> u64 {
        let duplicate = self.throttle_until > now && self.last_throttle_ms
            .is_some_and(|at| now.saturating_sub(at) < THROTTLE_BURST_MS);
        self.note_pressure(now);
        if !duplicate { self.last_throttle_ms = Some(now); }
        let seconds = match retry_after_s {
            Some(seconds) => seconds.clamp(1, MAX_RETRY_AFTER_S),
            None if duplicate => return self.throttle_until,
            None => {
                let seconds = BARE_THROTTLE_S[self.throttle_strikes];
                self.throttle_strikes = (self.throttle_strikes + 1).min(BARE_THROTTLE_S.len() - 1);
                seconds
            }
        };
        self.throttle_until = self.throttle_until.max(now.saturating_add(seconds * 1000));
        self.throttle_until
    }
}

/// A scope is only an address for notifications such as note_seek(), whose
/// existing API has no scope argument. All aliases share the same ledgers,
/// live leases, condition variable and per-cache generation map.
#[derive(Clone, Default)]
pub struct Policy {
    scope: u64,
    shared: Arc<OriginState>,
    #[cfg(test)]
    permissive: bool,
    #[cfg(test)]
    cap: Option<usize>,
    #[cfg(test)]
    wall_clock: bool,
}

impl std::ops::Deref for Policy {
    type Target = OriginState;
    fn deref(&self) -> &Self::Target { &self.shared }
}

#[derive(Default)]
pub struct OriginState {
    nodes: Mutex<Vec<Node>>,
    files: Mutex<Vec<(u64, Gate)>>,
    metadata: Mutex<Vec<(u64, u64)>>,
    connections: Mutex<HostConnections>,
    /// Also the single mutex paired with changed. Gate locks come first, and
    /// are released before sleeping. This closes the check-to-park race for
    /// both live-slot and rate waiters without nesting the two gate locks.
    demand: Mutex<Demands>,
    /// When the last seek was accepted. Background work stands down for 30 s
    /// so the seek's first Range does not queue behind a grid probe.
    seek_at: AtomicU64,
    /// Renewed only by the active player. Do not strand speculative work
    /// if that player's control connection disappears without a final tick.
    reserve_until: AtomicU64,
    foreground_activity: Mutex<HashMap<(u64, u64), u64>>,
    waiters: Mutex<HashMap<(u64, u64), usize>>,
    // Only active, timed demand waits are visible in playback diagnostics.
    // Retaining each waiter separately prevents cancellation of one TCP slot
    // or cache generation from clearing another request's countdown.
    next_timed_wait: AtomicU64,
    timed_waits: Mutex<HashMap<u64, TimedWait>>,
    changed: Condvar,
    #[cfg(test)]
    clock: Mutex<u64>,
    #[cfg(test)]
    parking: Mutex<Option<std::sync::mpsc::SyncSender<OriginWait>>>,
    /// Priorities actually admitted on a connection, in order. Test-only: lets
    /// a test prove which priority a retry hop really ran at.
    #[cfg(test)]
    priorities: Mutex<Vec<u8>>,
}

#[cfg(test)]
pub fn test_policy_with_cap(cap: usize) -> Arc<Policy> {
    Arc::new(Policy { cap: Some(cap), ..Policy::default() })
}

/// A real (non-permissive) policy for a single test: every budget gate and the
/// seek pause are live, exactly as in production.
#[cfg(test)]
pub fn real_test_policy() -> Arc<Policy> {
    Arc::new(Policy::default())
}

/// Live clock for loopback latency fixtures; unit tests retain their manual clock.
#[cfg(test)]
pub fn realtime_test_policy() -> Arc<Policy> {
    Arc::new(Policy { wall_clock: true, ..Policy::default() })
}

/// Bind `policy` to one cache scope. Parallel tests keep the process-wide
/// permissive policy; only requests carrying this scope use the real one.
#[cfg(test)]
pub fn install_test_policy(scope: u64, policy: Arc<Policy>) {
    let mut policies = TEST_POLICIES.lock().expect("test policies");
    policies.retain(|(entry, _)| *entry != scope);
    policies.push((scope, policy.for_scope(scope)));
}

#[cfg(test)]
pub fn remove_test_policy(scope: u64) {
    TEST_POLICIES.lock().expect("test policies").retain(|(entry, _)| *entry != scope);
}

#[cfg(test)]
static TEST_POLICIES: Mutex<Vec<(u64, Arc<Policy>)>> = Mutex::new(Vec::new());

/// The policy a request for `scope` is charged on. Production has one policy
/// for the process; a test can bind a real one to its own cache scope.
pub fn policy_for(scope: u64) -> Arc<Policy> {
    #[cfg(test)]
    {
        if let Some(policy) = TEST_POLICIES.lock().expect("test policies").iter()
            .find(|(entry, _)| *entry == scope).map(|(_, policy)| policy.clone()) {
            return policy;
        }
    }
    policy().for_scope(scope)
}

#[cfg(test)]
fn test_policy() -> &'static Arc<Policy> {
    static POLICY: OnceLock<Arc<Policy>> = OnceLock::new();
    POLICY.get_or_init(|| Arc::new(Policy { permissive: true, ..Policy::default() }))
}

#[derive(Default)]
struct HostConnections {
    next: u64,
    // A pending dial counts as busy. Once connected, consult the same
    // activity flag that the transport uses for checkout and preemption.
    entries: HashMap<u64, Vec<(u64, Weak<crate::transport::Socket>)>>,
}

pub struct ConnectionPermit {
    key: u64,
    id: u64,
    policy: Arc<Policy>,
}

impl ConnectionPermit {
    pub(crate) fn attach_socket(&self, socket: &Arc<crate::transport::Socket>) {
        let mut state = self.policy.connections.lock().expect("origin connections");
        if let Some((_, entry)) = state.entries.get_mut(&self.key)
            .and_then(|entries| entries.iter_mut().find(|(id, _)| *id == self.id)) {
            *entry = Arc::downgrade(socket);
        }
    }
}

#[derive(Clone, Copy)]
struct TimedWait {
    scope: u64,
    budget_until: u64,
    throttle_until: u64,
}

struct WaitGuard<'a> {
    policy: &'a Policy,
    scope: u64,
    generation: u64,
    seek_fence: u64,
    timed: Option<u64>,
}

pub(crate) fn cancelled_before_send() -> ureq::Error {
    metrics::origin_withdrawn();
    ureq::Error::Io(std::io::Error::new(std::io::ErrorKind::Interrupted, "cancelled-before-send"))
}

impl WaitGuard<'_> {
    fn check(&self, demand: &Demands, background: bool, cancelled: &impl Fn() -> bool)
        -> Result<(), ureq::Error> {
        let stale = self.generation != 0 && demand.get(&self.scope).is_some_and(|latest|
            latest.generation > self.generation || latest.seek_fence > self.seek_fence);
        if stale || cancelled() {
            // Priority::admit also uses this predicate to leave a speculative
            // queue and rejoin as playback. That is still the same live job,
            // including metadata pre-admitted outside metrics::request_since.
            let promoted = background && matches!(crate::transport::Priority::current(),
                crate::transport::Priority::Warm(flag) if flag.load(Ordering::Acquire));
            if stale || !promoted { return Err(cancelled_before_send()); }
            return Err(ureq::Error::ConnectionFailed);
        }
        Ok(())
    }

    fn park(&self, demand: MutexGuard<'_, Demands>, wait: u64, kind: OriginWait) {
        // Transport cancellation and priority promotion both call wake().
        // Legacy predicate-only callers may have no notifier, so bound their
        // fallback recheck without polling token-backed media requests.
        let notified = Arc::ptr_eq(&self.policy.shared, &policy().shared)
            && (metrics::request_seek_fence().is_some() || crate::transport::current_cancellation().is_some());
        // Tests can synchronize with the actual park, with predicate
        // polling disabled, even on an isolated, manually clocked policy.
        #[cfg(test)]
        let notified = if let Some(tx) = self.policy.parking.lock().unwrap().as_ref() {
            let _ = tx.try_send(kind);
            true
        } else { notified };
        let timeout = Duration::from_millis(wait.min(if notified { WINDOW } else { 4 }));
        let started = Instant::now();
        let (guard, _) = self.policy.changed.wait_timeout(demand, timeout).expect("origin admission");
        drop(guard);
        metrics::origin_wait(kind, started.elapsed());
    }

    fn report(&mut self, value: TimedWait) {
        let id = *self.timed.get_or_insert_with(|| self.policy.next_timed_wait.fetch_add(1, Ordering::Relaxed));
        self.policy.timed_waits.lock().expect("timed origin waits").insert(id, value);
    }

    fn clear(&mut self) {
        if let Some(id) = self.timed.take() {
            self.policy.timed_waits.lock().expect("timed origin waits").remove(&id);
        }
    }
}

impl Drop for WaitGuard<'_> {
    fn drop(&mut self) {
        self.clear();
        let mut waiters = self.policy.waiters.lock().expect("origin waiters");
        let key = (self.scope, self.generation);
        if let Some(count) = waiters.get_mut(&key) {
            *count = count.saturating_sub(1);
            if *count == 0 { waiters.remove(&key); }
        }
        drop(waiters);
        self.policy.wake();
    }
}

impl std::fmt::Debug for ConnectionPermit {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ConnectionPermit").field("id", &self.id).finish()
    }
}

impl Drop for ConnectionPermit {
    fn drop(&mut self) { self.policy.release_connection(self.key, self.id); }
}

pub fn policy() -> &'static Arc<Policy> {
    #[cfg(test)]
    { return test_policy(); }
    #[cfg(not(test))]
    {
        static POLICY: OnceLock<Arc<Policy>> = OnceLock::new();
        POLICY.get_or_init(|| Arc::new(Policy::default()))
    }
}

pub fn now_ms() -> u64 {
    static START: OnceLock<Instant> = OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_millis() as u64
}

/// Translate once to a relative delay. All subsequent waits use the policy's
/// monotonic clock, even if the system clock changes while we are waiting.
pub fn retry_after(headers: &ureq::http::HeaderMap) -> Option<u64> {
    retry_after_at(headers, SystemTime::now().duration_since(UNIX_EPOCH).ok()?.as_secs())
}

/// Record the final responding host before a superseded lane can discard
/// its response. The cache's own throttle marker is for its local pump.
pub(crate) fn observe_provider_response_at(response: &ureq::http::Response<ureq::Body>, offset: u64) {
    use ureq::ResponseExt;
    // get_uri() is the final hop, even when ureq followed several redirects.
    // Only the range transport can establish media eligibility.
    let policy = policy_for(crate::transport::scope());
    policy.observe_response(response.get_uri(), response.status().as_u16(), response.headers(), offset);
}

/// A new URL can be on the very same host and port. Never lift a provider
/// cooldown or refund its request/connection history when a link is swapped.
pub fn clear_host_block_for_url(url: &str) {
    if let Ok(uri) = url.parse::<ureq::http::Uri>() {
        if uri.host().is_some() { policy_for(crate::transport::scope()).clear_block(key(&uri)); }
    }
}

fn retry_after_at(headers: &ureq::http::HeaderMap, now: u64) -> Option<u64> {
    // A provider clock behind the local one must not shorten its own delay.
    let reference = headers.get("date").and_then(|v| v.to_str().ok())
        .and_then(|date| http_date(date, now)).map_or(now, |server| server.min(now));
    headers.get_all("retry-after").iter().filter_map(|value| {
        let value = value.to_str().ok()?.trim();
        if !value.is_empty() && value.bytes().all(|c| c.is_ascii_digit()) {
            Some(value.parse::<u64>().unwrap_or(u64::MAX))
        } else {
            http_date(value, now).map(|until| until.saturating_sub(reference))
        }
    }).max()
}

/// HTTP dates are UTC and English, independent of the playback locale.
/// Accept IMF-fixdate and the two obsolete HTTP formats without consulting
/// the process locale or normalizing an invalid calendar date.
fn http_date(value: &str, now: u64) -> Option<u64> {
    let mut parts = value.split_ascii_whitespace();
    let weekday = parts.next()?;
    let first = parts.next()?;
    let (day, month, year, time) = if weekday.ends_with(',') {
        let fields = if first.contains('-') {
            let mut date = first.split('-');
            let fields = (date.next()?, date.next()?, date.next()?, parts.next()?);
            if date.next().is_some() || fields.2.len() != 2 { return None; }
            fields
        } else {
            let fields = (first, parts.next()?, parts.next()?, parts.next()?);
            if fields.2.len() != 4 { return None; }
            fields
        };
        if parts.next()? != "GMT" || fields.0.len() != 2 { return None; }
        fields
    } else {
        let day = parts.next()?;
        let time = parts.next()?;
        let year = parts.next()?;
        if year.len() != 4 || !(1..=2).contains(&day.len()) { return None; }
        (day, first, year, time)
    };
    if parts.next().is_some() || !matches!(weekday.trim_end_matches(','),
        "Sun" | "Mon" | "Tue" | "Wed" | "Thu" | "Fri" | "Sat" |
        "Sunday" | "Monday" | "Tuesday" | "Wednesday" | "Thursday" | "Friday" | "Saturday") {
        return None;
    }
    let number = |s: &str| s.bytes().all(|c| c.is_ascii_digit()).then(|| s.parse::<u64>().ok()).flatten();
    let mut y = number(year)?;
    let days_before = |y: u64| {
        let n = y - 1;
        365 * n + n / 4 - n / 100 + n / 400
    };
    if year.len() == 2 {
        // An RFC 850 year more than 50 years in the future means last century.
        let today = now / 86_400 + days_before(1970);
        let mut current = 1970 + (now / 86_400 * 400 / 146_097).min(8029);
        while days_before(current) > today { current -= 1; }
        while current < 9999 && days_before(current + 1) <= today { current += 1; }
        y += current / 100 * 100;
        if y > current + 50 { y -= 100; }
        if y + 50 <= current { y += 100; }
    }
    if y == 0 { return None; }
    let month = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        .iter().position(|&m| m == month)?;
    let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0);
    let lengths = [31u64, if leap { 29 } else { 28 }, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
    let d = number(day)?;
    if d == 0 || d > lengths[month] { return None; }
    let mut clock = time.split(':');
    let mut pair = || {
        let s = clock.next()?;
        (s.len() == 2).then(|| number(s)).flatten()
    };
    let (h, m, s) = (pair()?, pair()?, pair()?);
    if clock.next().is_some() || h > 23 || m > 59 || s > 59 { return None; }
    let days = days_before(y) + lengths[..month].iter().sum::<u64>() + d - 1;
    Some((days * 86_400 + h * 3600 + m * 60 + s).saturating_sub(days_before(1970) * 86_400))
}

pub fn key(uri: &ureq::http::Uri) -> u64 {
    let mut hash = std::collections::hash_map::DefaultHasher::new();
    uri.host().unwrap_or("").trim_end_matches('.').to_ascii_lowercase().hash(&mut hash);
    uri.port_u16().unwrap_or(if uri.scheme_str() == Some("https") { 443 } else { 80 }).hash(&mut hash);
    hash.finish()
}

pub fn file_key(url: &str) -> u64 {
    let mut hash = std::collections::hash_map::DefaultHasher::new();
    url.hash(&mut hash);
    hash.finish()
}

/// Budget identity: the file without its minted query string, so every
/// `swap_url` keeps charging the same per-file and global windows.
pub fn file_identity(url: &str) -> u64 {
    let end = url.find(['?', '#']).unwrap_or(url.len());
    let mut hash = std::collections::hash_map::DefaultHasher::new();
    url[..end].hash(&mut hash);
    hash.finish()
}

fn block_ms(value: Option<&str>) -> u64 {
    // A deployment may shorten the ceiling. An old configuration must
    // never turn a transient failure back into a long host-wide ban.
    let max = NETWORK_BACKOFF_S[NETWORK_BACKOFF_S.len() - 1];
    value.and_then(|value| value.parse::<u64>().ok())
        .filter(|seconds| *seconds > 0).unwrap_or(max).min(max) * 1000
}

pub fn node_block_ms() -> u64 {
    block_ms(std::env::var("NVP_NODE_BLOCK_S").ok().as_deref())
}

pub fn refusal(status: u16) -> Option<&'static str> {
    (status == 403).then_some("origin forbidden")
}

fn prune(times: &mut VecDeque<u64>, now: u64) {
    while times.front().is_some_and(|time| now.saturating_sub(*time) >= WINDOW) {
        times.pop_front();
    }
}

fn gate_delay(gate: &mut Gate, now: u64, connection: bool, background: bool) -> u64 {
    prune(&mut gate.requests, now);
    prune(&mut gate.connections, now);
    let times = if connection { &gate.connections } else { &gate.requests };
    let limit = match (connection, background) { (true, true) => 4, (true, false) => 6,
        (false, true) => 8, (false, false) => 12 };
    let mut wait = if times.len() >= limit {
        times.front().copied().unwrap_or(now).saturating_add(WINDOW).saturating_sub(now)
    } else { 0 };
    if !connection {
        let recent = times.iter().filter(|time| now.saturating_sub(**time) < 5000);
        let burst = if background { 2 } else { 4 };
        if recent.clone().count() >= burst {
            wait = wait.max(recent.copied().next().unwrap_or(now).saturating_add(5000).saturating_sub(now));
        }
    }
    wait
}

/// Observed final TorBox media nodes. API and addon redirect hosts keep the
/// conservative rolling-minute budget; neither a URL path nor query qualifies.
pub fn is_torbox_media_host(host: &str) -> bool {
    let suffix = ".tb-cdn.pw";
    host.trim_end_matches('.').to_ascii_lowercase().strip_suffix(suffix)
        .is_some_and(|label| !label.is_empty())
}

fn media_burst_delay(times: &VecDeque<u64>, now: u64) -> u64 {
    burst_delay(times, now, 4)
}

fn burst_delay(times: &VecDeque<u64>, now: u64, limit: usize) -> u64 {
    if times.len() < limit { return 0; }
    times[times.len() - limit].saturating_add(MEDIA_WINDOW).saturating_sub(now)
}

// Check both clocks before queuing for a socket. Only the final, nonblocking
// check at the first dial can spend a TCP start. A pooled GET skips both.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Start {
    Request,
    Connection,
    CheckDial { request: bool },
    TryDial { request: bool },
}

fn gate_record(gate: &mut Gate, now: u64, connection: bool) {
    if connection { gate.connections.push_back(now); } else { gate.requests.push_back(now); }
}

fn delay(node: &mut Node, now: u64, connection: bool, background: bool) -> u64 {
    prune(&mut node.requests, now);
    prune(&mut node.connections, now);
    if node.blocked_until > now { return node.blocked_until - now; }
    let times = if connection { &node.connections } else { &node.requests };
    let limit = match (connection, background) { (true, true) => 4, (true, false) => 6,
        (false, true) => 8, (false, false) => 12 };
    let mut wait = if times.len() >= limit {
        times.front().copied().unwrap_or(now).saturating_add(WINDOW).saturating_sub(now)
    } else { 0 };
    if !connection {
        let recent = times.iter().filter(|time| now.saturating_sub(**time) < 5000);
        let burst = if background { 2 } else { 4 };
        if recent.clone().count() >= burst {
            wait = wait.max(recent.copied().next().unwrap_or(now).saturating_add(5000).saturating_sub(now));
        }
    }
    wait
}

fn file_gate(files: &mut Vec<(u64, Gate)>, key: u64) -> &mut Gate {
    if let Some(position) = files.iter().position(|(entry, _)| *entry == key) {
        return &mut files[position].1;
    }
    if files.len() >= 256 { files.remove(0); }
    files.push((key, Gate::default()));
    &mut files.last_mut().expect("file gate").1
}

fn gate_warn(gate: &mut Gate, connection: bool, kind: &str) {
    let times = if connection { &gate.connections } else { &gate.requests };
    let threshold = if connection { 5 } else { 9 };
    let bit = if connection { 2 } else { 1 };
    if times.len() >= threshold && gate.warned & bit == 0 {
        gate.warned |= bit;
        eprintln!("nvp: origin-budget warning kind={kind} count={} limit={}",
            times.len(), if connection { 6 } else { 12 });
    }
}

// One foreground connection may use the final slot while background work yields.
const MAX_LIVE_PER_HOST: usize = 4;

fn configured_live_cap(value: Option<&str>) -> usize {
    value.and_then(|v| v.parse::<usize>().ok())
        .unwrap_or(MAX_LIVE_PER_HOST).clamp(1, MAX_LIVE_PER_HOST)
}

#[cfg(not(test))]
fn origin_conns() -> usize {
    configured_live_cap(std::env::var("NVP_ORIGIN_CONNS").ok().as_deref())
}

impl Policy {
    fn for_scope(self: &Arc<Self>, scope: u64) -> Arc<Self> {
        if self.scope == scope { return self.clone(); }
        Arc::new(Self { scope, ..self.as_ref().clone() })
    }

    fn connection_cap(&self) -> usize {
        #[cfg(test)] { self.cap.unwrap_or(MAX_LIVE_PER_HOST) }
        #[cfg(not(test))] { origin_conns() }
    }

    /// Publish at seek commitment even if the new range is already local
    /// and will never have to compete for an origin slot.
    pub(crate) fn supersede(&self, scope: u64, generation: u64) {
        if generation == 0 { return; }
        let mut demand = self.demand.lock().expect("origin demand");
        let latest = demand.entry(scope).or_default();
        if generation <= latest.generation { return; }
        let previous = std::mem::replace(&mut latest.generation, generation);
        self.changed.notify_all();
        drop(demand);
        eprintln!("nvp: origin-newest scope={scope} gen={generation} old={previous}");
    }

    #[cfg(test)]
    fn observe_generation(&self, scope: u64, generation: u64) {
        self.supersede(scope, generation);
    }

    /// An explicit player command can precede the proxy's next Range. Fence
    /// only pre-command demand in the active scope. Never invent a cache
    /// generation, touch the parallel scope or refund an admitted start.
    /// Return false for a queued event that a newer fence already covers.
    pub(crate) fn commit_seek(&self, scope: u64, fence: u64) -> bool {
        self.fence_playhead(scope, fence, true)
    }

    /// Opening demuxer jumps still need a scoped fence: a growing head
    /// and the first GET can both carry generation 1. Keep their media
    /// pacing local and leave any existing process-wide seek pause alone.
    pub(crate) fn note_startup_reposition(&self) {
        self.fence_playhead(self.scope, new_seek_fence(), false);
    }

    fn fence_playhead(&self, scope: u64, fence: u64, pause_background: bool) -> bool {
        if scope == 0 { return false; }
        let mut demand = self.demand.lock().expect("origin demand");
        let latest = demand.entry(scope).or_default();
        if fence <= latest.seek_fence { return false; }
        latest.seek_fence = fence;
        let now = self.now();
        latest.seek_until = now.saturating_add(MEDIA_WINDOW);
        latest.seek_dial_started = false;
        latest.seek_request_started = false;
        if pause_background { self.seek_at.store(now.max(1), Ordering::Release); }
        self.changed.notify_all();
        true
    }

    pub fn is_superseded(&self, scope: u64, generation: u64) -> bool {
        let fence = metrics::request_seek_fence();
        let stale = self.demand.lock().expect("origin demand").get(&scope).is_some_and(|latest|
            generation < latest.generation || (generation != 0 && fence.is_some_and(|f| f < latest.seek_fence)));
        if stale && generation != 0 && fence.is_some() { metrics::origin_withdrawn(); }
        stale
    }

    fn wait_begin(&self, scope: u64, generation: u64) -> WaitGuard<'_> {
        let seek_fence = metrics::request_seek_fence().unwrap_or_else(seek_fence);
        self.supersede(scope, generation);
        *self.waiters.lock().expect("origin waiters").entry((scope, generation)).or_default() += 1;
        self.wake();
        WaitGuard { policy: self, scope, generation, seek_fence, timed: None }
    }

    fn newer_waiting(&self, scope: u64, generation: u64) -> bool {
        let waiters = self.waiters.lock().expect("origin waiters");
        // Generation 0 is background work that has no cache of its own (grid
        // probes, head fetches). It yields to a foreground request in any
        // namespace; a scoped request only yields to its own cache.
        if generation == 0 {
            return waiters.keys().any(|(_, gen)| *gen > 0);
        }
        waiters.keys().any(|(entry, gen)| *entry == scope && *gen > generation)
    }

    /// A foreground request is waiting for a budget unit or a connection.
    /// Background work must never take one from it.
    pub fn foreground_waiting(&self, scope: u64, generation: u64) -> bool {
        self.newer_waiting(scope, generation)
    }

    /// The cache calls policy_for(self.scope).note_seek() for a committed
    /// playhead jump. Withdraw old admission waits immediately, even before
    /// the cache starts its next Range. Already issued bodies remain under
    /// the cache's normal reuse and cancellation decisions.
    pub fn note_seek(&self) {
        if self.scope != 0 {
            self.commit_seek(self.scope, new_seek_fence());
            return;
        }
        self.seek_at.store(self.now().max(1), Ordering::Release);
        self.wake();
    }

    pub fn note_foreground(&self, key: u64, file: u64) {
        let now = self.now();
        let mut activity = self.foreground_activity.lock().expect("foreground activity");
        activity.retain(|_, until| *until > now);
        activity.insert((key, file), now.saturating_add(20_000));
        drop(activity);
        self.wake();
    }

    fn foreground_reserve(&self, key: u64, file: u64, now: u64) -> usize {
        if self.foreground_activity.lock().expect("foreground activity").iter()
            .any(|((host, entry), until)| (*host == key || *entry == file) && *until > now) {
            2
        } else { 1 }
    }

    fn reserved_delay(&self, node: &Node, gate: &Gate, file: u64, now: u64) -> u64 {
        let limit = 6usize.saturating_sub(self.foreground_reserve(node.key, file, now));
        [&node.connections, &gate.connections].into_iter().map(|times| {
            if times.len() < limit { 0 } else {
                times[times.len() - limit].saturating_add(WINDOW).saturating_sub(now)
            }
        }).max().unwrap_or(0)
    }

    fn seek_recent(&self) -> bool {
        let at = self.seek_at.load(Ordering::Acquire);
        at != 0 && self.now().saturating_sub(at) < 30_000
    }

    /// Producers check this before sizing speculative work and again at
    /// admission, during both the seek pause and a falling playback reserve.
    pub fn background_paused(&self) -> bool { self.seek_recent() || self.reserve_low() }

    fn reserve_low(&self) -> bool {
        self.reserve_until.load(Ordering::Acquire) > self.now()
    }

    pub(crate) fn note_playback_pressure(&self, held: bool) {
        #[cfg(test)]
        if self.permissive { return; }
        let until = if held { self.now().saturating_add(5000) } else { 0 };
        if self.reserve_until.swap(until, Ordering::AcqRel) != until {
            self.wake();
        }
    }

    pub fn held_connections(&self) -> usize {
        self.connections.lock().expect("origin connections").entries.values().map(Vec::len).sum()
    }

    pub fn held_connections_for(&self, key: u64) -> usize {
        self.connections.lock().expect("origin connections").entries.get(&key).map_or(0, Vec::len)
    }

    pub fn busy_connections(&self) -> usize {
        self.connections.lock().expect("origin connections").entries.values().flatten()
            .filter(|(_, entry)| entry.upgrade().is_none_or(|socket| socket.is_busy())).count()
    }

    pub fn busy_connections_for(&self, key: u64) -> usize {
        self.connections.lock().expect("origin connections").entries.get(&key).into_iter().flatten()
            .filter(|(_, entry)| entry.upgrade().is_none_or(|socket| socket.is_busy())).count()
    }

    pub(crate) fn has_idle_socket(&self, scope: u64, uri: &ureq::http::Uri) -> bool {
        if scope == 0 { return false; }
        let pool = crate::transport::pool_key(uri);
        self.connections.lock().expect("origin connections").entries.get(&key(uri)).is_some_and(|entries|
            entries.iter().any(|(_, entry)| entry.upgrade().is_some_and(|socket| socket.idle_for(scope, pool))))
    }

    #[cfg(test)]
    pub fn charged_connections(&self, key: u64) -> usize {
        self.nodes.lock().expect("origin policy").iter()
            .find(|node| node.key == key).map_or(0, |node| node.connections.len())
    }

    #[cfg(test)]
    pub fn test_priorities(&self) -> Vec<u8> {
        self.priorities.lock().expect("test priorities").clone()
    }

    pub fn acquire_connection(self: &Arc<Self>, scope: u64, key: u64, priority: u8, generation: u64,
        cancelled: impl Fn() -> bool) -> Result<ConnectionPermit, ureq::Error> {
        let waiter = self.wait_begin(scope, generation);
        let started = Instant::now();
        let mut counted = false;
        loop {
            let mut state = self.connections.lock().expect("origin connections");
            // Metadata/background work may not take the last connection: one
            // slot stays free for the urgent playhead or seek, so startup
            // probes cannot make the first media request wait a minute.
            let cap = if priority == 0 {
                self.connection_cap().saturating_sub(1).max(1)
            } else { self.connection_cap() };
            let available = state.entries.get(&key).map_or(0, Vec::len) < cap;
            let ready = available && self.provider_ready(key);
            let demand = self.demand.lock().expect("origin demand");
            waiter.check(&demand, priority == 0, &cancelled)?;
            if available {
                // A pre-admitted preview or a waiter can outlive its original
                // admission. Do not dial on a newly cooled or blocked host.
                // The normal foreground retry will wait in acquire_with_pacing.
                if !ready { return Err(ureq::Error::ConnectionFailed); }
                waiter.check(&demand, priority == 0, &cancelled)?;
                state.next += 1;
                let id = state.next;
                state.entries.entry(key).or_default().push((id, Weak::new()));
                drop(demand);
                let waited = started.elapsed().as_millis() as u64;
                if waited > 0 {
                    eprintln!("nvp: origin-conn-wait gen={generation} wait_ms={waited}");
                }
                #[cfg(test)]
                self.priorities.lock().expect("test priorities").push(priority);
                return Ok(ConnectionPermit { key, id, policy: self.clone() });
            }
            if !counted {
                counted = true;
                let count = self.waiters.lock().expect("origin waiters").len();
                drop(demand);
                drop(state);
                eprintln!("nvp: origin-conn-queue gen={generation} waiters={} cap={cap}",
                    count);
                // Logging can block. Recheck under the admission mutex
                // before parking in case a cancel or release raced with it.
                continue;
            }
            drop(state);
            waiter.park(demand, WINDOW, OriginWait::HostSlot);
        }
    }

    fn release_connection(&self, key: u64, id: u64) {
        let mut state = self.connections.lock().expect("origin connections");
        if let Some(entries) = state.entries.get_mut(&key) {
            entries.retain(|(entry, _)| *entry != id);
            if entries.is_empty() { state.entries.remove(&key); }
        }
        drop(state);
        self.wake();
    }

    fn now(&self) -> u64 {
        #[cfg(test)]
        { if self.wall_clock { now_ms() } else { *self.clock.lock().expect("origin clock") } }
        #[cfg(not(test))]
        { now_ms() }
    }

    fn node(nodes: &mut Vec<Node>, key: u64, now: u64) -> Option<&mut Node> {
        let position = if let Some(position) = nodes.iter().position(|node| node.key == key) {
            position
        } else {
            if nodes.len() >= 64 {
                let oldest = nodes.iter().enumerate().filter(|(_, node)|
                    node.blocked_until <= now && node.throttle_until <= now
                    && now.saturating_sub(node.used) >= MINUTE)
                    .min_by_key(|(_, node)| node.used).map(|(position, _)| position)?;
                nodes.swap_remove(oldest);
            }
            nodes.push(Node { key, requests: VecDeque::with_capacity(12),
                connections: VecDeque::with_capacity(6), ..Node::default() });
            nodes.len() - 1
        };
        nodes[position].used = now;
        Some(&mut nodes[position])
    }

    #[cfg(test)]
    pub fn try_background(&self, scope: u64, key: u64, file: u64, generation: u64) -> bool {
        !self.reserve_low() && self.background_admission(scope, key, file, generation, true, false, false)
    }

    pub fn background_ready(&self, scope: u64, key: u64, file: u64, generation: u64) -> bool {
        !self.reserve_low() && self.background_admission(scope, key, file, generation, false, false, false)
    }

    /// A pooled hover spends only a request. Its admission cannot be used
    /// for a fresh dial if another request takes the socket in the meantime.
    pub fn try_scene_preview(&self, scope: u64, uri: &ureq::http::Uri, file: u64, generation: u64) -> bool {
        let host = uri.host().unwrap_or("");
        if self.reserve_low() || crate::transfer_slots::cooling_down(host) { return false; }
        let media = self.is_media_host(uri)
            || host.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback());
        let reuse = self.has_idle_socket(scope, uri);
        if !crate::transfer_slots::room_with_idle(reuse)
            || !self.background_admission(scope, key(uri), file, generation, true, media, reuse) {
            return false;
        }
        crate::transport::preview_reuse_only(reuse);
        true
    }

    /// Warm at most one spare media socket. An already drained header
    /// connection can serve the next hover. If the extra connection is
    /// busy instead, its current work is more important than a warmup.
    /// This is only for the speculative 4 KiB probe, never a user hover.
    pub fn try_prime_preview(&self, scope: u64, uri: &ureq::http::Uri, file: u64, generation: u64) -> bool {
        self.busy_connections_for(key(uri)) < 2 && !self.has_idle_socket(scope, uri)
            && self.try_scene_preview(scope, uri, file, generation)
    }

    // Wait out only the remaining local spacing between media frames.
    // Poll cancellation before admission rather than returning 202 and
    // making the UI guess when it can retry. No locks are held while asleep.
    pub fn admit_frame(&self, scope: u64, uri: &ureq::http::Uri, file: u64, generation: u64,
                       cancelled: impl Fn() -> bool) -> bool {
        let key = key(uri);
        if cancelled() || self.reserve_low() || !self.provider_ready(key)
            || crate::transfer_slots::cooling_down(uri.host().unwrap_or("")) { return false; }
        let now = self.now();
        let host_due = self.nodes.lock().expect("origin policy").iter()
            .find(|n| n.key == key).map_or(0, |node| node.next_frame);
        let file_due = self.files.lock().expect("origin file budgets").iter()
            .find(|(id, _)| *id == file).map_or(0, |(_, gate)| gate.next_frame);
        let remaining = host_due.max(file_due).saturating_sub(now).min(250);
        let until = Instant::now() + Duration::from_millis(remaining);
        while Instant::now() < until {
            if cancelled() || self.foreground_waiting(scope, 0) { return false; }
            std::thread::sleep(until.saturating_duration_since(Instant::now()).min(Duration::from_millis(10)));
        }
        !cancelled() && self.try_frame(scope, uri, file, generation)
    }

    /// A pointer-selected keyframe on a resolved media host. Give these
    /// small reads their own clock so a handful of hovers cannot consume
    /// the playhead's seek budget (or vice versa).
    /// Metadata, unknown origins and redirects retain the general policy.
    pub fn try_frame(&self, scope: u64, uri: &ureq::http::Uri, file: u64, generation: u64) -> bool {
        let host = uri.host().unwrap_or("");
        if !self.is_media_host(uri) && !host.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback()) {
            return self.try_scene_preview(scope, uri, file, generation);
        }
        if self.reserve_low() || self.is_superseded(scope, generation) || self.foreground_waiting(scope, 0)
            || crate::transfer_slots::cooling_down(host) { return false; }
        let key = key(uri);
        let reuse = self.has_idle_socket(scope, uri);
        if !crate::transfer_slots::room_with_idle(reuse)
            || self.busy_connections() >= crate::transport::SOCKET_CAP
            || self.busy_connections_for(key) >= self.connection_cap().saturating_sub(1) { return false; }
        let mut nodes = self.nodes.lock().expect("origin policy");
        let mut files = self.files.lock().expect("origin file budgets");
        let now = self.now();
        let Some(node) = Self::node(&mut nodes, key, now) else { return false; };
        let gate = file_gate(&mut files, file);
        if node.throttle_until > now || node.blocked_until > now
            || node.next_frame > now || gate.next_frame > now { return false; }
        // Bank two intervals while idle. A short sweep can start three
        // overlapping ranges, then refills at the original four per second.
        let debt = node.frame_debt.max(gate.frame_debt).max(now).saturating_add(250);
        let next = now.saturating_add(80).max(debt.saturating_sub(500));
        node.frame_debt = debt;
        gate.frame_debt = debt;
        node.next_frame = next;
        gate.next_frame = next;
        crate::transport::preview_reuse_only(reuse);
        true
    }

    fn background_admission(&self, scope: u64, key: u64, file: u64, generation: u64,
        charge: bool, interactive: bool, reuse: bool) -> bool {
        #[cfg(test)]
        if self.permissive { return true; }
        if self.is_superseded(scope, generation) || self.foreground_waiting(scope, 0) {
            return false;
        }
        if self.busy_connections() >= crate::transport::SOCKET_CAP
            || self.busy_connections_for(key) >= self.connection_cap().saturating_sub(1).max(1) { return false; }
        let mut nodes = self.nodes.lock().expect("origin policy");
        let mut files = self.files.lock().expect("origin file budgets");
        let now = self.now();
        let Some(node) = Self::node(&mut nodes, key, now) else { return false; };
        let gate = file_gate(&mut files, file);
        if node.throttle_until > now || node.blocked_until > now { return false; }
        if interactive {
            // Preview and priming never borrow the playhead's extra starts.
            for times in [&mut node.requests, &mut gate.requests] {
                prune(times, now);
                if media_burst_delay(times, now) > 0 { return false; }
            }
            if !reuse {
                for times in [&mut node.connections, &mut gate.connections] {
                    prune(times, now);
                    if media_burst_delay(times, now) > 0 { return false; }
                }
            }
        } else if !reuse && (delay(node, now, true, false) > 0 || gate_delay(gate, now, true, false) > 0
            || self.reserved_delay(node, gate, file, now) > 0)
            || delay(node, now, false, true) > 0 || gate_delay(gate, now, false, true) > 0 {
            return false;
        }
        if charge {
            if !reuse {
                node.connections.push_back(now);
                gate_record(gate, now, true);
            }
            node.requests.push_back(now);
            gate_record(gate, now, false);
        }
        true
    }

    pub fn acquire(&self, scope: u64, key: u64, file: u64, connection: bool, background: bool,
        pausable: bool, generation: u64, cancelled: impl Fn() -> bool) -> Result<(), ureq::Error> {
        self.acquire_with_pacing(scope, key, file, connection, background, pausable, generation,
            false, cancelled)
    }

    pub fn acquire_with_pacing(&self, scope: u64, key: u64, file: u64, connection: bool,
        background: bool, pausable: bool, generation: u64, media_host: bool,
        cancelled: impl Fn() -> bool) -> Result<(), ureq::Error> {
        let start = if connection { Start::Connection } else { Start::Request };
        self.pace(scope, key, file, start, background, pausable, generation, media_host, cancelled)
            .map(|_| ())
    }

    pub(crate) fn pace(&self, scope: u64, key: u64, file: u64, start: Start,
        background: bool, pausable: bool, generation: u64, media_host: bool,
        cancelled: impl Fn() -> bool) -> Result<bool, ureq::Error> {
        #[cfg(test)]
        if self.permissive {
            return if cancelled() { Err(cancelled_before_send()) } else { Ok(true) };
        }
        let connection = start != Start::Request;
        let check_request = matches!(start, Start::CheckDial { request: true } | Start::TryDial { request: true });
        let try_dial = matches!(start, Start::TryDial { .. });
        let mut waiter = self.wait_begin(scope, generation);
        let playback = generation != 0 && !background;
        let playhead = playback && crate::transport::playhead_priority();
        let mut logged_wait = false;
        loop {
            let mut nodes = self.nodes.lock().expect("origin policy");
            let mut files = self.files.lock().expect("origin file budgets");
            let mut demand = self.demand.lock().expect("origin demand");
            waiter.check(&demand, background, &cancelled)?;
            // Background work must never take a budget unit while a foreground
            // request waits. Grid and prefetch probes also stand down for 30 s
            // after a seek: those are the units the seek's first Range needs.
            // Metadata and scrub-back traffic (`pausable == false`) is what the
            // player is blocked on, so it only yields to an actual waiter:
            // sleeping it for 30 s was a visible stall.
            let yield_to_demand = background && self.foreground_waiting(scope, generation);
            if yield_to_demand || (background && pausable && self.background_paused()) {
                if try_dial { return Ok(false); }
                waiter.clear();
                drop(nodes);
                drop(files);
                let seek = self.seek_at.load(Ordering::Acquire);
                let pause_until = self.reserve_until.load(Ordering::Acquire)
                    .max(if seek == 0 { 0 } else { seek.saturating_add(30_000) });
                let remaining = pause_until.saturating_sub(self.now());
                waiter.park(demand, if yield_to_demand { WINDOW } else { remaining.max(1) },
                    OriginWait::Priority);
                continue;
            }
            let now = self.now();
            let (wait, kind) = {
                let node = Self::node(&mut nodes, key, now).ok_or(ureq::Error::ConnectionFailed)?;
                if node.blocked_until > now { return Err(ureq::Error::ConnectionFailed); }
                let cooling = node.throttle_until.saturating_sub(now);
                let gate = file_gate(&mut files, file);
                let reserved = if connection && background {
                    self.reserved_delay(node, gate, file, now)
                } else { 0 };
                // Re-evaluate on every wake. A final response may verify
                // this host while another request is waiting on a strict gate.
                let interactive_media = playback && (media_host || node.verified_at(now));
                let clean_seek = interactive_media && playhead && node.pressure_until_ms <= now
                    && node.blocked_until <= now && demand.get(&scope).is_some_and(|latest|
                        latest.seek_until > now && latest.generation == generation
                        && latest.seek_fence <= waiter.seek_fence);
                let (tcp, http) = if interactive_media {
                    // Repeated starts for one gesture may use seven places.
                    // Reserve the eighth independently for the next seek's
                    // first TCP dial and GET, including a pooled first GET.
                    let burst = |times: &mut VecDeque<u64>, dial: bool| {
                        prune(times, now);
                        if !clean_seek { return media_burst_delay(times, now); }
                        let latest = &demand[&scope];
                        let started = if dial { latest.seek_dial_started } else { latest.seek_request_started };
                        burst_delay(times, now, SEEK_BURST - usize::from(started))
                    };
                    let tcp = if connection {
                        burst(&mut node.connections, true).max(burst(&mut gate.connections, true))
                    } else { 0 };
                    let http = if !connection || check_request {
                        burst(&mut node.requests, false).max(burst(&mut gate.requests, false))
                    } else { 0 };
                    (tcp, http)
                } else {
                    let tcp = if connection {
                        delay(node, now, true, false).max(gate_delay(gate, now, true, false)).max(reserved)
                    } else { 0 };
                    let http = if !connection || check_request {
                        delay(node, now, false, background).max(gate_delay(gate, now, false, background))
                    } else { 0 };
                    (tcp, http)
                };
                let mut budget = tcp.max(http);
                if playback && !interactive_media && node.verified_media {
                    // The strict minute gate can outlive the 60 s demotion.
                    budget = budget.min(node.pressure_until_ms.saturating_sub(now));
                }
                let wait = cooling.max(budget);
                if wait != 0 && try_dial { return Ok(false); }
                if scope != 0 && (!background || !pausable) && wait != 0 {
                    waiter.report(TimedWait { scope,
                        budget_until: if budget > 0 { now.saturating_add(budget) } else { 0 },
                        throttle_until: node.throttle_until,
                    });
                } else {
                    waiter.clear();
                }
                if wait == 0 {
                    // This is the admission point. Commits synchronize on
                    // demand. Recheck the token before changing either ledger.
                    waiter.check(&demand, background, &cancelled)?;
                    if matches!(start, Start::CheckDial { .. }) { return Ok(true); }
                    if clean_seek {
                        let latest = demand.get_mut(&scope).expect("committed seek");
                        if connection { latest.seek_dial_started = true; }
                        else { latest.seek_request_started = true; }
                    }
                    if connection { node.connections.push_back(now); } else { node.requests.push_back(now); }
                    gate_record(gate, now, connection);
                    drop(demand);
                    if interactive_media { return Ok(true); }
                    let threshold = if connection { 5 } else { 9 };
                    let bit = if connection { 2 } else { 1 };
                    let count = if connection { node.connections.len() } else { node.requests.len() };
                    if count >= threshold && node.warned & bit == 0 {
                        node.warned |= bit;
                        eprintln!("nvp: origin-budget warning kind=host-{} count={count} limit={}",
                            if connection { "tcp" } else { "request" }, if connection { 6 } else { 12 });
                    }
                    gate_warn(gate, connection, "file");
                    return Ok(true);
                }
                // Cooldown and pacing deadlines can overlap. Attribute the
                // overlap once to provider cooldown, then recompute the rest.
                if cooling > 0 { (cooling, OriginWait::Cooldown) }
                else if tcp >= http { (budget, OriginWait::TcpRate) }
                else { (budget, OriginWait::RequestRate) }
            };
            if !logged_wait {
                logged_wait = true;
                drop(demand);
                drop(files);
                drop(nodes);
                eprintln!("nvp: origin-budget-wait gen={generation} wait_ms={wait} kind={} priority={}",
                    if matches!(kind, OriginWait::TcpRate) { "tcp" } else { "request" },
                    if background { "background" } else { "foreground" });
                continue;
            }
            drop(files);
            drop(nodes);
            // A background connection reservation can relax earlier than
            // its rolling window when the last foreground activity expires.
            let wait = if background && connection { wait.min(100) } else { wait };
            waiter.park(demand, wait, kind);
        }
    }

    /// Earliest timed budget admission among demand requests for this cache,
    /// plus any observed provider cooldown. Idle full budgets, speculative
    /// work and waits for a live socket have no reliable playback countdown.
    pub fn wait_remaining(&self, scope: u64, host: Option<u64>) -> (Option<u64>, Option<u64>) {
        if host.is_some() {
            PLAYBACK_SCOPE.with(|capture| {
                if capture.get() == Some(0) { capture.set(Some(scope)); }
            });
        }
        let now = self.now();
        let host_throttle = host.and_then(|key| self.nodes.lock().expect("origin policy").iter()
            .find(|node| node.key == key).map(|node| node.throttle_until)).unwrap_or(0);
        let waits = self.timed_waits.lock().expect("timed origin waits");
        let scoped = waits.values().filter(|wait| wait.scope == scope);
        let budget = scoped.clone().map(|wait| wait.budget_until).filter(|until| *until > now).min();
        let throttle = scoped.map(|wait| wait.throttle_until).max().unwrap_or(0).max(host_throttle);
        let seconds = |until: u64| until.saturating_sub(now).div_ceil(1000);
        (budget.map(seconds), (throttle > now).then(|| seconds(throttle)))
    }

    /// An extra demand lane never displaces another foreground waiter. The
    /// ordinary acquire paths still charge the real request and live socket.
    pub fn media_lane_ready(&self, scope: u64, key: u64) -> bool {
        // A sibling download can report pressure without setting this
        // cache's cooldown. Keep optional lanes quiet even on known CDNs.
        let now = self.now();
        let ready = self.nodes.lock().expect("origin policy").iter().find(|node| node.key == key)
            .is_none_or(|node| node.blocked_until <= now && node.pressure_until_ms <= now);
        ready && self.busy_connections() < crate::transport::SOCKET_CAP
            && self.wait_remaining(scope, Some(key)) == (None, None)
            && !self.foreground_waiting(scope, 0)
    }

    /// Before giving up a working response, check the cost of one ordinary
    /// foreground GET and a possible reconnect. Never spend a budget here.
    /// The actual requests still go through acquire_with_pacing. Be
    /// conservative even on hosts eligible for interactive media pacing.
    pub fn can_replace_reader(&self, scope: u64, host: u64, file: u64) -> bool {
        if !self.media_lane_ready(scope, host) { return false; }
        let Ok(mut nodes) = self.nodes.try_lock() else { return false; };
        let Ok(mut files) = self.files.try_lock() else { return false; };
        let now = self.now();
        if let Some(node) = nodes.iter_mut().find(|n| n.key == host) {
            if node.throttle_until > now || delay(node, now, false, false) != 0 ||
                delay(node, now, true, false) != 0 { return false; }
        }
        if let Some((_, gate)) = files.iter_mut().find(|(id, _)| *id == file) {
            if gate_delay(gate, now, false, false) != 0 ||
                gate_delay(gate, now, true, false) != 0 { return false; }
        }
        true
    }

    /// Replace the connection a starved player is reading from. It is paced
    /// like the request it becomes: on a media host the second lane alone can
    /// use up the rolling minute, which left a dying connection in place.
    pub fn can_reopen_media(&self, scope: u64, host: u64, file: u64) -> bool {
        if !self.media_lane_ready(scope, host) { return false; }
        let Ok(nodes) = self.nodes.try_lock() else { return false; };
        let Ok(files) = self.files.try_lock() else { return false; };
        let now = self.now();
        let ready = |times: &VecDeque<u64>| media_burst_delay(times, now) == 0;
        nodes.iter().find(|n| n.key == host).is_none_or(|node| node.throttle_until <= now
            && node.blocked_until <= now && ready(&node.requests) && ready(&node.connections))
            && files.iter().find(|(id, _)| *id == file)
                .is_none_or(|(_, gate)| ready(&gate.requests) && ready(&gate.connections))
    }

    pub fn wake(&self) {
        let _demand = self.demand.lock().expect("origin demand");
        self.changed.notify_all();
    }

    /// An existing admission only pays for pacing. A newly issued provider
    /// cooldown still applies to that request, including a pooled connection.
    pub(crate) fn provider_ready(&self, key: u64) -> bool {
        let nodes = self.nodes.lock().expect("origin policy");
        let now = self.now();
        nodes.iter().find(|node| node.key == key).is_none_or(|node|
            node.blocked_until <= now && node.throttle_until <= now)
    }

    pub fn is_media_host(&self, uri: &ureq::http::Uri) -> bool {
        if is_torbox_media_host(uri.host().unwrap_or("")) { return true; }
        let host = key(uri);
        self.nodes.lock().expect("origin policy").iter().find(|node| node.key == host)
            .is_some_and(|node| node.verified_at(self.now()))
    }

    fn observe_response(&self, uri: &ureq::http::Uri, status: u16, headers: &ureq::http::HeaderMap,
        offset: u64) {
        let Some(host) = uri.host() else { return; };
        let key = key(uri);
        if matches!(status, 200 | 206) {
            let verified = status == 206 && crate::transport::valid_media_range(headers, offset);
            let mut nodes = self.nodes.lock().expect("origin policy");
            let Some(node) = Self::node(&mut nodes, key, self.now()) else { return; };
            let changed = node.network_failures != 0 || (verified && !node.verified_media);
            node.clear_network_failures();
            node.verified_media |= verified;
            drop(nodes);
            if changed { self.wake(); }
        }
        let retry = headers.contains_key("retry-after");
        // A 403 belongs to the minted URL. Link::notice_status owns renewal.
        // A bare 503 revokes media promotion without imposing a 429 delay.
        if status == 429 || (status == 503 && retry) {
            self.throttle_for(key, retry_after(headers), Some(host));
        } else if status == 503 || retry {
            self.note_pressure(key);
        }
    }

    pub(crate) fn note_pressure(&self, key: u64) {
        let mut nodes = self.nodes.lock().expect("origin policy");
        let now = self.now();
        if let Some(node) = Self::node(&mut nodes, key, now) {
            node.note_pressure(now);
        }
        drop(nodes);
        self.wake();
    }

    /// Return the authoritative monotonic deadline in milliseconds. The
    /// shared transfer lease only mirrors this decision, never recalculates it.
    pub fn throttle(&self, key: u64, retry_after_s: Option<u64>) -> u64 {
        self.throttle_for(key, retry_after_s, None)
    }

    fn throttle_for(&self, key: u64, retry_after_s: Option<u64>, host: Option<&str>) -> u64 {
        let mut nodes = self.nodes.lock().expect("origin policy");
        let now = self.now();
        // Even a full bounded table must still publish the provider's
        // deadline to the other process.
        let mut fallback = Node::default();
        let node = Self::node(&mut nodes, key, now).unwrap_or(&mut fallback);
        let previous = node.throttle_until;
        let until = node.throttle(now, retry_after_s);
        drop(nodes);
        if until > previous {
            self.wake();
            if let Some(host) = host {
                let remaining = until.saturating_sub(self.now());
                if remaining > 0 {
                    crate::transfer_slots::record_backoff_for(host, Duration::from_millis(remaining));
                }
            }
            let seconds = until.saturating_sub(now).div_ceil(1000);
            crate::diag::record(crate::diag::PlaybackEvent::Cooldown { seconds });
            eprintln!("nvp: origin-throttled host={key} for_s={seconds}");
        }
        until
    }

    pub fn block(&self, key: u64, reason: &'static str) {
        // Also protect callers still using the old refusal classifier.
        if Some(reason) == refusal(403) { return; }
        let ceiling = node_block_ms();
        let mut nodes = self.nodes.lock().expect("origin policy");
        let now = self.now();
        let Some(node) = Self::node(&mut nodes, key, now) else { return; };
        let delay = (NETWORK_BACKOFF_S[node.network_failures] * 1000).min(ceiling);
        node.network_failures = (node.network_failures + 1).min(NETWORK_BACKOFF_S.len() - 1);
        node.blocked_until = now.saturating_add(delay);
        node.reason = (delay > 0).then_some(reason);
        drop(nodes);
        if delay == 0 { return; }
        eprintln!("nvp: origin_down reason={reason} blocked_s={}", delay / 1000);
        self.wake();
    }

    pub fn clear_block(&self, key: u64) {
        let mut nodes = self.nodes.lock().expect("origin policy");
        let Some(node) = nodes.iter_mut().find(|node| node.key == key) else { return; };
        node.clear_network_failures();
        drop(nodes);
        self.wake();
    }

    pub fn status(&self, key: u64) -> (Option<&'static str>, u64) {
        let mut nodes = self.nodes.lock().expect("origin policy");
        let now = self.now();
        let Some(node) = nodes.iter_mut().find(|node| node.key == key) else { return (None, 0); };
        if node.blocked_until <= now { node.reason = None; }
        (node.reason, node.blocked_until.saturating_sub(now).div_ceil(1000))
    }

    pub fn total(&self, key: u64, value: Option<u64>) -> Option<u64> {
        let mut metadata = self.metadata.lock().expect("origin lengths");
        if let Some(position) = metadata.iter().position(|(entry, _)| *entry == key) {
            if let Some(value) = value { metadata[position].1 = value; }
            return Some(metadata[position].1);
        }
        if let Some(value) = value {
            if metadata.len() == 64 { metadata.remove(0); }
            metadata.push((key, value));
        }
        value
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;

    fn set_clock(policy: &Policy, now: u64) {
        *policy.clock.lock().expect("origin clock") = now;
    }

    fn throttle_until(policy: &Policy, key: u64) -> u64 {
        policy.nodes.lock().expect("origin policy").iter()
            .find(|node| node.key == key).expect("throttled node").throttle_until
    }

    fn observe_parking(policy: &Policy) -> mpsc::Receiver<OriginWait> {
        let (tx, rx) = mpsc::sync_channel(1);
        *policy.parking.lock().unwrap() = Some(tx);
        rx
    }

    fn media_headers() -> ureq::http::HeaderMap {
        let mut headers = ureq::http::HeaderMap::new();
        headers.insert("content-range", "bytes 7-10/100".parse().unwrap());
        headers.insert("content-length", "4".parse().unwrap());
        headers.insert("content-type", "video/mp4".parse().unwrap());
        headers
    }

    #[test]
    fn committed_clean_scrubs_share_eight_http_and_tcp_starts_without_resetting_either_clock() {
        let p = real_test_policy();
        let url = "https://fixture.apac.tb-cdn.pw/movie?mint=1";
        let uri = url.parse().unwrap();
        let (host, file) = (key(&uri), file_identity(url));
        let media = is_torbox_media_host(uri.host().unwrap());
        let dial = |generation| p.pace(42, host, file, Start::TryDial { request: true },
            false, false, generation, media, || false).unwrap();
        // Three opening starts followed by five seeks inside the first window.
        // Subsequent playhead jumps arrive every 1 s, well past the old minute cap.
        for i in 0..23u64 {
            set_clock(&p, if i < 8 { i * 320 } else { 5_000 + (i - 8) * 1_000 });
            if i >= 3 { p.commit_seek(42, new_seek_fence()); }
            assert!(dial(i + 1), "dial {i}");
            p.acquire_with_pacing(42, host, file, false, false, false, i + 1, media, || false).unwrap();
            if i == 7 {
                assert!(!dial(i + 1), "ninth start must still be paced");
                assert!(!p.can_reopen_media(42, host, file));
                assert!(!p.try_scene_preview(42, &uri, file, i + 1));
            }
        }
        let nodes = p.nodes.lock().unwrap();
        let files = p.files.lock().unwrap();
        assert_eq!(nodes[0].connections.len(), 23);
        assert_eq!(nodes[0].requests, nodes[0].connections);
        assert_eq!(files[0].1.connections, nodes[0].connections);
        assert_eq!(files[0].1.requests, nodes[0].requests);
    }

    #[test]
    fn extra_starts_require_the_seeking_playhead_and_no_recent_provider_pressure() {
        for cooled in [true, false] {
            let p = real_test_policy();
            if cooled {
                p.throttle(7, Some(30));
                set_clock(&p, 30_000);
            }
            for _ in 0..4 {
                p.acquire_with_pacing(42, 7, 9, false, false, false, 1, true, || false).unwrap();
            }
            let dial = |scope| p.pace(scope, 7, 9, Start::TryDial { request: true },
                false, false, 1, true, || false).unwrap();
            assert!(!dial(42));
            p.commit_seek(42, new_seek_fence());
            assert!(!dial(43));
            assert!(!crate::transport::scoped_priority(1, || dial(42)));
            assert!(!crate::transport::preview(true, || dial(42)));
            assert!(!crate::transport::background(|| crate::transport::scoped_priority(2, || dial(42))));
            let warm = crate::transport::Priority::warm();
            warm.promote();
            assert!(!warm.run(|| dial(42)));
            assert_eq!(dial(42), !cooled);
            p.note_pressure(7);
            assert!(!dial(42));
            assert_eq!(p.charged_connections(7), usize::from(!cooled));
            let recovery = p.now() + MINUTE;
            set_clock(&p, recovery - 1);
            for _ in 0..4 {
                p.acquire_with_pacing(42, 7, 9, false, false, false, 1, true, || false).unwrap();
            }
            p.commit_seek(42, new_seek_fence());
            assert!(!dial(42));
            set_clock(&p, recovery);
            assert!(dial(42), "pressure must expire after one minute");
        }
    }

    #[test]
    fn expired_network_block_allows_the_clean_seek_burst_again() {
        let p = real_test_policy();
        set_clock(&p, 1_000);
        for _ in 0..4 {
            p.acquire_with_pacing(42, 7, 9, false, false, false, 1, true, || false).unwrap();
        }
        p.block(7, "connection reset");
        p.block(7, "network timeout");
        p.commit_seek(42, new_seek_fence());
        let dial = || p.pace(42, 7, 9, Start::TryDial { request: true },
            false, false, 1, true, || false);
        set_clock(&p, 1_999);
        assert!(dial().is_err());
        set_clock(&p, 2_000);
        assert!(dial().unwrap(), "an expired nonzero deadline cannot disable the extra starts");
    }

    #[test]
    fn repeated_starts_leave_the_eighth_dial_and_get_for_the_newest_commit() {
        let p = real_test_policy();
        let dial = Start::TryDial { request: true };
        let start = |kind, generation| p.pace(42, 7, 9, kind, false, false, generation, true, || false);
        p.commit_seek(42, new_seek_fence());
        for _ in 0..7 {
            assert!(start(dial, 1).unwrap());
            assert!(start(Start::Request, 1).unwrap());
        }
        assert!(!start(dial, 1).unwrap(), "continuations cannot spend the reserved place");
        p.supersede(42, 2);
        p.commit_seek(42, new_seek_fence());
        assert!(start(dial, 1).is_err(), "stale generation is withdrawn");
        for _ in 0..2 {
            assert!(start(Start::CheckDial { request: true }, 2).unwrap());
        }
        assert!(start(dial, 2).unwrap());
        assert!(start(Start::Request, 2).unwrap(), "the dial did not spend the reserved GET");
        p.commit_seek(42, new_seek_fence());
        assert!(!start(dial, 3).unwrap(), "no ninth start and no refund for an abandoned seek");
        let nodes = p.nodes.lock().unwrap();
        assert_eq!(nodes[0].requests.len(), 8);
        assert_eq!(nodes[0].connections.len(), 8);
    }

    #[test]
    fn checking_both_start_clocks_and_losing_the_dial_race_spends_nothing() {
        let p = real_test_policy();
        let check = Start::CheckDial { request: true };
        let dial = Start::TryDial { request: true };
        assert!(p.pace(42, 7, 9, check, false, false, 1, true, || false).unwrap());
        for start in [dial, Start::Request] {
            let checks = AtomicU64::new(0);
            let error = p.pace(42, 7, 9, start, false, false, 1, true,
                || checks.fetch_add(1, Ordering::Relaxed) != 0).unwrap_err();
            assert!(matches!(error, ureq::Error::Io(ref e)
                if e.kind() == std::io::ErrorKind::Interrupted && e.to_string() == "cancelled-before-send"));
        }
        for _ in 0..4 {
            p.acquire_with_pacing(42, 7, 9, false, false, false, 1, true, || false).unwrap();
        }
        assert!(!p.pace(42, 7, 9, dial, false, false, 1, true, || false).unwrap());
        assert_eq!(p.charged_connections(7), 0);
        let files = p.files.lock().unwrap();
        assert!(files[0].1.connections.is_empty());
        assert_eq!(files[0].1.requests.len(), 4);
    }

    fn assert_withdrawn(began: Instant, rx: mpsc::Receiver<(bool, Instant)>) {
        let (rejected, ended) = rx.recv_timeout(Duration::from_secs(2)).expect("missed cancellation");
        assert!(rejected, "stale waiter was admitted");
        let elapsed = ended.duration_since(began);
        assert!(elapsed < Duration::from_millis(10), "withdrawal took {elapsed:?}");
    }

    #[test]
    fn sleeping_media_waiters_withdraw_before_the_burst_reopens() {
        for connection in [false, true] {
            for cause in ["generation", "token", "seek"] {
                let policy = real_test_policy();
                let host = 7;
                let file = file_identity("https://media.tb-cdn.pw/file?mint=1");
                let alias = file_identity("https://media.tb-cdn.pw/file?mint=2");
                assert_eq!(file, alias);
                for at in [0, 100, 200, 300] {
                    set_clock(&policy, at);
                    policy.acquire_with_pacing(42, host, file, connection, false, false, 1, true,
                        || false).unwrap();
                }
                set_clock(&policy, 2_000);
                let parked = observe_parking(&policy);
                let (done, ended) = mpsc::sync_channel(1);
                let token = Arc::new(crate::transport::Cancellation::default());
                let child = token.clone();
                let worker = policy.clone();
                let waiter = std::thread::spawn(move || {
                    let result = worker.acquire_with_pacing(42, host, alias, connection, false,
                        false, 1, true, || child.cancelled());
                    done.send((result.is_err(), Instant::now())).unwrap();
                });
                assert_eq!(parked.recv_timeout(Duration::from_secs(2)).unwrap(),
                    if connection { OriginWait::TcpRate } else { OriginWait::RequestRate });
                assert_eq!(policy.wait_remaining(42, Some(host)), (Some(3), None));
                let began = Instant::now();
                match cause {
                    "generation" => policy.supersede(42, 2),
                    // Cancellation::cancel wakes the production singleton.
                    // Deliver the same notification to this test's policy.
                    "token" => { token.cancel(); policy.wake(); }
                    _ => policy.for_scope(42).note_seek(),
                }
                assert_withdrawn(began, ended);
                waiter.join().unwrap();
                assert!(policy.waiters.lock().unwrap().is_empty());
                assert_eq!(policy.wait_remaining(42, None), (None, None));
                assert_eq!(policy.held_connections(), 0);
                {
                    let nodes = policy.nodes.lock().unwrap();
                    let files = policy.files.lock().unwrap();
                    let gate = &files[0].1;
                    let starts = if connection { &nodes[0].connections } else { &nodes[0].requests };
                    assert_eq!(starts, &VecDeque::from([0, 100, 200, 300]));
                    assert_eq!(starts, if connection { &gate.connections } else { &gate.requests });
                }
                // A title/scope alias cannot reset either ledger. Exactly
                // one start becomes available at the original 5 s boundary.
                set_clock(&policy, 4_999);
                assert!(!policy.can_reopen_media(43, host, alias));
                assert!(!policy.can_reopen_media(43, host + 1, alias));
                set_clock(&policy, 5_000);
                assert!(policy.can_reopen_media(43, host, alias));
                policy.acquire_with_pacing(43, host, alias, connection, false, false, 1, true,
                    || false).unwrap();
                assert!(!policy.can_reopen_media(43, host, alias));
            }
        }
    }

    #[test]
    fn seek_withdraws_only_the_waiter_and_keeps_all_four_live_leases() {
        let policy = real_test_policy();
        let mut held: Vec<_> = (0..4).map(|_|
            policy.acquire_connection(42, 7, 2, 1, || false).unwrap()).collect();
        let parked = observe_parking(&policy);
        let (done, ended) = mpsc::sync_channel(1);
        let worker = policy.clone();
        let waiter = std::thread::spawn(move || {
            let result = worker.acquire_connection(42, 7, 2, 1, || false);
            done.send((result.is_err(), Instant::now())).unwrap();
        });
        assert_eq!(parked.recv_timeout(Duration::from_secs(2)).unwrap(), OriginWait::HostSlot);
        assert_eq!(policy.wait_remaining(42, Some(7)), (None, None));
        let began = Instant::now();
        policy.commit_seek(42, new_seek_fence());
        assert_withdrawn(began, ended);
        waiter.join().unwrap();
        assert_eq!(policy.held_connections_for(7), 4);
        assert!(policy.waiters.lock().unwrap().is_empty());
        drop(held.pop());
        held.push(policy.acquire_connection(42, 7, 2, 1, || false).unwrap());
        assert_eq!(policy.held_connections(), 4);
        drop(held);
        assert_eq!(policy.held_connections(), 0);
    }

    #[test]
    fn final_token_check_precedes_both_ledger_writes() {
        for connection in [true, false] {
            let policy = real_test_policy();
            let checks = AtomicU64::new(0);
            let result = policy.acquire_with_pacing(42, 7, 9, connection, false, false, 1, true,
                || checks.fetch_add(1, Ordering::Relaxed) != 0);
            assert!(result.is_err());
            let nodes = policy.nodes.lock().unwrap();
            let files = policy.files.lock().unwrap();
            assert!(nodes[0].requests.is_empty() && nodes[0].connections.is_empty());
            assert!(files[0].1.requests.is_empty() && files[0].1.connections.is_empty());
        }
    }

    #[test]
    fn scoped_handles_share_budgets_and_snapshot_ignores_the_parallel_lane() {
        let policy = real_test_policy();
        let primary = policy.for_scope(42);
        let parallel = policy.for_scope(43);
        let capture = || playback_scope(|| {
            primary.wait_remaining(42, Some(7));
            parallel.wait_remaining(43, None);
        });
        assert_eq!(capture(), Some(42));
        assert_eq!(playback_scope(|| { parallel.wait_remaining(43, None); }), None);
        assert_eq!(playback_scope(|| {
            assert_eq!(capture(), Some(42));
            parallel.wait_remaining(43, Some(8));
        }), Some(43));
        assert_eq!(playback_scope(|| {}), None);
        for _ in 0..4 {
            primary.acquire_with_pacing(42, 7, 9, false, false, false, 1, true, || false).unwrap();
        }
        let before = parallel.wait_begin(43, 1);
        primary.note_seek();
        before.check(&policy.demand.lock().unwrap(), false, &|| false).unwrap();
        drop(before);
        assert!(!parallel.can_reopen_media(43, 7, 10));
        assert!(!parallel.can_reopen_media(43, 8, 9));
        let permit = primary.acquire_connection(42, 7, 2, 1, || false).unwrap();
        assert_eq!(parallel.held_connections(), 1);
        drop(permit);
        assert_eq!(policy.held_connections(), 0);
    }

    #[test]
    fn a_paused_probe_can_withdraw_without_waiting_out_the_seek_pause() {
        let policy = real_test_policy();
        let parked = observe_parking(&policy);
        policy.note_seek();
        let token = Arc::new(crate::transport::Cancellation::default());
        let child = token.clone();
        let worker = policy.clone();
        let (done, ended) = mpsc::sync_channel(1);
        let waiter = std::thread::spawn(move || {
            let result = worker.acquire(42, 7, 9, false, true, true, 0, || child.cancelled());
            done.send((result.is_err(), Instant::now())).unwrap();
        });
        assert_eq!(parked.recv_timeout(Duration::from_secs(2)).unwrap(), OriginWait::Priority);
        let began = Instant::now();
        token.cancel();
        policy.wake();
        assert_withdrawn(began, ended);
        waiter.join().unwrap();
        assert!(policy.nodes.lock().unwrap().is_empty());
        assert!(policy.background_paused());
    }

    #[test]
    fn a_startup_reposition_fences_the_opening_generation_without_extending_a_user_pause() {
        let policy = real_test_policy();
        let opening = policy.for_scope(42);
        let old = policy.wait_begin(42, 1);
        let metadata = policy.wait_begin(42, 0);
        let other = policy.wait_begin(43, 1);
        opening.note_startup_reposition();
        let current = policy.wait_begin(42, 1);
        {
            let demand = policy.demand.lock().unwrap();
            assert!(old.check(&demand, false, &|| false).is_err());
            for waiter in [&metadata, &other, &current] {
                waiter.check(&demand, false, &|| false).unwrap();
            }
        }
        assert!(!policy.background_paused());
        set_clock(&policy, 1_000);
        policy.for_scope(43).note_seek();
        policy.throttle(7, Some(120));
        set_clock(&policy, 30_000);
        opening.note_startup_reposition();
        assert!(policy.background_paused());
        set_clock(&policy, 31_000);
        assert!(!policy.background_paused());
        assert_eq!(policy.wait_remaining(42, Some(7)), (None, Some(90)));
    }

    #[test]
    fn seek_fence_is_scoped_and_leaves_metadata_and_future_demand_alone() {
        let policy = real_test_policy();
        let older = policy.wait_begin(42, 5);
        let metadata = policy.wait_begin(42, 0);
        let parallel = policy.wait_begin(43, 1);
        let delayed = new_seek_fence();
        policy.commit_seek(42, new_seek_fence());
        let current = policy.wait_begin(42, 5);
        policy.commit_seek(42, delayed);
        let demand = policy.demand.lock().unwrap();
        assert!(older.check(&demand, false, &|| false).is_err());
        for waiter in [&metadata, &parallel, &current] {
            waiter.check(&demand, false, &|| false).unwrap();
        }
    }

    #[test]
    fn cancelling_a_throttled_waiter_never_clears_the_provider_deadline() {
        let policy = real_test_policy();
        policy.throttle(7, Some(120));
        let parked = observe_parking(&policy);
        let worker = policy.clone();
        let (done, ended) = mpsc::sync_channel(1);
        let waiter = std::thread::spawn(move || {
            let result = worker.acquire(42, 7, 9, false, false, false, 1, || false);
            done.send((result.is_err(), Instant::now())).unwrap();
        });
        assert_eq!(parked.recv_timeout(Duration::from_secs(2)).unwrap(), OriginWait::Cooldown);
        let began = Instant::now();
        policy.supersede(42, 2);
        assert_withdrawn(began, ended);
        waiter.join().unwrap();
        assert_eq!(policy.wait_remaining(42, None), (None, None));
        assert_eq!(policy.wait_remaining(43, Some(7)), (None, Some(120)));
        assert!(!policy.provider_ready(7));
    }

    #[test]
    fn falling_reserve_pauses_probes_but_never_demand_or_required_metadata() {
        let policy = Policy::default();
        policy.note_playback_pressure(true);
        assert!(policy.background_paused());
        assert!(!policy.try_background(7, 8, 9, 0));
        assert!(!policy.background_ready(7, 8, 9, 0));
        let media = "https://node.tb-cdn.pw/movie".parse().unwrap();
        assert!(!policy.try_frame(7, &media, 9, 0));
        assert!(!policy.try_prime_preview(7, &media, 9, 0));
        assert_eq!(policy.charged_connections(8), 0);
        policy.acquire(7, 8, 9, true, false, true, 1, || false).unwrap();
        policy.acquire(7, 8, 9, false, true, false, 0, || false).unwrap();
        policy.note_playback_pressure(false);
        assert!(!policy.background_paused());
        assert!(policy.try_background(7, 8, 9, 1));
        policy.note_playback_pressure(true);
        set_clock(&policy, 4999);
        assert!(policy.background_paused());
        set_clock(&policy, 5000);
        assert!(!policy.background_paused(), "lost player cannot block probes forever");
    }

    #[test]
    fn replacing_a_slow_reader_respects_host_and_file_budgets_without_charging() {
        let policy = test_policy_with_cap(4);
        set_clock(&policy, 1_000);
        for _ in 0..6 {
            assert!(policy.can_replace_reader(8, 9, 10));
            policy.acquire(8, 9, 10, true, false, false, 1, || false).unwrap();
        }
        assert_eq!(policy.charged_connections(9), 6);
        assert!(!policy.can_replace_reader(8, 9, 11));
        assert!(!policy.can_replace_reader(8, 7, 10));
        assert!(policy.can_replace_reader(8, 7, 11));
        set_clock(&policy, 64_000);
        assert!(policy.can_replace_reader(8, 9, 10));
        for _ in 0..4 {
            policy.acquire(8, 9, 10, false, false, false, 1, || false).unwrap();
        }
        assert!(!policy.can_replace_reader(8, 9, 11));
        assert!(!policy.can_replace_reader(8, 7, 10));
        set_clock(&policy, 69_100);
        assert!(policy.can_replace_reader(8, 9, 10));
        policy.throttle(9, Some(45));
        assert!(!policy.can_replace_reader(8, 9, 10));
    }

    #[test]
    fn reopening_a_starved_media_reader_is_paced_like_the_request_it_becomes() {
        let policy = test_policy_with_cap(4);
        // Fourteen lane requests in under a minute, never more than one per 3 s.
        for step in 0..14 {
            set_clock(&policy, 1_000 + step * 3_000);
            policy.acquire_with_pacing(8, 9, 10, false, false, false, 1, true, || false).unwrap();
        }
        assert!(!policy.can_replace_reader(8, 9, 10));
        assert!(policy.can_reopen_media(8, 9, 10));
        for _ in 0..2 {
            policy.acquire_with_pacing(8, 9, 10, false, false, false, 1, true, || false).unwrap();
        }
        assert!(!policy.can_reopen_media(8, 9, 10), "four starts in five seconds");
        assert!(!policy.can_reopen_media(8, 7, 10), "the same file on another node");
        set_clock(&policy, 60_000);
        assert!(policy.can_reopen_media(8, 9, 10));
        policy.throttle(9, Some(45));
        assert!(!policy.can_reopen_media(8, 9, 10));
        policy.block(9, "fixture unavailable");
        assert!(!policy.can_reopen_media(8, 9, 10));
    }

    #[test]
    fn extra_media_lane_yields_to_real_provider_cooldown_and_occupied_connections() {
        let policy = test_policy_with_cap(4);
        assert!(policy.media_lane_ready(8, 9));
        policy.throttle(9, Some(45));
        assert!(!policy.media_lane_ready(8, 9));
        set_clock(&policy, 45_001);
        assert!(policy.provider_ready(9));
        assert!(!policy.media_lane_ready(8, 9));
        set_clock(&policy, MINUTE);
        assert!(policy.media_lane_ready(8, 9));
        let leases: Vec<_> = (0..3).map(|_| policy.acquire_connection(8, 9, 2, 1, || false).unwrap()).collect();
        assert!(!policy.media_lane_ready(8, 9));
        drop(leases);
        policy.block(9, "fixture unavailable");
        assert!(policy.media_lane_ready(8, 9), "first failure allows a fast retry");
        policy.block(9, "fixture unavailable");
        assert!(!policy.media_lane_ready(8, 9));
    }

    #[test]
    fn shared_pressure_holds_back_torbox_helpers_without_stopping_playback() {
        let policy = real_test_policy();
        let uri = "https://edge.tb-cdn.pw/movie".parse().unwrap();
        let host = key(&uri);
        policy.note_pressure(host);
        assert!(policy.is_media_host(&uri));
        assert!(policy.pace(8, host, 10, Start::TryDial { request: true },
            false, false, 1, true, || false).unwrap());
        set_clock(&policy, MINUTE - 1);
        assert!(!policy.media_lane_ready(8, host));
        assert!(!policy.can_reopen_media(8, host, 10));
        set_clock(&policy, MINUTE);
        assert!(policy.can_reopen_media(8, host, 10));
    }

    #[test]
    fn only_known_final_media_nodes_get_interactive_seek_pacing_without_range_proof() {
        assert!(is_torbox_media_host("nexus-170.apac.tb-cdn.pw"));
        assert!(is_torbox_media_host("Node.TB-CDN.PW."));
        for host in ["api.torbox.app", "example.org", "tb-cdn.pw.evil.invalid",
            "fake-tb-cdn.pw", "tb-cdn.pw", ""] {
            assert!(!is_torbox_media_host(host));
        }
    }

    #[test]
    fn final_verified_range_promotes_only_that_authority_and_only_playback() {
        let policy = real_test_policy();
        let uri = "https://edge.example/movie?token=a".parse().unwrap();
        let alias = "https://EDGE.example:443/other?token=b".parse().unwrap();
        let other_port = "https://edge.example:8443/movie".parse().unwrap();
        let redirect = "https://addon.example/redirect".parse().unwrap();
        let host = key(&uri);
        let headers = media_headers();
        policy.observe_response(&redirect, 302, &headers, 7);
        policy.observe_response(&uri, 200, &headers, 7);
        policy.observe_response(&uri, 206, &headers, 8);
        assert!(!policy.is_media_host(&uri));
        let dial = |generation| policy.pace(42, host, 9, Start::TryDial { request: true },
            false, false, generation, false, || false).unwrap();
        for n in 0..6 {
            set_clock(&policy, n * 1_500);
            assert!(dial(1));
        }
        set_clock(&policy, 10_000);
        assert!(!dial(1), "ordinary hosts keep the six-start minute gate");
        policy.observe_response(&uri, 206, &headers, 7);
        assert!(policy.is_media_host(&alias));
        assert!(!policy.is_media_host(&other_port));
        assert!(!policy.is_media_host(&redirect));
        assert!(!dial(0), "unscoped metadata still pays strict pacing");
        assert!(!policy.background_ready(42, host, 9, 1));
        assert!(dial(1), "a verified playback GET can start inside the old minute window");
        for n in 1..=13 {
            set_clock(&policy, 10_000 + n * 2_000);
            policy.acquire_with_pacing(42, host, 9, false, false, false, 1, false, || false).unwrap();
        }
        assert!(policy.can_reopen_media(42, host, 9));
    }

    #[test]
    fn verified_media_reverts_to_strict_pacing_for_one_minute_after_429_or_503() {
        for status in [429, 503] {
            let p = real_test_policy();
            let uri = "https://video-pressure.invalid/clip".parse().unwrap();
            let host = key(&uri);
            let headers = media_headers();
            p.observe_response(&uri, 206, &headers, 7);
            assert!(p.is_media_host(&uri));
            p.observe_response(&uri, status, &ureq::http::HeaderMap::new(), 7);
            assert_eq!(p.wait_remaining(42, Some(host)).1, (status == 429).then_some(2));
            set_clock(&p, 2_000);
            assert!(p.provider_ready(host));
            p.observe_response(&uri, 206, &headers, 7);
            assert!(!p.is_media_host(&uri), "a parallel 206 cannot cancel a pressure penalty");
            let dial = || p.pace(42, host, 9, Start::TryDial { request: false },
                false, false, 1, false, || false).unwrap();
            for _ in 0..6 { assert!(dial()); }
            set_clock(&p, MINUTE - 1);
            assert!(!dial());
            assert!(!p.is_media_host(&uri));
            set_clock(&p, MINUTE);
            assert!(p.is_media_host(&uri));
            assert!(dial(), "media pacing resumes despite a full strict ledger");
        }
    }

    #[test]
    fn an_existing_spare_does_not_consume_a_second_preview_reservation() {
        let p = test_policy_with_cap(4);
        let uri = "http://127.0.0.1:8080/movie".parse::<ureq::http::Uri>().unwrap();
        let host = key(&uri);
        let media = p.acquire_connection(42, host, 2, 1, || false).unwrap();
        let header = p.acquire_connection(42, host, 2, 1, || false).unwrap();
        assert!(!p.try_prime_preview(42, &uri, 9, 1));
        assert_eq!(p.charged_connections(host), 0);
        assert!(p.try_frame(42, &uri, 9, 1));
        drop(header);
        assert!(p.try_prime_preview(42, &uri, 9, 1));
        assert_eq!(p.charged_connections(host), 1);
        drop(media);
        assert_eq!(p.held_connections_for(host), 0);
    }

    #[test]
    fn preview_uses_media_pacing_only_for_resolved_media_and_honors_backoff() {
        let policy = Policy::default();
        let uri = "https://test.tb-cdn.pw/film.mkv".parse().unwrap();
        let normal = "https://example.org/film.mkv".parse().unwrap();
        for step in 0..4 {
            set_clock(&policy, 1000 + step * 100);
            assert!(policy.try_scene_preview(42, &uri, 9, 1));
        }
        assert!(!policy.try_scene_preview(42, &uri, 9, 1));
        assert!(!policy.try_scene_preview(42, &normal, 9, 1));
        set_clock(&policy, 7000);
        assert!(policy.try_scene_preview(42, &uri, 9, 1));
        policy.throttle(key(&uri), Some(60));
        assert!(!policy.try_scene_preview(42, &uri, 9, 1));
    }

    #[test]
    fn sweep_borrows_only_two_intervals_then_refills() {
        let p = Policy::default();
        let uri = "https://test.tb-cdn.pw/movie".parse().unwrap();
        for (when, allowed) in [(1000, true), (1079, false), (1080, true), (1160, true),
                                (1249, false), (1250, true), (1499, false), (1500, true)] {
            set_clock(&p, when);
            assert_eq!(p.try_frame(9, &uri, 1, 1), allowed);
        }
    }

    #[test]
    fn frame_clock_is_paced_and_independent_of_playback() {
        let p = Policy::default();
        let uri = "https://test.tb-cdn.pw/film.mkv".parse().unwrap();
        for n in 0..8 {
            set_clock(&p, 1000 + n * 250);
            assert!(p.try_frame(42, &uri, 9, 1));
            assert!(!p.try_frame(42, &uri, 10, 1));
        }
        // Four ordinary media starts are still available.
        for _ in 0..4 { assert!(p.try_scene_preview(42, &uri, 9, 1)); }
        assert!(!p.try_scene_preview(42, &uri, 9, 1));
        set_clock(&p, 3000);
        assert!(p.try_frame(42, &uri, 9, 1));
        p.throttle(key(&uri), Some(60));
        set_clock(&p, 3500);
        assert!(!p.try_frame(42, &uri, 9, 1));
    }

    #[test]
    fn foreground_media_seeks_keep_burst_and_throttle_without_minute_stall() {
        let policy = Arc::new(Policy::default());
        for step in 0..13 {
            set_clock(&policy, step * 2_000);
            for connection in [true, false] {
                policy.acquire_with_pacing(42, 7, 9, connection, false, false, step + 1,
                    true, || false).unwrap();
            }
        }
        assert_eq!(policy.charged_connections(7), 13);
        assert!(!policy.background_ready(42, 7, 9, 13));
        assert_eq!(media_burst_delay(&VecDeque::from([2_000, 3_000, 4_000, 5_000]), 5_001), 1_999);
        policy.throttle(7, Some(60));
        let p = policy.clone();
        let wait = std::thread::spawn(move || p.acquire_with_pacing(42, 7, 9, false,
            false, false, 14, true, || false));
        let deadline = Instant::now() + Duration::from_secs(2);
        while policy.wait_remaining(42, Some(7)).1 != Some(60) {
            assert!(Instant::now() < deadline);
            std::thread::yield_now();
        }
        assert!(!wait.is_finished());
        set_clock(&policy, 84_001);
        policy.wake();
        wait.join().unwrap().unwrap();
    }

    #[test]
    fn timed_wait_countdowns_round_up_and_release_each_request_independently() {
        let policy = Policy::default();
        let mut first = policy.wait_begin(40, 2);
        let mut sibling = policy.wait_begin(40, 2);
        let mut unrelated = policy.wait_begin(41, 2);
        first.report(TimedWait { scope: 40, budget_until: 5_000, throttle_until: 0 });
        sibling.report(TimedWait { scope: 40, budget_until: 12_000, throttle_until: 0 });
        unrelated.report(TimedWait { scope: 41, budget_until: 30_000, throttle_until: 0 });
        policy.throttle(9, Some(60));
        set_clock(&policy, 4_001);
        assert_eq!(policy.wait_remaining(40, Some(9)), (Some(1), Some(56)));
        assert_eq!(policy.wait_remaining(40, Some(8)), (Some(1), None));
        drop(first);
        assert_eq!(policy.wait_remaining(40, None), (Some(8), None));
        set_clock(&policy, 12_000);
        assert_eq!(policy.wait_remaining(40, None), (None, None));
        assert_eq!(policy.wait_remaining(41, None), (Some(18), None));
        drop(unrelated);
        set_clock(&policy, 60_000);
        assert_eq!(policy.wait_remaining(41, Some(9)), (None, None));
    }

    #[test]
    fn retry_after_accepts_seconds_and_http_dates_using_a_fixed_clock() {
        let mut headers = ureq::http::HeaderMap::new();
        headers.insert("retry-after", "5".parse().unwrap());
        assert_eq!(retry_after(&headers), Some(5));
        // All three spellings refer to 1994-11-06 08:49:37 UTC.
        let epoch = 784_111_777;
        for value in ["Sun, 06 Nov 1994 08:49:37 GMT", "Sunday, 06-Nov-94 08:49:37 GMT",
                      "Sun Nov  6 08:49:37 1994"] {
            headers.insert("retry-after", value.parse().unwrap());
            assert_eq!(retry_after_at(&headers, epoch - 7311), Some(7311));
            assert_eq!(retry_after_at(&headers, epoch + 1), Some(0));
        }
        headers.insert("date", "Sun, 06 Nov 1994 08:48:37 GMT".parse().unwrap());
        assert_eq!(retry_after_at(&headers, epoch + 10), Some(60), "local clock is ahead");
        headers.append("retry-after", "120".parse().unwrap());
        assert_eq!(retry_after_at(&headers, epoch + 10), Some(120));
    }

    #[test]
    fn retry_after_rejects_bad_dates_and_never_wraps_a_long_delay() {
        let mut headers = ureq::http::HeaderMap::new();
        for invalid in ["", "+5", "-1", "3.5", "tomorrow", "Sat, 29 Feb 2025 01:00:00 GMT",
                        "Wed, 21 Oct 2026 25:00:00 GMT", "Wed, 21 Oct 2026 07:28:00 PST"] {
            headers.insert("retry-after", invalid.parse().unwrap());
            assert_eq!(retry_after_at(&headers, 0), None, "{invalid}");
        }
        headers.insert("retry-after", "18446744073709551616".parse().unwrap());
        assert_eq!(retry_after_at(&headers, 0), Some(u64::MAX));
        let policy = Policy::default();
        set_clock(&policy, 1_000);
        policy.throttle(5, retry_after_at(&headers, 0));
        assert_eq!(throttle_until(&policy, 5), 301_000, "oversized delays cap at five minutes");
    }

    #[test]
    fn provider_cooldown_outlives_preadmission_and_shorter_retries() {
        let policy = real_test_policy();
        let uri = "https://node.tb-cdn.pw/movie".parse().unwrap();
        let host = key(&uri);
        assert_eq!(host, key(&"https://NODE.tb-cdn.pw.:443/other".parse().unwrap()));
        assert!(policy.try_frame(7, &uri, 1, 1));
        policy.throttle(host, Some(7200));
        assert_eq!(policy.wait_remaining(7, Some(host)), (None, Some(300)));
        set_clock(&policy, 100_000);
        policy.throttle(host, Some(30));
        assert_eq!(policy.wait_remaining(7, Some(host)), (None, Some(200)));
        assert!(!policy.try_frame(7, &uri, 1, 1));
        assert!(!policy.try_scene_preview(7, &uri, 1, 1));
        assert!(!policy.background_ready(7, host, 1, 1));
        assert!(policy.acquire_connection(7, host, 0, 1, || false).is_err());
        assert_eq!(policy.held_connections(), 0);
        assert!(policy.waiters.lock().unwrap().is_empty());
        set_clock(&policy, 299_999);
        assert!(!policy.provider_ready(host));
        set_clock(&policy, 300_000);
        assert!(policy.try_frame(7, &uri, 1, 1));
        let permit = policy.acquire_connection(7, host, 0, 1, || false).unwrap();
        assert_eq!(policy.held_connections(), 1);
        drop(permit);
        assert_eq!(policy.held_connections(), 0);
    }

    #[test]
    fn cancellation_after_a_budget_wait_or_at_admission_leaks_no_permit() {
        let policy = real_test_policy();
        policy.throttle(12, Some(120));
        let calls = AtomicU64::new(0);
        assert!(policy.acquire(8, 12, 1, false, false, false, 1, ||
            calls.fetch_add(1, Ordering::Relaxed) != 0).is_err());
        assert_eq!(policy.wait_remaining(8, None), (None, None));
        assert!(policy.timed_waits.lock().unwrap().is_empty());
        let calls = AtomicU64::new(0);
        assert!(policy.acquire_connection(8, 13, 1, 1, ||
            calls.fetch_add(1, Ordering::Relaxed) != 0).is_err());
        assert!(policy.waiters.lock().unwrap().is_empty());
        assert_eq!(policy.held_connections(), 0);
        assert_eq!(policy.charged_connections(12), 0);
    }

    #[test]
    fn throttle_cools_the_host_until_retry_after_then_acquire_resumes() {
        let policy = real_test_policy();
        let mut headers = ureq::http::HeaderMap::new();
        headers.insert("retry-after", "2".parse().unwrap());
        assert_eq!(policy.throttle(7, retry_after(&headers)), 2_000);
        assert_eq!(policy.throttle(8, Some(0)), 1_000);
        assert_eq!(policy.throttle(9, Some(5)), 5_000);
        assert_eq!(policy.throttle(10, Some(301)), 300_000);
        set_clock(&policy, 1_999);
        let parked = observe_parking(&policy);
        let waiting = policy.clone();
        let waiter = std::thread::spawn(move ||
            waiting.acquire(0, 7, 1, false, false, false, 0, || false));
        assert_eq!(parked.recv_timeout(Duration::from_secs(2)).unwrap(), OriginWait::Cooldown);
        assert!(!waiter.is_finished(), "acquire must wait out the cooldown");
        set_clock(&policy, 2_000);
        policy.wake();
        assert!(waiter.join().unwrap().is_ok());
    }

    #[test]
    fn bare_429_ladder_deduplicates_parallel_lanes_and_resets_after_a_clean_minute() {
        let p = real_test_policy();
        let mut now = 0;
        for seconds in [2, 5, 15, 30, 30] {
            set_clock(&p, now);
            let deadline = now + seconds * 1_000;
            assert_eq!(p.throttle(8, None), deadline);
            assert_eq!(p.wait_remaining(42, Some(8)), (None, Some(seconds)));
            assert_eq!(p.status(8), (None, 0), "cooldown is not a network refusal");
            for delta in [0, 1, 1_500, 1_999] {
                set_clock(&p, now + delta);
                assert_eq!(p.throttle(8, None), deadline, "dedupe must not extend the wave");
            }
            now = deadline;
        }
        assert_eq!(p.throttle(9, None), p.now() + 2_000, "hosts do not share strikes");
        let last = p.now();
        set_clock(&p, last + MINUTE);
        assert_eq!(p.throttle(8, None), p.now() + 2_000);
    }

    #[test]
    fn simultaneous_429s_are_one_strike_and_an_explicit_deadline_still_wins() {
        let p = real_test_policy();
        let lanes: Vec<_> = (0..3).map(|_| {
            let lane = p.clone();
            std::thread::spawn(move || lane.throttle(7, None))
        }).collect();
        for lane in lanes { assert_eq!(lane.join().unwrap(), 2_000); }
        set_clock(&p, 2_000);
        assert_eq!(p.throttle(7, None), 7_000);
        set_clock(&p, 2_500);
        assert_eq!(p.throttle(7, Some(12)), 14_500);
        assert_eq!(p.throttle(7, None), 14_500);
        assert_eq!(p.throttle(7, Some(1)), 14_500);
        set_clock(&p, 14_500);
        assert_eq!(p.throttle(7, None), 29_500);
    }

    #[test]
    fn consecutive_network_failures_back_off_by_host_and_good_responses_reset_immediately() {
        let p = real_test_policy();
        let uri = "https://node.example/clip".parse().unwrap();
        let host = key(&uri);
        let mut now = 500;
        for seconds in [0, 1, 2, 5, 15, 30, 30] {
            set_clock(&p, now);
            p.block(host, "connection reset");
            assert_eq!(p.status(host), ((seconds > 0).then_some("connection reset"), seconds));
            assert_eq!(p.provider_ready(host), seconds == 0);
            assert!(p.provider_ready(host.wrapping_add(1)));
            if seconds == 0 {
                p.acquire(0, host, 11, false, false, false, 0, || false).unwrap();
            } else {
                assert!(p.acquire(0, host, 11, false, false, false, 0, || false).is_err());
                assert!(p.acquire(0, host, 11, true, false, false, 0, || false).is_err());
                now += seconds * 1000;
                set_clock(&p, now - 1);
                assert_eq!(p.status(host), (Some("connection reset"), 1));
            }
        }
        for status in [206, 200] {
            p.observe_response(&uri, status, &media_headers(), 7);
            assert!(p.provider_ready(host));
            p.block(host, "connection refused");
            assert_eq!(p.status(host), (None, 0));
            p.block(host, "network timeout");
            assert_eq!(p.status(host), (Some("network timeout"), 1));
        }
    }

    #[test]
    fn expired_url_never_bans_its_host_and_same_host_renewal_keeps_provider_cooldowns() {
        let p = real_test_policy();
        let scope = 9_750_342;
        install_test_policy(scope, p.clone());
        let old = "https://edge.example/movie?token=old".parse().unwrap();
        let fresh = "https://EDGE.example:443/movie?token=fresh";
        let host = key(&old);
        p.observe_response(&old, 403, &ureq::http::HeaderMap::new(), 0);
        for _ in 0..3 { p.block(host, refusal(403).unwrap()); }
        assert!(p.provider_ready(host), "an expired link is a URL failure");
        let renew = || crate::transport::scoped_scope(scope, || clear_host_block_for_url(fresh));
        p.block(host, "network timeout");
        p.block(host, "connection refused");
        assert!(!p.provider_ready(host));
        renew();
        assert!(p.provider_ready(host));
        p.block(host, "connection reset");
        assert_eq!(p.status(host), (None, 0), "renewal also resets the network strike count");
        p.throttle(host, Some(2));
        renew();
        assert_eq!(p.wait_remaining(scope, Some(host)), (None, Some(2)));
        assert!(!p.provider_ready(host));
        remove_test_policy(scope);
    }

    #[test]
    fn strict_file_budget_keeps_the_rolling_guard_for_unverified_hosts() {
        let mut gate = Gate::default();
        for now in [0, 1000, 2000, 3000] {
            assert_eq!(gate_delay(&mut gate, now, false, false), 0);
            gate_record(&mut gate, now, false);
        }
        assert_eq!(gate_delay(&mut gate, 4000, false, false), 1000);
        let mut gate = Gate::default();
        gate.connections.extend([0, 1000, 2000, 3000, 4000, 5000]);
        // The 60 s boundary itself is refused: the origin may see the pair
        // a few ms closer together than nvp sent them (WINDOW guard).
        assert_eq!(gate_delay(&mut gate, 60000, true, false), 2000);
        assert_eq!(gate_delay(&mut gate, 61999, true, false), 1);
        assert_eq!(gate_delay(&mut gate, 62000, true, false), 0);
    }

    #[test]
    fn file_identity_survives_mints_and_network_overrides_can_only_shorten_the_cap() {
        assert_eq!(file_identity("https://h/p?token=a"), file_identity("https://h/p?token=b"));
        assert_ne!(file_identity("https://h/p1?token=a"), file_identity("https://h/p2?token=a"));
        assert_eq!(block_ms(None), 30_000);
        assert_eq!(block_ms(Some("1800")), 30_000);
        assert_eq!(block_ms(Some("7")), 7_000);
        assert_eq!(block_ms(Some("0")), 30_000);
        assert_eq!(block_ms(Some("18446744073709551615")), 30_000);
        assert_eq!(refusal(403), Some("origin forbidden"));
        assert_eq!(refusal(429), None);
    }

    #[test]
    fn unverified_origins_keep_strict_sliding_request_and_connection_budgets() {
        let mut node = Node::default();
        for now in [0, 1000, 2000, 3000] {
            assert_eq!(delay(&mut node, now, false, false), 0);
            node.requests.push_back(now);
        }
        assert_eq!(delay(&mut node, 4000, false, false), 1000);
        for now in [5000, 10000, 15000, 20000, 25000, 30000, 35000, 40000] {
            assert_eq!(delay(&mut node, now, false, false), 0);
            node.requests.push_back(now);
        }
        assert_eq!(delay(&mut node, 45000, false, false), 17000);
        assert_eq!(delay(&mut node, 60000, false, false), 2000);
        assert_eq!(delay(&mut node, 62000, false, false), 0);
        node.connections.extend([0, 1000, 2000, 3000, 4000, 5000]);
        assert_eq!(delay(&mut node, 60000, true, false), 2000);
        assert_eq!(delay(&mut node, 61999, true, false), 1);
        assert_eq!(delay(&mut node, 62000, true, false), 0);
    }

    #[test]
    fn speculative_admission_reserves_two_connections_and_obeys_window() {
        let policy = Policy::default();
        for now in [0, 5000, 10000, 15000] {
            set_clock(&policy, now);
            policy.note_foreground(7, 1);
            assert!(policy.try_background(0, 7, 1, 0));
        }
        set_clock(&policy, 20000);
        assert!(!policy.try_background(0, 7, 2, 0), "host reserve");
        assert!(!policy.try_background(0, 8, 1, 0), "file reserve");
        assert_eq!(policy.charged_connections(7), 4);
        for _ in 0..2 {
            assert!(policy.acquire(0, 7, 1, true, false, false, 0, || false).is_ok());
        }
        set_clock(&policy, 60000);
        assert!(!policy.try_background(0, 8, 1, 0), "arrival guard remains");
        set_clock(&policy, 72000);
        assert!(policy.try_background(0, 8, 1, 0));
    }

    #[test]
    fn foreground_reservation_relaxes_only_after_twenty_seconds() {
        let policy = Policy::default();
        policy.note_foreground(7, 11);
        for now in [0, 5000, 10000, 15000] {
            set_clock(&policy, now);
            assert!(policy.try_background(1, 7, 11, 0));
        }
        set_clock(&policy, 19999);
        assert!(!policy.background_ready(1, 7, 12, 0));
        assert!(!policy.background_ready(1, 8, 11, 0));
        set_clock(&policy, 20000);
        assert!(policy.background_ready(1, 7, 11, 0));
        assert_eq!(policy.charged_connections(7), 4);
        assert!(policy.try_background(1, 7, 11, 0));
        set_clock(&policy, 25000);
        assert!(!policy.background_ready(1, 7, 12, 0));
        assert!(!policy.background_ready(1, 8, 11, 0));
        assert!(policy.acquire(1, 7, 11, true, false, false, 1, || false).is_ok());
        assert_eq!(policy.charged_connections(7), 6);
    }

    #[test]
    fn renewed_seek_reservation_blocks_background_without_charging() {
        let policy = Policy::default();
        for now in [0, 5000, 10000, 15000, 20000] {
            set_clock(&policy, now);
            assert!(policy.try_background(1, 7, 11, 0));
        }
        policy.note_foreground(7, 11);
        set_clock(&policy, 40000);
        assert!(!policy.background_ready(1, 7, 11, 0));
        assert_eq!(policy.charged_connections(7), 5);
        set_clock(&policy, 62000);
        assert!(policy.background_ready(1, 7, 11, 0));
        assert_eq!(policy.charged_connections(7), 4);
    }

    #[test]
    fn read_ahead_keeps_foreground_request_headroom_at_host_and_file() {
        let policy = Policy::default();
        for now in [0, 5000, 10000, 15000, 20000, 25000, 30000, 35000] {
            set_clock(&policy, now);
            assert!(policy.acquire(1, 7, 11, false, true, false, 0, || false).is_ok());
        }
        set_clock(&policy, 40000);
        {
            let mut nodes = policy.nodes.lock().unwrap();
            let node = nodes.iter_mut().find(|node| node.key == 7).unwrap();
            assert_eq!(delay(node, 40000, false, true), 22000);
            let mut files = policy.files.lock().unwrap();
            assert_eq!(gate_delay(file_gate(&mut files, 11), 40000, false, true), 22000);
        }
        for _ in 0..4 {
            assert!(policy.acquire(1, 7, 11, false, false, false, 1, || false).is_ok());
        }
        let mut nodes = policy.nodes.lock().unwrap();
        let node = nodes.iter_mut().find(|node| node.key == 7).unwrap();
        assert_eq!(node.requests.len(), 12);
        assert_eq!(delay(node, 40000, false, false), 22000);
        let mut files = policy.files.lock().unwrap();
        assert_eq!(gate_delay(file_gate(&mut files, 11), 40000, false, false), 22000);
    }

    #[test]
    fn speculative_admission_yields_to_demand_and_obeys_request_burst() {
        let policy = Arc::new(Policy::default());
        let waiting = policy.wait_begin(3, 1);
        assert!(!policy.try_background(3, 7, 1, 1));
        assert_eq!(policy.charged_connections(7), 0);
        drop(waiting);
        assert!(policy.try_background(3, 7, 1, 1));
        assert!(policy.try_background(3, 7, 1, 1));
        assert!(!policy.try_background(3, 7, 1, 1), "two requests per five seconds");
        assert_eq!(policy.charged_connections(7), 2);
        set_clock(&policy, 5000);
        let occupied: Vec<_> = (1..MAX_LIVE_PER_HOST)
            .map(|_| policy.acquire_connection(3, 7, 2, 1, || false).unwrap())
            .collect();
        assert!(!policy.try_background(3, 7, 1, 1), "last live socket is foreground");
        drop(occupied);
        assert!(policy.try_background(3, 7, 1, 1));
    }

    #[test]
    fn speculative_work_keeps_demand_headroom_and_network_block_ends_at_its_deadline() {
        let mut node = Node::default();
        node.requests.extend([0, 1000]);
        assert_eq!(delay(&mut node, 1000, false, true), 4000);
        assert_eq!(delay(&mut node, 1000, false, false), 0);
        node.connections.extend([0, 1000, 2000, 3000]);
        assert_eq!(delay(&mut node, 4000, true, true), 58000);
        assert_eq!(delay(&mut node, 4000, true, false), 0);
        node.blocked_until = 30_000;
        assert_eq!(delay(&mut node, 29_999, false, false), 1);
        assert_eq!(delay(&mut node, 30_000, false, false), 0);
    }

    #[test]
    fn node_budget_ignores_tokens_but_file_lengths_do_not() {
        let first: ureq::http::Uri = "http://127.0.0.1:8080/first?token=one".parse().unwrap();
        let second: ureq::http::Uri = "http://127.0.0.1:8080/second?token=two".parse().unwrap();
        assert_eq!(key(&first), key(&second));
        let policy = Policy::default();
        policy.total(file_key(&first.to_string()), Some(143569));
        assert_eq!(policy.total(file_key(&second.to_string()), None), None);
    }

    #[test]
    fn bounded_node_table_never_evicts_recent_budgets_or_blocked_nodes() {
        let mut nodes = Vec::new();
        for key in 0..64 {
            Policy::node(&mut nodes, key, 0).unwrap().throttle_until = MINUTE + 1;
        }
        assert!(Policy::node(&mut nodes, 65, MINUTE).is_none());
        nodes[0].throttle_until = 0;
        assert!(Policy::node(&mut nodes, 65, MINUTE - 1).is_none());
        assert!(Policy::node(&mut nodes, 65, MINUTE).is_some());
        assert_eq!(nodes.len(), 64);
        assert!(nodes.iter().any(|node| node.key == 63 && node.throttle_until == MINUTE + 1));
    }
    #[test]
    fn live_cap_defaults_to_four_and_allows_only_lower_overrides() {
        assert_eq!(configured_live_cap(None), 4);
        assert_eq!(configured_live_cap(Some("16")), 4);
        assert_eq!(configured_live_cap(Some("2")), 2);
        assert_eq!(configured_live_cap(Some("0")), 1);
        assert_eq!(configured_live_cap(Some("bad")), 4);
    }

    #[test]
    fn hard_connection_cap_waits_and_raii_releases_a_slot() {
        let policy = std::sync::Arc::new(Policy { cap: Some(2), ..Policy::default() });
        let first = policy.acquire_connection(0, 7, 2, 0, || false).unwrap();
        let second = policy.acquire_connection(0, 7, 1, 0, || false).unwrap();
        let waiting = policy.clone();
        let waiter = std::thread::spawn(move || waiting.acquire_connection(0, 7, 2, 0, || false));
        std::thread::sleep(std::time::Duration::from_millis(30));
        assert!(!waiter.is_finished(), "third connection must wait for a slot");
        drop(first);
        let third = waiter.join().unwrap().unwrap();
        drop(second);
        drop(third);
        assert!(policy.acquire_connection(0, 7, 2, 0, || false).is_ok());
    }

    #[test]
    fn background_connections_reserve_one_slot_for_the_playhead() {
        let policy = std::sync::Arc::new(Policy { cap: Some(3), ..Policy::default() });
        let first = policy.acquire_connection(0, 7, 0, 0, || false).unwrap();
        let second = policy.acquire_connection(0, 7, 0, 0, || false).unwrap();
        let waiting = policy.clone();
        let background = std::thread::spawn(move || waiting.acquire_connection(0, 7, 0, 0, || false));
        std::thread::sleep(std::time::Duration::from_millis(40));
        assert!(!background.is_finished(), "background work must leave the last slot");
        let urgent = policy.acquire_connection(0, 7, 2, 0, || false).unwrap();
        assert_eq!(policy.held_connections(), 3);
        drop(urgent);
        drop(first);
        drop(second);
        assert!(background.join().unwrap().is_ok());
        assert_eq!(policy.held_connections(), 0);
    }

    #[test]
    fn a_newer_generation_cancels_an_older_connection_wait_at_once() {
        let policy = std::sync::Arc::new(Policy { cap: Some(1), ..Policy::default() });
        let held = policy.acquire_connection(0, 7, 2, 1, || false).unwrap();
        let waiting = policy.clone();
        let older = std::thread::spawn(move || waiting.acquire_connection(0, 7, 2, 1, || false));
        std::thread::sleep(std::time::Duration::from_millis(40));
        let newest_policy = policy.clone();
        let newest = std::thread::spawn(move || newest_policy.acquire_connection(0, 7, 2, 2, || false));
        std::thread::sleep(std::time::Duration::from_millis(40));
        assert!(older.join().unwrap().is_err(), "older generation must be superseded");
        assert!(!newest.is_finished(), "newest seek keeps the queue slot");
        drop(held);
        assert!(newest.join().unwrap().is_ok());
        assert_eq!(policy.held_connections(), 0);
    }

    #[test]
    fn newer_acquire_is_not_reported_as_an_origin_error() {
        let policy = std::sync::Arc::new(Policy { cap: Some(1), ..Policy::default() });
        let held = policy.acquire_connection(0, 7, 2, 1, || false).unwrap();
        let waiting = policy.clone();
        let older = std::thread::spawn(move || waiting.acquire_connection(0, 7, 2, 1, || false));
        std::thread::sleep(std::time::Duration::from_millis(40));
        policy.observe_generation(0, 2);
        assert!(older.join().unwrap().is_err());
        assert_eq!(policy.status(7), (None, 0));
        assert_eq!(policy.held_connections(), 1);
        drop(held);
    }

    #[test]
    fn connection_wait_stops_when_the_client_cancels() {
        let policy = std::sync::Arc::new(Policy { cap: Some(1), ..Policy::default() });
        let held = policy.acquire_connection(0, 7, 2, 0, || false).unwrap();
        let cancelled = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let flag = cancelled.clone();
        let waiting = policy.clone();
        let waiter = std::thread::spawn(move || waiting.acquire_connection(0, 7, 2, 0, || {
            flag.load(std::sync::atomic::Ordering::SeqCst)
        }));
        std::thread::sleep(std::time::Duration::from_millis(30));
        cancelled.store(true, std::sync::atomic::Ordering::SeqCst);
        assert!(waiter.join().unwrap().is_err());
        drop(held);
    }

    #[test]
    fn cancelled_waiters_leave_the_map_empty_and_newest_acquires_at_once() {
        let policy = std::sync::Arc::new(Policy { cap: Some(1), ..Policy::default() });
        let held = policy.acquire_connection(0, 7, 2, 1, || false).unwrap();
        let flags: Vec<_> = (0..2).map(|_| std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false))).collect();
        let older: Vec<_> = flags.iter().enumerate().map(|(index, flag)| {
            let waiting = policy.clone();
            let flag = flag.clone();
            std::thread::spawn(move || waiting.acquire_connection(0, 7, 2, index as u64 + 2, || {
                flag.load(std::sync::atomic::Ordering::SeqCst)
            }))
        }).collect();
        std::thread::sleep(std::time::Duration::from_millis(40));
        for flag in &flags { flag.store(true, std::sync::atomic::Ordering::SeqCst); }
        policy.wake();
        for waiter in older { assert!(waiter.join().unwrap().is_err()); }
        assert!(policy.waiters.lock().expect("origin waiters").is_empty());
        drop(held);
        let start = std::time::Instant::now();
        assert!(policy.acquire_connection(0, 7, 2, 9, || false).is_ok());
        assert!(start.elapsed() < std::time::Duration::from_millis(100));
        assert!(policy.waiters.lock().expect("origin waiters").is_empty());
    }

    #[test]
    fn a_generation_in_another_cache_never_supersedes_this_one() {
        // Each Cache owns its generation namespace. Before this, one parallel
        // test's newest generation superseded another's stream, which was
        // cancelled silently and left the client waiting forever.
        let policy = Policy::default();
        policy.observe_generation(1, 8);
        assert!(!policy.is_superseded(1, 8));
        assert!(!policy.is_superseded(2, 1), "another cache's stream was superseded");
        policy.observe_generation(2, 3);
        assert!(policy.is_superseded(2, 2));
        assert!(!policy.is_superseded(1, 8), "a newer other cache superseded this one");
        // A gen-0 background probe yields to a foreground waiter in any cache.
        let seek = policy.wait_begin(3, 4);
        assert!(policy.foreground_waiting(0, 0));
        drop(seek);
        assert!(!policy.foreground_waiting(0, 0));
    }

    #[test]
    fn a_seek_waiting_while_a_probe_is_due_is_served_first() {
        // The grid probe runs at generation 0 and used to bypass the priority
        // wait, so a due probe could hold the unit a seek needed. A waiting
        // foreground request must make the probe stand down, leaving the whole
        // minute free for the seek.
        let policy = std::sync::Arc::new(Policy::default());
        let seek = policy.wait_begin(0, 2);
        let probe = std::thread::spawn({
            let policy = policy.clone();
            move || policy.acquire(0, 7, 8, true, true, true, 0, || false).is_ok()
        });
        std::thread::sleep(std::time::Duration::from_millis(150));
        assert!(!probe.is_finished(), "the probe took a unit while a seek waited");
        let began = std::time::Instant::now();
        policy.acquire(0, 9, 10, true, false, false, 2, || false).unwrap();
        assert!(began.elapsed() < std::time::Duration::from_millis(200),
            "the seek's own unit was queued behind a probe");
        drop(seek);
        policy.wake();
        assert!(probe.join().unwrap(), "the probe never resumed after the seek");
    }

    #[test]
    fn the_seek_pause_only_holds_grid_and_prefetch_probes() {
        // A resume seeks within a second of the open. Metadata (head, Cues/tail)
        // and scrub-back reads are what mpv is blocked on: making them sleep out
        // the 30 s pause was a 30 s TTFF, and a paused head held the metadata
        // gate in front of the Cues probe.
        let policy = std::sync::Arc::new(Policy::default());
        policy.note_seek();
        let began = std::time::Instant::now();
        assert!(policy.acquire(0, 7, 8, true, true, false, 0, || false).is_ok());
        assert!(policy.acquire(1, 7, 9, true, true, false, 0, || false).is_ok());
        assert!(began.elapsed() < std::time::Duration::from_millis(100),
            "metadata or scrub-back waited out the seek pause");
        let probe = std::thread::spawn({
            let policy = policy.clone();
            move || policy.acquire(2, 7, 10, true, true, true, 0, || false).is_ok()
        });
        std::thread::sleep(std::time::Duration::from_millis(150));
        assert!(!probe.is_finished(), "a grid probe ignored the seek pause");
        *policy.clock.lock().expect("origin clock") = 31_000;
        policy.wake();
        assert!(probe.join().unwrap(), "the grid probe never resumed after the pause");
    }

}
