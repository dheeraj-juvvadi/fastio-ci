use std::collections::{HashMap, VecDeque};
use std::hash::{Hash, Hasher};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

const MINUTE: u64 = 60_000;
/// Spec O counts per rolling minute as the origin sees arrivals, which can land a
/// few ms closer together than nvp dispatched them (observed 59.9995 s for 60.001 s).
/// An entry leaves nvp's window only after this guard, so the origin never counts
/// one more than the limit. Limits themselves are unchanged.
const WINDOW: u64 = MINUTE + 2_000;
const THROTTLE_DEFAULT_S: u64 = 300;
const THROTTLE_MIN_S: u64 = 30;
const THROTTLE_MAX_S: u64 = 3600;
#[cfg(test)]
const BLOCK_MS: u64 = 30 * MINUTE;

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
    throttle_until: u64,
    reason: Option<&'static str>,
    used: u64,
    warned: u8,
}

#[derive(Default)]
pub struct Policy {
    nodes: Mutex<Vec<Node>>,
    files: Mutex<Vec<(u64, Gate)>>,
    global: Mutex<Gate>,
    metadata: Mutex<Vec<(u64, u64)>>,
    connections: Mutex<HostConnections>,
    /// Newest generation per cache, not process-wide: parallel Cache instances
    /// (each test owns one) must never supersede each other's streams.
    newest: Mutex<Vec<(u64, u64)>>,
    /// When the last seek was accepted. Background work stands down for 30 s
    /// so the seek's first Range does not queue behind a grid probe.
    seek_at: AtomicU64,
    foreground_activity: Mutex<HashMap<(u64, u64), u64>>,
    waiters: Mutex<HashMap<(u64, u64), usize>>,
    // Only active, timed demand waits are visible in playback diagnostics.
    // Retaining each waiter separately prevents cancellation of one TCP slot
    // or cache generation from clearing another request's countdown.
    next_timed_wait: AtomicU64,
    timed_waits: Mutex<HashMap<u64, TimedWait>>,
    changed: Condvar,
    #[cfg(test)]
    permissive: bool,
    #[cfg(test)]
    cap: Option<usize>,
    #[cfg(test)]
    clock: Mutex<u64>,
    #[cfg(test)]
    wall_clock: bool,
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
    policies.push((scope, policy));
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
    #[cfg(not(test))]
    let _ = scope;
    policy().clone()
}

#[cfg(test)]
fn test_policy() -> &'static Arc<Policy> {
    static POLICY: OnceLock<Arc<Policy>> = OnceLock::new();
    POLICY.get_or_init(|| Arc::new(Policy { permissive: true, ..Policy::default() }))
}

#[derive(Default)]
struct HostConnections {
    next: u64,
    entries: HashMap<u64, Vec<(u64, u8)>>,
}

pub struct ConnectionPermit {
    key: u64,
    id: u64,
    policy: Arc<Policy>,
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
    timed: Option<u64>,
}

impl WaitGuard<'_> {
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
        self.policy.changed.notify_all();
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

/// Integer seconds only; an HTTP-date (or any other form) is treated as absent
/// and falls back to the policy default.
pub fn retry_after(headers: &ureq::http::HeaderMap) -> Option<u64> {
    headers.get("retry-after")?.to_str().ok()?.trim().parse().ok()
}

pub fn key(uri: &ureq::http::Uri) -> u64 {
    let mut hash = std::collections::hash_map::DefaultHasher::new();
    uri.host().unwrap_or("").hash(&mut hash);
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
    value.and_then(|value| value.parse::<u64>().ok())
        .filter(|seconds| *seconds > 0).unwrap_or(1800) * 1000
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
    // Keep foreground Range/connect attempts paced during a held key. The
    // fourth most recent start must age out before another one is admitted.
    if times.len() < 4 { return 0; }
    times[times.len() - 4].saturating_add(5000).saturating_sub(now)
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
    fn connection_cap(&self) -> usize {
        #[cfg(test)] { self.cap.unwrap_or(MAX_LIVE_PER_HOST) }
        #[cfg(not(test))] { origin_conns() }
    }

    fn observe_generation(&self, scope: u64, generation: u64) {
        let previous = {
            let mut newest = self.newest.lock().expect("origin newest");
            match newest.iter_mut().find(|(entry, _)| *entry == scope) {
                Some((_, value)) => std::mem::replace(value, (*value).max(generation)),
                None => { newest.push((scope, generation)); 0 }
            }
        };
        if generation > previous {
            eprintln!("nvp: origin-newest scope={scope} gen={generation} old={previous}");
            self.changed.notify_all();
        }
    }

    fn newest_in(&self, scope: u64) -> u64 {
        self.newest.lock().expect("origin newest").iter()
            .find(|(entry, _)| *entry == scope).map_or(0, |(_, value)| *value)
    }

    pub fn is_superseded(&self, scope: u64, generation: u64) -> bool {
        generation < self.newest_in(scope)
    }

    fn superseded(&self, scope: u64, generation: u64) -> bool {
        self.is_superseded(scope, generation)
    }

    fn wait_begin(&self, scope: u64, generation: u64) -> WaitGuard<'_> {
        *self.waiters.lock().expect("origin waiters").entry((scope, generation)).or_default() += 1;
        self.changed.notify_all();
        WaitGuard { policy: self, scope, generation, timed: None }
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

    /// Mark a seek: every background probe pauses for 30 s.
    pub fn note_seek(&self) {
        self.seek_at.store(self.now().max(1), Ordering::Release);
        self.changed.notify_all();
    }

    pub fn note_foreground(&self, key: u64, file: u64) {
        let now = self.now();
        let mut activity = self.foreground_activity.lock().expect("foreground activity");
        activity.retain(|_, until| *until > now);
        activity.insert((key, file), now.saturating_add(20_000));
        self.changed.notify_all();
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

    /// True while background probes must stay out of the way (30 s after a
    /// seek). The producers check this before sizing a request, not only at
    /// admission, so a probe cannot be in flight when the seek lands.
    pub fn background_paused(&self) -> bool { self.seek_recent() }

    pub fn held_connections(&self) -> usize {
        self.connections.lock().expect("origin connections").entries.values().map(Vec::len).sum()
    }

    #[cfg(test)]
    pub fn held_connections_for(&self, key: u64) -> usize {
        self.connections.lock().expect("origin connections").entries.get(&key).map_or(0, Vec::len)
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
        self.observe_generation(scope, generation);
        let _waiter = self.wait_begin(scope, generation);
        let started = std::time::Instant::now();
        let mut counted = false;
        let mut state = self.connections.lock().expect("origin connections");
        loop {
            if cancelled() || (generation != 0 && self.superseded(scope, generation)) {
                return Err(ureq::Error::ConnectionFailed);
            }
            // Metadata/background work may not take the last connection: one
            // slot stays free for the urgent playhead or seek, so startup
            // probes cannot make the first media request wait a minute.
            let cap = if priority == 0 {
                self.connection_cap().saturating_sub(1).max(1)
            } else { self.connection_cap() };
            if generation != 0 && self.newer_waiting(scope, generation) {
                let (next, _) = self.changed.wait_timeout(state, Duration::from_millis(100))
                    .expect("origin connection wait");
                state = next;
                continue;
            }
            if state.entries.get(&key).map_or(0, Vec::len) < cap {
                state.next += 1;
                let id = state.next;
                state.entries.entry(key).or_default().push((id, priority));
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
                eprintln!("nvp: origin-conn-queue gen={generation} waiters={} cap={cap}",
                    self.waiters.lock().expect("origin waiters").len());
            }
            let (next, _) = self.changed.wait_timeout(state, Duration::from_millis(100))
                .expect("origin connection wait");
            state = next;
        }
    }

    fn release_connection(&self, key: u64, id: u64) {
        let mut state = self.connections.lock().expect("origin connections");
        if let Some(entries) = state.entries.get_mut(&key) {
            entries.retain(|(entry, _)| *entry != id);
            if entries.is_empty() { state.entries.remove(&key); }
        }
        self.changed.notify_all();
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

    pub fn try_background(&self, scope: u64, key: u64, file: u64, generation: u64) -> bool {
        self.background_admission(scope, key, file, generation, true, false)
    }

    pub fn background_ready(&self, scope: u64, key: u64, file: u64, generation: u64) -> bool {
        self.background_admission(scope, key, file, generation, false, false)
    }

    /// One explicit hover, on a resolved media URL. Charge both budgets
    /// before issuing the range and keep a socket free for real playback.
    pub fn try_scene_preview(&self, scope: u64, uri: &ureq::http::Uri, file: u64, generation: u64) -> bool {
        let host = uri.host().unwrap_or("");
        let media = is_torbox_media_host(host)
            || host.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback());
        self.background_admission(scope, key(uri), file, generation, true, media)
    }

    // Wait out only the remaining local spacing between media frames.
    // Poll cancellation before admission rather than returning 202 and
    // making the UI guess when it can retry. No locks are held while asleep.
    pub fn admit_frame(&self, scope: u64, uri: &ureq::http::Uri, file: u64, generation: u64,
                       cancelled: impl Fn() -> bool) -> bool {
        let key = key(uri);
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
        !cancelled() && crate::transfer_slots::room_for_assist()
            && self.try_frame(scope, uri, file, generation)
    }

    /// A pointer-selected keyframe on a resolved media host. Give these
    /// small reads their own clock so a handful of hovers cannot consume
    /// the playhead's seek budget (or vice versa).
    /// Metadata, unknown origins and redirects retain the general policy.
    pub fn try_frame(&self, scope: u64, uri: &ureq::http::Uri, file: u64, generation: u64) -> bool {
        let host = uri.host().unwrap_or("");
        if !is_torbox_media_host(host) && !host.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback()) {
            return self.try_scene_preview(scope, uri, file, generation);
        }
        if self.is_superseded(scope, generation) || self.foreground_waiting(scope, 0) { return false; }
        let key = key(uri);
        let live = self.connections.lock().expect("origin connections")
            .entries.get(&key).map_or(0, Vec::len);
        if live >= self.connection_cap().saturating_sub(1) { return false; }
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
        true
    }

    fn background_admission(&self, scope: u64, key: u64, file: u64, generation: u64,
        charge: bool, interactive: bool) -> bool {
        #[cfg(test)]
        if self.permissive { return true; }
        if self.is_superseded(scope, generation) || self.foreground_waiting(scope, 0) {
            return false;
        }
        let live = self.connections.lock().expect("origin connections")
            .entries.get(&key).map_or(0, Vec::len);
        if live >= self.connection_cap().saturating_sub(1).max(1) { return false; }
        let mut nodes = self.nodes.lock().expect("origin policy");
        let mut files = self.files.lock().expect("origin file budgets");
        let now = self.now();
        let Some(node) = Self::node(&mut nodes, key, now) else { return false; };
        let gate = file_gate(&mut files, file);
        if node.throttle_until > now || node.blocked_until > now { return false; }
        if interactive {
            // Same per-host and per-file burst limits as an interactive seek.
            for times in [&mut node.connections, &mut gate.connections, &mut node.requests, &mut gate.requests] {
                prune(times, now);
                if media_burst_delay(times, now) > 0 { return false; }
            }
        } else if delay(node, now, true, false) > 0 || gate_delay(gate, now, true, false) > 0
            || self.reserved_delay(node, gate, file, now) > 0
            || delay(node, now, false, true) > 0 || gate_delay(gate, now, false, true) > 0 {
            return false;
        }
        if charge {
            node.connections.push_back(now);
            node.requests.push_back(now);
            gate_record(gate, now, true);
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
        #[cfg(test)]
        if self.permissive {
            let _ = (scope, key, file, connection, background, pausable);
            return if cancelled() { Err(ureq::Error::ConnectionFailed) } else { Ok(()) };
        }
        self.observe_generation(scope, generation);
        let mut waiter = self.wait_begin(scope, generation);
        let mut nodes = self.nodes.lock().expect("origin policy");
        let mut files = self.files.lock().expect("origin file budgets");
        let mut global = self.global.lock().expect("origin global budget");
        let interactive_media = media_host && generation != 0 && !background;
        let mut logged_wait = false;
        let mut logged_priority = false;
        loop {
            if cancelled() || (generation != 0 && self.superseded(scope, generation)) { return Err(ureq::Error::ConnectionFailed); }
            // Background work must never take a budget unit while a foreground
            // request waits. Grid and prefetch probes also stand down for 30 s
            // after a seek: those are the units the seek's first Range needs.
            // Metadata and scrub-back traffic (`pausable == false`) is what the
            // player is blocked on, so it only yields to an actual waiter:
            // sleeping it for 30 s was a visible stall.
            if background && (self.foreground_waiting(scope, generation)
                || (pausable && self.seek_recent())) {
                waiter.clear();
                drop(nodes);
                drop(files);
                drop(global);
                std::thread::sleep(Duration::from_millis(50));
                if cancelled() { return Err(ureq::Error::ConnectionFailed); }
                nodes = self.nodes.lock().expect("origin policy");
                files = self.files.lock().expect("origin file budgets");
                global = self.global.lock().expect("origin global budget");
                continue;
            }
            let now = self.now();
            let wait = {
                let node = Self::node(&mut nodes, key, now).ok_or(ureq::Error::ConnectionFailed)?;
                if node.blocked_until > now { return Err(ureq::Error::ConnectionFailed); }
                let cooling = node.throttle_until.saturating_sub(now);
                let gate = file_gate(&mut files, file);
                let reserved = if connection && background {
                    self.reserved_delay(node, gate, file, now)
                } else { 0 };
                let budget = if interactive_media {
                    // A user moving playback on an existing media link does
                    // not mint a link. Limit simultaneous sockets, foreground
                    // bursts, and actual cooldowns. Recording all admissions
                    // still keeps speculative work behind its stricter budget.
                    let (host, file) = if connection {
                        (&mut node.connections, &mut gate.connections)
                    } else { (&mut node.requests, &mut gate.requests) };
                    prune(host, now);
                    prune(file, now);
                    media_burst_delay(host, now).max(media_burst_delay(file, now))
                } else {
                    delay(node, now, connection, background && !connection)
                        .max(gate_delay(gate, now, connection, background && !connection))
                        .max(reserved)
                };
                let wait = cooling.max(budget);
                if scope != 0 && (!background || !pausable) && wait != 0 {
                    waiter.report(TimedWait { scope,
                        budget_until: if budget > 0 { now.saturating_add(budget) } else { 0 },
                        throttle_until: node.throttle_until,
                    });
                } else {
                    waiter.clear();
                }
                // No global gate: spec O budgets are per host. Summed over the
                // four hosts of one addon -> TorBox walk, one cold start used
                // 4 of 6 global connections and every later range waited.
                if wait == 0 && generation != 0 && self.newer_waiting(scope, generation) {
                    if !logged_priority {
                        logged_priority = true;
                        eprintln!("nvp: origin-priority scope={scope} gen={generation} newest={} waiters={:?}",
                            self.newest_in(scope),
                            self.waiters.lock().expect("origin waiters"));
                    }
                    drop(files); drop(global);
                    let (next, _) = self.changed.wait_timeout(nodes, Duration::from_millis(100))
                        .expect("origin priority wait");
                    nodes = next;
                    files = self.files.lock().expect("origin file budgets");
                    global = self.global.lock().expect("origin global budget");
                    continue;
                }
                if wait == 0 {
                    if connection { node.connections.push_back(now); } else { node.requests.push_back(now); }
                    gate_record(gate, now, connection);
                    if interactive_media { return Ok(()); }
                    let threshold = if connection { 5 } else { 9 };
                    let bit = if connection { 2 } else { 1 };
                    let count = if connection { node.connections.len() } else { node.requests.len() };
                    if count >= threshold && node.warned & bit == 0 {
                        node.warned |= bit;
                        eprintln!("nvp: origin-budget warning kind=host-{} count={count} limit={}",
                            if connection { "tcp" } else { "request" }, if connection { 6 } else { 12 });
                    }
                    gate_warn(gate, connection, "file");
                    return Ok(());
                }
                wait
            };
            if !logged_wait {
                logged_wait = true;
                eprintln!("nvp: origin-budget-wait gen={generation} wait_ms={wait} kind={} priority={}",
                    if connection { "tcp" } else { "request" }, if background { "background" } else { "foreground" });
            }
            drop(files);
            drop(global);
            // Sleep in 100 ms slices: a cancel (seek, cache drop) does not
            // always notify, and a full 5 s sleep held up cache teardown. The
            // budget itself is recomputed each pass, so the limits are unchanged.
            let (next, _) = self.changed.wait_timeout(nodes, Duration::from_millis(wait.min(100)))
                .expect("origin budget wait");
            nodes = next;
            files = self.files.lock().expect("origin file budgets");
            global = self.global.lock().expect("origin global budget");
        }
    }

    /// Earliest timed budget admission among demand requests for this cache,
    /// plus any observed provider cooldown. Idle full budgets, speculative
    /// work and waits for a live socket have no reliable playback countdown.
    pub fn wait_remaining(&self, scope: u64, host: Option<u64>) -> (Option<u64>, Option<u64>) {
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
        self.held_connections() < 3 && self.status(key).0.is_none()
            && self.wait_remaining(scope, Some(key)) == (None, None)
            && !self.foreground_waiting(scope, 0)
    }

    pub fn wake(&self) {
        let _nodes = self.nodes.lock().expect("origin policy");
        self.changed.notify_all();
    }

    pub fn throttle(&self, key: u64, retry_after_s: Option<u64>) {
        let seconds = retry_after_s.unwrap_or(THROTTLE_DEFAULT_S)
            .clamp(THROTTLE_MIN_S, THROTTLE_MAX_S);
        let now = self.now();
        let mut nodes = self.nodes.lock().expect("origin policy");
        let Some(node) = Self::node(&mut nodes, key, now) else { return; };
        let until = now.saturating_add(seconds.saturating_mul(1000));
        if until > node.throttle_until {
            node.throttle_until = until;
            eprintln!("nvp: origin-throttled host={key} for_s={seconds}");
        }
        self.changed.notify_all();
    }

    pub fn block(&self, key: u64, reason: &'static str) {
        let now = self.now();
        let mut nodes = self.nodes.lock().expect("origin policy");
        let Some(node) = Self::node(&mut nodes, key, now) else { return; };
        let block_ms = node_block_ms();
        node.blocked_until = now + block_ms;
        node.reason = Some(reason);
        eprintln!("nvp: origin_down reason={reason} blocked_s={}", block_ms / 1000);
        self.changed.notify_all();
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



    fn set_clock(policy: &Policy, now: u64) {
        *policy.clock.lock().expect("origin clock") = now;
    }

    fn throttle_until(policy: &Policy, key: u64) -> u64 {
        policy.nodes.lock().expect("origin policy").iter()
            .find(|node| node.key == key).expect("throttled node").throttle_until
    }

    #[test]
    fn extra_media_lane_yields_to_real_provider_cooldown_and_occupied_connections() {
        let policy = test_policy_with_cap(4);
        assert!(policy.media_lane_ready(8, 9));
        policy.throttle(9, Some(45));
        assert!(!policy.media_lane_ready(8, 9));
        set_clock(&policy, 45_001);
        assert!(policy.media_lane_ready(8, 9));
        let leases: Vec<_> = (0..3).map(|_| policy.acquire_connection(8, 9, 2, 1, || false).unwrap()).collect();
        assert!(!policy.media_lane_ready(8, 9));
        drop(leases);
        policy.block(9, "fixture unavailable");
        assert!(!policy.media_lane_ready(8, 9));
    }

    #[test]
    fn only_known_final_media_nodes_get_interactive_seek_pacing() {
        assert!(is_torbox_media_host("nexus-170.apac.tb-cdn.pw"));
        assert!(is_torbox_media_host("Node.TB-CDN.PW."));
        for host in ["api.torbox.app", "example.org", "tb-cdn.pw.evil.invalid",
            "fake-tb-cdn.pw", "tb-cdn.pw", ""] {
            assert!(!is_torbox_media_host(host));
        }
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
    fn retry_after_parses_integer_seconds_only() {
        let mut headers = ureq::http::HeaderMap::new();
        headers.insert("retry-after", "5".parse().unwrap());
        assert_eq!(retry_after(&headers), Some(5));
        headers.insert("retry-after", "Wed, 21 Oct 2026 07:28:00 GMT".parse().unwrap());
        assert_eq!(retry_after(&headers), None);
    }

    #[test]
    fn throttle_cools_the_host_until_retry_after_then_acquire_resumes() {
        let policy = std::sync::Arc::new(Policy::default());
        policy.throttle(7, Some(5));
        assert_eq!(throttle_until(&policy, 7), 30_000, "five seconds clamps to the thirty-second floor");
        set_clock(&policy, 29_999);
        let entered = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let flag = entered.clone();
        let waiting = policy.clone();
        let waiter = std::thread::spawn(move || waiting.acquire(0, 7, 1, false, false, false, 0, || {
            flag.store(true, std::sync::atomic::Ordering::SeqCst);
            false
        }));
        while !entered.load(std::sync::atomic::Ordering::SeqCst) {
            std::thread::yield_now();
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
        assert!(!waiter.is_finished(), "acquire must wait out the cooldown");
        set_clock(&policy, 30_000);
        policy.wake();
        assert!(waiter.join().unwrap().is_ok());
    }

    #[test]
    fn throttle_defaults_to_five_minutes_and_does_not_block_the_node() {
        let policy = Policy::default();
        policy.throttle(8, None);
        assert_eq!(throttle_until(&policy, 8), 300_000);
        for _ in 0..3 { policy.throttle(9, Some(5)); }
        assert_eq!(policy.status(9), (None, 0));
    }

    #[test]
    fn blocked_node_is_refused_and_reports_thirty_minutes() {
        let policy = Policy::default();
        policy.block(7, "connection reset");
        let (reason, seconds) = policy.status(7);
        assert_eq!(reason, Some("connection reset"));
        assert!(seconds > 1700 && seconds <= 1800);
        assert!(policy.acquire(0, 7, 11, false, false, false, 0, || false).is_err());
        assert!(policy.acquire(0, 7, 11, true, false, false, 0, || false).is_err());
    }

    #[test]
    fn per_file_and_global_budgets_match_the_host_limits() {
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
    fn file_identity_survives_mints_and_block_seconds_are_configurable() {
        assert_eq!(file_identity("https://h/p?token=a"), file_identity("https://h/p?token=b"));
        assert_ne!(file_identity("https://h/p1?token=a"), file_identity("https://h/p2?token=a"));
        assert_eq!(block_ms(None), 1_800_000);
        assert_eq!(block_ms(Some("60")), 60_000);
        assert_eq!(block_ms(Some("0")), 1_800_000);
        assert_eq!(refusal(403), Some("origin forbidden"));
        assert_eq!(refusal(429), None);
    }

    #[test]
    fn strict_sliding_request_and_connection_budgets() {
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
    fn speculative_work_keeps_demand_headroom_and_refusal_blocks_thirty_minutes() {
        let mut node = Node::default();
        node.requests.extend([0, 1000]);
        assert_eq!(delay(&mut node, 1000, false, true), 4000);
        assert_eq!(delay(&mut node, 1000, false, false), 0);
        node.connections.extend([0, 1000, 2000, 3000]);
        assert_eq!(delay(&mut node, 4000, true, true), 58000);
        assert_eq!(delay(&mut node, 4000, true, false), 0);
        node.blocked_until = BLOCK_MS;
        assert_eq!(delay(&mut node, BLOCK_MS - 1, false, false), 1);
        assert_eq!(delay(&mut node, BLOCK_MS, false, false), 0);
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
            Policy::node(&mut nodes, key, 0).unwrap().blocked_until = BLOCK_MS;
        }
        assert!(Policy::node(&mut nodes, 65, MINUTE).is_none());
        nodes[0].blocked_until = 0;
        assert!(Policy::node(&mut nodes, 65, MINUTE - 1).is_none());
        assert!(Policy::node(&mut nodes, 65, MINUTE).is_some());
        assert_eq!(nodes.len(), 64);
        assert!(nodes.iter().any(|node| node.key == 63 && node.blocked_until == BLOCK_MS));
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
