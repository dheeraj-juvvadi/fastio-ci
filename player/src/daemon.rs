use crate::{cache, metrics};
use crate::transport::Priority;
use anyhow::{bail, Context, Result};
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::io::{self, BufReader, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{mpsc, Arc, Mutex, Weak};
use std::time::{Duration, Instant};

type Peer = Arc<Mutex<UnixStream>>;
type Subscriber = Weak<Mutex<UnixStream>>;

const MAX_PEERS: usize = 4;
const MAX_WAITERS_PER_ENTRY: usize = MAX_PEERS * 4;
// Two live titles, plus headroom for two retiring or superseded caches.
const CACHE_CAPACITY: usize = 4;

pub enum Message {
    Request(Value, Peer),
    Ready(String, u64, Result<cache::Cache>),
    Player(Value),
    PlayerLoad(u64, Value),
    Link(String, &'static str),
    OriginDown(String, &'static str),
    ParentGone,
    AcceptorFailed(io::Error),
}

// A bounded queue with one outstanding wakeup. Unlike a sync_channel of
// jobs, queued work can be superseded even while the worker is blocked in
// connect. The mutex only protects the queue, never preparation or I/O.
pub(crate) struct JobSender<T> {
    pending: Arc<Mutex<VecDeque<T>>>,
    wake: mpsc::SyncSender<()>,
    limit: usize,
}

pub(crate) struct Jobs<T> {
    pending: Arc<Mutex<VecDeque<T>>>,
    wake: mpsc::Receiver<()>,
}

pub(crate) fn job_queue<T>(limit: usize) -> (JobSender<T>, Jobs<T>) {
    let pending = Arc::new(Mutex::new(VecDeque::new()));
    let (wake, receiver) = mpsc::sync_channel(1);
    (JobSender { pending: pending.clone(), wake, limit }, Jobs { pending, wake: receiver })
}

impl<T> JobSender<T> {
    pub(crate) fn offer(&self, job: T, supersede: impl FnOnce(&mut VecDeque<T>, &mut T)) -> bool {
        self.enqueue(job, false, supersede)
    }

    fn enqueue(&self, mut job: T, first: bool, supersede: impl FnOnce(&mut VecDeque<T>, &mut T)) -> bool {
        let mut pending = self.pending.lock().expect("pending jobs");
        supersede(&mut pending, &mut job);
        if pending.len() >= self.limit { return false; }
        if first { pending.push_front(job); } else { pending.push_back(job); }
        drop(pending);
        // Full means the worker already has a wakeup, not a lost job.
        !matches!(self.wake.try_send(()), Err(mpsc::TrySendError::Disconnected(())))
    }
}

impl<T> Iterator for Jobs<T> {
    type Item = T;

    fn next(&mut self) -> Option<T> {
        loop {
            if let Some(job) = self.pending.lock().expect("pending jobs").pop_front() {
                return Some(job);
            }
            self.wake.recv().ok()?;
        }
    }
}

impl<T> Jobs<T> {
    pub(crate) fn next_matches(&self, predicate: impl FnOnce(&T) -> bool) -> bool {
        self.pending.lock().expect("pending jobs").front().is_some_and(predicate)
    }
}

struct Preparation {
    priority: Priority,
    placeholder: cache::PlaceholderCheck,
    key: String,
    url: String,
    generation: u64,
    duration: Option<f64>,
    size: Option<u64>,
    cancel: Arc<crate::transport::Cancellation>,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum PreparationState {
    Preparing,
    Ready(u16),
    Failed(&'static str),
}

impl PreparationState {
    fn snapshot(self, key: &str, generation: u64) -> Value {
        let mut reply = json!({"key": key, "generation": generation});
        match self {
            Self::Preparing => reply["state"] = json!("preparing"),
            Self::Ready(port) => {
                reply["state"] = json!("ready");
                reply["proxy_port"] = json!(port);
                reply["url"] = json!(format!("http://127.0.0.1:{port}/stream"));
            }
            Self::Failed(reason) => {
                reply["state"] = json!("failed");
                reply["reason"] = json!(reason);
            }
        }
        reply
    }

    fn response(self, key: &str, generation: u64, request_id: u64, event: bool) -> Value {
        let mut reply = self.snapshot(key, generation);
        reply["request_id"] = json!(request_id);
        if event { reply["event"] = json!("preparation"); }
        else { reply["ok"] = json!(true); }
        reply
    }
}

struct Watch {
    peer: Subscriber,
    request_id: u64,
}

struct Entry {
    key: String,
    priority: Priority,
    url: String,
    cache: Option<cache::Cache>,
    used: u64,
    prepared_at: u64,
    state: PreparationState,
    watchers: Vec<Watch>,
    origin_scope: Option<u64>,
    seek_serial: u64,
    cancel: Arc<crate::transport::Cancellation>,
    retire: mpsc::SyncSender<cache::Cache>,
}

impl Entry {
    fn commit_seek(&mut self, serial: u64, fence: u64, value: &Value) -> bool {
        if serial <= self.seek_serial || !matches!(self.state, PreparationState::Ready(_))
            || self.cancel.cancelled() { return false; }
        if let Some(cache) = &self.cache {
            let target = seek_target(value, cache.duration_s());
            cache.commit_seek(fence, target, value["target_offset"].as_u64());
        } else if let Some(scope) = self.origin_scope {
            crate::origin::policy_for(scope).commit_seek(scope, fence);
        } else { return false; }
        self.seek_serial = serial;
        true
    }

    /// Registration and completion both run on the control loop. The
    /// ordered reply is immediate. Only a preparing reply promises an event.
    fn subscribe(&mut self, peer: &Peer, request_id: u64, warmed: Option<bool>) -> Result<()> {
        let pending = self.state == PreparationState::Preparing;
        self.watchers.retain(|watch| watch.peer.strong_count() > 0);
        let subscriber = Arc::downgrade(peer);
        let new = pending && !self.watchers.iter().any(|watch|
            watch.peer.ptr_eq(&subscriber) && watch.request_id == request_id);
        if new && self.watchers.len() >= MAX_WAITERS_PER_ENTRY { bail!("too many preparation waiters"); }
        let mut reply = self.state.response(&self.key, self.prepared_at, request_id, false);
        if let Some(warmed) = warmed { reply["warmed"] = json!(warmed); }
        if send(peer, &reply) && new {
            self.watchers.push(Watch { peer: subscriber, request_id });
        }
        Ok(())
    }

    fn finish(&mut self, state: PreparationState) {
        if self.state != PreparationState::Preparing { return; }
        self.state = state;
        for watch in self.watchers.drain(..) {
            if let Some(peer) = watch.peer.upgrade() {
                send(&peer, &state.response(&self.key, self.prepared_at, watch.request_id, true));
            }
        }
    }
}

impl Drop for Entry {
    fn drop(&mut self) {
        self.cancel.cancel();
        self.finish(PreparationState::Failed("superseded"));
        if let Some(cache) = self.cache.take() {
            // The preparer reserved this position before building the cache.
            let _ = self.retire.send(cache);
        }
    }
}

#[derive(Default)]
struct PlayerState {
    frame: Option<f64>,
    buffering: Option<f64>,
    paused: Option<f64>,
    seeking: Option<f64>,
    buffer_ahead_s: Option<f64>,
    preview_progress: Option<f64>,
    extra_fill: Option<f64>,
    position: Option<f64>,
}

impl PlayerState {
    fn parse(line: &str) -> Self {
        let mut state = Self::default();
        for part in line.split_ascii_whitespace() {
            let Some((name, value)) = part.split_once('=') else { continue };
            let field = match name {
                "frame" => &mut state.frame,
                "buffering" => &mut state.buffering,
                "paused" => &mut state.paused,
                "seeking" => &mut state.seeking,
                "buffer_ahead_s" => &mut state.buffer_ahead_s,
                "preview_progress" => &mut state.preview_progress,
                "extra_fill" => &mut state.extra_fill,
                "position" => &mut state.position,
                _ => continue,
            };
            if field.is_none() { *field = value.parse::<f64>().ok().filter(|v| v.is_finite()); }
        }
        state
    }
}

struct Session {
    sender: mpsc::SyncSender<Message>,
    entries: HashMap<String, Entry>,
    active: Option<String>,
    // A title can be reopened with the same key before the previous
    // window finishes teardown. Only that window's lease may close it.
    embedded_owner: Option<String>,
    generation: u64,
    start: f64,
    duration: Option<f64>,
    size: Option<u64>,
    window: Option<String>,
    embedded: bool,
    app_state: String,
    /// Last embedded state line, including clients predating scoped release.
    state_at: Option<Instant>,
    first_pending: bool,
    pending_prefetch: HashMap<String, (f64, u64)>,
    /// Warm requests waiting for their cache to finish preparing.
    pending_warm: HashMap<String, (f64, bool)>,
    // Keep a small terminal history after a failed warm leaves the title
    // budget. Late subscribers must never attach to a later same-key open.
    failed: VecDeque<(String, u64, &'static str)>,
    peers: Vec<Subscriber>,
    prepare: JobSender<Preparation>,
    retire: mpsc::SyncSender<cache::Cache>,
    control: String,
    player: Option<crate::daemon_mpv::Player>,
}

fn send_line(peer: &Peer, line: &[u8]) -> bool {
    let Ok(mut writer) = peer.lock() else { return false };
    if writer.write_all(line).is_ok() { return true; }
    // A partial reply or a lost terminal event makes this stream unusable.
    // Let the client fail its outstanding waits at EOF.
    let _ = writer.shutdown(std::net::Shutdown::Both);
    false
}

fn send(peer: &Peer, value: &Value) -> bool {
    let Ok(mut line) = serde_json::to_vec(value) else { return false };
    line.push(b'\n');
    send_line(peer, &line)
}

fn acknowledge(peer: &Peer) {
    send_line(peer, b"{\"ok\":true}\n");
}

fn placeholder_check(value: &Value, allow_force: bool) -> cache::PlaceholderCheck {
    let tag = value["source_measurement"].as_str().filter(|tag|
        tag.len() == 64 && tag.bytes().all(|byte| byte.is_ascii_hexdigit())).map(str::to_owned);
    cache::PlaceholderCheck { force: allow_force && value["recheck_placeholder"].as_bool().unwrap_or(false), tag }
}

fn valid_key(key: &str) -> bool {
    if key.len() > 160 { return false; }
    let mut parts = key.split('/');
    let (Some(hash), Some(file), Some(size), None) =
        (parts.next(), parts.next(), parts.next(), parts.next()) else { return false };
    (hash == "-" || ((32..=64).contains(&hash.len()) && hash.bytes().all(|b| b.is_ascii_hexdigit())))
        && [file, size].into_iter().all(|part| part == "-"
            || (!part.is_empty() && part.len() <= 20 && part.bytes().all(|b| b.is_ascii_digit())))
}

fn key(value: &Value) -> Result<String> {
    let key = value["key"].as_str().context("missing cache key")?;
    if !valid_key(key) { bail!("invalid cache key"); }
    Ok(key.to_ascii_lowercase())
}

fn url(value: &Value) -> Result<String> {
    let url = value["url"].as_str().context("missing stream link")?;
    let parsed: ureq::http::Uri = url.parse().map_err(|_| anyhow::anyhow!("invalid stream link"))?;
    if url.len() > 16 * 1024 || !matches!(parsed.scheme_str(), Some("http" | "https"))
        || parsed.host().is_none() { bail!("invalid stream link"); }
    Ok(url.to_string())
}

fn seconds(value: &Value, field: &str) -> Result<f64> {
    let time = value[field].as_f64().unwrap_or(0.0);
    if !time.is_finite() || !(0.0..=604800.0).contains(&time) { bail!("invalid media time"); }
    Ok(time)
}

impl JobSender<Preparation> {
    fn prepare(&self, job: Preparation) -> Result<()> {
        let playback = job.priority.foreground();
        if !self.enqueue(job, playback, |pending, _| pending.retain(|p| !p.cancel.cancelled())) {
            bail!("cache preparation busy");
        }
        Ok(())
    }
}

/// At most `capacity` values can be under construction, queued for delivery,
/// live or retiring, combined. The sole producer takes a credit *before*
/// construction. Only the reaper gives it back after all destructors (and
/// therefore worker joins and lease releases) have run. Every live cache
/// consequently has a reserved place in the bounded retirement queue.
fn reaper<T: Send + 'static>(capacity: usize)
    -> (mpsc::SyncSender<T>, mpsc::Receiver<()>, std::thread::JoinHandle<()>) {
    let (retire, retired) = mpsc::sync_channel::<T>(capacity);
    let (release, credits) = mpsc::sync_channel(capacity);
    for _ in 0..capacity { release.send(()).expect("initial reaper credit"); }
    let cleanup = std::thread::spawn(move || {
        crate::resources::utility();
        for item in retired {
            drop(item);
            let _ = release.send(());
        }
    });
    (retire, credits, cleanup)
}

fn prepare_loop(receiver: Jobs<Preparation>, sender: mpsc::SyncSender<Message>,
    credits: mpsc::Receiver<()>) {
    crate::resources::utility();
    let mut reserved = false;
    for job in receiver {
        if job.cancel.cancelled() { continue; }
        if !reserved && credits.recv().is_err() { return; }
        reserved = true;
        // A newer open may have won while the reaper was draining.
        if job.cancel.cancelled() { continue; }
        let duration = job.duration.or_else(|| std::env::var("NVP_DURATION").ok()
            .and_then(|value| value.parse().ok()));
        let result = job.priority.run(|| cache::Cache::start_key_cancellable(&job.url,
            cache::Config::from_env(), duration, job.size, &job.key, job.cancel.clone(), job.placeholder));
        // Failed construction owns no cache. Reuse its credit on the next job.
        reserved = result.is_err();
        // A successful result owns workers. Let ready() hand a superseded
        // cache to cleanup rather than joining it on the sole preparer.
        if job.cancel.cancelled() && result.is_err() { continue; }
        if sender.send(Message::Ready(job.key, job.generation, result)).is_err() { return; }
    }
}

/// Protocol v1 clients may still send only a serial. Never substitute a
/// periodic time-pos observation, which describes the pre-seek playhead.
fn seek_target(value: &Value, duration: f64) -> Option<f64> {
    ["target_s", "target", "at"].iter().find_map(|&key| value[key].as_f64())
        .or_else(|| value["target_percent"].as_f64()
            .filter(|p| (0.0..=100.0).contains(p) && duration > 0.0)
            .map(|p| p * duration / 100.0))
        .filter(|time| time.is_finite() && *time >= 0.0)
}

fn preheat_target(value: &Value) -> Option<(f64, f64)> {
    let at = value.get("at_s")?.as_f64()?;
    let duration = match value.get("duration_s") {
        Some(seconds) => seconds.as_f64()?,
        None => 2.5,
    };
    (at.is_finite() && at >= 0.0 && duration.is_finite() && duration > 0.0)
        .then_some((at, duration))
}

impl Session {
    fn broadcast(&mut self, value: &Value) {
        self.peers.retain(|peer| peer.upgrade().is_some_and(|peer| send(&peer, value)));
    }

    fn prepare_wait(&mut self, value: &Value, peer: &Peer, request_id: u64) -> Result<()> {
        let key = key(value)?;
        let generation = value["generation"].as_u64().context("missing preparation generation")?;
        if let Some(owner) = value.get("owner") {
            if self.active.as_ref() != Some(&key) || owner.as_str().is_none()
                || owner.as_str() != self.embedded_owner.as_deref() {
                bail!("stale playback owner");
            }
        }
        if let Some(entry) = self.entries.get_mut(&key).filter(|e| e.prepared_at == generation) {
            return entry.subscribe(peer, request_id, None);
        }
        let reason = self.failed.iter().find(|(k, id, _)| k == &key && *id == generation)
            .map_or("superseded", |(_, _, reason)| *reason);
        send(peer, &PreparationState::Failed(reason).response(&key, generation, request_id, false));
        Ok(())
    }

    fn seek_commit(&mut self, value: &Value) -> Result<bool> {
        let key = key(value)?;
        let generation = value["generation"].as_u64().context("missing preparation generation")?;
        let serial = value["seek_serial"].as_u64().context("missing seek serial")?;
        if self.active.as_ref() != Some(&key)
            || self.embedded_owner.as_deref() != value["owner"].as_str() { return Ok(false); }
        let Some(entry) = self.entries.get_mut(&key) else { return Ok(false); };
        let PreparationState::Ready(port) = entry.state else { return Ok(false); };
        if generation != entry.prepared_at || value.get("proxy_port")
            .is_some_and(|p| p.as_u64() != Some(u64::from(port))) { return Ok(false); }
        Ok(entry.commit_seek(serial, crate::origin::new_seek_fence(), value))
    }

    fn preheat_range(&self, value: &Value) -> Result<(), &'static str> {
        let key = key(value).map_err(|_| "invalid-key")?;
        let (at, duration) = preheat_target(value).ok_or("invalid-target")?;
        if self.active.as_ref() != Some(&key) { return Err("inactive-key"); }
        let cache = self.entries.get(&key)
            .filter(|entry| matches!(entry.state, PreparationState::Ready(_)) && !entry.cancel.cancelled())
            .and_then(|entry| entry.cache.as_ref()).ok_or("not-ready")?;
        cache.preheat_range(at, duration)
    }

    fn preparation_reply(&mut self, value: &Value, peer: &Peer, request_id: Option<u64>,
        warmed: Option<bool>) -> Result<()> {
        if let Some(id) = request_id {
            let key = key(value)?;
            if warmed == Some(false) {
                let mut reply = PreparationState::Failed("warm skipped").response(&key, 0, id, false);
                reply["warmed"] = json!(false);
                send(peer, &reply);
            } else {
                self.entries.get_mut(&key).context("unknown preparation")?.subscribe(peer, id, warmed)?;
            }
        } else if let Some(warmed) = warmed {
            send(peer, &json!({"ok": true, "warmed": warmed}));
        } else {
            acknowledge(peer);
        }
        Ok(())
    }

    /// Fastio normally presents video through its in-process decoder. Only
    /// a standalone session needs another mpv, its IPC and its render stack.
    fn standalone(&mut self) -> Result<&crate::daemon_mpv::Player> {
        if self.player.is_none() {
            self.player = Some(crate::daemon_mpv::Player::start(&self.control, self.sender.clone())?);
        }
        Ok(self.player.as_ref().expect("started standalone player"))
    }

    fn load(&mut self) -> Result<()> {
        let Some(key) = self.active.as_ref() else { return Ok(()) };
        let Some(cache) = self.entries.get(key).and_then(|entry| entry.cache.as_ref()) else {
            return Ok(());
        };
        cache.prime_resume(self.start);
        if self.embedded {
            // The app owns libmpv; nvp only prepares and serves the proxy.
            self.first_pending = true;
            return Ok(());
        }
        let url = cache.url();
        let start = self.start;
        let window = self.window.clone();
        self.standalone()?.load(&url, start, window.as_deref())?;
        self.first_pending = true;
        Ok(())
    }

    fn request(&mut self, value: Value, peer: Peer) -> Result<bool> {
        let op = value["op"].as_str().context("missing operation")?;
        // Opt in on the initiating request to avoid a second IPC round trip.
        // Validate the id before changing the active title or pending work.
        let watch = value["prepare_wait"] == true && matches!(op, "open" | "warm" | "prefetch" | "swap_url");
        let request_id = if watch {
            Some(value["request_id"].as_u64().context("missing preparation request id")?)
        } else { None };
        match op {
            "capabilities" => {
                send(&peer, &json!({"ok": true, "capabilities": {
                    "prepare_wait": 1, "seek_commit": 1, "preheat_range": 1
                }}));
                return Ok(false);
            }
            "preheat_range" => {
                // This reply acknowledges admission only. The speculative
                // worker performs all network and disk I/O off the IPC loop.
                let reply = match self.preheat_range(&value) {
                    Ok(()) => json!({"ok": true, "admitted": true}),
                    Err(reason) => json!({"ok": true, "admitted": false, "reason": reason}),
                };
                send(&peer, &reply);
                return Ok(false);
            }
            "prepare_wait" => {
                let id = value["request_id"].as_u64().context("missing preparation request id")?;
                self.prepare_wait(&value, &peer, id)?;
                return Ok(false);
            }
            "seek_commit" => {
                // Only an explicit commitment retires demand. The periodic
                // seeking flag can also mean startup or an in-cache resume.
                let accepted = self.seek_commit(&value)?;
                send(&peer, &json!({"ok": accepted}));
                return Ok(false);
            }
            "transfer_slots" => {
                let dir = crate::transfer_slots::directory();
                let expected = value["directory"].as_str().map(std::path::Path::new);
                send(&peer, &json!({"ok": dir.is_some() && dir.as_deref() == expected}));
                return Ok(false);
            }
            "stats" => { send(&peer, &self.stats()); return Ok(false); }
            "embedded" => {
                if value["on"].as_bool().unwrap_or(false) {
                    if !self.embedded {
                        if let Some(player) = &self.player { player.invalidate(); }
                    }
                    self.embedded = true;
                    acknowledge(&peer);
                } else {
                    // The app connects before issuing open or loading a
                    // direct file. Report this daemon generation's socket.
                    let socket = self.standalone()?.socket().to_owned();
                    self.embedded = false;
                    send(&peer, &json!({"ok": true, "mpv_socket": socket}));
                }
                return Ok(false);
            }
            "proxy" => {
                let entry = self.active.as_ref().and_then(|key| self.entries.get(key));
                if value.get("key").is_some() || value.get("owner").is_some() {
                    if self.active.as_ref() != Some(&key(&value)?)
                        || value.get("owner").is_some_and(|id| id.as_str() != self.embedded_owner.as_deref()) {
                        bail!("stale playback owner");
                    }
                    let entry = entry.context("unknown preparation")?;
                    let mut reply = entry.state.snapshot(&entry.key, entry.prepared_at);
                    reply["ok"] = json!(true);
                    reply["owner"] = json!(self.embedded_owner);
                    send(&peer, &reply);
                } else {
                    let url = entry.and_then(|entry| entry.cache.as_ref()).map(cache::Cache::url);
                    send(&peer, &json!({"ok": true, "url": url}));
                }
                return Ok(false);
            }
            "mpv_state" => {
                let line = value["line"].as_str().context("missing mpv state")?;
                if line.len() > 4096 { bail!("mpv state too large"); }
                let reported_key = value["key"].as_str();
                let cache = self.active.as_ref().and_then(|key| self.entries.get(key))
                    .and_then(|entry| entry.cache.as_ref());
                // Older clients only send a key. Where a client supplies a
                // lease or proxy port, a same-key reopen must match it too.
                if (reported_key.is_some() && reported_key != self.active.as_deref())
                    || value["owner"].as_str().is_some_and(|id| Some(id) != self.embedded_owner.as_deref())
                    || value["proxy_port"].as_u64().is_some_and(|port|
                        cache.map(|c| u64::from(c.port())) != Some(port)) {
                    acknowledge(&peer);
                    return Ok(false);
                }
                line.clone_into(&mut self.app_state);
                self.state_at = Some(Instant::now());
                // Embedded playback has no mpv IPC here: the app's 2 s state
                // line is the only position and first-frame signal. Without
                // it the cache stayed in startup mode for the whole session.
                if let Some(cache) = cache {
                    let state = PlayerState::parse(line);
                    if reported_key.is_some() {
                        let ahead = (state.frame == Some(1.0) && state.buffering != Some(1.0))
                            .then(|| state.buffer_ahead_s.or_else(|| {
                                // mpv can omit the duration while paused. A known pause
                                // may preview, but supplies no headroom for playback.
                                (state.paused == Some(1.0) && state.buffering == Some(0.0)).then_some(0.0)
                            })).flatten();
                        let progressing = state.preview_progress == Some(1.0)
                            && state.frame == Some(1.0) && state.buffering == Some(0.0)
                            && state.paused == Some(0.0) && state.seeking == Some(0.0);
                        let extra_fill = self.embedded
                            && state.extra_fill == Some(1.0) && state.frame == Some(1.0)
                            && state.buffering == Some(0.0);
                        // Before the first picture of either Play or Resume
                        // the player can be waiting on its first bytes. mpv reports
                        // `seeking` for that whole wait, so it means nothing yet.
                        let need = self.embedded && waits_for_bytes(
                            state.frame, state.buffering, state.paused, state.seeking);
                        // A control tick between these calls must see either the
                        // need or a known reserve, or it drops the second lane.
                        if need { cache.decoder_need(true); }
                        cache.player_reserve(ahead, state.paused != Some(0.0),
                            state.seeking != Some(0.0), progressing, extra_fill);
                        if !need { cache.decoder_need(false); }
                        // Keep the preview gate closed during an underrun. Only
                        // explicit starvation on the active, keyed stream can
                        // qualify a trickling media connection for recovery.
                        cache.decoder_wait(self.embedded && state.frame == Some(1.0)
                            && state.buffering == Some(1.0) && state.paused == Some(0.0)
                            && state.seeking == Some(0.0)
                            && state.buffer_ahead_s.is_some_and(|s| (0.0..=0.5).contains(&s)));
                    }
                    if self.embedded && state.frame == Some(1.0) {
                        if self.first_pending {
                            self.first_pending = false;
                            cache.first_frame();
                        }
                        if let Some(time) = state.position.filter(|time| *time >= 0.0 && state.seeking != Some(1.0)) {
                            cache.observe_media(time);
                        }
                        if reported_key.is_some() && value["packet_reserve"] == true {
                            let (seconds, rewind) = cache.packet_reserve();
                            send(&peer, &json!({"ok": true, "key": self.active,
                                "proxy_port": cache.port(), "ahead_s": seconds,
                                "measured_bytes": cache.measured_packet_length(),
                                "duration_s": cache.duration_s(),
                                "ram_only_ahead": cache.ram_only_ahead(),
                                "rewind_on_disk": rewind}));
                            return Ok(false);
                        }
                    }
                }
                acknowledge(&peer);
                return Ok(false);
            }
            "open" => {
                crate::diag::session_open();
                let key = key(&value)?;
                let url = url(&value)?;
                let start = seconds(&value, "start")?;
                let window = value["wid"].as_str().map(str::to_string);
                if window.as_ref().is_some_and(|window| window.parse::<u64>().is_err()) {
                    bail!("invalid window identifier");
                }
                self.duration = value["duration_s"].as_f64().or_else(|| value["duration"].as_f64())
                    .filter(|duration| duration.is_finite() && *duration > 1.0);
                self.size = value["size_bytes"].as_u64().filter(|size| *size > 0);
                let check = placeholder_check(&value, true);
                if let Some(player) = &self.player { player.invalidate(); }
                self.first_pending = false;
                self.app_state.clear();
                let previous = self.active.take();
                // Say why a prepared title was or was not reused. Changing what
                // counts as the same file needs this evidence first: nearly
                // equal sizes are not proof.
                let mut reuse = if self.entries.is_empty() { "none" } else { "" };
                self.entries.retain(|entry, stored| {
                    let reason = if check.force { "evict-forced" }
                        else if entry != &key { if stored.url == url { "evict-key-same-url" } else { "evict-other-title" } }
                        else if Some(entry) == previous.as_ref() { "evict-reopened" }
                        else if matches!(stored.state, PreparationState::Failed(_)) { "evict-failed" }
                        else if stored.cache.as_ref().is_some_and(cache::Cache::rejected_placeholder) { "evict-placeholder" }
                        else if stored.cache.is_none() && stored.url != url { "evict-new-link" }
                        else if stored.cache.is_none() { "reuse-preparing" } else { "reuse-ready" };
                    let keep = reason.starts_with("reuse");
                    // An unrelated title says the least, so it never hides another reason.
                    if keep || reuse.is_empty() || (!reuse.starts_with("reuse")
                        && (entry == &key || reuse == "evict-other-title")) { reuse = reason; }
                    keep
                });
                eprintln!("nvp: open-warm result={reuse}");
                self.pending_warm.clear();
                self.pending_prefetch.clear();
                let ready = self.install(key.clone(), url, check, Priority::PLAYBACK)?;
                self.active = Some(key);
                self.embedded_owner = value["owner"].as_str()
                    .filter(|id| self.embedded && !id.is_empty() && id.len() <= 64)
                    .map(str::to_owned);
                // Counts as playing until the first 2 s state line arrives.
                self.state_at = Some(Instant::now());
                self.start = start;
                self.window = window;
                if ready { self.load()?; }
            }
            "prefetch" => {
                let key = key(&value)?;
                let url = url(&value)?;
                let at = seconds(&value, "at")?;
                let bytes = value["bytes"].as_u64().context("invalid prefetch size")?
                    .min(3 * cache::BLOCK);
                // A stale hover URL must never undo a renewal of the playing
                // title. Only open/swap_url/renew_url replace its live link.
                if self.active.as_ref() != Some(&key) {
                    self.install(key.clone(), url, placeholder_check(&value, false), Priority::warm())?;
                }
                self.pending_prefetch.insert(key, (at, bytes));
            }
            "warm" => {
                // Details page / source hover: prepare the title before Play
                // so the click is served from cache on a kept-open stream.
                let key = key(&value)?;
                let url = url(&value)?;
                let at = seconds(&value, "at")?;
                if self.active.as_ref() == Some(&key) {
                    self.preparation_reply(&value, &peer, request_id, None)?;
                    return Ok(false);
                }
                // While a title plays, a warm of another source spends the
                // same host's 6-per-minute connection budget the player's next
                // seek needs (seen: a 50 s seek wait right after start).
                let playing = self.active.is_some()
                    && self.state_at.is_some_and(|at| at.elapsed() < Duration::from_secs(6));
                // Quick-start upgrade (docs/plan/quickstart-upgrade.md): the app
                // plays a moderate source and warms the picked one ahead of the
                // playhead, once per play, on the background budget.
                let upgrade = value["upgrade"].as_bool().unwrap_or(false);
                if upgrade { eprintln!("nvp: warm-upgrade at={at:.1}"); }
                // Zero-wait next episode: prepare only the head and the seek
                // index (the cache's own preparation) while the current
                // episode plays. No parked stream, never a quick-start
                // entry's place, and only with two of the four shared slots
                // spare so the playing title's next seek keeps its socket.
                let next = value["next"].as_bool().unwrap_or(false);
                if next {
                    let full = self.entries.len() >= 2 && !self.entries.contains_key(&key);
                    // Any active title counts, embedded or not: `playing`
                    // above only knows embedded state lines.
                    let room = self.active.is_none() || url.parse::<ureq::http::Uri>().ok()
                        .is_some_and(|uri| crate::transfer_slots::room_for_assist_for(&uri));
                    if let Err(reason) = next_warm_admit(full, room) {
                        eprintln!("nvp: warm-next-skip {reason}");
                        self.preparation_reply(&value, &peer, request_id, Some(false))?;
                        return Ok(false);
                    }
                    eprintln!("nvp: warm-next");
                    let saved = (self.duration, self.size);
                    self.duration = value["duration_s"].as_f64()
                        .filter(|duration| duration.is_finite() && *duration > 1.0);
                    self.size = value["size_bytes"].as_u64().filter(|size| *size > 0);
                    let installed = self.install(key.clone(), url, placeholder_check(&value, false),
                        Priority::warm());
                    (self.duration, self.size) = saved;
                    installed?;
                    self.preparation_reply(&value, &peer, request_id, Some(true))?;
                    return Ok(false);
                }
                if playing && !upgrade {
                    eprintln!("nvp: warm-skip playing");
                    self.preparation_reply(&value, &peer, request_id, request_id.map(|_| false))?;
                    return Ok(false);
                }
                // The hints describe the warmed title only; the playing
                // session keeps its own.
                let saved = (self.duration, self.size);
                self.duration = value["duration_s"].as_f64()
                    .filter(|duration| duration.is_finite() && *duration > 1.0);
                self.size = value["size_bytes"].as_u64().filter(|size| *size > 0);
                let installed = self.install(key.clone(), url, placeholder_check(&value, false),
                    Priority::warm());
                (self.duration, self.size) = saved;
                if installed? {
                    self.entries[&key].cache.as_ref().expect("ready cache").warm_at(at, upgrade);
                } else { self.pending_warm.insert(key, (at, upgrade)); }
            }
            "forget" => {
                // Quick-start switch done: drop the start source's cache (and
                // its kept-open connection). Never the active title.
                let key = key(&value)?;
                if self.active.as_ref() != Some(&key) {
                    self.entries.remove(&key);
                    self.pending_warm.remove(&key);
                    self.pending_prefetch.remove(&key);
                }
            }
            "warm_status" => {
                let key = key(&value)?;
                let at = seconds(&value, "at")?;
                let cache = self.entries.get(&key).and_then(|entry| entry.cache.as_ref());
                let ready = cache.is_some_and(|cache| cache.ready_at(at));
                let duration = cache.map(|cache| cache.duration_s()).unwrap_or(0.0);
                send(&peer, &json!({"ok": true, "ready": ready, "duration_s": duration}));
                return Ok(false);
            }
            "preview_lite" => {
                let key = key(&value)?;
                let url = url(&value)?;
                let port = value["port"].as_u64();
                let token = value["token"].as_str().unwrap_or_default();
                let total = value["size_bytes"].as_u64().unwrap_or(0);
                let duration = seconds(&value, "duration_s")?;
                let accepted = self.active.as_ref() == Some(&key)
                    && self.entries.get(&key).and_then(|e| e.cache.as_ref()).is_some_and(|cache|
                        port == Some(u64::from(cache.port())) && cache.prepare_lite(token.to_owned(), url, total, duration));
                send(&peer, &json!({"ok": accepted}));
                return Ok(false);
            }
            "preview_url" => {
                let key = key(&value)?;
                let url = url(&value)?;
                let port = value["port"].as_u64();
                let accepted = self.active.as_ref() == Some(&key)
                    && self.entries.get(&key).and_then(|e| e.cache.as_ref()).is_some_and(|cache|
                        port == Some(u64::from(cache.port())) && cache.update_preview_url(url));
                send(&peer, &json!({"ok": accepted}));
                return Ok(false);
            }
            "swap_url" => {
                let key = key(&value)?;
                let url = url(&value)?;
                let entry = self.entries.get_mut(&key).context("unknown cache key")?;
                entry.url = url;
                if let Some(cache) = &entry.cache { cache.swap_url(&entry.url); }
                else {
                    self.generation += 1;
                    entry.cancel.cancel();
                    entry.finish(PreparationState::Failed("superseded"));
                    entry.cancel = Arc::new(crate::transport::Cancellation::default());
                    entry.prepared_at = self.generation;
                    entry.state = PreparationState::Preparing;
                    entry.origin_scope = None;
                    entry.seek_serial = 0;
                    if let Err(error) = self.prepare.prepare(Preparation { priority: entry.priority.clone(),
                        placeholder: Default::default(), key: key.clone(), url: entry.url.clone(),
                        generation: self.generation, duration: self.duration, size: self.size,
                        cancel: entry.cancel.clone() }) {
                        self.ready(key, self.generation, Err(anyhow::anyhow!("preparation busy")));
                        return Err(error);
                    }
                }
            }
            // Proactive renewal of the same file (the app checks file, account
            // and profile before minting). Unlike swap_url it keeps response
            // bodies already streaming on the old, still valid link. An entry
            // still preparing only records the link: ready() swaps it in.
            "renew_url" => {
                let key = key(&value)?;
                let url = url(&value)?;
                let entry = self.entries.get_mut(&key).context("unknown cache key")?;
                let accepted = match &entry.cache {
                    Some(cache) => cache.renew_url(&url),
                    None => entry.state == PreparationState::Preparing,
                };
                if accepted { entry.url = url; }
                send(&peer, &json!({"ok": accepted}));
                return Ok(false);
            }
            "grid" => {
                let key = key(&value)?;
                let times = value["times"].as_array().context("invalid grid")?;
                if times.len() > 256 { bail!("grid budget exceeded"); }
                let times: Vec<f64> = times.iter().map(|time| time.as_f64()
                    .filter(|time| time.is_finite() && *time >= 0.0)
                    .context("invalid grid time")).collect::<Result<_>>()?;
                self.entries.get(&key).and_then(|entry| entry.cache.as_ref())
                    .context("cache not ready")?.grid(&times);
            }
            "release_embedded" => {
                if self.embedded && self.embedded_owner.is_some()
                    && value["owner"].as_str() == self.embedded_owner.as_deref() {
                    self.embedded_owner = None;
                    self.first_pending = false;
                    self.state_at = None;
                    self.app_state.clear();
                    if let Some(key) = self.active.take() {
                        self.pending_prefetch.remove(&key);
                        self.pending_warm.remove(&key);
                        self.entries.remove(&key);
                    }
                }
            }
            "stop" => {
                let stopped = self.player.as_ref().map(|player| player.command(json!(["stop"])));
                self.active = None;
                self.embedded_owner = None;
                self.first_pending = false;
                self.pending_prefetch.clear();
                self.pending_warm.clear();
                self.app_state.clear();
                self.state_at = None;
                self.entries.clear();
                if !self.embedded { stopped.transpose()?; }
            }
            "quit" => { acknowledge(&peer); return Ok(true); }
            _ => bail!("unknown operation"),
        }
        self.preparation_reply(&value, &peer, request_id, None)?;
        Ok(false)
    }

    fn flush_prefetch(&mut self) {
        self.pending_prefetch.retain(|key, (at, bytes)| {
            let Some(entry) = self.entries.get(key) else { return false };
            let Some(cache) = entry.cache.as_ref() else { return entry.state == PreparationState::Preparing };
            cache.prefetch(*at, *bytes);
            false
        });
    }

    fn ready(&mut self, key: String, generation: u64, result: Result<cache::Cache>) {
        let Some(entry) = self.entries.get_mut(&key).filter(|entry|
            entry.prepared_at == generation && !entry.cancel.cancelled()
                && entry.state == PreparationState::Preparing) else {
            if let Ok(cache) = result { let _ = self.retire.send(cache); }
            return;
        };
        // A delayed header check can reject the source while a successful
        // construction result is in the control queue. Never publish its port.
        let result = match result {
            Ok(cache) if cache.rejected_placeholder() => {
                let _ = self.retire.send(cache);
                Err(anyhow::anyhow!(cache::PLACEHOLDER_SOURCE))
            }
            other => other,
        };
        match result {
            Ok(cache) => {
                // Link forwards its subscription name unchanged. Include the
                // preparation id privately so a queued error from a retired
                // cache cannot stall a same-key reopen.
                cache.subscribe_link(format!("{generation}:{key}"), self.sender.clone());
                // Only a link that changed while preparing is swapped in. The
                // unconditional swap raced the head pump: when the pump had
                // already pinned the CDN, it un-pinned it and cancelled the head.
                if entry.url != cache.origin_url() { cache.swap_url(&entry.url); }
                if let Some((at, bytes)) = self.pending_prefetch.remove(&key) {
                    cache.prefetch(at, bytes);
                }
                if let Some((at, upgrade)) = self.pending_warm.remove(&key) {
                    if self.active.as_ref() != Some(&key) { cache.warm_at(at, upgrade); }
                }
                let port = cache.port();
                entry.cache = Some(cache);
                // Preserve the polling contract: prime_resume and first-frame
                // tracking must be set up before a subscriber can issue a GET.
                let stalled = self.active.as_ref() == Some(&key) && self.load().is_err();
                self.entries.get_mut(&key).expect("installed cache").finish(PreparationState::Ready(port));
                if stalled { self.event("stall", Some(self.start)); }
            }
            Err(error) => {
                self.pending_prefetch.remove(&key);
                self.pending_warm.remove(&key);
                let reason = if error.to_string() == cache::PLACEHOLDER_SOURCE {
                    cache::PLACEHOLDER_SOURCE
                } else { "origin preparation failed" };
                entry.finish(PreparationState::Failed(reason));
                entry.cancel.cancel();
                if self.failed.len() == CACHE_CAPACITY { self.failed.pop_front(); }
                self.failed.push_back((key.clone(), generation, reason));
                self.broadcast(&json!({"event": "origin_down", "key": key, "reason": reason,
                    "generation": generation}));
                if self.active.as_ref() == Some(&key) { self.event("stall", Some(self.start)); }
                else {
                    // A preempted warm has no worker left for Play to adopt.
                    self.entries.remove(&key);
                }
                eprintln!("nvp: cache preparation failed");
            }
        }
    }

    fn live_subscription<'a>(&self, subscription: &'a str) -> Option<&'a str> {
        let (generation, key) = subscription.split_once(':')?;
        let entry = self.entries.get(key)?;
        (generation.parse::<u64>().ok()? == entry.prepared_at && !entry.cancel.cancelled())
            .then_some(key)
    }

    fn player_event(&mut self, value: Value) {
        match value["event"].as_str() {
            Some("seek") => {
                if let (Some(entry), Some(serial), Some(fence)) = (
                    self.active.as_ref().and_then(|key| self.entries.get_mut(key)),
                    value["seek_serial"].as_u64(), value["fence"].as_u64()) {
                    entry.commit_seek(serial, fence, &value);
                }
            }
            Some("playback-restart") if self.first_pending => {
                self.first_pending = false;
                if let Some(cache) = self.active.as_ref().and_then(|key| self.entries.get(key))
                    .and_then(|entry| entry.cache.as_ref()) { cache.first_frame(); }
                self.event("first_frame", Some(self.start));
            }
            Some("end-file") => self.event("ended", value["at"].as_f64()),
            Some("player-error") => self.event("stall", Some(self.start)),
            Some("property-change") if value["name"] == "paused-for-cache" && value["data"] == true => {
                self.event("stall", value["at"].as_f64());
            }
            Some("property-change") if value["name"] == "time-pos" => {
                if let Some(time) = value["data"].as_f64() {
                    if let Some(cache) = self.active.as_ref().and_then(|key| self.entries.get(key))
                        .and_then(|entry| entry.cache.as_ref()) { cache.observe_media(time); }
                }
            }
            _ => {}
        }
    }
    fn event(&mut self, name: &str, at: Option<f64>) {
        let value = json!({"event": name, "key": self.active, "at": at});
        self.broadcast(&value);
    }

    fn stats(&self) -> Value {
        let mut value = self.active.as_ref().and_then(|key| self.entries.get(key))
            .and_then(|entry| entry.cache.as_ref()).map(cache::Cache::stats_json)
            .unwrap_or_else(|| metrics::counters().snapshot(0.0, 0));
        value["ok"] = json!(true);
        value["key"] = json!(self.active);
        value["cached_titles"] = json!(self.entries.len());
        // Retiring caches still own real sockets and leases until close.
        value["origin_conns"] = json!(crate::transport::budget().live());
        value["origin_host_leases"] = json!(crate::origin::policy().held_connections());
        if let Some(entry) = self.active.as_ref().and_then(|key| self.entries.get(key)) {
            value["preparation_generation"] = json!(entry.prepared_at);
            value["preparation_state"] = json!(match entry.state {
                PreparationState::Preparing => "preparing",
                PreparationState::Ready(_) => "ready",
                PreparationState::Failed(_) => "failed",
            });
            if let PreparationState::Failed(reason) = entry.state {
                value["origin_down"] = json!({"reason": reason});
            }
        }
        value["proxy_port"] = json!(self.active.as_ref().and_then(|key| self.entries.get(key))
            .and_then(|entry| entry.cache.as_ref()).map(cache::Cache::port));
        // stats_json snapshots the cache under several locks. Reuse the
        // active snapshot instead of taking it again for the combined total.
        let hot_bytes = self.entries.iter().filter_map(|(key, entry)| {
            let cache = entry.cache.as_ref()?;
            if self.active.as_ref() == Some(key) { value["hot_bytes"].as_u64() }
            else { cache.stats_json()["hot_bytes"].as_u64() }
        }).sum::<u64>();
        value["hot_bytes"] = json!(hot_bytes);
        value["embedded"] = json!(self.embedded);
        value["app_state"] = json!(self.app_state);
        value
    }

    fn log_stats(&self) -> Value {
        // The control reply keeps the client's full state for compatibility.
        // Only numeric playback fields belong in the persistent diagnostic log.
        let mut stats = self.stats();
        if let Some(fields) = stats.as_object_mut() {
            fields.retain(|_, value| value.is_number() || value.is_boolean());
        }
        let state = self.app_state.split_ascii_whitespace().filter_map(|field| {
            let (name, value) = field.split_once('=')?;
            if !matches!(name, "frame" | "buffering" | "paused" | "seeking" | "buffer_ahead_s"
                | "preview_progress" | "extra_fill" | "position" | "hidden" | "window_hidden"
                | "decoder_drops" | "display_drops") { return None; }
            let value = value.parse::<f64>().ok().filter(|v| v.is_finite())?;
            Some(format!("{name}={value}"))
        }).collect::<Vec<_>>().join(" ");
        stats["app_state"] = json!(state);
        stats
    }

    fn install(&mut self, key: String, url: String, placeholder: cache::PlaceholderCheck,
        priority: Priority) -> Result<bool> {
        // Every installation, including a next-episode warm, has a unique
        // generation even when a forgotten key comes back immediately.
        self.generation += 1;
        if let Some(entry) = self.entries.get_mut(&key) {
            if priority.foreground() { entry.priority.promote(); }
            // The same link again (a warm cache being opened) keeps the CDN
            // pin: swapping to the addon URL un-pinned it and the click
            // walked the redirect chain once more.
            let changed = entry.url != url;
            entry.url = url;
            entry.used = self.generation;
            if let Some(cache) = &entry.cache {
                if changed { cache.swap_url(&entry.url); }
                if let Some(tag) = placeholder.tag { cache.set_measurement_tag(tag); }
            }
            if let (Some(cache), Some(duration)) = (&entry.cache, self.duration) { cache.seed_rate(duration); }
            return Ok(entry.cache.is_some());
        }
        if self.entries.len() >= 2 {
            let victim = self.entries.iter().filter(|(key, _)| Some(*key) != self.active.as_ref())
                .min_by_key(|(_, entry)| entry.used).map(|(key, _)| key.clone())
                .context("cache title budget busy")?;
            self.pending_warm.remove(&victim);
            self.pending_prefetch.remove(&victim);
            self.entries.remove(&victim);
        }
        let cancel = Arc::new(crate::transport::Cancellation::default());
        self.prepare.prepare(Preparation { priority: priority.clone(), placeholder, key: key.clone(),
            url: url.clone(), generation: self.generation,
            duration: self.duration, size: self.size, cancel: cancel.clone() })?;
        self.entries.insert(key.clone(), Entry { key, priority, url, cache: None, used: self.generation,
            prepared_at: self.generation, state: PreparationState::Preparing, watchers: Vec::new(),
            origin_scope: None, seek_serial: 0, cancel, retire: self.retire.clone() });
        Ok(false)
    }
}

/// Next-episode warm admission. `full`: both cache titles are taken by other
/// keys (the playing title and a quick-start source), so a warm would evict
/// one. `room`: the shared four-slot budget has two spare, or nothing plays.
fn next_warm_admit(full: bool, room: bool) -> std::result::Result<(), &'static str> {
    if full { return Err("titles"); }
    if !room { return Err("slots"); }
    Ok(())
}

fn watched_parent(value: Option<&str>) -> Option<i32> {
    value?.parse::<i32>().ok().filter(|pid| *pid > 1)
}

/// A dormant proxy should have no periodic work. Register the parent before
/// waiting, so a parent which exits before registration is detected too.
#[cfg(target_os = "macos")]
fn wait_for_exit(pid: i32) -> io::Result<()> {
    use std::os::fd::{FromRawFd, OwnedFd};
    let raw = unsafe { libc::kqueue() };
    if raw < 0 { return Err(io::Error::last_os_error()); }
    // SAFETY: kqueue returned a new descriptor, owned only by this watcher.
    let queue = unsafe { OwnedFd::from_raw_fd(raw) };
    let fd = queue.as_raw_fd();
    if unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } < 0 {
        return Err(io::Error::last_os_error());
    }
    let mut event = libc::kevent {
        ident: pid as usize, filter: libc::EVFILT_PROC,
        flags: libc::EV_ADD | libc::EV_ONESHOT, fflags: libc::NOTE_EXIT,
        data: 0, udata: std::ptr::null_mut(),
    };
    // SAFETY: one fully initialized change and no output events.
    if unsafe { libc::kevent(fd, &event, 1, std::ptr::null_mut(), 0, std::ptr::null()) } < 0 {
        let err = io::Error::last_os_error();
        if err.raw_os_error() == Some(libc::ESRCH) { return Ok(()); }
        return Err(err);
    }
    loop {
        // SAFETY: one writable event and no further changes. No timeout.
        let count = unsafe { libc::kevent(fd, std::ptr::null(), 0, &mut event, 1, std::ptr::null()) };
        if count < 0 {
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::Interrupted { continue; }
            return Err(err);
        }
        if count == 1 && event.flags & libc::EV_ERROR == 0 && event.fflags & libc::NOTE_EXIT != 0 {
            return Ok(());
        }
        return Err(io::Error::other("unexpected kqueue process event"));
    }
}

/// Exit when the app that spawned us is gone. The control socket alone is not
/// enough: an app crash leaves no client to send `stop`, and an orphaned
/// daemon keeps mpv and its cache alive until the next launch replaces it.
fn watch_parent(sender: mpsc::SyncSender<Message>) {
    let Some(pid) = watched_parent(std::env::var("NVP_PARENT_PID").ok().as_deref()) else { return; };
    let original_ppid = unsafe { libc::getppid() };
    // Non-direct launchers and sandbox policies that disallow the filter
    // retain the portable check of both the recorded PID and the parent.
    #[cfg(target_os = "macos")]
    if pid == original_ppid && wait_for_exit(pid).is_ok() {
        let _ = sender.send(Message::ParentGone);
        return;
    }
    loop {
        std::thread::sleep(Duration::from_secs(1));
        if unsafe { libc::getppid() } != original_ppid {
            let _ = sender.send(Message::ParentGone);
            return;
        }
        let alive = unsafe { libc::kill(pid, 0) } == 0;
        if !alive {
            let error = std::io::Error::last_os_error().raw_os_error();
            if error == Some(libc::ESRCH) {
                let _ = sender.send(Message::ParentGone);
                return;
            }
        }
    }
}

/// SIGTERM/SIGINT must take the same graceful path as the app leaving:
/// dropping the session kills the owned mpv and unlinks only the socket this
/// process bound. A handler may only write to a pipe; the reader thread turns
/// that byte into the ordinary ParentGone message.
static SHUTDOWN_PIPE: std::sync::OnceLock<(std::os::fd::RawFd, std::os::fd::RawFd)> =
    std::sync::OnceLock::new();

extern "C" fn shutdown_signal(_: libc::c_int) {
    if let Some(&(_, write)) = SHUTDOWN_PIPE.get() {
        let byte = 1u8;
        unsafe { libc::write(write, (&byte as *const u8).cast(), 1) };
    }
}

fn shutdown_loop(fd: std::os::fd::RawFd, sender: mpsc::SyncSender<Message>) {
    let mut buf = [0u8; 16];
    loop {
        let read = unsafe { libc::read(fd, buf.as_mut_ptr().cast(), buf.len()) };
        if read > 0 {
            if sender.send(Message::ParentGone).is_err() { break; }
        } else if read == 0 || std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
            break;
        }
    }
    unsafe { libc::close(fd) };
}

fn install_shutdown(sender: mpsc::SyncSender<Message>) {
    let &(read, _) = SHUTDOWN_PIPE.get_or_init(|| {
        let mut fds = [0; 2];
        if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 { return (-1, -1); }
        let mut action: libc::sigaction = unsafe { std::mem::zeroed() };
        action.sa_sigaction = shutdown_signal as extern "C" fn(libc::c_int) as usize;
        action.sa_flags = libc::SA_RESTART;
        unsafe {
            libc::sigemptyset(&mut action.sa_mask);
            libc::sigaction(libc::SIGTERM, &action, std::ptr::null_mut());
            libc::sigaction(libc::SIGINT, &action, std::ptr::null_mut());
        }
        (fds[0], fds[1])
    });
    if read < 0 { return; }
    std::thread::spawn(move || shutdown_loop(read, sender));
}

// The private endpoint is owned by this process for the entire session. EOF
// wakes poll even after another daemon takes over the public control path.
fn accept_until_closed(
    listener: UnixListener,
    wake: UnixStream,
    mut connected: impl FnMut(UnixStream),
) -> io::Result<()> {
    let mut fds = [
        libc::pollfd { fd: wake.as_raw_fd(), events: libc::POLLIN, revents: 0 },
        libc::pollfd { fd: listener.as_raw_fd(), events: libc::POLLIN, revents: 0 },
    ];
    loop {
        if unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as _, -1) } == -1 {
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::Interrupted { continue; }
            return Err(err);
        }
        if fds[0].revents != 0 { return Ok(()); }
        if fds[1].revents & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL) != 0 {
            return Err(io::Error::other("control listener closed unexpectedly"));
        }
        if fds[1].revents & libc::POLLIN != 0 {
            match listener.accept() {
                Ok((stream, _)) => {
                    // Make client reads blocking on platforms where accept
                    // inherits the listener's O_NONBLOCK setting.
                    stream.set_nonblocking(false)?;
                    connected(stream);
                }
                Err(err) if matches!(err.kind(), io::ErrorKind::Interrupted
                    | io::ErrorKind::WouldBlock | io::ErrorKind::ConnectionAborted) => {}
                Err(err) => return Err(err),
            }
        }
    }
}

fn bind_control(path: &std::path::Path) -> Result<UnixListener> {
    use std::os::unix::fs::FileTypeExt;
    match UnixListener::bind(path) {
        Ok(listener) => return Ok(listener),
        Err(err) if err.kind() == io::ErrorKind::AddrInUse => {}
        Err(err) => return Err(err.into()),
    }
    let id = crate::control::SocketId::of(path);
    match UnixStream::connect(path) {
        Ok(_) => bail!("daemon already running"),
        // Only a refused connection on the original socket means it is stale.
        Err(err) if err.kind() == io::ErrorKind::ConnectionRefused
            && std::fs::symlink_metadata(path).is_ok_and(|m| m.file_type().is_socket()) => {
                crate::control::unlink_if_ours(path, id);
            }
        Err(err) if err.kind() == io::ErrorKind::NotFound => {}
        Err(err) => return Err(err.into()),
    }
    Ok(UnixListener::bind(path)?)
}

struct BoundSocket<'a> {
    path: &'a std::path::Path,
    id: Option<crate::control::SocketId>,
}

impl Drop for BoundSocket<'_> {
    fn drop(&mut self) { crate::control::unlink_if_ours(self.path, self.id); }
}

pub fn run(control: &str) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let control = crate::control::resolved(control);
    let path = std::path::Path::new(&control);
    if let Some(parent) = path.parent() { std::fs::create_dir_all(parent)?; }
    let listener = bind_control(path)?;
    // Record the inode immediately after bind. Shutdown compares it so a
    // replacement daemon that already rebound the path keeps its socket.
    let _bound_socket = BoundSocket { path, id: crate::control::SocketId::of(path) };
    listener.set_nonblocking(true)?;
    let (stop_accepting, wake) = UnixStream::pair()?;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    let (sender, receiver) = mpsc::sync_channel::<Message>(64);
    install_shutdown(sender.clone());
    let (prepare, jobs) = job_queue::<Preparation>(2);
    let prepared = sender.clone();
    let (retire, credits, cleanup) = reaper::<cache::Cache>(CACHE_CAPACITY);
    let preparer = std::thread::spawn(move || prepare_loop(jobs, prepared, credits));
    // Keep the standalone CLI's eager startup contract, including failures
    // when its configured player is unavailable.
    let player = if std::env::var("NVP_DEFER_MPV").as_deref() == Ok("1") {
        None
    } else {
        Some(crate::daemon_mpv::Player::start(&control, sender.clone())?)
    };
    std::thread::spawn({ let sender = sender.clone(); move || watch_parent(sender) });
    let requests = sender.clone();
    let peers = Arc::new(Mutex::new(Vec::<Subscriber>::new()));
    let connections = peers.clone();
    let live = Arc::new(AtomicUsize::new(0));
    let acceptor = std::thread::spawn(move || {
        let result = accept_until_closed(listener, wake, |stream| {
            if live.fetch_add(1, Ordering::Relaxed) >= MAX_PEERS {
                live.fetch_sub(1, Ordering::Relaxed);
                return;
            }
            let Ok(writer) = stream.try_clone() else {
                live.fetch_sub(1, Ordering::Relaxed);
                return;
            };
            let _ = writer.set_write_timeout(Some(Duration::from_millis(100)));
            let peer = Arc::new(Mutex::new(writer));
            let mut peers = connections.lock().expect("daemon peers");
            peers.retain(|peer| peer.strong_count() > 0);
            peers.push(Arc::downgrade(&peer));
            drop(peers);
            let requests = requests.clone();
            let count = live.clone();
            std::thread::spawn(move || {
                let mut reader = BufReader::new(stream);
                let mut scratch = Vec::new();
                while let Ok(Some(value)) = crate::ipc::read_json(&mut reader, &mut scratch) {
                    if requests.send(Message::Request(value, peer.clone())).is_err() { break; }
                }
                count.fetch_sub(1, Ordering::Relaxed);
            });
        });
        if let Err(err) = result { let _ = requests.send(Message::AcceptorFailed(err)); }
    });
    let mut session = Session { entries: HashMap::new(), active: None, embedded_owner: None, generation: 0,
        start: 0.0, duration: None, size: None, window: None, embedded: false, app_state: String::new(),
        state_at: None, first_pending: false, pending_prefetch: HashMap::new(), pending_warm: HashMap::new(),
        failed: VecDeque::new(), peers: Vec::new(), prepare, retire, control: control.clone(), player,
        sender: sender.clone() };
    let mut logged = Instant::now();
    let mut next = None;
    let result = loop {
        let message = if let Some(queued) = next.take() {
            Ok(queued)
        } else if session.active.is_some() {
            receiver.recv_timeout(Duration::from_secs(30))
        } else {
            receiver.recv().map_err(|_| mpsc::RecvTimeoutError::Disconnected)
        };
        match message {
            Ok(Message::Request(value, peer)) => {
                let prefetch = value["op"] == "prefetch";
                let subscriber = Arc::downgrade(&peer);
                if !session.peers.iter().any(|known| known.ptr_eq(&subscriber)) {
                    session.peers.retain(|known| known.strong_count() > 0);
                    if session.peers.len() < MAX_PEERS { session.peers.push(subscriber); }
                }
                match session.request(value, peer.clone()) {
                    Ok(true) => break Ok(()),
                    Err(error) => { send(&peer, &json!({"ok": false, "err": error.to_string()})); }
                    _ => {}
                }
                if prefetch {
                    // Coalesce only work already queued; no timer or debounce
                    // delay on a solitary hover. Every caller still gets its
                    // own reply and non-prefetch messages remain in order.
                    next = receiver.try_recv().ok();
                    if !matches!(&next, Some(Message::Request(v, _)) if v["op"] == "prefetch") {
                        session.flush_prefetch();
                    }
                }
            }
            Ok(Message::Ready(key, generation, result)) => session.ready(key, generation, result),
            Ok(Message::Player(value)) => {
                if !session.embedded { session.player_event(value); }
            }
            Ok(Message::PlayerLoad(generation, value)) => {
                if !session.embedded && session.player.as_ref().is_some_and(|p| p.is_current(generation)) {
                    session.player_event(value);
                }
            }
            Ok(Message::Link(subscription, reason)) => {
                let Some(key) = session.live_subscription(&subscription) else { continue };
                let value = json!({"event": "link_expiring", "key": key,
                    "at": session.start, "reason": reason});
                session.broadcast(&value);
            }
            Ok(Message::OriginDown(subscription, reason)) => {
                let Some(key) = session.live_subscription(&subscription) else { continue };
                let value = json!({"event": "origin_down", "key": key, "reason": reason});
                session.broadcast(&value);
            }
            Ok(Message::ParentGone) => break Ok(()),
            Ok(Message::AcceptorFailed(err)) => break Err(err).context("accept control connection"),
            Err(mpsc::RecvTimeoutError::Disconnected) => break Ok(()),
            Err(_) => {}
        }
        if session.active.is_some() && logged.elapsed() >= Duration::from_secs(30) {
            eprintln!("nvp: stats {}", session.log_stats());
            logged = Instant::now();
        }
    };
    drop(stop_accepting);
    // Stop playback before any queued success can run a slow destructor.
    // An orphaned mpv would outlive the app's 1.5 s shutdown grace.
    drop(session.player.take());
    session.entries.clear();
    for message in receiver.try_iter().take(64) {
        if let Message::Ready(_, _, Ok(cache)) = message { let _ = session.retire.send(cache); }
    }
    // Drop the receiver before joining so a full request queue cannot hold a
    // reader (or a failed acceptor reporting its error) during teardown.
    drop(receiver);
    let _ = acceptor.join();
    for peer in peers.lock().expect("daemon peers").iter().filter_map(Weak::upgrade) {
        let _ = peer.lock().expect("daemon peer").shutdown(std::net::Shutdown::Both);
    }
    drop(session);
    let _ = preparer.join();
    let _ = cleanup.join();
    result
}

/// The embedded player has nothing to show until more bytes arrive.
fn waits_for_bytes(frame: Option<f64>, buffering: Option<f64>, paused: Option<f64>, seeking: Option<f64>) -> bool {
    paused == Some(0.0) && (frame == Some(0.0)
        || (frame == Some(1.0) && seeking == Some(0.0) && buffering == Some(1.0)))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn embedded_session() -> (Session, Jobs<Preparation>) {
        let (prepare, jobs) = job_queue(2);
        let (sender, _) = mpsc::sync_channel(8);
        let session = Session { entries: HashMap::new(), active: None, embedded_owner: None,
            generation: 0, start: 0., duration: None, size: None, window: None,
            embedded: true, app_state: String::new(), state_at: None, first_pending: false,
            pending_prefetch: HashMap::new(), pending_warm: HashMap::new(), failed: VecDeque::new(), peers: vec![],
            prepare, retire: mpsc::sync_channel(1).0, control: String::new(), player: None, sender };
        (session, jobs)
    }

    fn client() -> (Peer, BufReader<UnixStream>) {
        let (writer, reader) = UnixStream::pair().unwrap();
        reader.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        (Arc::new(Mutex::new(writer)), BufReader::new(reader))
    }

    fn receive(reader: &mut BufReader<UnixStream>) -> Value {
        crate::ipc::read_json(reader, &mut Vec::new()).unwrap().expect("expected control JSON")
    }

    #[test]
    fn preheat_range_is_keyed_additive_and_only_acknowledges_admission() {
        let url = "http://127.0.0.1:9/offline.mkv";
        cache::Cache::with_preheat_fixture(url, |cache| {
            let (mut session, mut jobs) = embedded_session();
            let (peer, mut reader) = client();
            let key = "-/7/134217728";
            let request = json!({"op":"preheat_range","key":key,"at_s":40.25});
            assert_eq!(preheat_target(&request), Some((40.25, 2.5)));
            assert_eq!(preheat_target(&json!({"at_s":1.5,"duration_s":0.75})), Some((1.5, 0.75)));
            for bad in [json!({}), json!({"at_s":-0.1}), json!({"at_s":"1"}),
                json!({"at_s":1,"duration_s":0}), json!({"at_s":1,"duration_s":null})] {
                assert_eq!(preheat_target(&bad), None);
            }
            session.request(request.clone(), peer.clone()).unwrap();
            assert_eq!(receive(&mut reader), json!({"ok":true,"admitted":false,"reason":"inactive-key"}));
            session.request(json!({"op":"open","key":key,"url":url}), peer.clone()).unwrap();
            assert_eq!(receive(&mut reader), json!({"ok":true}));
            let job = jobs.next().unwrap();
            session.request(request.clone(), peer.clone()).unwrap();
            assert_eq!(receive(&mut reader), json!({"ok":true,"admitted":false,"reason":"not-ready"}));
            session.ready(key.to_string(), job.generation, Ok(cache));
            for (reserve, seeking, expected) in [
                (14.99, 0, json!({"ok":true,"admitted":false,"reason":"low-reserve"})),
                (16.0, 1, json!({"ok":true,"admitted":false,"reason":"seek-active"})),
                (15.0, 0, json!({"ok":true,"admitted":true})),
                (20.0, 0, json!({"ok":true,"admitted":false,"reason":"in-flight"})),
            ] {
                let line = format!("frame=1 paused=0 buffering=0 seeking={seeking} buffer_ahead_s={reserve}");
                session.request(json!({"op":"mpv_state","key":key,"line":line}), peer.clone()).unwrap();
                assert_eq!(receive(&mut reader), json!({"ok":true}));
                session.request(request.clone(), peer.clone()).unwrap();
                assert_eq!(receive(&mut reader), expected);
            }
            session.request(json!({"op":"preheat_range","key":key,"at_s":70,"duration_s":-1}), peer).unwrap();
            assert_eq!(receive(&mut reader), json!({"ok":true,"admitted":false,"reason":"invalid-target"}));
            assert_eq!(session.active.as_deref(), Some(key));
            assert!(session.pending_prefetch.is_empty());
        });
    }

    #[test]
    fn preparing_ack_and_one_shot_ready_are_ordered_and_peer_scoped() {
        let (mut session, mut jobs) = embedded_session();
        let (peer, mut reader) = client();
        let (other, mut other_reader) = client();
        let key = "-/7/900";
        session.request(json!({"op":"capabilities"}), peer.clone()).unwrap();
        let capabilities = receive(&mut reader);
        assert_eq!(capabilities["capabilities"]["prepare_wait"], 1);
        assert_eq!(capabilities["capabilities"]["seek_commit"], 1);
        assert_eq!(capabilities["capabilities"]["preheat_range"], 1);
        session.request(json!({"op":"open","key":key,"owner":"one","url":"http://localhost/source",
            "prepare_wait":true,"request_id":123}), peer.clone()).unwrap();
        let job = jobs.next().unwrap();
        let ack = receive(&mut reader);
        assert_eq!(ack, json!({"ok":true,"key":key,"generation":job.generation,
            "request_id":123,"state":"preparing"}));
        // A second operation must not have to wait behind preparation.
        session.request(json!({"op":"proxy"}), peer.clone()).unwrap();
        assert_eq!(receive(&mut reader), json!({"ok":true,"url":null}));
        session.request(json!({"op":"proxy"}), other.clone()).unwrap();
        assert_eq!(receive(&mut other_reader), json!({"ok":true,"url":null}));
        let wait = json!({"op":"prepare_wait","key":key,"owner":"one",
            "generation":job.generation,"request_id":123});
        session.request(wait.clone(), peer.clone()).unwrap();
        assert_eq!(receive(&mut reader), ack);
        let entry = session.entries.get_mut(key).unwrap();
        assert_eq!(entry.watchers.len(), 1);
        // A synthetic bound port exercises publication without a listener.
        entry.finish(PreparationState::Ready(4321));
        entry.finish(PreparationState::Failed("late duplicate"));
        assert!(entry.watchers.is_empty());
        assert_eq!(receive(&mut reader), json!({"event":"preparation","state":"ready",
            "generation":job.generation,"key":key,"request_id":123,"proxy_port":4321,
            "url":"http://127.0.0.1:4321/stream"}));
        session.request(wait, other).unwrap();
        let snapshot = receive(&mut other_reader);
        assert_eq!(snapshot["ok"], true);
        assert_eq!(snapshot["state"], "ready");
        assert_eq!(snapshot["proxy_port"], 4321);
        assert!(snapshot.get("event").is_none());
        session.request(json!({"op":"stop"}), peer).unwrap();
        assert_eq!(receive(&mut reader), json!({"ok":true}));
    }

    #[test]
    fn legacy_polling_and_malformed_opt_in_preserve_the_in_flight_open() {
        let (mut session, mut jobs) = embedded_session();
        let (peer, mut reader) = client();
        let key = "-/7/900";
        let url = "http://localhost/source";
        session.request(json!({"op":"warm","key":key,"url":url}), peer.clone()).unwrap();
        assert_eq!(receive(&mut reader), json!({"ok":true}));
        let warm = jobs.next().unwrap();
        session.request(json!({"op":"warm_status","key":key,"at":0}), peer.clone()).unwrap();
        assert_eq!(receive(&mut reader), json!({"ok":true,"ready":false,"duration_s":0.0}));
        session.request(json!({"op":"open","key":key,"url":url}), peer.clone()).unwrap();
        assert_eq!(receive(&mut reader), json!({"ok":true}));
        assert!(session.request(json!({"op":"open","key":key,"url":url,"prepare_wait":true}),
            peer.clone()).is_err());
        assert_eq!(session.entries[key].prepared_at, warm.generation);
        assert!(!warm.cancel.cancelled());
        assert!(session.entries[key].watchers.is_empty());
        session.peers.push(Arc::downgrade(&peer));
        session.ready(key.into(), warm.generation, Err(anyhow::anyhow!("source failed")));
        let failure = receive(&mut reader);
        assert_eq!(failure["event"], "origin_down");
        assert_eq!(failure["key"], key);
        assert_eq!(failure["reason"], "origin preparation failed");
        assert_eq!(receive(&mut reader)["event"], "stall");
        session.request(json!({"op":"proxy"}), peer).unwrap();
        assert_eq!(receive(&mut reader), json!({"ok":true,"url":null}));
    }

    #[test]
    fn failed_warm_notifies_every_subscriber_and_late_waiters_without_retaining_a_title() {
        let (mut session, mut jobs) = embedded_session();
        let (peer, mut reader) = client();
        let (other, mut second) = client();
        let key = "-/1/900";
        let url = "https://example.invalid/private-title?token=secret";
        session.request(json!({"op":"warm","next":true,"key":key,"url":url,
            "prepare_wait":true,"request_id":11}), peer.clone()).unwrap();
        let old = jobs.next().unwrap();
        let ack = receive(&mut reader);
        assert_eq!(ack["state"], "preparing");
        assert_eq!(ack["warmed"], true);
        let wait = json!({"op":"prepare_wait","key":key,"request_id":12,"generation":old.generation});
        session.request(wait.clone(), other.clone()).unwrap();
        assert_eq!(receive(&mut second)["state"], "preparing");
        session.ready(key.into(), old.generation, Err(anyhow::anyhow!("GET {url} failed")));
        assert!(!session.entries.contains_key(key));
        for (reader, id) in [(&mut reader, 11), (&mut second, 12)] {
            assert_eq!(receive(reader), json!({"event":"preparation","state":"failed",
                "key":key,"generation":old.generation,"request_id":id,"reason":"origin preparation failed"}));
        }
        session.request(json!({"op":"open","key":key,"url":url}), peer).unwrap();
        assert_eq!(receive(&mut reader), json!({"ok":true}));
        let retry = jobs.next().unwrap();
        assert!(retry.generation > old.generation);
        session.request(wait, other).unwrap();
        let terminal = receive(&mut second);
        assert_eq!(terminal["generation"], old.generation);
        assert_eq!(terminal["state"], "failed");
        assert_eq!(terminal["reason"], "origin preparation failed");
        assert!(!terminal.to_string().contains("secret"));
        assert!(session.entries[key].watchers.is_empty());
        assert!(!retry.cancel.cancelled());
    }

    #[test]
    fn reopen_and_swap_complete_old_subscriptions_and_ignore_late_results() {
        let (mut session, mut jobs) = embedded_session();
        let (peer, mut reader) = client();
        let key = "-/2/56789";
        let open = |owner, id| json!({"op":"open","key":key,"url":"http://localhost/source",
            "owner":owner,"request_id":id,"prepare_wait":true});
        session.request(open("first", 1), peer.clone()).unwrap();
        let first = jobs.next().unwrap();
        assert_eq!(receive(&mut reader)["generation"], first.generation);
        session.request(open("second", 2), peer.clone()).unwrap();
        let second = jobs.next().unwrap();
        let stale = receive(&mut reader);
        assert_eq!(stale["reason"], "superseded");
        assert_eq!(stale["request_id"], 1);
        assert_eq!(receive(&mut reader)["generation"], second.generation);
        assert!(session.request(json!({"op":"prepare_wait","key":key,"owner":"first",
            "request_id":3,"generation":second.generation}), peer.clone()).is_err());
        session.ready(key.into(), first.generation, Err(anyhow::anyhow!("stale")));
        session.request(json!({"op":"swap_url","key":key,"url":"http://localhost/replacement",
            "request_id":4,"prepare_wait":true}), peer.clone()).unwrap();
        let third = jobs.next().unwrap();
        let stale = receive(&mut reader);
        assert_eq!(stale["request_id"], 2);
        assert_eq!(stale["reason"], "superseded");
        assert_eq!(receive(&mut reader)["generation"], third.generation);
        assert!(first.cancel.cancelled() && second.cancel.cancelled());
        session.ready(key.into(), second.generation, Err(anyhow::anyhow!("late")));
        session.ready(key.into(), third.generation, Err(anyhow::anyhow!(cache::PLACEHOLDER_SOURCE)));
        let terminal = receive(&mut reader);
        assert_eq!(terminal["request_id"], 4);
        assert_eq!(terminal["reason"], cache::PLACEHOLDER_SOURCE);
        assert_eq!(session.stats()["origin_down"]["reason"], cache::PLACEHOLDER_SOURCE);
        session.request(json!({"op":"proxy","key":key,"owner":"second"}), peer.clone()).unwrap();
        let reply = receive(&mut reader);
        assert_eq!(reply["state"], "failed");
        assert!(reply.get("url").is_none());
        session.request(json!({"op":"stop"}), peer).unwrap();
        assert_eq!(receive(&mut reader), json!({"ok":true}));
    }

    #[test]
    fn subscriptions_are_bounded_and_do_not_own_disconnected_clients() {
        let (mut session, _jobs) = embedded_session();
        let key = "-/3/901";
        session.install(key.into(), "http://localhost/source".into(), Default::default(), Priority::warm()).unwrap();
        let entry = session.entries.get_mut(key).unwrap();
        let (peer, mut reader) = client();
        for id in 0..MAX_WAITERS_PER_ENTRY as u64 {
            entry.subscribe(&peer, id, None).unwrap();
            assert_eq!(receive(&mut reader)["request_id"], id);
        }
        assert!(entry.subscribe(&peer, 999, None).is_err());
        assert_eq!(Arc::strong_count(&peer), 1);
        drop(peer);
        let (fresh, mut reader) = client();
        entry.subscribe(&fresh, 1000, None).unwrap();
        assert_eq!(receive(&mut reader)["state"], "preparing");
        assert_eq!(entry.watchers.len(), 1);
        session.request(json!({"op":"forget","key":key}), fresh).unwrap();
        assert_eq!(receive(&mut reader)["reason"], "superseded");
        assert_eq!(receive(&mut reader), json!({"ok":true}));
    }

    #[test]
    fn seek_targets_preserve_seconds_and_reject_ambiguous_destinations() {
        assert_eq!(seek_target(&json!({"target_s": 302.25}), 600.0), Some(302.25));
        assert_eq!(seek_target(&json!({"target_percent": 75}), 600.0), Some(450.0));
        assert_eq!(seek_target(&json!({"target_percent": 75}), 0.0), None);
        assert_eq!(seek_target(&json!({"target_s": -1}), 600.0), None);
        assert_eq!(seek_target(&json!({"seek_serial": 11, "position": 70}), 600.0), None);
    }

    #[test]
    fn committed_seek_requires_the_current_owner_generation_port_and_increasing_serial() {
        let (mut session, mut jobs) = embedded_session();
        let (peer, mut reader) = client();
        let key = "-/1/900";
        let scope = u64::MAX - 301;
        let policy = crate::origin::real_test_policy();
        crate::origin::install_test_policy(scope, policy.clone());
        session.request(json!({"op":"open","key":key,"owner":"new","url":"http://localhost/source"}),
            peer.clone()).unwrap();
        assert_eq!(receive(&mut reader), json!({"ok":true}));
        let generation = jobs.next().unwrap().generation;
        let entry = session.entries.get_mut(key).unwrap();
        entry.origin_scope = Some(scope);
        entry.finish(PreparationState::Ready(4321));
        let commit = |id, owner, port, serial| json!({"op":"seek_commit","key":key,"owner":owner,
            "generation":id,"proxy_port":port,"seek_serial":serial});
        for stale in [commit(generation, "old", 4321, 1), commit(generation + 1, "new", 4321, 2),
            commit(generation, "new", 4322, 3), commit(generation, "new", 4321, 0)] {
            session.request(stale, peer.clone()).unwrap();
            assert_eq!(receive(&mut reader)["ok"], false);
        }
        assert!(!policy.background_paused());
        for (serial, accepted) in [(7, true), (7, false), (2, false), (9, true)] {
            session.request(commit(generation, "new", 4321, serial), peer.clone()).unwrap();
            assert_eq!(receive(&mut reader)["ok"], accepted);
        }
        assert!(policy.background_paused());
        assert_eq!(session.entries[key].seek_serial, 9);
        crate::origin::remove_test_policy(scope);
    }

    #[test]
    fn reaper_holds_capacity_and_leases_until_destructors_finish() {
        struct SlowDrop {
            started: mpsc::SyncSender<std::thread::ThreadId>,
            close: mpsc::Receiver<()>,
            _lease: crate::origin::ConnectionPermit,
        }
        impl Drop for SlowDrop {
            fn drop(&mut self) {
                self.started.send(std::thread::current().id()).unwrap();
                self.close.recv_timeout(Duration::from_secs(2)).expect("controlled close");
            }
        }
        let policy = crate::origin::real_test_policy();
        let (retire, credits, cleanup) = reaper::<SlowDrop>(2);
        let (started, worker) = mpsc::sync_channel(2);
        let mut closers = VecDeque::new();
        for _ in 0..2 {
            credits.try_recv().unwrap();
            let (close, receiver) = mpsc::sync_channel(1);
            closers.push_back(close);
            let item = SlowDrop { started: started.clone(), close: receiver,
                _lease: policy.acquire_connection(42, 7, 2, 1, || false).unwrap() };
            assert!(retire.try_send(item).is_ok(), "one position per credit");
        }
        for remaining in [2, 1] {
            let id = worker.recv_timeout(Duration::from_secs(2)).unwrap();
            assert_ne!(id, std::thread::current().id());
            assert_eq!(policy.held_connections(), remaining);
            assert_eq!(credits.try_recv(), Err(mpsc::TryRecvError::Empty));
            closers.pop_front().unwrap().send(()).unwrap();
            credits.recv_timeout(Duration::from_secs(2)).unwrap();
            assert_eq!(policy.held_connections(), remaining - 1);
        }
        drop(retire);
        cleanup.join().unwrap();
        assert_eq!(credits.try_recv(), Err(mpsc::TryRecvError::Disconnected));
    }

    #[test]
    fn play_adopts_warm_and_prefetch_preparations_at_foreground_priority() {
        let key = "-/1/900";
        let url = "http://localhost/episode";
        for request in [
            json!({"op":"warm", "key":key, "url":url}),
            json!({"op":"warm", "key":key, "url":url, "next":true}),
            json!({"op":"warm", "key":key, "url":url, "upgrade":true}),
            json!({"op":"prefetch", "key":key, "url":url, "at":17, "bytes":4096}),
        ] {
            let (mut session, mut jobs) = embedded_session();
            let (out, _reader) = UnixStream::pair().unwrap();
            let peer = Arc::new(Mutex::new(out));
            session.request(request, peer.clone()).unwrap();
            let job = jobs.next().unwrap();
            let head = job.priority.run(|| {
                assert_eq!(crate::transport::priority(), 0);
                Priority::current()
            });
            assert_eq!(crate::transport::priority(), 2);
            session.request(json!({"op":"open", "key":key, "url":url, "start":4500}), peer).unwrap();
            assert_eq!(session.entries[key].prepared_at, job.generation);
            assert!(!job.cancel.cancelled());
            assert_eq!(job.priority.run(crate::transport::priority), 2);
            assert_eq!(head.run(crate::transport::priority), 2);
            assert!(session.prepare.pending.lock().unwrap().is_empty());
        }
    }

    #[test]
    fn active_link_replacement_precedes_warm_and_failed_warm_can_be_opened() {
        let (mut session, mut jobs) = embedded_session();
        let (out, _reader) = UnixStream::pair().unwrap();
        let peer = Arc::new(Mutex::new(out));
        let playing = "-/1/900";
        let warm = "-/2/901";
        let url = "http://localhost/episode";
        let mut submit = |op, key| session.request(
            json!({"op":op, "key":key, "url":url, "upgrade":true}), peer.clone()).unwrap();
        submit("open", playing);
        submit("warm", warm);
        submit("swap_url", warm);
        submit("swap_url", playing);
        let first = jobs.next().unwrap();
        let second = jobs.next().unwrap();
        assert_eq!(first.key, playing);
        assert_eq!(first.priority.run(crate::transport::priority), 2);
        assert_eq!(second.key, warm);
        assert_eq!(second.priority.run(crate::transport::priority), 0);
        session.ready(second.key, second.generation, Err(anyhow::anyhow!("preempted")));
        assert!(!session.entries.contains_key(warm));
        session.request(json!({"op":"open", "key":warm, "url":url}), peer).unwrap();
        let retry = jobs.next().unwrap();
        assert!(retry.generation > second.generation);
        assert_eq!(retry.priority.run(crate::transport::priority), 2);
    }

    #[test]
    fn rapid_reopens_cancel_in_flight_work_and_keep_only_the_final_far_target() {
        let (mut session, mut jobs) = embedded_session();
        let (writer, reader) = UnixStream::pair().unwrap();
        let peer = Arc::new(Mutex::new(writer));
        let mut reader = BufReader::new(reader);
        let key = "-/2/56789";
        let mut submit = |s: &mut Session, request: Value| {
            assert!(!s.request(request, peer.clone()).unwrap());
            assert_eq!(crate::ipc::read_json(&mut reader, &mut Vec::new()).unwrap(), Some(json!({"ok":true})));
        };
        let open = |start, owner| json!({"op":"open", "key": key, "url":"http://localhost/movie",
            "owner":owner, "start":start});
        submit(&mut session, open(2., "old"));
        let old = jobs.next().unwrap();
        for at in [5999., 7., 4500., 60., 3888., 8111.] {
            submit(&mut session, open(at, "new"));
        }
        assert!(old.cancel.cancelled());
        let last = jobs.next().unwrap();
        assert_eq!(last.generation, session.entries[key].prepared_at);
        let old_link = format!("{}:{key}", old.generation);
        let latest_link = format!("{}:{key}", last.generation);
        assert_eq!(session.live_subscription(&old_link), None);
        assert_eq!(session.live_subscription(&latest_link), Some(key));
        assert!(!last.cancel.cancelled());
        assert_eq!(session.start, 8111.);
        for at in [5., 4801., 990., 8000.] {
            submit(&mut session, json!({"op":"prefetch", "key":key, "url":"http://localhost/stale",
                "at":at, "bytes":9*cache::BLOCK}));
        }
        session.flush_prefetch();
        session.ready(key.into(), old.generation, Err(anyhow::anyhow!("superseded")));
        assert_eq!(session.pending_prefetch[key], (8000., 3 * cache::BLOCK));
        assert_eq!(session.entries[key].url, "http://localhost/movie");
        submit(&mut session, json!({"op":"mpv_state", "key":key, "owner":"old", "line":"position=2 frame=1"}));
        assert!(session.app_state.is_empty());
        submit(&mut session, json!({"op":"mpv_state", "key":key, "owner":"new", "line":"position=8111 frame=1"}));
        assert_eq!(session.app_state, "position=8111 frame=1");
        submit(&mut session, json!({"op":"stop"}));
        assert!(last.cancel.cancelled());
        assert!(session.pending_prefetch.is_empty());
        drop(session);
        assert!(jobs.next().is_none());
    }

    #[test]
    fn repeated_next_warms_never_accept_an_earlier_completion_for_the_same_key() {
        let (mut session, mut jobs) = embedded_session();
        let (out, _reader) = UnixStream::pair().unwrap();
        let peer = Arc::new(Mutex::new(out));
        let key = "-/1/900";
        let warm = json!({"op":"warm", "next":true, "url":"http://localhost/episode", "key":key});
        session.request(warm.clone(), peer.clone()).unwrap();
        let first = jobs.next().unwrap();
        session.request(json!({"op":"forget", "key":key}), peer.clone()).unwrap();
        session.request(warm, peer).unwrap();
        let second = jobs.next().unwrap();
        assert!(first.cancel.cancelled());
        assert!(second.generation > first.generation);
        assert!(Arc::ptr_eq(&second.cancel, &session.entries[key].cancel));
    }

    #[test]
    fn log_stats_leave_private_control_fields_out_of_diagnostics() {
        let (mut session, _jobs) = embedded_session();
        session.active = Some("private-title".into());
        session.app_state = "frame=1 seeking=0 position=5.75 buffering=NaN token=secret url=https://example.invalid".into();
        let snapshot = session.stats();
        assert_eq!(snapshot["app_state"], session.app_state);
        let logged = session.log_stats();
        assert_eq!(logged["app_state"], "frame=1 seeking=0 position=5.75");
        assert!(logged.get("key").is_none());
        let text = logged.to_string();
        for forbidden in ["private-title", "secret", "NaN", "https:", "example.invalid"] {
            assert!(!text.contains(forbidden));
        }
    }

    #[test]
    fn player_state_reads_whole_fields_once_and_rejects_nonfinite_values() {
        let state = PlayerState::parse("frame=1 seek=1 seeking=0 position=4321.25 paused=0 \
            buffering=1 buffer_ahead_s=NaN extra_fill=1 preview_progress=0 frame=0");
        assert_eq!(state.position, Some(4321.25));
        assert_eq!(state.frame, Some(1.));
        assert!(state.buffer_ahead_s.is_none());
        assert!(waits_for_bytes(state.frame, state.buffering, state.paused, state.seeking));
    }

    #[test]
    fn a_resume_waits_for_bytes_although_mpv_calls_it_seeking() {
        let (yes, no) = (Some(1.0), Some(0.0));
        // The state line mpv produces from loadfile until the first picture.
        assert!(waits_for_bytes(no, no, no, yes));
        assert!(waits_for_bytes(yes, yes, no, no));
        for (frame, buffering, paused, seeking) in [(yes, no, no, no), (yes, yes, no, yes),
            (yes, yes, yes, no), (no, yes, yes, yes), (None, yes, no, no), (yes, yes, None, no)] {
            assert!(!waits_for_bytes(frame, buffering, paused, seeking));
        }
    }

    #[test]
    fn release_does_not_evict_a_reopened_title_or_another_warm_title() {
        let (mut s, _hold) = embedded_session();
        let (out, _hold_output) = UnixStream::pair().unwrap();
        let peer = Arc::new(Mutex::new(out));
        for owner in ["old", "new"] {
            s.request(json!({"op":"open", "key":"-/1/901", "url":"http://localhost/synthetic",
                "owner":owner}), peer.clone()).unwrap();
        }
        s.install("-/2/902".into(), "http://localhost/next".into(), Default::default(),
            Priority::warm()).unwrap();
        for owner in ["", "old"] {
            s.request(json!({"op":"release_embedded", "owner":owner}), peer.clone()).unwrap();
            assert_eq!(s.active.as_deref(), Some("-/1/901"));
            assert_eq!(s.entries.len(), 2);
        }
        s.request(json!({"op":"release_embedded", "owner":"new"}), peer).unwrap();
        assert!(s.active.is_none() && s.embedded_owner.is_none() && s.state_at.is_none());
        assert_eq!(s.entries.len(), 1);
        assert!(s.entries.contains_key("-/2/902"));
    }
    #[test]
    fn replacing_an_unready_entry_cancels_its_queued_preparation() {
        let cancel = Arc::new(crate::transport::Cancellation::default());
        let entry = Entry { key: String::new(), priority: Priority::warm(), url: String::new(),
            cache: None, used: 0, prepared_at: 0, state: PreparationState::Preparing,
            watchers: Vec::new(), origin_scope: None, seek_serial: 0, cancel: cancel.clone(),
            retire: mpsc::sync_channel(1).0 };
        drop(entry);
        assert!(cancel.cancelled());
    }

    #[test]
    fn keys_follow_the_app_identity_including_placeholders() {
        assert!(valid_key(&format!("{}/3/1073741824", "a".repeat(40))));
        assert!(valid_key(&format!("{}/-/-", "a".repeat(40))));
        assert!(valid_key("-/-/-"));
        for invalid in ["", "../../secret", "stream/key/10", "http://origin/1"] {
            assert!(!valid_key(invalid));
        }
    }
    #[test]
    fn parent_watch_only_accepts_a_real_parent_pid() {
        assert_eq!(watched_parent(Some("1234")), Some(1234));
        assert_eq!(watched_parent(Some("1")), None);
        assert_eq!(watched_parent(Some("0")), None);
        assert_eq!(watched_parent(Some("pid")), None);
        assert_eq!(watched_parent(None), None);
    }
    #[cfg(target_os = "macos")]
    #[test]
    fn process_watch_blocks_until_exit_and_detects_an_already_reaped_parent() {
        use std::process::{Command, Stdio};
        let mut child = Command::new("/bin/cat").stdin(Stdio::piped())
            .stdout(Stdio::null()).spawn().unwrap();
        let pid = child.id() as i32;
        let (tx, rx) = mpsc::channel();
        let watch = std::thread::spawn(move || tx.send(wait_for_exit(pid)).unwrap());
        let early = rx.recv_timeout(Duration::from_millis(80));
        drop(child.stdin.take());
        assert!(child.wait().unwrap().success());
        assert!(matches!(early, Err(mpsc::RecvTimeoutError::Timeout)), "{early:?}");
        rx.recv_timeout(Duration::from_secs(2)).unwrap().unwrap();
        watch.join().unwrap();
        wait_for_exit(pid).unwrap();
    }
    #[test]
    fn a_shutdown_signal_becomes_the_graceful_parent_gone_message() {
        let mut fds = [0; 2];
        assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
        let (read, write) = (fds[0], fds[1]);
        let (sender, receiver) = mpsc::sync_channel(1);
        let reader = std::thread::spawn(move || shutdown_loop(read, sender));
        assert_eq!(unsafe { libc::write(write, b"x".as_ptr().cast(), 1) }, 1);
        assert!(matches!(receiver.recv_timeout(Duration::from_secs(2)), Ok(Message::ParentGone)));
        unsafe { libc::close(write) };
        reader.join().unwrap();
    }

    #[test]
    fn next_episode_warm_never_takes_a_title_or_the_last_spare_slots() {
        assert_eq!(next_warm_admit(false, true), Ok(()));
        // Playing title + quick-start source: a next warm would evict one.
        assert_eq!(next_warm_admit(true, true), Err("titles"));
        // Fewer than two of the four shared slots spare while playing.
        assert_eq!(next_warm_admit(false, false), Err("slots"));
        assert_eq!(next_warm_admit(true, false), Err("titles"));
    }

    #[test]
    fn newline_json_is_bounded_and_ordered() {
        let mut input = std::io::Cursor::new(b"{\"op\":\"stats\"}\n{\"op\":\"stop\"}\n");
        let mut scratch = Vec::new();
        assert_eq!(crate::ipc::read_json(&mut input, &mut scratch).unwrap().unwrap()["op"], "stats");
        assert_eq!(crate::ipc::read_json(&mut input, &mut scratch).unwrap().unwrap()["op"], "stop");
        assert!(crate::ipc::read_json(&mut std::io::Cursor::new(vec![b'x'; 65537]), &mut scratch).is_err());
    }
}
