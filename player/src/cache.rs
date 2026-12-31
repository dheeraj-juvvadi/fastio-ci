//! Tiered read-through cache for remote streams.
//!
//! mpv reads a localhost URL and this module owns the fetch. Bytes flow through
//! a hot RAM window and a write-once cold region on disk. On long remuxes,
//! upcoming scenes have priority over rewind history. The cold region is
//! filled linearly and never rewritten, so
//! the session's write volume equals the space it occupies: its size is bounded
//! by measured bitrate and free disk, which bounds wear at once.
//! When that budget is spent nothing further is written; history is dropped and
//! the origin refetches on demand. The cold file is unlinked the moment it is
//! created, so it is never visible and a crash leaves nothing behind.
//!
//! The origin side keeps one shared keep-alive `ureq` agent per link, so a fetch
//! reuses an established TCP+TLS connection instead of paying a handshake and a
//! process fork per request. HTTPS, redirects and the proxy list (`NVP_ORIGIN_PROXY`)
//! all come from the agent configuration.

use anyhow::{bail, Result};
use ureq::ResponseExt;
use std::collections::{HashMap, VecDeque};
use std::io::{BufRead, BufReader, Read, Write};
use std::process::Command;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use crate::index::{self, HeadPlan, SeekIndex};
use std::sync::{Arc, Mutex};

#[path = "buffer.rs"]
mod buffer;
#[path = "starvation.rs"]
mod starvation;
#[path = "scene_preview.rs"]
mod scene_preview;

/// Response headers must arrive promptly: a CDN that accepts a connection but
/// never answers is a stall, not a slow transfer.
const HEADER_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);

/// Minimum assumed throughput when sizing a body deadline: 100 KiB/s. The
/// timeout is a stall guard, not a throughput target, so it must cover the whole
/// body at a deliberately pessimistic rate instead of killing a healthy transfer.
const MIN_BODY_BPS: u64 = 100 * 1024;

/// Total body-receive budget for a response of `len` bytes: 20 s floor, then
/// one second per 100 KiB. A 16 MiB chunk gets ~164 s; the old fixed 20 s killed
/// any chunk under ~0.8 MB/s.
fn body_timeout(len: u64) -> std::time::Duration {
    std::time::Duration::from_secs(len.div_ceil(MIN_BODY_BPS).max(20))
}

/// `urgent` sentinel: no seek is waiting for a stream.
const NO_URGENT: u64 = u64::MAX;

/// A request whose range starts further than this from the playhead is a seek.
const SEEK_WINDOW: u64 = 8 << 20;

/// Give mpv's seek interrupt time to close the old loopback reader. This
/// bounds the lifetime of that socket only, below a 250 ms scrub interval.
const OBSOLETE_RECONNECT_GRACE: std::time::Duration = std::time::Duration::from_millis(200);
/// A serial-only event can trail its still-empty GET by less than one scrub interval.
const UNTARGETED_SEEK_MS: u64 = 200;

/// The reconnect guard allows for alignment reads on either side of the
/// destination. That tolerance is too wide to identify two nearby gestures.
#[derive(Clone, Copy)]
struct SeekTarget {
    window: (u64, u64),
    landing: (u64, u64),
}

impl SeekTarget {
    fn matches(self, start: u64) -> bool {
        (self.landing.0..=self.landing.1).contains(&start)
    }
}

/// The media GET and the player's seek event can arrive in either order.
/// Keep the original offset for snap coalescing even after pairing the event.
#[derive(Clone, Copy)]
struct SeekGet {
    start: u64,
    at_ms: u64,
    awaiting_commit: Option<u64>,
}

impl SeekGet {
    fn matches(self, now: u64, generation: u64, cursor: u64, target: Option<SeekTarget>) -> bool {
        if self.awaiting_commit != Some(generation) { return false; }
        let age = now.saturating_sub(self.at_ms);
        match target {
            Some(target) => age < SEEK_SETTLE_MS && target.matches(self.start),
            // A serial-only event gives us no position to compare. Admit
            // just the immediate race before the first byte moves the cursor.
            None => age < UNTARGETED_SEEK_MS && cursor == self.start,
        }
    }
}

/// Bridge the short interval between a committed player command and the
/// replacement media GET. FFmpeg may reconnect to its previous, withdrawn
/// offset on a brand new socket during that interval.
#[derive(Clone, Copy)]
struct CommittedSeek {
    at_ms: u64,
    generation: u64,
    previous: u64,
    target: Option<SeekTarget>,
}

impl CommittedSeek {
    fn obsolete(self, now: u64, generation: u64, withdrawn: u64, start: u64) -> bool {
        if self.generation == 0 || self.generation != generation
            || now.saturating_sub(self.at_ms) >= SEEK_SETTLE_MS
            || start.abs_diff(self.previous) > SEEK_WINDOW { return false; }
        match self.target.map(|t| t.window) {
            Some((low, high)) => !(low..=high).contains(&start),
            // Older clients sent only a serial. Limit the fallback to one
            // exact retry of a known cancelled-before-send request.
            None => self.generation == withdrawn && start == self.previous,
        }
    }
}

/// The generation a read carries when it does not own the playhead: a probe,
/// an index read, or one of several parallel ranges from another client
/// connection. It is distinct from the cache's background generation, so a
/// parallel foreground read stays on the normal path instead of
/// `read_passive`, however late it arrives.
const PARALLEL_GEN: u64 = u64::MAX - 1;
/// The largest closed Range still treated as one worker's read-ahead chunk.
const PARALLEL_RANGE_MAX: u64 = 16 << 20;

/// How much of a seek response the proxy answers in one go. Two MiB is what
/// the player actually needs to start decoding, and it is also the range the
/// real CDN serves without truncating. The next request resumes at the end.
const SEEK_BODY: u64 = 2 * BLOCK;
const CLIENT_READ_BYTES: usize = 256 * 1024;
const PREHEAT_BYTES: u64 = 6 * BLOCK;
const PREHEAT_TARGETS: usize = 3;
const PREHEAT_START_S: f64 = 15.0;
const PREHEAT_STOP_S: f64 = 10.0;
const PREDICTION_SPACING_MS: u64 = 10_000;

fn seek_slice_end(start: u64, total: u64) -> u64 {
    start.saturating_add(SEEK_BODY).min(total)
}

pub(crate) const PLACEHOLDER_SOURCE: &str = "source size is below 1% of the hint and under 64 MiB; likely placeholder/error video";

fn placeholder_size(real: u64, hinted: u64) -> bool {
    real > 0 && real < 64 * BLOCK && (real as u128) * 100 < hinted as u128
}

fn stream_request_priority(metadata: bool, seek_slice: bool, slice: bool, inherited: u8) -> u8 {
    if metadata { 2 } else if seek_slice && !slice { 0 } else { inherited }
}

#[derive(Clone, Copy)]
struct PrefetchJob {
    generation: u64,
    offset: u64,
    length: u64,
    predicted: bool,
}

/// The one speculative worker owns the front target until its HTTP
/// response is closed. Queued and active targets share the same limit.
struct Preheat {
    start: u64,
    end: u64,
    epoch: u64,
    generation: u64,
    file: FileGeneration,
    uri: ureq::http::Uri,
    cancel: Arc<crate::transport::Cancellation>,
}

/// MKV clusters, MP4 sync samples and independent fragments all use
/// absolute offsets in SeekIndex. Keep the preceding keyframe intact.
/// Estimate only the end inside its own cue interval, so a sparse map
/// cannot turn a short skip into an entire remote chapter.
fn preheat_span(index: &SeekIndex, at_s: f64, duration_s: f64) -> Option<(u64, u64)> {
    if !at_s.is_finite() || at_s < 0.0 || !duration_s.is_finite() || duration_s <= 0.0
        || index.is_empty() || index.len() != index.bytes.len()
        || index.duration_s.is_some_and(|end| at_s >= end) { return None; }
    let (time, start) = index.snap(at_s);
    if !time.is_finite() || time > at_s || start >= index.total { return None; }
    let until = at_s + duration_s;
    if !until.is_finite() || until <= at_s { return None; }
    let last = index.cluster_at(until);
    let from = index.bytes[last];
    let through = index.byte_after(until);
    let next = index.times.get(last + 1).copied().or(index.duration_s);
    let end = if let Some(to) = next.filter(|&to| to > until && to > index.times[last]) {
        let fraction = (until - index.times[last]) / (to - index.times[last]);
        from.saturating_add((through.saturating_sub(from) as f64 * fraction).ceil() as u64)
    } else { through };
    let end = end.min(index.total).min(start.saturating_add(PREHEAT_BYTES));
    (end > start).then_some((start, end))
}

#[derive(Default)]
struct Prediction {
    in_flight: bool,
    next_at_ms: u64,
    attempted: Vec<u64>,
    failed: bool,
}

impl Prediction {
    fn eligible(&self, now: u64, target: u64) -> bool {
        !self.in_flight && !self.failed && now >= self.next_at_ms
            && !self.attempted.contains(&target)
    }

    fn claim(&mut self, now: u64, target: u64, ready: bool, local: bool) -> bool {
        if !ready || local || !self.eligible(now, target) { return false; }
        self.in_flight = true;
        self.attempted.push(target);
        true
    }

    fn finish(&mut self, now: u64) {
        self.in_flight = false;
        self.next_at_ms = now.saturating_add(PREDICTION_SPACING_MS);
    }
}

fn prediction_permitted(frame_seen: bool, healthy: bool, settling: bool,
    throttled: bool, failing: bool) -> bool {
    frame_seen && healthy && !settling && !throttled && !failing
}

/// End-of-file demuxer probes usually fall in this window. The final movie
/// scenes also live here; an indexed media cluster identifies playback.
const TAIL_PROBE: u64 = 32 << 20;
/// Each Cache owns a generation namespace; scopes are never reused.
static NEXT_SCOPE: AtomicU64 = AtomicU64::new(1);

/// What a request does to the shared playhead, decided once from its headers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SeekAction {
    /// Close enough to the playhead to be ordinary playback.
    Near,
    /// A real seek: retire the old position and stream this one urgently.
    Seek,
    /// Index/Cues probe from the end of the file: leave the playhead alone.
    Tail,
}

fn seek_slice_for_request(action: SeekAction, frame_seen: bool, open_ended: bool,
    length: u64, bitrate_bps: u64) -> bool {
    // When the first slice contains less than one second of video, decoding
    // may already need its continuation. Use one foreground request for both.
    let usable_prefix = bitrate_bps <= SEEK_BODY * 8;
    action == SeekAction::Seek && frame_seen
        && if open_ended { usable_prefix } else { length <= SEEK_BODY }
}

/// Called only inside the footer window. A request for a known Matroska
/// cluster is affirmative evidence of media, even on startup/resume. Without
/// an index, a long EOF-reaching read after confirmed playback is the same
/// evidence used by the reader-handoff path. Short or bounded probes remain
/// passive, including an HTTP suffix range whose normalized end equals EOF.
fn tail_metadata(start: u64, total: u64, bounded: Option<u64>, first_frame: bool,
    index: Option<&SeekIndex>) -> bool {
    if bounded.is_some() { return true; }
    if let Some(index) = index.filter(|index| !index.is_empty()) {
        return index.bytes.binary_search(&start).is_err();
    }
    !first_frame || total.saturating_sub(start) <= PARALLEL_RANGE_MAX
}

/// The one seek decision, kept pure so the rules are unit-testable.
///
/// `is_newest` is true when this request owns the highest `req_gen`: only the
/// newest request may move the playhead. A parallel request from the player is
/// served normally but must not move it. The tail exception applies to every
/// request because metadata probes must stay harmless.
fn seek_decision(start: u64, playhead: u64, metadata: bool, is_newest: bool) -> SeekAction {
    if metadata { return SeekAction::Tail; }
    if !is_newest {
        // Z1: a player keeps several ranges in flight (the sim uses four).
        // Calling the older ones stale closed them with no body and made the
        // player retry, which read as proxy latency. They are parallel reads,
        // not seeks: `begin_request` skips the playhead move for them.
        return SeekAction::Near;
    }
    if start.abs_diff(playhead) > SEEK_WINDOW {
        SeekAction::Seek
    } else {
        SeekAction::Near
    }
}

use crate::engine::{free_mb, MIN_FREE_MB};

/// Send every origin request through a proxy when one is configured. The point
/// is not anonymity: it is that the route to a CDN is a property of the *host*,
/// and a host whose IP a CDN has decided to drop can still stream by letting a
/// machine that is allowed reach the origin. `socks5h://` keeps DNS on the far
/// side, which matters when the CDN is only reachable from there.
/// The proxy may be a list. One `ssh -D` tunnel multiplexes every SOCKS
/// connection into a single TCP connection, so N fetches through one tunnel are
/// still one TCP path, and one lost packet stalls all of them (RFC 4254:
/// channels are multiplexed into one transport). Several tunnels on different
/// ports give N independent TCP paths, and a worker pinned to one of them is a
/// separate congestion domain. Measured on a Mac->VM link: 4 fetches through
/// one tunnel 1.88 MB/s, spread over 4 tunnels 6.33 MB/s.
fn proxy_list() -> &'static Vec<String> {
    static LIST: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();
    LIST.get_or_init(|| {
        std::env::var("NVP_ORIGIN_PROXY")
            .unwrap_or_default()
            .split(',')
            .map(|p| p.trim().to_string())
            .filter(|p| !p.is_empty())
            .collect()
    })
}

/// Build the single shared keep-alive agent for one link. A pooled connection is
/// what removes the per-fetch TCP+TLS handshake and the curl fork; the idle
/// limits keep enough sockets warm for the worker pool to reuse them.
fn build_agent(proxy: Option<&str>) -> ureq::Agent {
    build_agent_with_pool(proxy, false)
}

fn build_agent_with_pool(proxy: Option<&str>, seek_pool: bool) -> ureq::Agent {
    build_agent_with_budget(proxy, seek_pool, crate::transport::budget().clone())
}

fn build_agent_with_budget(proxy: Option<&str>, seek_pool: bool,
    budget: Arc<crate::transport::Budget>) -> ureq::Agent {
    use ureq::unversioned::transport::{ConnectProxyConnector, Connector, RustlsConnector};
    let mut cfg = ureq::Agent::config_builder()
        // Connect (including the TLS handshake) is bounded, and response headers
        // must arrive within 10 s. The body deadline is *per request*: ureq's
        // recv-body timeout is the total body budget, so a fixed agent value
        // would kill any large range on a slow link. `body_timeout(len)` sizes it
        // from the requested length at a pessimistic 100 KiB/s.
        .timeout_connect(Some(std::time::Duration::from_secs(5)))
        .timeout_recv_response(Some(HEADER_TIMEOUT))
        .timeout_recv_body(None)
        .timeout_global(None)
        // Two bounded playback ranges can finish together. Keep both
        // checked-in sockets eligible for their next GET. The transport
        // still owns and enforces the process-wide live socket budget.
        .max_idle_connections(2 * usize::from(seek_pool))
        .max_idle_connections_per_host(2 * usize::from(seek_pool))
        .max_idle_age(std::time::Duration::from_secs(if seek_pool { 60 } else { 15 }))
        // A3: keep the redirect chain so the resolved CDN host can become the
        // pinned URL for every later range instead of re-walking the 302.
        .save_redirect_history(true)
        // Statuses are classified by us, so a 429 can be told from a 403.
        .http_status_as_error(false);
    if let Some(p) = proxy {
        // ureq spells remote-resolving SOCKS5 without the trailing `h`;
        // resolve_target defaults to false for SOCKS5, so the proxy still does
        // the DNS lookup that `socks5h://` asked for.
        let norm = match p.strip_prefix("socks5h://") {
            Some(rest) => format!("socks5://{rest}"),
            None => p.to_string(),
        };
        if let Ok(px) = ureq::Proxy::new(&norm) {
            cfg = cfg.proxy(Some(px));
        }
    }
    ureq::Agent::with_parts(
        cfg.build(),
        ConnectProxyConnector::default()
            .chain(crate::transport::SocketConnector { budget })
            .chain(RustlsConnector::default())
            .chain(crate::transport::RequestConnector),
        ureq::unversioned::resolver::DefaultResolver::default(),
    )
}

/// The agents, one per link, built once. Workers pinned to different links use
/// different agents so each keeps its own connection pool.
fn agents() -> &'static Vec<ureq::Agent> {
    static AGENTS: std::sync::OnceLock<Vec<ureq::Agent>> = std::sync::OnceLock::new();
    AGENTS.get_or_init(|| {
        let list = proxy_list();
        if list.is_empty() {
            vec![build_agent(None)]
        } else {
            list.iter().map(|p| build_agent(Some(p))).collect()
        }
    })
}

fn agent_for(idx: usize) -> &'static ureq::Agent {
    let a = agents();
    &a[idx % a.len()]
}
/// A non-2xx HTTP status from the origin, carried as an error so a worker can
/// tell a dead/expired link (which must rotate and refresh at once) from
/// congestion (which must back off instead).
#[derive(Debug)]
struct HttpStatus(u16);

/// The origin refused the request because it is being asked too often (429 or
/// 5xx). The link itself is fine: the answer is to slow down and back away, not
/// to re-mint it. Debrid CDNs rate-limit per IP, so a burst of "dead link"
/// refreshes is exactly the wrong reaction to this.
#[derive(Debug)]
struct Throttled;

/// Map a non-2xx origin status to the error a worker reacts to: a 429/408/5xx is
/// the provider asking us to slow down, anything else is a dead/expired link.
fn classify(code: u16) -> anyhow::Error {
    if code == 429 || code == 408 || code >= 500 {
        anyhow::Error::new(Throttled)
    } else {
        anyhow::Error::new(HttpStatus(code))
    }
}

fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

impl std::fmt::Display for HttpStatus {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "origin HTTP {}", self.0)
    }
}

impl std::error::Error for HttpStatus {}

impl std::fmt::Display for Throttled {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "origin throttled this IP")
    }
}

impl std::error::Error for Throttled {}

/// Physical memory in MB. The RAM window is sized from the machine rather than
/// from a number that happens to suit a laptop: an 8 GB box should not open a
/// 1 GB tier because the default said so.
fn ram_mb() -> Option<u64> {
    static PHYSICAL_MB: std::sync::OnceLock<Option<u64>> = std::sync::OnceLock::new();
    *PHYSICAL_MB.get_or_init(physical_ram_mb)
}

fn physical_ram_mb() -> Option<u64> {
    if cfg!(target_os = "macos") {
        let o = Command::new("sysctl").args(["-n", "hw.memsize"]).output().ok()?;
        let b: u64 = String::from_utf8_lossy(&o.stdout).trim().parse().ok()?;
        Some(b / (1024 * 1024))
    } else {
        let t = std::fs::read_to_string("/proc/meminfo").ok()?;
        let line = t.lines().find(|l| l.starts_with("MemTotal:"))?;
        let kb: u64 = line.split_whitespace().nth(1)?.parse().ok()?;
        Some(kb / 1024)
    }
}

/// Cache granularity. One MiB keeps the map small for an eight-hour file
/// (a few thousand entries) while staying large enough that scheduling a block
/// costs nothing next to fetching it.
pub const BLOCK: u64 = 1 << 20;

/// Passive (superseded/scrub-back) reads coalesce into one bounded origin
/// request. With pooling disabled every request is a new connection, and the
/// per-host budget is six connections a minute; 2 MiB pieces capped passive
/// service at about 12 MiB/min and produced a fresh stall.
const PASSIVE_CHUNK: u64 = 16 * BLOCK;

fn passive_request_len(left: u64) -> usize {
    left.min(PASSIVE_CHUNK) as usize
}
/// X1: blocks behind the playhead kept for rewind before eviction starts at
/// the oldest one. Seven minutes of video at 1 MiB per 0.5 s is 840 blocks; the
/// tier keeps whatever fits, but the policy never evicts a recent rewind block
/// while a far-ahead one is resident.
#[cfg(test)]
const BACK_BLOCKS: u64 = 840;
/// Z2: the origin must never see more than this many sockets from one file,
/// counting draining and superseded ones until their body is dropped.
const CONN_CAP: usize = 3;
/// How long a stream behind the playhead may go unread before it is closed.
/// Long enough to cover mpv's pauses between header reads on a resume.
const STALE_STREAM_MS: u64 = 3_000;
/// The file head remains a candidate for disk even after a far seek.
const DISK_HEAD_BYTES: u64 = 16 * BLOCK;
/// Conservative fallback for unmeasured supply and seek reuse. Verified
/// steady playback uses a separate storage-limited forward window.
const DEMAND_AHEAD_MAX: u64 = 256 * BLOCK;
const ASSIST_AHEAD_S: u64 = 24;
const ASSIST_RESERVE_S: f64 = 20.0;
const THIRD_LANE_BPS: u64 = 64_000_000;
/// A warm from the start needs no index. A resume waits for the exact cluster.
const WARM_START_WAIT: std::time::Duration = std::time::Duration::from_secs(5);
const WARM_INDEX_WAIT: std::time::Duration = std::time::Duration::from_secs(20);
/// Keep speculative work out of a scrub. A confirmed underrun or falling
/// reserve can override this after a second of actual payload.
const SEEK_SETTLE_MS: u64 = 3_000;
const URGENT_SAMPLE_MS: u64 = 1_000;
const OPENING_SAMPLE_MS: u64 = 2_000;

/// What the origin says about the stream before we proxy it: total length and
/// MIME type. The CDN answers a one-byte range with
/// `Content-Range: bytes 0-0/<total>`, which is the only reliable length here —
/// a bare `Content-Length` on a 200 would mean range requests are ignored
/// entirely, in which case seeking is impossible and we must not proxy.
#[derive(serde::Serialize, serde::Deserialize)]
pub struct Origin {
    pub len: u64,
    pub ctype: String,
    /// This title's link once served a file of another size (an addon that
    /// re-resolves to a different file). Its size must come from the origin
    /// and its saved head must not be served: that head belonged to the other
    /// file and mpv "could not decode this stream".
    #[serde(default)]
    pub unstable: bool,
    /// `len` came from the origin (a probe or a Content-Range), not a hint.
    #[serde(default)]
    pub measured: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    negative: Option<NegativeMeasurement>,
}

/// Negative size evidence is about one exact input URL and viewing scope.
#[derive(Clone, Default)]
pub(crate) struct PlaceholderCheck {
    pub force: bool,
    pub tag: Option<String>,
}

#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
struct NegativeMeasurement {
    tag: String,
    expires: u64,
}

impl NegativeMeasurement {
    fn new(tag: String) -> Self { Self { tag, expires: now_secs().saturating_add(300) } }
}

/// A ranged GET with the per-request deadline applied. ureq's body timeout is a
/// *total* budget, so it belongs here where the range length is known.
fn ranged_request(
    url: &str,
    off: u64,
    len: u64,
) -> ureq::RequestBuilder<ureq::typestate::WithoutBody> {
    ranged_request_with_agent(agent_for(0), url, off, len)
}

fn ranged_request_with_agent(agent: &ureq::Agent, url: &str, off: u64, len: u64)
    -> ureq::RequestBuilder<ureq::typestate::WithoutBody> {
    agent
        .get(url)
        .header("Accept-Encoding", "identity")
        .header("Range", &format!("bytes={}-{}", off, off + len - 1))
        .config()
        .timeout_recv_response(Some(HEADER_TIMEOUT))
        .timeout_recv_body(Some(body_timeout(len)))
        .build()
}

/// One bounded origin read for an already-superseded request.
/// It deliberately has no region and never touches the playhead or the stream
/// set: it only fills the caller's slice.
enum RangePiece {
    Served(usize),
    /// Non-206 status and whether it was classified as a host throttle.
    Status(u16, bool),
}

/// The origin answered a ranged GET with bytes from somewhere else. This is a
/// cache-corrupting condition, not a transient failure: retrying the same
/// request would only fetch the wrong bytes again.
#[derive(Debug)]
struct RangeMismatch {
    requested: u64,
    status: u16,
    start: Option<u64>,
}

impl std::fmt::Display for RangeMismatch {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self.start {
            Some(start) => write!(f, "origin range starts at {start}, requested {}",
                self.requested),
            None => write!(f, "origin answered {} for range at {}", self.status, self.requested),
        }
    }
}

impl std::error::Error for RangeMismatch {}

/// The total after the slash in `Content-Range: bytes 1-2/789` or `bytes */789`.
fn range_total(response: &ureq::http::Response<ureq::Body>) -> Option<u64> {
    response.headers().get("content-range")?.to_str().ok()?
        .rsplit('/').next()?.trim().parse::<u64>().ok()
}

/// Parse the first byte of `Content-Range: bytes 123-456/789`.
fn content_range_start(value: &str) -> Option<u64> {
    let (unit, span) = value.trim().split_once(' ')?;
    if !unit.eq_ignore_ascii_case("bytes") { return None; }
    span.trim_start().split_once('-')?.0.trim().parse().ok()
}

/// A 206 must start at the requested offset. A 200 is the whole file, so it is
/// only usable at offset zero; elsewhere its bytes belong to a different part
/// of the file and must never enter the cache at this position.
fn check_range(response: &ureq::http::Response<ureq::Body>, off: u64) -> Result<(), RangeMismatch> {
    let status = response.status().as_u16();
    if status == 206 {
        let start = response.headers().get("content-range")
            .and_then(|value| value.to_str().ok())
            .and_then(content_range_start);
        return match start {
            Some(start) if start == off => Ok(()),
            _ => Err(RangeMismatch { requested: off, status, start }),
        };
    }
    if status == 200 && off == 0 { return Ok(()); }
    Err(RangeMismatch { requested: off, status, start: None })
}

/// Some providers impose their own end on the first open-ended GET.
/// Only an exact, explicitly shorter 206 can complete that first piece.
/// A broken body still uses the normal short-read retry and failure path.
fn capped_opening_end(range: &str, declared: Option<u64>, total: u64) -> Option<u64> {
    let end = declared?;
    (end < total && exact_assist_range(range, 0, end, total, declared)).then_some(end)
}

fn client_gone(stream: &std::net::TcpStream) -> bool {
    let Ok(probe) = stream.try_clone() else { return false; };
    if probe.set_nonblocking(true).is_err() { return false; }
    let mut byte = [0u8; 1];
    let gone = match probe.peek(&mut byte) {
        Ok(0) => true,
        Ok(_) => false,
        Err(error) => !matches!(error.kind(), std::io::ErrorKind::WouldBlock),
    };
    let _ = probe.set_nonblocking(false);
    gone
}

struct ClientWatch {
    cancel: Arc<crate::transport::Cancellation>,
    handle: Option<std::thread::JoinHandle<()>>,
}

impl Drop for ClientWatch {
    fn drop(&mut self) {
        self.cancel.cancel();
        if let Some(handle) = self.handle.take() {
            handle.thread().unpark();
            let _ = handle.join();
        }
    }
}

fn origin_range_into_with_agent(agent: &ureq::Agent, url: &str, off: u64, output: &mut [u8],
    stopped: impl Fn() -> bool, validate_total: impl Fn(u64) -> Result<()>,
    parent: Arc<crate::transport::Cancellation>,
    client: Option<&std::net::TcpStream>, mut route: Option<&mut OriginRoute<'_>>) -> Result<RangePiece> {
    if output.is_empty() { return Ok(RangePiece::Served(0)); }
    if stopped() { bail!("cache stopped"); }
    let len = output.len() as u64;
    let attempt = Arc::new(crate::transport::Cancellation::default());
    let _bridge = CancelBridge::spawn(parent, attempt.clone());
    let watch = ClientWatch {
        cancel: attempt.clone(),
        handle: client.and_then(|client| client.try_clone().ok()).map(|client| {
            let cancel = attempt.clone();
            std::thread::spawn(move || loop {
                if cancel.cancelled() { return; }
                if client_gone(&client) { cancel.cancel(); return; }
                std::thread::park_timeout(std::time::Duration::from_millis(100));
            })
        }),
    };
    let requested_at = std::time::Instant::now();
    let send = |url: &str, discover| {
        let request = ranged_request_with_agent(agent, url, off, len);
        let request = if discover { request.config().max_redirects(0).build() } else { request };
        crate::transport::owned(attempt.clone(),
            || crate::metrics::request_since(request, off, len, requested_at))
    };
    let response = match route.as_deref_mut() {
        Some(route) => route.request(send),
        None => send(url, false),
    };
    let mut response = response.map_err(|_| anyhow::anyhow!("origin read at {off} failed"))?;
    if stopped() || route.as_ref().is_some_and(|lease| !lease.current()) { bail!("cache read superseded"); }
    let status = response.status().as_u16();
    if matches!(status, 200 | 206 | 416) {
        if let Some(real) = range_total(&response) { validate_total(real)?; }
    }
    if status != 206 && status != 200 {
        let retry_header = response.headers().contains_key("retry-after");
        let throttled = throttle_status(status, retry_header);
        if !throttled {
            if let Some(lease) = &mut route { lease.failed("origin did not return media"); }
        }
        return Ok(RangePiece::Status(status, throttled));
    }
    if let Err(mismatch) = check_range(&response, off) {
        if let Some(lease) = &mut route { lease.failed("origin returned wrong byte range"); }
        return Err(anyhow::Error::new(mismatch).context(format!("origin read at {off}")));
    }
    if route.as_mut().is_some_and(|lease| !lease.ready(&response)) { bail!("cache read superseded"); }
    let declared = response.body().content_length();
    let mut body = response.reader();
    let mut got = 0usize;
    while got < output.len() {
        if stopped() { bail!("cache stopped"); }
        let n = crate::transport::owned(attempt.clone(), || body.read(&mut output[got..]))?;
        if n == 0 { break; }
        got += n;
    }
    if got < output.len() { bail!("short origin body at {off}: {got}/{}", output.len()); }
    let drained = crate::transport::owned(attempt.clone(), || body.read(&mut [0u8; 1]));
    if !matches!(drained, Ok(0)) {
        attempt.cancel();
        match drained {
            Ok(_) => bail!("oversized origin body at {off}"),
            Err(error) if declared != Some(len) => return Err(error.into()),
            Err(_) => {}
        }
    }
    drop(body);
    drop(watch);
    Ok(RangePiece::Served(got))
}

fn parse_origin(res: &ureq::http::Response<ureq::Body>) -> Result<Origin> {
    let mut ctype = "application/octet-stream".to_string();
    let mut total = None;
    for (name, value) in res.headers() {
        let name = name.as_str().to_ascii_lowercase();
        let value = value.to_str().unwrap_or("");
        match name.as_str() {
            "content-range" => {
                if let Some(t) = value.rsplit('/').next() {
                    if let Ok(n) = t.trim().parse::<u64>() {
                        total = Some(n);
                    }
                }
            }
            "content-type" => ctype = value.trim().to_string(),
            _ => {}
        }
    }
    match total {
        Some(len) => Ok(Origin { len, ctype, unstable: false, measured: true, negative: None }),
        None => bail!("origin does not answer range requests; playing direct"),
    }
}

fn throttle_status(status: u16, retry_header: bool) -> bool {
    status == 429 || (status == 503 && retry_header)
}

// The request-local seek fence is gone by the time request_since returns.
// Admission carries its decision out as Interrupted("cancelled-before-send").
// A wrapped cancellation must not be retried as a broken keep-alive either.
fn withdrawn_io(error: &std::io::Error) -> bool {
    error.kind() == std::io::ErrorKind::Interrupted || error.get_ref().is_some_and(|cause| {
        let reason = cause.to_string();
        reason.contains("cancelled-before-send") || reason.contains("cancelled_before_send")
            || reason.contains("superseded")
    })
}

fn withdrawn_origin(error: &ureq::Error) -> bool {
    matches!(error, ureq::Error::Io(e) if withdrawn_io(e))
}

// Retry a transient response at the first missing byte. The original
// request and both retries share the same three-attempt refetch guard.
fn transient_retry_ms(status: u16, retries: u32) -> Option<u64> {
    if !matches!(status, 500 | 502 | 503 | 504) { return None; }
    [150, 400].get(retries as usize).copied()
}

pub fn origin_info(url: &str) -> Result<Origin> {
    loop {
        let res = crate::metrics::request(ranged_request(url, 0, 1), 0, 1)
            .map_err(|_| anyhow::anyhow!("origin metadata request failed"))?;
        let code = res.status().as_u16();
        if code != 206 && throttle_status(code, res.headers().contains_key("retry-after")) {
            continue;
        }
        if !(200..300).contains(&code) {
            return Err(classify(code).context("origin metadata"));
        }
        if let Err(mismatch) = check_range(&res, 0) {
            return Err(anyhow::Error::new(mismatch).context("origin metadata"));
        }
        let info = parse_origin(&res)?;
        crate::origin::policy().total(crate::origin::file_key(url), Some(info.len));
        return Ok(info);
    }
}

/// Open the single ranged GET that serves both the origin header and the index
/// read. The response is returned unread so the caller can consume it on the
/// index thread while playback starts; its bytes are installed in the hot tier.
fn origin_open_with_agent(agent: &ureq::Agent, url: &str, head_len: u64)
    -> Result<(Origin, crate::metrics::Response, Option<String>)> {
    // A zero length would format as `bytes=0-18446744073709551615`, i.e. the
    // whole file: one hidden full-rate connection. The open probe is exactly
    // one byte, and the response is dropped at once.
    loop {
        let res = crate::metrics::request(ranged_request_with_agent(agent, url, 0, head_len.max(1)), 0, head_len.max(1))
            .map_err(|_| anyhow::anyhow!("origin metadata request failed"))?;
        let code = res.status().as_u16();
        if code != 206 && throttle_status(code, res.headers().contains_key("retry-after")) {
            continue;
        }
        if !(200..300).contains(&code) {
            return Err(classify(code).context("origin metadata"));
        }
        if let Err(mismatch) = check_range(&res, 0) {
            return Err(anyhow::Error::new(mismatch).context("origin metadata"));
        }
        let info = parse_origin(&res)?;
        crate::origin::policy().total(crate::origin::file_key(url), Some(info.len));
        let final_url = res
            .get_redirect_history()
            .and_then(|h| h.last())
            .map(|u| u.to_string())
            .filter(|u| u != url);
        return Ok((info, res, final_url));
    }
}


/// Fetch `len` bytes at `off` into memory. A non-2xx becomes the same classified
/// error a worker sees, so an expired token is a real error rather than a
/// zero-filled buffer that looks like corrupt video.
/// Set by the first client read that has to wait for the opening head/tail
/// sockets. Those two requests exist to warm the index, not to hold a seek
/// behind one 2 MiB body; when a player is already asking for bytes they stop
/// at the next chunk and give their slots back.
static OPEN_STOPPED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

fn open_stopped() -> bool {
    OPEN_STOPPED.load(Ordering::Relaxed)
}

pub fn fetch(url: &str, off: u64, len: u64) -> Result<Vec<u8>> {
    let mut bytes = Vec::with_capacity(len.min(8 * BLOCK) as usize);
    let identity = crate::origin::file_key(url);
    let total = crate::origin::policy().total(identity, None);
    let len = total.map(|total| len.min(total.saturating_sub(off))).unwrap_or(len);
    while (bytes.len() as u64) < len && !open_stopped() {
        let position = off + bytes.len() as u64;
        if crate::origin::policy().total(identity, None).is_some_and(|total| position >= total) { break; }
        let requested = len - bytes.len() as u64;
        let body = fetch_range(url, position, requested)?;
        if body.is_empty() { break; }
        bytes.extend_from_slice(&body);
    }
    Ok(bytes)
}

fn fetch_range(url: &str, off: u64, len: u64) -> Result<Vec<u8>> {
    if len == 0 || crate::origin::policy().total(crate::origin::file_key(url), None)
        .is_some_and(|total| off >= total) { return Ok(Vec::new()); }
    loop {
        let mut res = crate::metrics::request(ranged_request(url, off, len), off, len)
            .map_err(|_| anyhow::anyhow!("origin fetch {off}+{len} failed"))?;
        let code = res.status().as_u16();
        if code != 206 && throttle_status(code, res.headers().contains_key("retry-after")) {
            continue;
        }
        if let Ok(info) = parse_origin(&res) {
            crate::origin::policy().total(crate::origin::file_key(url), Some(info.len));
            if off >= info.len { return Ok(Vec::new()); }
        }
        if code == 416 { return Ok(Vec::new()); }
        if !(200..300).contains(&code) {
            return Err(classify(code)
                .context(format!("origin fetch {off}+{len}")));
        }
        if let Err(mismatch) = check_range(&res, off) {
            return Err(anyhow::Error::new(mismatch).context(format!("origin fetch {off}+{len}")));
        }
        let mut buf = Vec::with_capacity(len as usize);
        let mut body = res.reader();
        let mut tmp = [0u8; 64 * 1024];
        // A 206 body is not trusted to respect the requested length: a server
        // that answers 200 (or ignores the end of the range) would otherwise
        // read the whole file into RAM before the caller sees it.
        while (buf.len() as u64) < len {
            if open_stopped() {
                break;
            }
            let remaining = (len - buf.len() as u64).min(tmp.len() as u64) as usize;
            match body.read(&mut tmp[..remaining]) {
                Ok(0) => break,
                Ok(n) => buf.extend_from_slice(&tmp[..n]),
                Err(e) => return Err(anyhow::anyhow!("origin fetch {off}+{len} body ({e})")),
            }
        }
        if buf.is_empty() {
            bail!("origin fetch {off}+{len} returned nothing");
        }
        return Ok(buf);
    }
}

/// X4: the head window and its Cues span survive the process. Replaying a
/// title (or opening it again from Continue Watching) costs zero origin bytes
/// for the index. One key per stream URL, 4 MiB per title, 256 MiB total.
const HEAD_CACHE_TOTAL: u64 = 256 << 20;

fn head_cache_key(url: &str, part: &str) -> String {
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    url.hash(&mut h);
    format!("{:016x}.{part}", h.finish())
}

fn head_cache_dir(dir: &str) -> std::path::PathBuf {
    std::path::Path::new(dir).join("head")
}

/// Read a cached head window. Only a full-length hit counts: a truncated file
/// (a crash mid-write) would parse as a broken index.
fn head_cache_load(dir: &str, url: &str, part: &str, total: u64, head_len: u64) -> Option<Vec<u8>> {
    let want = head_len.min(total) as usize;
    let data = std::fs::read(head_cache_dir(dir).join(head_cache_key(url, part))).ok()?;
    (data.len() >= want && want > 0 && data.len() <= (32 << 20)).then_some(data)
}

/// Read a cached Cues span. The entry is only usable when it is exactly the
/// span that was asked for and that span still lies inside the file: an
/// oversized or truncated blob would otherwise be copied into blocks outside
/// the index, or underflow the tail of the file.
fn head_cache_load_cues(dir: &str, url: &str, part: &str, off: u64, len: u64,
    total: u64) -> Option<Vec<u8>> {
    if len == 0 || len > 32 * BLOCK { return None; }
    if off.checked_add(len)? > total { return None; }
    let path = head_cache_dir(dir).join(head_cache_key(url, part));
    let have = std::fs::metadata(&path).ok()?.len();
    if have != len {
        eprintln!("nvp: cues-cache-corrupt part={part} have={have} want={len}");
        let _ = std::fs::remove_file(&path);
        return None;
    }
    let bytes = std::fs::read(&path).ok()?;
    (bytes.len() as u64 == len).then_some(bytes)
}

/// Write a head window and evict the least recently used titles until the
/// cache is back under its 256 MiB budget.
fn head_cache_save(dir: &str, url: &str, part: &str, data: &[u8]) {
    head_cache_write(dir, url, part, data.len(), std::iter::once(data));
}

fn head_cache_write<'a>(dir: &str, url: &str, part: &str, length: usize,
    pieces: impl Iterator<Item = &'a [u8]>) {
    if length == 0 || length > (32 << 20) {
        return;
    }
    let d = head_cache_dir(dir);
    if std::fs::create_dir_all(&d).is_err() {
        return;
    }
    let path = d.join(head_cache_key(url, part));
    static NEXT_WRITE: AtomicU64 = AtomicU64::new(0);
    let tmp = d.join(format!("{}.{}.{}.tmp", head_cache_key(url, part), std::process::id(),
        NEXT_WRITE.fetch_add(1, Ordering::Relaxed)));
    let result = std::fs::File::create(&tmp).and_then(|mut file| {
        for piece in pieces { file.write_all(piece)?; }
        std::fs::rename(&tmp, &path)
    });
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
        return;
    }
    let mut files: Vec<(std::time::SystemTime, u64, std::path::PathBuf)> =
        std::fs::read_dir(&d)
            .map(|rd| {
                rd.flatten()
                    .filter_map(|e| {
                        let m = e.metadata().ok()?;
                        if !m.is_file() {
                            return None;
                        }
                        Some((m.modified().ok()?, m.len(), e.path()))
                    })
                    .collect()
            })
            .unwrap_or_default();
    let mut total: u64 = files.iter().map(|(_, n, _)| *n).sum();
    files.sort_by_key(|(t, _, _)| *t);
    for (_, n, p) in files {
        if total <= HEAD_CACHE_TOTAL {
            break;
        }
        if p != path && std::fs::remove_file(&p).is_ok() {
            total = total.saturating_sub(n);
        }
    }
}

/// Read the container's index and publish it, so window sizing can follow the
/// clusters that actually lie ahead instead of an average bitrate. Runs on its
/// own thread at startup: playback must not wait on an index, and a file whose
/// index cannot be parsed simply keeps the rate-based estimate.
fn opening_read(s: &Shared, region: Option<&crate::streaming::Region>, off: u64,
    output: &mut [u8]) -> Option<usize> {
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(20);
    loop {
        // Past the origin's own end there is nothing to wait for.
        if s.inner.stop.load(Ordering::Acquire) || off >= s.real_end() { return None; }
        if let Some(amount) = s.read_metadata_span(off, output) { return Some(amount); }
        if let Some(region) = region {
            let amount = region.read(off, output);
            if amount > 0 { return Some(amount); }
            // A growing playback head may have handed its remainder to
            // a helper before the index parser reached the split.
            if !region.metadata && off >= region.partition_end.load(Ordering::Acquire) {
                if let Some(n) = s.read_passive_span(off, output) { return Some(n); }
                if let Some(n) = s.streams.regions.lock().expect("origin streams").iter()
                    .filter(|r| !r.metadata).map(|r| r.read(off, output)).find(|&n| n > 0) {
                    return Some(n);
                }
            }
        }
        if let Some(amount) = s.cold.read_span(off, output) { return Some(amount); }
        let block = off / BLOCK;
        if let Some(bytes) = s.hot.lock().expect("hot").get(block) {
            let within = (off % BLOCK) as usize;
            let amount = output.len().min(bytes.len().saturating_sub(within));
            if amount > 0 {
                output[..amount].copy_from_slice(&bytes[within..within + amount]);
                return Some(amount);
            }
        }
        if region.is_none_or(|region| region.error().is_some() || region.cancel.cancelled()
            && (region.metadata || off < region.partition_end.load(Ordering::Acquire)))
            || std::time::Instant::now() >= deadline { return None; }
        if !s.wait(std::time::Duration::from_millis(50)) { return None; }
    }
}

/// Cache part for an index span. The directory is already keyed by the file's
/// identity, so the listing's total must not take part: it can be corrected
/// between two opens of the same file.
fn metadata_span_part(start: u64, end: u64) -> String { format!("span-{start}-{end}") }

/// mpv reads from the Cues element through EOF on Matroska files. Include a
/// small trailing Tags/SeekHead in that same HTTP response. A separate request
/// for a few KiB otherwise uses a burst slot just before a cold resume.
fn cues_request_end(off: u64, len: u64, total: u64) -> Option<u64> {
    let end = off.checked_add(len)?;
    if len == 0 || end > total { return None; }
    Some(if total - end <= 64 * 1024 && total - off <= 32 * BLOCK { total } else { end })
}

fn opening_span(s: &Arc<Shared>, off: u64, len: u64,
    existing: Option<Arc<crate::streaming::Region>>) -> Option<Vec<u8>> {
    if len > 32 * BLOCK {
        eprintln!("nvp: cues-too-large len={len}");
        return None;
    }
    let request_end = cues_request_end(off, len, s.real_end())?;
    if let Some(bytes) = s.read_cached_span(off, len) { return Some(bytes); }
    let region = existing.or_else(|| s.streams.regions.lock().expect("origin streams")
        .iter().find(|region| region.pending(off)).cloned())
        .or_else(|| s.start_stream(off, request_end, true, true, std::time::Instant::now(), s.req_gen.load(Ordering::Relaxed)).ok())?;
    let mut bytes = vec![0; len as usize];
    let mut have = 0;
    while have < bytes.len() {
        let end = (have + 65536).min(bytes.len());
        have += opening_read(s, Some(&region), off + have as u64, &mut bytes[have..end])?;
    }
    Some(bytes)
}

fn load_index(s: &Arc<Shared>, region: Option<Arc<crate::streaming::Region>>, head_len: u64) {
    let total = s.inner.total;
    if total == 0 {
        return;
    }
    let head_len = head_len.min(total).min(8 * BLOCK);
    let mut head = Vec::with_capacity(head_len as usize);
    while (head.len() as u64) < head_len {
        let mut chunk = [0; 65536];
        let want = chunk.len().min((head_len - head.len() as u64) as usize);
        let Some(amount) = opening_read(s, region.as_deref(), head.len() as u64,
            &mut chunk[..want]) else { return; };
        head.extend_from_slice(&chunk[..amount]);
        if !matches!(index::parse_head(&head, total), HeadPlan::None) { break; }
    }
    s.declared_end.store(index::declared_end(&head).unwrap_or(0), Ordering::Release);
    // The head response carried the origin's own length. A listing that claims
    // more would send the index read into bytes that do not exist.
    let total = s.real_end();
    // One parse for both the Cues launch and the later index build.
    let plan = index::parse_head(&head, total);
    let mut cached_cues = None;
    let mut pending = None;
    if let HeadPlan::NeedCues { off, len, scale_ns, seg_start } = &plan {
        let (off, len, scale_ns, seg_start) = (*off, *len, *scale_ns, *seg_start);
        let part = format!("cues-{off}-{len}");
        match head_cache_load_cues(&s.inner.dir, &s.inner.identity, &part, off, len, total) {
            Some(bytes) => {
                // mpv reads on past Cues to the end of the file. The first open
                // saved that span too; without it a resume pays a second
                // request for the last few KiB.
                if let Some(end) = cues_request_end(off, len, total).filter(|end| *end > off + len) {
                    if let Some(span) = head_cache_load_cues(&s.inner.dir, &s.inner.identity,
                        &metadata_span_part(off, end), off, end - off, total) {
                        s.retain_metadata_span(off, span);
                    }
                }
                eprintln!("nvp: cues-cache-hit off={off} len={len}");
                cached_cues = Some((bytes, off, scale_ns, seg_start, part))
            }
            None => {
                let s2 = s.clone();
                let handle = std::thread::spawn(move || opening_span(&s2, off, len, None));
                pending = Some((handle, off, scale_ns, seg_start, part));
            }
        }
    }
    // A short opening read can contain SeekHead but no Tracks yet. The
    // remote Cues request has already started. Gather only the missing
    // prefix from the same opening stream, up to the preview header limit.
    // A subtitle CueTrack must never become the video seek target merely
    // because the first network packet ended before Tracks.
    let mut video = s.preview_video_track(&head);
    let prefix_limit = (head_len as usize).min(scene_preview::HEADER_LIMIT);
    while video.is_none() && head.len() < prefix_limit && matches!(plan, HeadPlan::NeedCues { .. }) {
        let mut chunk = [0; 16384];
        let want = chunk.len().min(prefix_limit - head.len());
        let Some(n) = opening_read(s, region.as_deref(), head.len() as u64,
                                   &mut chunk[..want]) else { break; };
        if n == 0 { break; }
        head.extend_from_slice(&chunk[..n]);
        video = s.preview_video_track(&head);
    }
    if s.duration_us.load(Ordering::Relaxed) == 0 {
        if let Some(duration) = index::parse_head_duration(&head) { s.set_duration(duration); }
    }
    // The Cues request now overlaps head installation. Inserting this head is
    // idempotent with the head pump and makes a cached head available to the
    // first player read without waiting for that pump.
    for (index, bytes) in head.chunks(BLOCK as usize).enumerate() {
        if bytes.len() as u64 == BLOCK || (index as u64 * BLOCK + bytes.len() as u64) == total {
            s.insert_block(index as u64, Arc::new(bytes.to_vec()));
        }
    }
    let mut preview = None;
    let mut save_cues = None;
    let mut idx = match plan {
        HeadPlan::Index(i) => {
            if let Some(track) = video {
                if let HeadPlan::Index(grid) = index::parse_head_for_track(&head, total, Some(track)) {
                    preview = Some(grid);
                }
            }
            i
        },
        HeadPlan::NeedCues { len, .. } => {
            let from_disk = cached_cues.is_some();
            let (bytes, off, scale_ns, seg_start, part) = match cached_cues.take() {
                Some(cached) => cached,
                None => {
                    let (handle, off, scale_ns, seg_start, part) =
                        pending.take().expect("Cues request launched");
                    let Some(bytes) = handle.join().ok().flatten() else { return; };
                    (bytes, off, scale_ns, seg_start, part)
                }
            };
            let Some(end) = off.checked_add(bytes.len() as u64) else {
                eprintln!("nvp: cues-cache-overflow off={off} len={}", bytes.len());
                return;
            };
            if bytes.len() as u64 != len || end > total {
                eprintln!("nvp: cues-span-invalid off={off} have={} want={len} total={total}",
                    bytes.len());
                return;
            }
            let parsed = index::parse_cues(&bytes, seg_start, scale_ns, total);
            preview = video.map(|track| index::parse_cues_for_track(&bytes, seg_start, scale_ns, total, Some(track)));
            if !parsed.is_empty() && s.metadata_valid.load(Ordering::Acquire) && total == s.real_end() {
                let span = ResidentSpan::metadata(&s.hot, off, bytes);
                s.install_metadata_span(off, span.clone());
                if !from_disk { save_cues = Some((off, part, span)); }
            }
            parsed
        }
        HeadPlan::None => return,
    };
    let current = total == s.real_end() && s.metadata_valid.load(Ordering::Acquire);
    let duration = s.duration_us.load(Ordering::Relaxed);
    idx.duration_s = (duration > 0).then_some(duration as f64 / 1e6).or(idx.duration_s);
    if current && duration == 0 {
        // A tail moov may be the first source of a trustworthy duration.
        if let Some(seconds) = idx.duration_s { s.set_duration(seconds); }
    }
    if let Some(grid) = &mut preview { grid.duration_s = idx.duration_s.or(grid.duration_s); }
    if idx.len() < 8 || !current {
        // Short clips still have useful video keyframes. Keep the eight-
        // point threshold for playback rate estimation and seek snapping.
        if current {
            let grid = preview.filter(|p| !p.is_empty()).unwrap_or(idx);
            if !grid.is_empty() && grid.total == total { let _ = s.preview_index.set(grid); }
        }
        if let Some((off, part, span)) = save_cues { s.persist_metadata(off, part, span, true); }
        return;
    }
    let span = idx.times.last().copied().unwrap_or(0.0);
    let bps = s.seed.load(Ordering::Relaxed);
    println!(
        "cache : index {} cues spanning {:.1}h, avg cluster {:.1} MB, media {:.1} Mbps",
        idx.len(),
        span / 3600.0,
        idx.avg_cluster() / 1048576.0,
        bps as f64 / 1e6
    );
    if let Some(grid) = preview.filter(|grid| !grid.is_empty() && (grid.bytes != idx.bytes || grid.times != idx.times)) {
        let _ = s.preview_index.set(grid);
    }
    *s.index.lock().expect("index") = Some(std::sync::Arc::new(idx));
    s.signal();
    s.start_indexed_resume();
    if let Some((off, part, span)) = save_cues { s.persist_metadata(off, part, span, true); }
}

fn index_report(i: &SeekIndex) {
    let span = i.times.last().copied().unwrap_or(0.0);
    println!(
        "index : {} cues, {:.2}h span, first {:.1}s @ {} , last {:.1}s @ {}, avg cluster {:.2} MB, implied {:.1} Mbps",
        i.len(),
        span / 3600.0,
        i.times.first().copied().unwrap_or(0.0),
        i.bytes.first().copied().unwrap_or(0),
        i.times.last().copied().unwrap_or(0.0),
        i.bytes.last().copied().unwrap_or(0),
        i.avg_cluster() / 1048576.0,
        i.implied_bps() as f64 / 1e6
    );
    for probe in [0.0, span / 3.0, span / 2.0, span * 0.9, span - 30.0] {
        if probe >= 0.0 && probe < span.max(1.0) {
            println!(
                "        t={:8.1}s -> byte {:>13}  window(90s) {:>7.1} MB",
                probe,
                i.byte_at(probe),
                i.window_bytes(probe, 90.0) as f64 / 1048576.0
            );
        }
    }
}

/// `nvp index <url>`: read a container's index and print what it says, without
/// playing anything. This is the measurement that tells remux troubleshooting
/// whether a far seek is a known byte range or a guess.
pub fn index_report_url(url: &str) -> Result<()> {
    let o = origin_info(url)?;
    println!("origin: {} bytes, {}", o.len, o.ctype);
    let head_len = (8u64 << 20).min(o.len);
    let head = fetch(url, 0, head_len)?;
    println!("head  : {} KiB read", head.len() / 1024);
    match index::parse_head(&head, o.len) {
        HeadPlan::Index(i) => index_report(&i),
        HeadPlan::NeedCues { off, len, scale_ns, seg_start } => {
            println!("cues  : not in the head; seekhead points to {off} (len {len}, scale {scale_ns} ns)");
            let len = len.clamp(256 << 10, 8 << 20);
            let b = fetch(url, off, len)?;
            println!("cues  : read {} KiB", b.len() / 1024);
            index_report(&index::parse_cues(&b, seg_start, scale_ns, o.len));
        }
        HeadPlan::None => println!("index : none found (not Matroska, or it carries no cues)"),
    }
    Ok(())
}

/// Cold addon URLs can mint a provider link while walking redirects. One
/// ordinary ranged GET discovers the route; its response body remains entirely
/// independent from the other readers. All route data lives in this cache.
struct OriginRoutes {
    state: Mutex<OriginRouteState>,
    changed: std::sync::Condvar,
}

struct OriginRouteState {
    source: String,
    pinned: Option<String>,
    // Only a playback response may establish the identity used to admit
    // speculative bytes. A preview redirect cannot validate itself.
    verified: Option<AssistFile>,
    // A redirect already received but not yet validated by a media response.
    // Keep it across owner cancellation so a seek cannot mint the URL again.
    hop: Option<(String, usize)>,
    direct: bool,
    revision: u64,
    next: u64,
    leader: Option<u64>,
    failure: Option<(u64, &'static str)>,
}

struct OriginRoute<'a> {
    routes: &'a OriginRoutes,
    url: String,
    revision: u64,
    ticket: Option<u64>,
    hops: usize,
}

fn resolve_redirect_location(base: &str, location: &str) -> Option<String> {
    let location = location.trim().split('#').next()?;
    if location.is_empty() { return None; }
    let base: ureq::http::Uri = base.parse().ok()?;
    let scheme = base.scheme_str()?;
    let authority = base.authority()?;
    let target = if location.parse::<ureq::http::Uri>().is_ok_and(|uri| uri.scheme().is_some()) {
        location.to_owned()
    } else if location.starts_with("//") {
        format!("{scheme}:{location}")
    } else if location.starts_with('/') {
        format!("{scheme}://{authority}{location}")
    } else if location.starts_with('?') {
        format!("{scheme}://{authority}{}{location}", base.path())
    } else {
        let (parent, _) = base.path().rsplit_once('/')?;
        let (path, query) = location.split_once('?').map_or((location, ""), |(path, _)| {
            (path, &location[path.len()..])
        });
        let mut segments: Vec<&str> = parent.split('/').skip(1).collect();
        for segment in path.split('/') {
            match segment {
                "." => {}
                ".." => { segments.pop(); }
                _ => segments.push(segment),
            }
        }
        if path == "." || path == ".." || path.ends_with("/.") || path.ends_with("/..") {
            segments.push("");
        }
        format!("{scheme}://{authority}/{}{query}", segments.join("/"))
    };
    let uri: ureq::http::Uri = target.parse().ok()?;
    matches!(uri.scheme_str(), Some("http" | "https")).then_some(target)
}

impl OriginRoutes {
    fn new(source: &str, pinned: Option<String>, measured_direct: bool) -> Self {
        let direct = measured_direct || Self::known_direct(source);
        Self { state: Mutex::new(OriginRouteState { source: source.to_string(), pinned, verified: None, hop: None, direct,
            revision: 0, next: 0, leader: None, failure: None }), changed: std::sync::Condvar::new() }
    }

    fn known_direct(source: &str) -> bool {
        source.parse::<ureq::http::Uri>().ok().and_then(|uri| uri.host()
            .map(crate::origin::is_torbox_media_host)).unwrap_or(false)
    }

    fn url(&self) -> String {
        let state = self.state.lock().expect("origin route");
        state.pinned.as_ref().unwrap_or(&state.source).clone()
    }

    fn discovering(&self) -> bool { self.state.lock().expect("origin route").leader.is_some() }

    fn acquire(&self, cancelled: impl Fn() -> bool) -> Result<OriginRoute<'_>, &'static str> {
        let mut state = self.state.lock().expect("origin route");
        let revision = state.revision;
        let mut waiting = None;
        loop {
            if cancelled() || state.revision != revision { return Err("origin route superseded"); }
            if let Some((failed, reason)) = state.failure {
                if waiting == Some(failed) { return Err(reason); }
            }
            let ticket = if state.pinned.is_some() || state.direct { None }
            else if let Some(leader) = state.leader {
                waiting = Some(leader);
                state = self.changed.wait_timeout(state, std::time::Duration::from_millis(50))
                    .expect("origin route wait").0;
                continue;
            } else {
                state.next += 1;
                let leader = state.next;
                state.leader = Some(leader);
                Some(leader)
            };
            let (url, hops) = match (&state.pinned, &state.hop) {
                (Some(url), _) => (url, 0),
                (None, Some((url, hops))) => (url, *hops),
                (None, None) => (&state.source, 0),
            };
            return Ok(OriginRoute { routes: self, url: url.clone(), revision, ticket, hops });
        }
    }

    fn replace(&self, source: &str) -> bool {
        let mut state = self.state.lock().expect("origin route");
        if state.pinned.as_deref().unwrap_or(&state.source) == source { return false; }
        state.revision += 1;
        state.source = source.to_string();
        state.pinned = None;
        state.verified = None;
        state.hop = None;
        state.direct = Self::known_direct(source);
        state.leader = None;
        state.failure = None;
        self.changed.notify_all();
        true
    }

    fn unpin(&self, used: &str) -> bool {
        let mut state = self.state.lock().expect("origin route");
        let expired = state.pinned.as_deref() == Some(used)
            || state.hop.as_ref().is_some_and(|(url, _)| url == used);
        if !expired { return false; }
        state.revision += 1;
        state.pinned = None;
        state.verified = None;
        state.hop = None;
        state.direct = Self::known_direct(&state.source);
        state.leader = None;
        state.failure = None;
        self.changed.notify_all();
        true
    }
}

impl OriginRoute<'_> {
    fn current(&self) -> bool {
        self.routes.state.lock().expect("origin route").revision == self.revision
    }

    // Expose each redirect response during discovery. ureq's redirect
    // history is otherwise available only after the final headers arrive.
    fn request(&mut self, mut send: impl FnMut(&str, bool) -> Result<crate::metrics::Response, ureq::Error>)
        -> Result<crate::metrics::Response, ureq::Error> {
        let discover = self.ticket.is_some();
        let mut url = self.url.clone();
        loop {
            let response = send(&url, discover)?;
            let status = response.status().as_u16();
            if !discover || self.hops >= 10 || !matches!(status, 301 | 302 | 303 | 307 | 308) {
                return Ok(response);
            }
            let Some(next) = response.headers().get("location")
                .and_then(|location| location.to_str().ok())
                .and_then(|location| resolve_redirect_location(&url, location)) else {
                return Ok(response);
            };
            if !self.remember_redirect(next.clone()) { return Ok(response); }
            url = next;
        }
    }

    fn remember_redirect(&mut self, url: String) -> bool {
        let mut state = self.routes.state.lock().expect("origin route");
        if state.revision != self.revision { return false; }
        self.hops += 1;
        state.hop = Some((url, self.hops));
        true
    }

    fn ready(&mut self, response: &crate::metrics::Response) -> bool {
        let mut state = self.routes.state.lock().expect("origin route");
        if state.revision != self.revision { return false; }
        let target = response.get_uri().to_string();
        if target != state.source && state.pinned.as_ref() != Some(&target) {
            let hops = response.get_redirect_history().map_or(1, |chain| chain.len()) + self.hops;
            eprintln!("nvp: origin-pin hops={hops}");
            state.pinned = Some(target);
        } else if self.ticket.is_some() && target == state.source {
            state.direct = true;
        }
        if response.status().as_u16() == 206 {
            state.verified = AssistFile::verified_response(response);
        }
        state.hop = None;
        if self.ticket.take().is_some() { state.leader = None; }
        self.routes.changed.notify_all();
        true
    }

    fn failed(&mut self, reason: &'static str) {
        let Some(ticket) = self.ticket.take() else { return; };
        let mut state = self.routes.state.lock().expect("origin route");
        if state.revision == self.revision && state.leader == Some(ticket) {
            state.failure = Some((ticket, reason));
            state.leader = None;
            self.routes.changed.notify_all();
        }
    }
}

impl Drop for OriginRoute<'_> {
    fn drop(&mut self) {
        let Some(ticket) = self.ticket else { return; };
        let mut state = self.routes.state.lock().expect("origin route");
        if state.revision == self.revision && state.leader == Some(ticket) {
            state.leader = None;
            self.routes.changed.notify_all();
        }
    }
}

/// Blocks already in flight, so two readers wanting the same block do not both
/// fetch it (mpv readily issues overlapping range requests after a seek).
pub struct Inner {
    pub url: String,
    identity: String,
    measurement_tag: Mutex<String>,
    link: crate::link::Link,
    routes: OriginRoutes,
    pub total: u64,
    /// `total` was measured from the origin earlier. A different size now
    /// means the link changed files, not that a hint was wrong.
    pub measured: bool,
    pub ctype: String,
    pub dir: String,
    pub stop: AtomicBool,
}

impl Inner {
    pub fn url_now(&self) -> String { self.routes.url() }

    pub fn unpin(&self, used: &str) -> bool {
        let expired = self.routes.unpin(used);
        if expired { eprintln!("nvp: origin-unpin expired"); }
        expired
    }
}

impl Drop for Inner {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
    }
}

/// The hot window lives in RAM and is evicted strictly by age: the block that
/// entered longest ago leaves first. Each entry carries the instant it was
/// fetched, which is what makes the tier boundary meaningful without any
/// time-to-byte map: a block that entered RAM long enough ago to have passed
/// under the decoder's buffer has been *played*, so eviction tiers it down to
/// disk. A block evicted soon after arriving was only read-ahead, so it is
/// dropped and refetched if it is ever wanted. Nothing unseen is ever written.
pub struct Hot {
    /// P1: ordered by block index, so the eviction scan finds the oldest
    /// unplayed block or the furthest read-ahead block in O(log n).
    map: std::collections::BTreeMap<u64, (Arc<Vec<u8>>, std::time::Instant)>,
    /// Insertion order, used only when every block is inside the playhead
    /// window (the old FIFO behaviour).
    order: std::collections::VecDeque<u64>,
    cap: usize,
}

impl Hot {
    pub fn new(cap: usize) -> Hot {
        Hot { map: std::collections::BTreeMap::new(), order: std::collections::VecDeque::new(), cap: cap.max(4) }
    }

    pub fn get(&self, b: u64) -> Option<Arc<Vec<u8>>> {
        self.map.get(&b).map(|(d, _)| d.clone())
    }

    pub fn len(&self) -> usize {
        self.map.len()
    }

    /// Credit only complete, adjoining blocks the demuxer has not already
    /// taken. The regular progress display can include active transfers, but
    /// trimming the player queue on that basis would remove both reserves if
    /// the transfer stalled. Never read from disk or wait for the writer.
    fn packet_coverage(&self, cold: &Cold, rewind: u64, cursor: u64, limit: u64, total: u64) -> (u64, bool) {
        if cursor >= total { return (cursor, false); }
        let Ok(index) = cold.index.try_lock() else { return (cursor, false); };
        let first = cursor / BLOCK;
        let start = rewind / BLOCK;
        let mirrored = first > start && index.run_end(start) >= first;
        (self.complete_end(&index, cursor, first.saturating_add(limit), total), mirrored)
    }

    fn complete_end(&self, index: &ColdIndex, cursor: u64, limit: u64, total: u64) -> u64 {
        let mut b = cursor / BLOCK;
        let last = limit.min(total.div_ceil(BLOCK));
        let mut end = cursor;
        while b < last {
            let run = index.run_end(b).min(last);
            if run > b {
                end = run.saturating_mul(BLOCK).min(total);
                b = run;
                continue;
            }
            let offset = b * BLOCK;
            let n = BLOCK.min(total - offset);
            if !index.get(&b).is_some_and(|&(_, len, at)| at == 0 && len == n)
                && !self.map.get(&b).is_some_and(|(bytes, _)| bytes.len() as u64 == n) {
                break;
            }
            end = offset + n;
            b += 1;
        }
        end
    }

    /// Never displace a pending write or a RAM-only block. The cold index
    /// is populated only after a complete write. Keep the immediate window
    /// hot so a running client need not touch disk for sequential playback.
    fn hot_window(&self, cursor: u64, bitrate: u64) -> std::ops::Range<u64> {
        let current = cursor / BLOCK;
        let rewind = bytes_for_seconds(bitrate, 2).div_ceil(BLOCK).max(1)
            .min(self.cap.saturating_sub(4) as u64);
        current.saturating_sub(rewind)..current.saturating_add(4)
    }

    fn release_mirrors(&mut self, cold: &Cold, cursor: u64, bitrate: u64) {
        if self.map.is_empty() || cold.file.is_none() { return; }
        let Ok(index) = cold.index.try_lock() else { return; };
        let window = self.hot_window(cursor, bitrate);
        self.map.retain(|&block, (data, _)| {
            window.contains(&block) ||
                !index.get(&block).is_some_and(|&(_, len, start)| start == 0 && len == data.len() as u64)
        });
        drop(index);
        self.order.retain(|block| self.map.contains_key(block));
    }

    /// Once the writer stops, each disk block credited to ahead_storage
    /// must actually free a RAM slot if the reader needs it. Prefer a
    /// confirmed mirror even inside the normally hot working set.
    fn make_room_for_unmirrored(&mut self, cold: &Cold, cursor: u64, incoming: u64) {
        if cold.file.is_none() || self.len() < self.cap || incoming < cursor
            || self.map.contains_key(&incoming)
            || self.map.first_key_value().is_some_and(|(&block, _)| block < cursor) { return; }
        let index = cold.index.lock().expect("cold index");
        let mirror = self.map.iter().rev().find_map(|(&block, (data, _))| {
            index.get(&block).is_some_and(|&(_, len, at)| at == 0 && len == data.len() as u64)
                .then_some(block)
        });
        drop(index);
        if let Some(block) = mirror {
            self.map.remove(&block);
            self.order.retain(|&b| b != block);
        }
    }

    /// Insert, returning whatever RAM had to drop to make room, with the age of
    /// the dropped block. Playhead-aware (P1): first the oldest block behind
    /// the rewind window, then the furthest read-ahead block, and only then the
    /// oldest insertion. Those first two are the blocks playback is least
    /// likely to touch again; FIFO would evict the rewind buffer while keeping
    /// minutes of unread prefetch.
    #[cfg(test)]
    pub fn insert(
        &mut self,
        b: u64,
        data: Arc<Vec<u8>>,
        cursor: u64,
        ahead: u64,
    ) -> Option<(u64, Arc<Vec<u8>>, std::time::Instant)> {
        self.insert_window(b, data, cursor.saturating_sub(BACK_BLOCKS),
            cursor.saturating_add(ahead).saturating_add(1))
    }

    fn insert_window(&mut self, b: u64, data: Arc<Vec<u8>>, back_edge: u64, ahead_edge: u64)
        -> Option<(u64, Arc<Vec<u8>>, std::time::Instant)> {
        if self.map.contains_key(&b) {
            return None;
        }
        self.map.insert(b, (data, std::time::Instant::now()));
        self.order.push_back(b);
        if self.map.len() <= self.cap {
            return None;
        }
        let victim = self
            .map
            .range(..back_edge)
            .next()
            .map(|(k, _)| *k)
            .or_else(|| {
                self.map.range(ahead_edge..).next_back().map(|(k, _)| *k)
            })
            .or_else(|| {
                while let Some(old) = self.order.pop_front() {
                    if self.map.contains_key(&old) {
                        return Some(old);
                    }
                }
                None
            })?;
        let (data, t) = self.map.remove(&victim)?;
        self.order.retain(|block| *block != victim);
        Some((victim, data, t))
    }

    /// Shrink or grow the RAM window. Shrinking returns the oldest entries so
    /// the caller can tier the played ones to disk instead of losing them.
    pub fn set_cap(
        &mut self,
        cap: usize,
    ) -> Vec<(u64, Arc<Vec<u8>>, std::time::Instant)> {
        self.cap = cap.max(4);
        let mut out = Vec::new();
        while self.order.len() > self.cap {
            let Some(old) = self.order.pop_front() else { break };
            if let Some((data, t)) = self.map.remove(&old) {
                out.push((old, data, t));
            }
        }
        out
    }
}

/// Only successfully appended full blocks enter a run. Skipping entire
/// runs keeps capacity and seek checks independent of forward cache depth.
#[derive(Default)]
struct ColdIndex {
    blocks: HashMap<u64, (u64, u64, u64)>,
    runs: std::collections::BTreeMap<u64, u64>,
    // Exact half-open chapter ranges, including both unaligned edges.
    // A block can already have an unrelated prefix from playback.
    preheated: std::collections::BTreeMap<u64, (u64, u64)>,
}

impl ColdIndex {
    fn get(&self, block: &u64) -> Option<&(u64, u64, u64)> { self.blocks.get(block) }

    fn preheated_at(&self, at: u64) -> Option<(u64, u64)> {
        let (&start, &(end, disk)) = self.preheated.range(..=at).next_back()?;
        (at < end).then(|| (disk + (at - start), end))
    }

    /// Return the exact file position and contiguous end of this piece.
    fn piece(&self, at: u64) -> Option<(u64, u64)> {
        if let Some(&(disk, length, within)) = self.get(&(at / BLOCK)) {
            let offset = at % BLOCK;
            if (within..within + length).contains(&offset) {
                let skip = offset - within;
                return Some((disk + skip, at + (length - skip)));
            }
        }
        self.preheated_at(at)
    }

    fn run_end(&self, block: u64) -> u64 {
        self.runs.range(..=block).next_back().map_or(block, |(_, &end)| end.max(block))
    }

    fn insert(&mut self, block: u64, entry: (u64, u64, u64)) -> Option<(u64, u64, u64)> {
        if entry.1 == BLOCK && entry.2 == 0 && self.run_end(block) == block {
            let start = self.runs.range(..block).next_back()
                .filter(|(_, &end)| end == block).map_or(block, |(&start, _)| start);
            let end = self.runs.remove(&(block + 1)).unwrap_or(block + 1);
            self.runs.insert(start, end);
        }
        self.blocks.insert(block, entry)
    }
}

/// The cold region: one unlinked file holding playback and rewind blocks.
/// Written strictly in append order and never rewritten, so bytes
/// written equals bytes resident — `budget` is simultaneously the space cap,
/// the session write cap, and the wear cap. When it is exhausted the tier goes
/// read-only: further evictions are dropped rather than written. That is the
/// whole disk-health story in one struct.
pub struct Cold {
    file: Option<Arc<std::fs::File>>,
    writer: Mutex<()>,
    /// Byte offset of each cached block. The only lock on this tier: the writer
    /// takes it for the few microseconds of an index insert, after the disk
    /// write has completed. Readers take it for the lookup only.
    index: Mutex<ColdIndex>,
    written: AtomicU64,
    resident: AtomicU64,
    budget: AtomicU64,
    hits: AtomicU64,
    spent: AtomicBool,
}

impl Cold {
    /// Create the cold file inside `dir`. A budget below two blocks, or an
    /// unwritable dir, yields a disabled tier: RAM-only tiering, never a hard
    /// error, because the cache must never be the reason playback fails.
    pub fn open(dir: &str, budget: u64) -> Cold {
        let mut c = Cold {
            file: None,
            writer: Mutex::new(()),
            index: Mutex::new(ColdIndex::default()),
            written: AtomicU64::new(0),
            resident: AtomicU64::new(0),
            budget: AtomicU64::new(budget),
            hits: AtomicU64::new(0),
            spent: AtomicBool::new(false),
        };
        if budget < 2 * BLOCK || std::fs::create_dir_all(dir).is_err() {
            return c;
        }
        let path = format!("{dir}/cold");
        // Read *and* write: `get` serves cold blocks with pread, and a
        // write-only file makes every cold hit an EBADF miss.
        let Ok(f) = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(true)
            .open(&path)
        else {
            return c;
        };
        // Unlink immediately: the fd keeps working, nothing is ever visible,
        // and the space returns to the filesystem the instant we close it —
        // including when the process is killed.
        if std::fs::remove_file(&path).is_err() {
            return c;
        }
        c.file = Some(Arc::new(f));
        c
    }

    /// Test whether the cold index includes the start of this block.
    #[cfg(test)]
    pub fn has(&self, b: u64) -> bool {
        self.index.lock().expect("cold index").get(&b).is_some_and(|entry| entry.2 == 0)
    }

    fn has_complete(&self, block: u64, length: u64) -> bool {
        self.index.lock().expect("cold index").get(&block)
            .is_some_and(|&(_, stored, at)| at == 0 && stored == length)
    }

    /// Lower the write ceiling mid-session. Free space is not a constant — a
    /// download, a Time Machine run, another player's cache — and the tier must
    /// give way rather than be the reason a disk fills. Only ever lowered:
    /// writes already made are never revisited.
    pub fn set_budget(&self, b: u64) {
        let _writer = self.writer.lock().expect("cold writer");
        self.budget.fetch_min(b, Ordering::Relaxed);
    }

    /// This is an append-only tier. Already-written history cannot hold
    /// new read-ahead, even when the original budget was several GiB.
    fn writable_bytes(&self) -> u64 {
        self.writable_until(u64::MAX)
    }

    fn writable_until(&self, limit: u64) -> u64 {
        if self.file.is_none() || self.spent.load(Ordering::Relaxed) { return 0; }
        self.budget.load(Ordering::Relaxed).min(limit)
            .saturating_sub(self.written.load(Ordering::Relaxed))
    }

    fn ahead_storage(&self, hot: &Mutex<Hot>, cursor: u64, hot_blocks: u64,
        limit: u64, ceiling: u64) -> u64 {
        // One RAM block belongs to the partial block under the playhead.
        // A sub-block remainder cannot take another complete media block.
        let capacity = || hot_blocks.saturating_sub(1)
            .saturating_add(self.writable_until(limit) / BLOCK).saturating_mul(BLOCK);
        let room = capacity();
        if room >= ceiling || self.file.is_none() { return room; }
        // Appending an upcoming block converts write room into local media.
        // Keep credit for those blocks only in the contiguous run. A mirror
        // is counted once, a hole or partial block ends the run.
        let hot = hot.lock().expect("hot");
        let index = self.index.lock().expect("cold index");
        let first = cursor / BLOCK + 1;
        // A writer might have appended between the fast check and taking
        // the index lock. Never credit both its write budget and its data.
        let mut bytes = capacity();
        let mut b = first;
        let last = first.saturating_add(ceiling.div_ceil(BLOCK));
        while b < last {
            let end = index.run_end(b).min(last);
            if end > b {
                bytes = bytes.saturating_add((end - b).saturating_mul(BLOCK));
                if bytes >= ceiling { break; }
                b = end;
            } else if hot.map.get(&b).is_some_and(|(data, _)| data.len() as u64 == BLOCK) {
                b += 1;
            } else { break; }
        }
        bytes
    }

    /// Append a block. The index lock is released during the file write.
    #[cfg(test)]
    pub fn put(&self, b: u64, data: &[u8]) -> bool {
        self.put_span(b * BLOCK, data)
    }

    #[cfg(test)]
    pub fn put_span(&self, start: u64, data: &[u8]) -> bool {
        self.put_span_until(start, data, u64::MAX)
    }

    fn put_span_until(&self, start: u64, data: &[u8], limit: u64) -> bool {
        let _writer = self.writer.lock().expect("cold writer");
        let b = start / BLOCK;
        let within = start % BLOCK;
        if data.is_empty() || data.len() as u64 > BLOCK - within { return false; }
        if self.index.lock().expect("cold index").get(&b).is_some_and(|entry|
            entry.2 <= within && entry.2 + entry.1 >= within + data.len() as u64) {
            return true;
        }
        let Some(off) = self.append_locked(data, limit) else { return false; };
        let previous = self.index.lock().expect("cold index")
            .insert(b, (off, data.len() as u64, within)).map(|entry| entry.1).unwrap_or(0);
        self.resident.fetch_add(data.len() as u64, Ordering::Relaxed);
        self.resident.fetch_sub(previous, Ordering::Relaxed);
        true
    }

    /// The caller holds writer. Charge even an append superseded before
    /// publication, so cancellation cannot reclaim the session wear budget.
    fn append_locked(&self, data: &[u8], limit: u64) -> Option<u64> {
        if self.spent.load(Ordering::Relaxed) { return None; }
        let off = self.written.load(Ordering::Relaxed);
        if data.len() as u64 > self.budget.load(Ordering::Relaxed).saturating_sub(off) {
            self.spent.store(true, Ordering::Relaxed);
            return None;
        }
        // A temporary scene or history limit must never close this tier.
        if data.len() as u64 > limit.saturating_sub(off) { return None; }
        let f = self.file.as_ref()?;
        if write_all_at(f, data, off).is_none() {
            self.spent.store(true, Ordering::Relaxed);
            return None;
        }
        self.written.store(off + data.len() as u64, Ordering::Relaxed);
        crate::metrics::written(data.len() as u64);
        Some(off)
    }

    fn publish_preheat(&self, start: u64, end: u64, disk: u64) {
        let mut index = self.index.lock().expect("cold index");
        // The worker skips any resident prefix, so no earlier range
        // contains start. Suppress nested entries to keep ends ordered.
        index.preheated.retain(|&at, (to, _)| at < start || *to > end);
        index.preheated.insert(start, (end, disk));
        let mut replaced = 0;
        // Only whole pages count for ordinary read-ahead and rewind.
        for b in start.div_ceil(BLOCK)..end / BLOCK {
            if let Some((_, size, _)) = index.insert(b, (disk + (b * BLOCK - start), BLOCK, 0)) {
                replaced += size;
            }
        }
        self.resident.fetch_add(end - start - replaced, Ordering::Relaxed);
    }

    /// Read a block back. Returns None on any I/O error so the caller falls
    /// through to a network fetch rather than failing playback.
    #[cfg(test)]
    pub fn get(&self, b: u64, len: u64) -> Option<Vec<u8>> {
        let (off, stored, within) = *self.index.lock().expect("cold index").get(&b)?;
        if stored != len || within != 0 { return None; }
        let f = self.file.as_ref()?;
        let mut buf = vec![0u8; len as usize];
        let n = read_exact_at(f, &mut buf, off)?;
        if n == len as usize {
            self.hits.fetch_add(1, Ordering::Relaxed);
            Some(buf)
        } else {
            None
        }
    }

    pub fn written_mb(&self) -> f64 {
        self.written.load(Ordering::Relaxed) as f64 / (1024.0 * 1024.0)
    }

    #[cfg(test)]
    fn clear(&self) {
        *self.index.lock().expect("cold index") = ColdIndex::default();
        self.written.store(0, Ordering::Relaxed);
        self.resident.store(0, Ordering::Relaxed);
        self.spent.store(false, Ordering::Relaxed);
    }

    fn read_span(&self, start: u64, output: &mut [u8]) -> Option<usize> {
        let (disk, end) = self.index.lock().expect("cold index").piece(start)?;
        let amount = output.len().min((end - start) as usize);
        if read_exact_at(self.file.as_ref()?, &mut output[..amount], disk)? != amount { return None; }
        self.hits.fetch_add(1, Ordering::Relaxed);
        Some(amount)
    }

    fn has_byte(&self, start: u64) -> bool {
        self.index.lock().expect("cold index").piece(start).is_some()
    }

    fn span_end(&self, start: u64) -> Option<u64> {
        let index = self.index.lock().expect("cold index");
        let block = start / BLOCK;
        let run = index.run_end(block);
        if run > block { return Some(run.saturating_mul(BLOCK)); }
        index.piece(start).map(|(_, end)| end)
    }

    pub fn blocks(&self) -> usize {
        self.index.lock().expect("cold index").blocks.len()
    }

    pub fn hits(&self) -> u64 {
        self.hits.load(Ordering::Relaxed)
    }
}

#[cfg(unix)]
fn write_all_at(f: &std::fs::File, buf: &[u8], off: u64) -> Option<()> {
    use std::os::unix::fs::FileExt;
    let mut done = 0;
    while done < buf.len() {
        match f.write_at(&buf[done..], off + done as u64) {
            Ok(0) => return None,
            Ok(n) => done += n,
            Err(_) => return None,
        }
    }
    Some(())
}

#[cfg(unix)]
fn read_exact_at(f: &std::fs::File, buf: &mut [u8], off: u64) -> Option<usize> {
    use std::os::unix::fs::FileExt;
    let mut done = 0;
    while done < buf.len() {
        match f.read_at(&mut buf[done..], off + done as u64) {
            Ok(0) => break,
            Ok(n) => done += n,
            Err(_) => return None,
        }
    }
    Some(done)
}

/// Tier configuration. All of it is user-decidable; nothing here scales with
/// watch time, because what is not in RAM or the cold budget is simply not
/// stored and gets refetched.
pub struct Config {
    pub hot_mb: u64,
    pub dir: String,
    pub ahead_mb: u64,
    /// Bytes per fetch job. Large enough to amortise the connection setup,
    /// small enough that a seek abandons little work.
    pub chunk_mb: u64,
}

impl Config {
    /// Defaults follow the device. The RAM window is an eighth of physical
    /// memory (bounded), the disk budget half of what is free above the floor
    /// (bounded), so the same build behaves on a 8 GB laptop and a 16 GB one,
    /// a 30 GB-free drive and a 2 TB one, without a settings screen.
    pub fn from_env() -> Config {
        let g = |k: &str, d: u64| {
            std::env::var(k).ok().and_then(|v| v.parse::<u64>().ok()).unwrap_or(d)
        };
        let dir = crate::resources::cache_dir();
        let hot_default = ram_mb().map(|m| (m / 8).clamp(256, 4096)).unwrap_or(1024);
        Config {
            hot_mb: g("NVP_HOT_MB", hot_default).clamp(16, 4096),
            dir,
            // Enough for two minutes at 120 Mbps. This is a byte ceiling,
            // never a reservation. The disk and RAM limits still apply.
            ahead_mb: g("NVP_AHEAD_MB", 2048).clamp(8, 65536),
            // TorBox policy: steady 4 connections, absolute max 6 per file. The
            // file-wide ceiling is enforced in `start`: read-ahead gets three
            // and one slot is reserved for the head/seek/direct paths, so the
            // origin never sees more than four GETs at once. The two-unit gap
            // to the absolute max is the budget for sockets the origin still
            // counts after we closed them (it notices a dead peer on its next
            // write, not when the client goes away).
            chunk_mb: g("NVP_CHUNK_MB", 16).clamp(2, 64),
        }
    }
}


/// State shared by the server threads, the read path and the fetch workers.
///
/// Everything that has to track the stream — how far ahead to read, how big a
/// fetch job is, how many sockets to open — is an atomic here rather than part
/// of `Config`, because a 3 Mbps episode and a 100 Mbps remux need numbers two
/// orders of magnitude apart and the cache has to find them on its own. The
/// user only ever decides *time* (how many seconds of buffer) and the cold
/// budget; bytes follow the measured bitrate.
pub struct Shared {
    scene_preview: Mutex<scene_preview::PreviewState>,
    preview_header: Mutex<scene_preview::HeaderCache>,
    lite_generation: AtomicU64,
    streams: crate::streaming::Streams,
    seek_agent: ureq::Agent,
    background_agent: ureq::Agent,
    #[cfg(test)]
    socket_budget: Arc<crate::transport::Budget>,
    #[cfg(test)]
    transport_retry_count: AtomicU64,
    #[cfg(test)]
    offline_assists: Mutex<Option<std::sync::mpsc::Sender<AssistJob>>>,
    stream_threads: Mutex<Vec<std::thread::JoinHandle<()>>>,
    worker_threads: Mutex<Vec<std::thread::JoinHandle<()>>>,
    stop_cancel: Arc<crate::transport::Cancellation>,
    self_weak: std::sync::OnceLock<std::sync::Weak<Shared>>,
    origin_reason: Mutex<Option<&'static str>>,
    fatal_reason: Mutex<Option<&'static str>>,
    size_hint: Option<u64>,
    /// When nvp lifts an origin failure by itself (backoff 2 s doubling to
    /// 30 s), and how many lifts in a row found the origin still failing.
    origin_heal_at: Mutex<Option<std::time::Instant>>,
    origin_heals: std::sync::atomic::AtomicU32,
    /// The file's length as the origin reports it, when that is shorter
    /// than the hinted `inner.total` (u64::MAX until learned).
    real_total: AtomicU64,
    /// A slow opening header must not block the index that the player needs
    /// to interpret it. Serialize each kind of read separately. Both still
    /// use the shared origin admission policy and connection budget.
    opening_head_gate: Mutex<()>,
    opening_choice: Mutex<Option<OpeningChoice>>,
    metadata_gate: Mutex<()>,
    metadata_spans: Mutex<Vec<(u64, ResidentSpan)>>,
    metadata_valid: AtomicBool,
    passive_spans: Mutex<VecDeque<(u64, ResidentSpan)>>,
    /// One passive origin fetch per file; old bounded ranges queue here.
    passive_gate: Mutex<()>,
    wake: std::sync::Condvar,
    stop_wake: std::sync::Condvar,
    wake_generation: Mutex<u64>,
    control_pending: AtomicBool,
    sample_due_ms: AtomicU64,
    proxy_clients: Arc<Mutex<Vec<std::net::TcpStream>>>,
    proxy_accept_stop: Arc<std::os::unix::net::UnixStream>,
    listener_port: std::sync::atomic::AtomicU16,
    control_path: Mutex<Option<(String, Option<crate::control::SocketId>)>>,
    inner: Arc<Inner>,
    refetch: Mutex<crate::refetch::Guard>,
    hot: Mutex<Hot>,
    /// Read/index side of the cold tier. Disk writes go through `cold_tx` to a
    /// single writer thread, so a playhead read never waits behind a 1 MiB
    /// append.
    cold: Arc<Cold>,
    cold_tx: Mutex<Option<std::sync::mpsc::SyncSender<(u64, Arc<Vec<u8>>)>>>,
    /// Two owned block allocations can cycle from the disk writer back to
    /// assemblers. Readers and span captures keep their shared Arcs intact.
    spare_blocks: Mutex<Vec<Vec<u8>>>,
    cursor: AtomicU64,
    /// Bumped when a GET replaces the playhead request. A request keeps its own
    /// generation: only the newest may move the playhead, and every older
    /// response ends at the next chunk boundary.
    req_gen: AtomicU64,
    /// A player seek can withdraw admission before its replacement GET
    /// advances req_gen. Do not let the old client re-register that offset.
    withdrawn_gen: AtomicU64,
    committed_seek: Mutex<Option<CommittedSeek>>,
    /// The client connection that owns the playhead, or 0 before the first
    /// GET. C2.1: only that connection (or a real seek from a new one) retires
    /// the reads in flight, so a probe or a parallel range cannot push the
    /// player into `read_passive` by arriving first. Released when the
    /// connection closes.
    owner_conn: AtomicU64,
    owner_activity: Mutex<Option<std::time::Instant>>,
    /// Allocates one id per accepted connection (`owner_conn` namespace).
    next_conn: AtomicU64,
    request_gate: Mutex<()>,
    /// This cache's generation namespace. Requests carry it into the origin
    /// Policy so parallel Cache instances never supersede each other.
    scope: u64,
    parallel_scope: u64,
    /// The last accepted seek (target, when), so a follow-up request under a
    /// second later joins that stream instead of cancelling it.
    last_seek: Mutex<Option<SeekGet>>,
    /// Largest range the current client request asked for. A single large range
    /// must be read to its end even before the first frame; ordinary 1 MiB
    /// seeks keep the smaller startup ceiling.
    request_span: AtomicU64,
    demand_start: AtomicU64,
    demand_end: AtomicU64,
    /// Bumped on every seek. Workers compare it to abandon a chunk nobody will
    /// read: this is what makes an abandoned scrub cost one chunk, not a file.
    epoch: AtomicU64,
    /// Set when a seek takes the playhead and cleared by the first request
    /// that reads where it landed. Read-ahead for a position the client has
    /// not asked to continue from is wasted when the next request is another
    /// seek, which is exactly what scrubbing is.
    ahead_hold: AtomicBool,
    /// The same ceiling applies at open, on a corrected duration and on
    /// each subsequent control tick. The plan may only go below it.
    hot_budget: HotBudget,
    hot_target: AtomicU64,
    /// Whole-file caching is a privilege granted after 30 s of clean playback,
    /// not a property of file size alone (D2).
    whole_candidate: AtomicBool,
    started: std::time::Instant,
    /// Last time the player consumed anything. Five quiet minutes mean pause
    /// (>5 min), and the hot tier is then returned to the OS (D5).
    last_activity: AtomicU64,
    /// Furthest byte the client has asked for and been served. A near request
    /// that starts *behind* this is a scrub backwards, not sequential reading;
    /// only that case gets the parallel demand stream. Sequential requests are
    /// read-ahead's job, and streaming them too would fetch every block twice.
    read_pos: AtomicU64,
    /// Byte ranges the workers have claimed, as (start, end). A job is always
    /// taken from the *nearest* uncovered position in the window, so the data
    /// the client is about to read is fetched first and never waits behind
    /// read-ahead. Ranges rather than a counter, because the job size adapts
    /// and a counter would silently misalign when it changes.
    inflight: Mutex<Vec<(u64, u64)>>,
    // Cancellation is cooperative: a seek bumps `epoch` and the read loop in
    // `fetch_chunk` drops its response after the next read, closing the pooled
    // connection. No child-process registry and no `kill` fork.
    /// Largest response the origin actually honours. Measured, not assumed: a
    /// CDN that truncates every range at 3 MiB cannot be asked for 16 MiB
    /// without wasting a connection setup per retry.
    cap: AtomicU64,
    /// Fetch outcomes for the control loop. A flaky route shows up as failures
    /// with a *falling* fetch rate, which is the opposite of congestion: the
    /// pool must shrink and the retries must slow down, or the cache answers a
    /// dropped connection by opening more of them and making it worse.
    fetch_ok: AtomicU64,
    fetch_fail: AtomicU64,
    fail_run: AtomicU64,
    /// Unix-seconds until which the origin is known to be throttling this IP.
    /// Concurrency must not grow while it is set - that is what caused it.
    cool_until: AtomicU64,
    /// Global request gate: no worker starts a request before this instant.
    /// Honor the provider's full Retry-After, including long cooldowns.
    throttle_until: AtomicU64,
    /// Offset of a seek whose first range is being streamed straight to mpv,
    /// together with the request generation that owns it. Read-ahead runs only
    /// after this range has been served.
    urgent: Mutex<Urgent>,
    /// Bytes read out of the cache by the client, and bytes pulled from the
    /// origin. Their per-second rates are the two signals the control loop
    /// steers on: what the decoder needs, and what a socket can deliver.
    served: AtomicU64,
    fetched: AtomicU64,
    bitrate: AtomicU64,
    /// The construction-time estimate from size and duration, refined once the
    /// probe reports the real duration. It floors the measured bitrate so a
    /// quiet moment in the stream cannot be mistaken for the whole stream.
    seed: AtomicU64,
    duration_us: AtomicU64,
    ahead_byte_ceiling: u64,
    watch_progress: Mutex<WatchProgress>,
    /// An optional reduction of the earned playback lead. Never used for
    /// seek coalescing, foreground ranges or speculative admission.
    playback_cap: AtomicU64,
    /// A faster fill is confined to the existing playback reader. It
    /// cannot increase the reach of a seek, preview or extra range.
    steady_lead: AtomicU64,
    steady_allowed: AtomicBool,
    primary_supply: Mutex<Option<buffer::Supply>>,
    assist_epoch: AtomicU64,
    player_reserve: Mutex<Option<PlayerReserve>>,
    /// (epoch, observed_ms) of the latest report that the player is waiting
    /// for bytes. Kept apart from `PlayerReserve`: previews and read-ahead
    /// rely on an unknown reserve meaning "no spare capacity".
    decoder_need: Mutex<Option<(u64, u64)>>,
    /// End of the Matroska Segment as declared by its own header, 0 if unknown.
    declared_end: AtomicU64,
    /// The origin itself reported the length in use, not only the listing.
    size_confirmed: AtomicBool,
    #[cfg(test)]
    assist_loopback: AtomicBool,
    starvation: starvation::Recovery,
    preview_progress: AtomicBool,
    supply_assists: AtomicU64,
    last_supply_assist: Mutex<Option<(u64, u64)>>,
    /// Present only between starting body reads and parking or dropping the
    /// response. A connection waiting for headers has no delivery sample.
    assist_readers: Mutex<Vec<AssistReader>>,
    // One primary and up to two bounded helpers. Take the stream table
    // before this lock when changing partition ownership.
    assist_partition: Mutex<Option<AssistPartition>>,
    assist_cooldown: Mutex<Option<AssistCooldown>>,
    assist_ttfb_ms: AtomicU64,
    startup: crate::startup::Startup,
    resume_byte: AtomicU64,
    /// The latest start request. An older warm still waiting for the index
    /// must not move the position a click has chosen since.
    start_request: AtomicU64,
    pending_resume: Mutex<Option<PendingResume>>,
    /// The request mpv opened at byte 0 during a resume: its reads are the
    /// container header, however long, not playback.
    head_gen: AtomicU64,
    fetch_rate: AtomicU64,
    /// Derived from the two rates above, recomputed by the control loop.
    ahead_blocks: AtomicU64,
    chunk: AtomicU64,
    /// How many sockets the stream appears to need, and the ceiling the pool
    /// may grow to. A 3 Mbps episode settles at one or two; a remux that needs
    /// more than the starting pool is given more sockets rather than being
    /// allowed to starve — the pool follows the stream, not the stream the pool.
    want_conns: AtomicU64,
    max_conns: usize,
    /// The container's cue index once it has been read. With it the read-ahead
    /// window is measured across real clusters (so VBR peaks are covered) and
    /// the playhead has a clock even though the cache only sees byte offsets.
    index: Mutex<Option<std::sync::Arc<SeekIndex>>>,
    // Preview seeks need video-only keyframes. Playback keeps its own grid.
    preview_index: std::sync::OnceLock<SeekIndex>,
    media_rate: Mutex<crate::media::Rate>,
    media_position: Mutex<Option<(f64, u64)>>,
    /// True when the file is small enough to cache in full. Read-ahead then
    /// earns disk as well as RAM, because all of it is going to be watched and
    /// the budget was chosen to hold it.
    whole: AtomicBool,
    slots: Mutex<usize>,
    slot_cvar: std::sync::Condvar,
    /// A1: hover prefetch. The newest hover wins; at most one dedicated
    /// request runs, and only on a slot nobody else is using.
    /// A6: no read-ahead before the client asks for a byte. The open is then
    /// exactly two origin requests (head + tail), whatever the pool size.
    read_started: AtomicBool,
    /// Z2 diagnostic: high-water mark of the global socket gate.
    conn_peak: AtomicUsize,
    /// X6: bytes fetched speculatively (hover and seek-grid), reported apart
    /// from waste so the 3 % budget is measured, not assumed.
    /// Start/seek time for the legacy unknown-bitrate window and settle guard.
    ramp_from: AtomicU64,
    /// Until this time (ms) after a seek the pool stays at one socket: a
    /// scrub sends the next seek within seconds, and extra stripes opened for
    /// the abandoned spot spent the spec O burst it needed (a 5.4 s wait).
    settle_until: AtomicU64,
    fill_stage: AtomicUsize,
    /// The media-seconds ahead target the tick is enforcing, in ms (0 until
    /// the first tick). Reported as `target_ahead_s`, so the app's throughput
    /// meter can tell a full window (idle by design) from a slow CDN.
    ahead_target_ms: AtomicU64,
    window_full: AtomicBool,
    spec_hover: AtomicU64,
    spec_grid: AtomicU64,
    prefetch: Mutex<Option<PrefetchJob>>,
    preheats: Mutex<VecDeque<Arc<Preheat>>>,
    prediction: Mutex<Prediction>,
    grid_requests: Mutex<VecDeque<f64>>,
    prefetch_gen: AtomicU64,
    prefetch_stamps: Mutex<Vec<u64>>,
    prefetch_spans: Mutex<VecDeque<u64>>,
    /// Bytes of each hover span as they arrive. A hover is only 300 ms, so the
    /// seek usually lands before a whole 1 MiB block exists; serving this
    /// partial buffer is what makes the first byte instant.
    hover: Mutex<VecDeque<(u64, Vec<u8>)>>,
}

/// Construction precedes Session::load, which is where the daemon first
/// tells us whether the user clicked Play or Resume. Reserve the head in
/// the stream table immediately, then select its one pump before dialing.
struct OpeningChoice {
    bounded: Arc<crate::streaming::Region>,
    selected: std::sync::mpsc::Sender<Arc<crate::streaming::Region>>,
}

fn can_grow_opening(priority: &crate::transport::Priority, must_stay_bounded: bool, stable: bool,
    head_len: u64, total: u64) -> bool {
    matches!(priority, crate::transport::Priority::Fixed(level) if *level >= 2)
        && !must_stay_bounded && stable && head_len > 0 && head_len < total
}

impl OpeningChoice {
    fn select(self, regions: &mut [Arc<crate::streaming::Region>], total: u64, grow: bool) {
        let mut selected = self.bounded;
        if grow && !selected.cancel.cancelled() {
            if let Some(slot) = regions.iter_mut().find(|r| Arc::ptr_eq(r, &selected)) {
                let media = Arc::new(crate::streaming::Region::new(0, total, false));
                // This is the parser's bounded demand, not permission to
                // consume the entire response before the player starts.
                media.demand_end.store(selected.limit.load(Ordering::Acquire), Ordering::Release);
                *slot = media.clone();
                selected.cancel.cancel();
                selected = media;
            }
        }
        let _ = self.selected.send(selected);
    }
}

#[derive(Clone, Copy)]
struct PendingResume {
    request: u64,
    time: f64,
    hint: u64,
    epoch: u64,
    version: u64,
    requested_at: std::time::Instant,
    scheduled: bool,
}

/// The urgent post-seek stream, owned by exactly one request generation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Urgent {
    off: u64,
    gen: u64,
}

impl Urgent {
    fn none() -> Urgent {
        Urgent { off: NO_URGENT, gen: 0 }
    }
}

/// What the urgent post-seek stream did for one client request.
enum Streamed {
    /// Not an unresolved seek: use the block loop.
    NotUrgent,
    /// `usize` bytes were pushed to the client.
    Bytes(usize),
    /// A newer request took over. This connection must stop: it no longer owns
    /// the playhead and must not disturb the new request's stream.
    Superseded,
    /// The client closed the connection; there is nobody left to serve.
    ClientGone,
    /// The origin stream failed; the block loop may still make progress.
    Failed(anyhow::Error),
}

/// Bridges a region's seek cancellation to the per-request cancellation that
/// the transport watches. Without this, a stream blocked in the origin budget
/// or connect path never sees a seek and keeps its waiter and connection
/// permit, so the urgent request waits behind work nobody will read.
struct CancelBridge {
    stop: Arc<AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl CancelBridge {
    fn spawn(parent: Arc<crate::transport::Cancellation>,
        child: Arc<crate::transport::Cancellation>) -> Self {
        Self::spawn_either(parent.clone(), parent, child)
    }

    fn spawn_epoch(shared: std::sync::Weak<Shared>, epoch: u64,
        child: Arc<crate::transport::Cancellation>) -> Self {
        let stop = Arc::new(AtomicBool::new(false));
        let flag = stop.clone();
        let thread = std::thread::spawn(move || {
            while !flag.load(Ordering::Acquire) {
                if child.cancelled() { return; }
                let cancelled = shared.upgrade().is_none_or(|shared|
                    shared.inner.stop.load(Ordering::Acquire)
                        || shared.epoch.load(Ordering::Acquire) != epoch);
                if cancelled { child.cancel(); return; }
                std::thread::park_timeout(std::time::Duration::from_millis(25));
            }
        });
        Self { stop, thread: Some(thread) }
    }

    /// Cancels `child` when either parent cancels. Workers pass their region
    /// and the cache's stop: a region already dropped from the stream list is
    /// not cancelled by teardown, and its budget wait held the drop for 5 s.
    fn spawn_either(parent: Arc<crate::transport::Cancellation>,
        other: Arc<crate::transport::Cancellation>,
        child: Arc<crate::transport::Cancellation>) -> Self {
        let stop = Arc::new(AtomicBool::new(false));
        let flag = stop.clone();
        let thread = std::thread::spawn(move || {
            while !flag.load(Ordering::Acquire) {
                if child.cancelled() { return; }
                if parent.cancelled() || other.cancelled() { child.cancel(); return; }
                std::thread::park_timeout(std::time::Duration::from_millis(25));
            }
        });
        Self { stop, thread: Some(thread) }
    }
}

impl Drop for CancelBridge {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(thread) = self.thread.take() {
            thread.thread().unpark();
            let _ = thread.join();
        }
    }
}

/// Result of one `read_at_stream` attempt, carrying the request generation so
/// the block loop can stop as soon as a newer request owns the playhead.
struct StreamAttempt {
    streamed: Streamed,
    gen: u64,
}

impl Shared {
    fn select_opening(&self, grow: bool) {
        let Some(choice) = self.opening_choice.lock().expect("opening choice").take() else { return; };
        let grow = grow && !self.read_started.load(Ordering::Acquire)
            && self.resume_byte.load(Ordering::Acquire) == 0 && !self.inner.stop.load(Ordering::Acquire);
        choice.select(&mut self.streams.regions.lock().expect("origin streams"), self.real_end(), grow);
    }

    fn watch_preparation(self: &Arc<Self>, cancel: Arc<crate::transport::Cancellation>) {
        self.spawn_worker(move |shared| {
            while !shared.inner.stop.load(Ordering::Acquire) {
                if cancel.cancelled() { shared.stop_session(); return; }
                if !shared.stop_timer(std::time::Duration::from_millis(25)) { return; }
            }
        });
    }

    fn stop_session(&self) {
        self.inner.stop.store(true, Ordering::Release);
        self.cancel_preheats();
        self.opening_choice.lock().expect("opening choice").take();
        let _ = self.proxy_accept_stop.shutdown(std::net::Shutdown::Both);
        self.stop_cancel.cancel();
        self.streams.cancel(true);
        self.inner.link.stop();
        self.signal();
        self.stop_wake.notify_all();
        self.cold_tx.lock().expect("cold sender").take();
        self.slot_cvar.notify_all();
        for client in self.proxy_clients.lock().expect("proxy clients").drain(..) {
            let _ = client.shutdown(std::net::Shutdown::Both);
        }
    }

    fn set_duration(&self, duration: f64) {
        let Some(bitrate) = media_bitrate(self.real_end(), duration) else { return; };
        self.playback_cap.store(u64::MAX, Ordering::Relaxed);
        self.steady_lead.store(0, Ordering::Relaxed);
        self.duration_us.store((duration * 1e6) as u64, Ordering::Relaxed);
        self.seed.store(bitrate, Ordering::Relaxed);
        self.bitrate.store(bitrate, Ordering::Relaxed);
        if let Some(index) = self.index.lock().expect("index").as_mut() {
            Arc::make_mut(index).duration_s = Some(duration);
        }
        let hot = self.hot_budget.blocks(bitrate, hot_ram_target(bitrate as f64 / 8.0), self.hover_held());
        self.resize_hot(hot);
        // Learning the true bitrate changes the time window, never the
        // disk allowance. A late header cannot undo a free-space reduction.
        self.ahead_blocks.store(self.watch_ahead_blocks().expect("known duration"), Ordering::Relaxed);
        println!("cache : duration {:.3}s, {:.3} Mbps, hot {} MiB", duration, bitrate as f64 / 1e6, hot);
        self.signal();
    }
    /// C2.1: has a newer request retired this read? Only a seek -- or the next
    /// GET on the playhead's own connection -- advances `req_gen`, so a probe
    /// or a parallel range is never "older" just because another reader
    /// arrived. This, not arrival order, decides who falls into `read_passive`.
    fn superseded(&self, generation: u64) -> bool {
        generation != 0 && generation != PARALLEL_GEN
            && (self.req_gen.load(Ordering::Acquire) != generation
                || self.withdrawn_gen.load(Ordering::Acquire) == generation)
    }

    /// True while this read is the one that owns the playhead: only such a
    /// read moves the cursor, extends a cached island, or advances `read_pos`.
    fn owns_playhead(&self, generation: u64) -> bool {
        generation != 0 && generation != PARALLEL_GEN
            && !self.superseded(generation)
    }

    fn origin_admission(&self, generation: u64) -> (u64, u64) {
        if generation == PARALLEL_GEN { (self.parallel_scope, 1) }
        else { (self.scope, generation) }
    }

    /// A growing zero-start body or indexed resume can beat mpv's first
    /// media GET. It already belongs to that first playhead, so give it
    /// the first nonzero generation and let an explicit seek withdraw it.
    /// Metadata and speculative work cannot supersede the playhead.
    fn stream_admission(&self, generation: u64, metadata: bool, priority: u8) -> (u64, u64) {
        let (scope, generation) = self.origin_admission(generation);
        (scope, if metadata || priority == 0 { 0 } else { generation.max(1) })
    }

    fn note_foreground(&self) {
        let url = self.inner.url_now();
        if let Ok(uri) = url.parse::<ureq::http::Uri>() {
            crate::origin::policy_for(self.scope).note_foreground(crate::origin::key(&uri),
                crate::origin::file_identity(&url));
        }
    }

    /// Forward reuse window: 1.5 s of measured fetch throughput, but never
    /// less than 16 MiB. A seek inside it reads the existing stream forward;
    /// behind the ring or beyond it cancels this stream and opens one new
    /// Range at the target.
    fn reuse_ahead(&self) -> u64 {
        reuse_gap_bytes(self.fetch_rate.load(Ordering::Relaxed))
    }

    /// Only for a confirmed, uncached playhead jump after startup. A
    /// stream can fall inside the 32 MiB join window yet take tens of
    /// seconds to reach the requested frame. Allow two seconds of measured
    /// transfer and at least one seek body. Keep a productive connection
    /// if its replacement would have to wait for a budget or cooldown.
    fn open_seek_reach(&self, start: u64, cursor: u64) -> Option<u64> {
        if !self.startup.frame_seen() || start <= cursor || self.throttled() ||
            self.duration_us.load(Ordering::Relaxed) == 0 { return None; }
        let rate = self.fetch_rate.load(Ordering::Relaxed);
        if rate == 0 { return None; }
        let reach = rate.saturating_mul(2).max(SEEK_BODY);
        if start - cursor <= reach || reach >= seek_join_ahead(self.reuse_ahead()) { return None; }
        let url = self.inner.url_now();
        let uri = url.parse::<ureq::http::Uri>().ok()?;
        crate::origin::policy_for(self.scope).can_replace_reader(self.scope,
            crate::origin::key(&uri), crate::origin::file_identity(&url)).then_some(reach)
    }

    fn stream_survives_seek(&self, region: &crate::streaming::Region, off: u64) -> bool {
        if off >= region.partition_end.load(Ordering::Acquire) { return false; }
        if region.read_ahead_waiting.load(Ordering::Acquire)
            && !region.awaiting_demand.load(Ordering::Acquire)
            && off >= region.position.load(Ordering::Acquire) { return false; }
        // The ring need not hold the target yet: a seek opens a stream at its
        // target, and mpv's follow-up index read lands a few MiB further on.
        // Joining keeps the one connection they share; cancelling it made the
        // second request open a fresh one and left the first with served=0.
        seek_joins_stream(region.metadata, region.cancel.cancelled(), region.start,
            region.position.load(Ordering::Relaxed), off,
            seek_join_ahead(self.reuse_ahead()))
    }

    /// True when a live region could still deliver this offset. Passive reads
    /// wait briefly only in that case; an offset no region covers (the usual
    /// state of an old range after a seek) goes straight to the origin.
    fn covered_now(&self, off: u64) -> bool {
        let ahead = self.reuse_ahead();
        self.streams.regions.lock().expect("origin streams").iter()
            .any(|region| !region.metadata && !region.cancel.cancelled()
                && region.pending_window(off, ahead))
    }

    #[cfg(test)]
    fn delivery_pending(&self, off: u64) -> bool {
        let ahead = self.reuse_ahead();
        self.streams.regions.lock().expect("origin streams").iter()
            .any(|region| stream_can_advance(region, off, ahead)
                && off < region.limit.load(Ordering::Acquire))
    }

    /// Walk actual half-open byte ranges, including unaligned edges. A
    /// partial cold block or a hover in the same block is not a cache hit
    /// for the bytes on either side of it. No disk reads on this path.
    fn resident_end(&self, off: u64, limit: u64) -> u64 {
        contiguous_end(off, limit.min(self.real_end()), |at| {
            let block = at / BLOCK;
            if let Some(end) = self.hot.lock().expect("hot").map.get(&block)
                .map(|(bytes, _)| (block * BLOCK).saturating_add(bytes.len() as u64))
                .filter(|&end| end > at) { return Some(end); }
            if let Some(end) = self.cold.span_end(at) { return Some(end); }
            if let Some(end) = self.passive_spans.lock().expect("passive spans").iter()
                .filter_map(|(start, span)| span.end_from(*start, at)
                    .filter(|_| self.span_current(span))).max() { return Some(end); }
            if !self.metadata_valid.load(Ordering::Acquire) { return None; }
            self.metadata_spans.lock().expect("metadata spans").iter()
                .filter_map(|(start, span)| span.end_from(*start, at)).max()
        })
    }

    fn cached_run_end(&self, off: u64) -> Option<u64> {
        let (_, hard) = self.window_bounds(0.0, 120.0);
        let end = self.resident_end(off, hard.max(off.saturating_add(1)));
        (end > off).then_some(end)
    }

    /// Start a missing continuation before writing the resident prefix.
    /// Longer runs are extended by continue_from_cache using the playback
    /// window. A resume header never owns a media continuation.
    fn eager_start(&self, start: u64, end: u64, tail: bool, generation: u64) -> Option<u64> {
        if tail && self.resume_head(start, generation) { return None; }
        let end = end.min(self.real_end());
        let limit = if tail { end } else { end.min(start.saturating_add(SEEK_BODY)) };
        let missing = self.resident_end(start, limit);
        (missing < limit).then_some(missing)
    }

    /// A seek may land inside a cached island. The client then drains it in
    /// silence while the next origin request waits for the island to end,
    /// which was a 21 s TTFB after a seek that took 0 ms. When the client is
    /// within 30 s of the run's end, open the continuation there now.
    fn continue_from_cache(&self, off: u64, remaining: u64, generation: u64) {
        let _request = self.request_gate.lock().expect("request gate");
        if let Some(end) = self.cached_continuation(off, remaining, generation) {
            let _ = self.start_stream(end, self.inner.total, false, false,
                std::time::Instant::now(), generation);
        }
    }

    fn cached_continuation(&self, off: u64, remaining: u64, generation: u64) -> Option<u64> {
        if remaining == 0 || (off < 2 * BLOCK && remaining <= 65536)
            || off >= self.inner.total || !self.owns_playhead(generation) { return None; }
        // mpv requests the whole file while it reads the container header
        // for a resume. This generation is metadata, even when the initial
        // bytes happen to be cached. A speculative continuation at 2 MiB
        // steals a connection from the actual resume cluster. Missing
        // header bytes still use the bounded metadata path in stream_at.
        if generation == self.head_gen.load(Ordering::Relaxed)
            && self.resume_head(off, generation) { return None; }
        let end = self.cached_run_end(off)?;
        if end.saturating_sub(off) >= remaining {
            if self.cold.index.lock().expect("cold index").preheated_at(off).is_some()
                || self.passive_spans.lock().expect("passive spans").iter().any(|(start, span)|
                    span.speculative.is_some() && *start < off.saturating_add(remaining)
                        && start.saturating_add(span.len() as u64) > off && self.span_current(span)) {
                return None;
            }
        }
        let (_, target) = self.window_bounds(0.0, 120.0);
        if end >= target.min(self.real_end()) { return None; }
        let bps = self.bitrate.load(Ordering::Relaxed).max(1);
        // The client drains the island at link speed, so waiting until it
        // reaches the edge adds the origin's TTFB to a stall. A run shorter
        // than the 120 s window is continued now, not when it runs out.
        if end.saturating_sub(off) >= bytes_for_seconds(bps, 120) || self.covered_now(end) { return None; }
        Some(end)
    }

    fn stream_at(&self, off: u64, metadata: bool, generation: u64) -> Result<Arc<crate::streaming::Region>> {
        let _request = self.request_gate.lock().expect("request gate");
        if !metadata && self.superseded(generation) {
            bail!("cache read superseded");
        }
        // A resume header read is fetched 8 MiB at a time: one block per
        // request spent the request budget on a 4 MB Matroska head.
        let span = if metadata && self.resume_head(off, generation) { 8 } else { 1 };
        let shared_demand = off.abs_diff(self.cursor.load(Ordering::Relaxed))
            <= seek_join_ahead(self.reuse_ahead());
        let limit = if metadata || generation == PARALLEL_GEN && !shared_demand {
            ((off / BLOCK + span) * BLOCK).min(self.inner.total) }
            else { self.inner.total };
        self.start_stream(off, limit, metadata, false, std::time::Instant::now(), generation)
    }

    /// Mark every stream whose range covers a client read as in use, whether
    /// the bytes came from its ring or from a cache tier it filled.
    fn touch_streams(&self, off: u64) {
        let now = crate::origin::now_ms();
        let reach = self.reuse_ahead();
        for region in self.streams.regions.lock().expect("origin streams").iter() {
            if off >= region.start
                && off <= region.position.load(Ordering::Acquire).saturating_add(reach) {
                region.last_use.store(now, Ordering::Relaxed);
            }
        }
    }

    fn demand_stream(&self, region: &crate::streaming::Region, off: u64, length: usize) {
        region.demand_end.fetch_max(off.saturating_add(length as u64)
            .min(self.real_end()), Ordering::Release);
        region.last_use.store(crate::origin::now_ms(), Ordering::Relaxed);
        self.signal();
    }

    /// A playback stream far behind the playhead that no reader has used for
    /// a while feeds nobody. Every pump target is measured from the cursor, so
    /// left alone it runs on toward the playhead: one resume header stream
    /// fetched 6 GB from the file start, filled the disk tier and held the
    /// stream slot while the playhead crawled on 1 MiB requests.
    fn stream_is_stale(&self, region: &crate::streaming::Region, position: u64) -> bool {
        self.stream_is_stale_at(region, position, crate::origin::now_ms())
    }

    fn stream_is_stale_at(&self, region: &crate::streaming::Region, position: u64, now: u64)
        -> bool {
        let cursor = self.cursor.load(Ordering::Relaxed);
        let idle = now.saturating_sub(region.last_use.load(Ordering::Relaxed));
        position.saturating_add(self.reuse_ahead()) < cursor && idle >= STALE_STREAM_MS
    }

    fn lowest_stream_gap(&self, off: u64) -> u64 {
        let ahead = seek_join_ahead(self.reuse_ahead());
        let cursor = self.cursor.load(Ordering::Acquire);
        // A near click can keep the older demand_start. Do not rewind a
        // continuation across a resident prefix just to fill that old gap.
        if cursor < off && off - cursor <= ahead && self.resident_end(cursor, off) == off {
            return off;
        }
        let mut gap = self.demand_start.load(Ordering::Acquire)
            .max(cursor.saturating_sub(ahead)).min(off);
        if off - gap > ahead { return off; }
        while gap < off {
            gap = self.resident_end(gap, off);
            if gap == off { return off; }
            let metadata_end = self.streams.regions.lock().expect("origin streams").iter()
                .filter(|region| region.metadata && !region.cancel.cancelled()
                    && region.error().is_none() && region.start <= gap)
                .map(|region| region.limit.load(Ordering::Acquire))
                .filter(|end| *end > gap).max();
            let Some(end) = metadata_end else { break; };
            gap = end.min(off);
        }
        // The read loop waits only for a stream whose ring is within
        // `pending_window` reach of `off`. Starting lower than that made it
        // reroute, cancel the new stream and redial the same gap until it gave
        // up with "no origin stream can serve" and cut the response short.
        // (reuse_ahead is >= 16 MiB, above the 2 MiB ring floor there.)
        if off - gap > self.reuse_ahead() { off } else { gap }
    }

    /// Register a region without starting its reader. Startup owns the
    /// opening response and pumps it through `receive_stream_response` so the
    /// head does not pay a second TTFB.
    pub(crate) fn register_stream(&self, off: u64, limit: u64, metadata: bool, speculative: bool)
        -> Result<Arc<crate::streaming::Region>> {
        Ok(self.register_stream_created(off, limit, metadata, speculative, false)?.0)
    }

    /// `true` when this call created the region and therefore owns starting
    /// its pump. A reused region already has a reader; spawning another one
    /// would duplicate the origin request.
    fn register_stream_created(&self, off: u64, limit: u64, metadata: bool, speculative: bool,
        parallel: bool)
        -> Result<(Arc<crate::streaming::Region>, bool)> {
        let mut regions = self.streams.regions.lock().expect("origin streams");
        if self.inner.stop.load(Ordering::Acquire) { bail!("cache stopped"); }
        self.release_cancelled_assist(&regions);
        let ahead = self.reuse_ahead();
        let reusable = regions.iter().find(|region| !region.cancel.cancelled()
            && if metadata || region.metadata { region.pending(off) }
            else { region.pending_window(off, ahead) || stream_awaits_demand(region, off, ahead) })
            .or_else(|| regions.iter().find(|region| !metadata && !speculative
                && stream_can_advance(region, off, ahead)));
        if let Some(region) = reusable {
            // Metadata bodies are bounded by their exact HTTP Range. Extending
            // the region past that bound would make the reader hit EOF and
            // report a short body; the following byte starts a fresh region.
            if !region.metadata {
                region.limit.fetch_max(limit.min(self.inner.total).min(region.partition_end.load(Ordering::Acquire)), Ordering::Release);
                if region.awaiting_demand.load(Ordering::Acquire) {
                    self.demand_stream(region, off, 65536);
                }
            }
            return Ok((region.clone(), false));
        }
        if off >= self.inner.total { bail!("read at EOF"); }
        if !metadata && !speculative && parallel && limit == self.inner.total {
            for region in regions.iter().filter(|region| !region.metadata
                && off < region.start && region.start - off <= ahead) {
                region.cancel.cancel();
            }
            regions.retain(|region| !region.cancel.cancelled() || region.metadata);
        }
        if !metadata && !speculative && !parallel {
            for region in regions.iter().filter(|region| !region.metadata) { region.cancel.cancel(); }
        }
        // Keep a region that is still waiting for its first byte: pending(position - 1)
        // is false before any byte lands, and a dropped waiter escaped both
        // CONN_CAP and teardown's cancel (a 5 s budget wait held the drop).
        regions.retain(|region| {
            let position = region.position.load(Ordering::Relaxed);
            region.pending(position.saturating_sub(1)) || region.pending(position)
        });
        if speculative && regions.len() >= 2 { bail!("speculative stream budget busy"); }
        if regions.len() >= CONN_CAP {
            if parallel { bail!("parallel stream budget busy"); }
            let cursor = self.cursor.load(Ordering::Acquire);
            let victim = regions.iter().enumerate().min_by_key(|(_, r)| {
                let rank = if !active_lane(r) { 0 }
                else if r.supply_assist && r.start > cursor { 1 }
                else if r.supply_assist || r.read_ahead_waiting.load(Ordering::Acquire) { 2 }
                else if r.metadata { 3 }
                else if r.start > cursor || r.limit.load(Ordering::Acquire) <= cursor { 4 }
                else { 5 };
                (rank, std::cmp::Reverse(r.start))
            }).map(|(i, _)| i).expect("full region table");
            regions.remove(victim).cancel.cancel();
            self.release_cancelled_assist(&regions);
        }
        let region = Arc::new(crate::streaming::Region::new(off, self.inner.total, metadata));
        region.limit.store(limit.min(self.inner.total), Ordering::Relaxed);
        regions.push(region.clone());
        Ok((region, true))
    }

    fn start_stream(&self, off: u64, limit: u64, metadata: bool, speculative: bool,
        requested_at: std::time::Instant, generation: u64)
        -> Result<Arc<crate::streaming::Region>> {
        self.start_stream_with_slice(off, limit, metadata, speculative, requested_at,
            generation, false)
    }

    fn start_stream_with_slice(&self, off: u64, limit: u64, metadata: bool, speculative: bool,
        requested_at: std::time::Instant, generation: u64, seek_slice: bool)
        -> Result<Arc<crate::streaming::Region>> {
        let ahead = self.reuse_ahead();
        let reusable = self.streams.regions.lock().expect("origin streams").iter()
            .any(|region| !region.cancel.cancelled()
                && if metadata || region.metadata { region.pending(off) }
                else { region.pending_window(off, ahead)
                    || !speculative && stream_awaits_demand(region, off, ahead)
                    || !speculative && stream_can_advance(region, off, ahead) });
        let off = if !metadata && !speculative
            && !reusable && limit == self.inner.total
            && off >= self.demand_start.load(Ordering::Acquire)
            && off < self.demand_end.load(Ordering::Acquire) {
            self.lowest_stream_gap(off)
        } else { off };
        let mut threads = self.stream_threads.lock().expect("stream threads");
        let (region, created) = self.register_stream_created(off, limit, metadata, speculative,
            generation == PARALLEL_GEN)?;
        if !created { return Ok(region); }
        let check_background = speculative && !metadata;
        let priority = crate::transport::priority();
        let seek_slice = seek_slice && priority > 0 && !speculative && !metadata
            && generation != PARALLEL_GEN && limit == self.inner.total;
        if check_background {
            let url = self.inner.url_now();
            let admitted = url.parse::<ureq::http::Uri>().ok().is_some_and(|uri|
                crate::origin::policy_for(self.scope).background_ready(self.scope,
                    crate::origin::key(&uri), crate::origin::file_identity(&url), generation));
            if !admitted {
                region.cancel.cancel();
                self.signal();
                bail!("speculative origin budget busy");
            }
        }
        // Head and Cues reads run beside playback and never move the playhead,
        // so they must not become the origin's newest generation. A Cues probe
        // 3 ms after mpv's head read made the policy refuse the head; that
        // read as origin_down, the app minted a link and nvp walked the
        // four-hop redirect again (53 s to first frame). Generation 0 is never
        // superseded and supersedes nothing.
        let generation = if metadata { 0 } else { generation };
        let shared = self.self_weak.get().and_then(std::sync::Weak::upgrade)
            .ok_or_else(|| anyhow::anyhow!("cache stopped"))?;
        let owned = region.clone();
        let mut index = 0;
        while index < threads.len() {
            if threads[index].is_finished() { let _ = threads.swap_remove(index).join(); }
            else { index += 1; }
        }
        threads.push(std::thread::spawn(move || {
            if speculative { crate::transport::background(|| shared.receive_stream(owned, requested_at, generation)); }
            else { crate::transport::scoped_priority(priority,
                || shared.receive_stream_with_slice(owned, requested_at, None, generation, seek_slice, None, None)); }
        }));
        Ok(region)
    }

    fn spawn_worker(self: &Arc<Self>, operation: impl FnOnce(Arc<Self>) + Send + 'static) {
        let mut threads = self.worker_threads.lock().expect("worker threads");
        if self.inner.stop.load(Ordering::Acquire) { return; }
        let mut index = 0;
        while index < threads.len() {
            if threads[index].is_finished() { let _ = threads.swap_remove(index).join(); }
            else { index += 1; }
        }
        let shared = self.clone();
        threads.push(std::thread::spawn(move || operation(shared)));
    }

    /// Read directly into the caller's storage. No live region, playhead
    /// change or origin fallback, including on an unaligned cold hit.
    fn read_resident(&self, off: u64, out: &mut [u8]) -> Option<usize> {
        self.read_passive_span(off, out)
            .or_else(|| self.read_metadata_span(off, out))
            .or_else(|| read_cached_block(&self.hot, &self.cold, off, out))
            .filter(|&n| n > 0)
    }

    fn read_cached_span(&self, off: u64, len: u64) -> Option<Vec<u8>> {
        let len = len.min(self.inner.total.saturating_sub(off));
        if len > 8 * BLOCK || self.resident_end(off, off + len) != off + len { return None; }
        // Metadata callers need ownership of the final result only.
        let mut bytes = vec![0; len as usize];
        let mut done = 0;
        while done < bytes.len() {
            done += self.read_resident(off + done as u64, &mut bytes[done..])?;
        }
        Some(bytes)
    }

    fn read_metadata_span(&self, off: u64, output: &mut [u8]) -> Option<usize> {
        if !self.metadata_valid.load(Ordering::Acquire) { return None; }
        let spans = self.metadata_spans.lock().expect("metadata spans");
        let (start, span) = spans.iter().find(|(start, span)|
            off >= *start && off - *start < span.len() as u64)?;
        Some(span.read((off - *start) as usize, output))
    }

    fn metadata_covers(&self, start: u64, end: u64) -> bool {
        if start >= end || end > self.real_end() || !self.metadata_valid.load(Ordering::Acquire) {
            return false;
        }
        let spans = self.metadata_spans.lock().expect("metadata spans");
        contiguous_end(start, end, |off| spans.iter()
            .filter_map(|(base, span)| span.end_from(*base, off)).max()) == end
    }

    fn metadata_permit(&self, region: &crate::streaming::Region)
        -> Option<std::sync::MutexGuard<'_, ()>> {
        let gate = if region.start == 0 { &self.opening_head_gate } else { &self.metadata_gate };
        loop {
            if region.cancel.cancelled() || self.inner.stop.load(Ordering::Acquire) { return None; }
            match gate.try_lock() {
                Ok(permit) => return Some(permit),
                Err(std::sync::TryLockError::WouldBlock) => {
                    if !self.wait(std::time::Duration::from_millis(50)) { return None; }
                }
                Err(std::sync::TryLockError::Poisoned(_)) => panic!("metadata gate"),
            }
        }
    }

    fn retain_metadata_span(&self, off: u64, bytes: Vec<u8>) {
        if bytes.is_empty() || bytes.len() > 32 * BLOCK as usize { return; }
        let span = ResidentSpan::metadata(&self.hot, off, bytes);
        self.install_metadata_span(off, span);
    }

    fn install_metadata_span(&self, off: u64, span: ResidentSpan) {
        if !self.metadata_valid.load(Ordering::Acquire) || span.len() == 0
            || span.len() > 32 * BLOCK as usize || off.checked_add(span.len() as u64)
                .is_none_or(|end| end > self.real_end()) { return; }
        let mut spans = self.metadata_spans.lock().expect("metadata spans");
        // Never replace a complete Cues+Tags response with its parser prefix.
        if spans.iter().any(|(start, bytes)| bytes.end_from(*start, off)
            .is_some_and(|end| end - off >= span.len() as u64)) { return; }
        spans.retain(|(start, _)| *start != off);
        while spans.iter().map(|(_, bytes)| bytes.len()).sum::<usize>() + span.len()
            > 32 * BLOCK as usize {
            if spans.is_empty() { return; }
            spans.remove(0);
        }
        spans.push((off, span));
        drop(spans);
        self.signal();
        // A metadata reader can be parked in policy.acquire. Wake it to
        // recheck coverage before a rate-limit deadline charges the GET.
        crate::origin::policy_for(self.scope).wake();
    }

    fn save_opening_head(&self, bytes: &[u8]) {
        if !self.metadata_valid.load(Ordering::Acquire) || bytes.len() as u64 > self.real_end() { return; }
        if self.duration_us.load(Ordering::Relaxed) == 0 {
            if let Some(duration) = index::parse_head_duration(bytes) { self.set_duration(duration); }
        }
        head_cache_save(&self.inner.dir, &self.inner.identity, "head", bytes);
    }

    fn persist_metadata(&self, off: u64, part: String, span: ResidentSpan, cues: bool) {
        let Some(shared) = self.self_weak.get().and_then(std::sync::Weak::upgrade) else { return; };
        let version = self.inner.link.version();
        shared.spawn_worker(move |s| {
            crate::resources::utility();
            if !s.metadata_valid.load(Ordering::Acquire) || s.inner.link.version() != version
                || off.checked_add(span.len() as u64).is_none_or(|end| end > s.real_end()) { return; }
            head_cache_write(&s.inner.dir, &s.inner.identity, &part, span.len(),
                span.chunks.iter().map(|chunk| chunk.as_slice()));
            if !cues { return; }
            let mut start = off;
            for bytes in &span.chunks {
                let mut bytes = bytes.as_slice();
                while !bytes.is_empty() {
                    if !s.metadata_valid.load(Ordering::Acquire) || s.inner.link.version() != version { return; }
                    let n = bytes.len().min((BLOCK - start % BLOCK) as usize);
                    s.write_span(start, &bytes[..n]);
                    if start.is_multiple_of(BLOCK) && complete_block(start / BLOCK, n, s.real_end()) {
                        s.insert_block(start / BLOCK, Arc::new(bytes[..n].to_vec()));
                    }
                    start += n as u64;
                    bytes = &bytes[n..];
                }
            }
        });
    }

    // The parser alone never advances demand_end. Once a client joins its
    // large EOF range, avoid extending the grace for another slow half MiB.
    // This only releases the existing reader to ordinary metadata admission.
    fn can_overlap_opening_footer(&self, footer: &crate::streaming::Region,
        remaining: u64, head_seconds_left: f64) -> bool {
        let total = self.real_end();
        if remaining < BLOCK / 2 || head_seconds_left <= 0.2
            || footer.limit.load(Ordering::Acquire) != total
            || !(2 * BLOCK..=TAIL_PROBE).contains(&total.saturating_sub(footer.start))
            || footer.demand_end.load(Ordering::Acquire) <= footer.start
            || !self.read_started.load(Ordering::Acquire) || self.startup.frame_seen()
            || footer.cancel.cancelled() { return false; }
        let Some(file) = self.validated_file() else { return false; };
        let Ok(uri) = file.url.parse::<ureq::http::Uri>() else { return false; };
        let policy = crate::origin::policy_for(self.scope);
        // Metadata uses ordinary pacing even on verified media hosts. Leave
        // a foreground slot and check both request and dial budgets.
        policy.busy_connections() < CONN_CAP - 1
            && policy.can_replace_reader(self.scope, crate::origin::key(&uri),
                crate::origin::file_identity(&file.url))
            && self.assist_generation(&file.file, self.epoch.load(Ordering::Acquire),
                AssistKind::Opening).is_ok()
    }

    /// A footer can usually reuse the header's socket. Allow a short grace
    /// period, extending it only if the measured header rate predicts it will
    /// finish within one second of the footer request.
    fn wait_for_header_reuse(&self, footer: &crate::streaming::Region) -> bool {
        use std::time::{Duration, Instant};
        let head = self.streams.regions.lock().expect("origin streams").iter()
            .find(|region| region.metadata && region.start == 0 && !region.cancel.cancelled()).cloned();
        let Some(head) = head else { return true; };
        let initial = head.position.load(Ordering::Acquire);
        let began = Instant::now();
        let mut overlap = None;
        while self.opening_head_gate.try_lock().is_err() {
            if footer.cancel.cancelled() || self.inner.stop.load(Ordering::Acquire) { return false; }
            if self.metadata_covers(footer.start, footer.limit.load(Ordering::Acquire).min(self.real_end())) {
                return true;
            }
            let elapsed = began.elapsed();
            if elapsed >= Duration::from_millis(200) {
                let position = head.position.load(Ordering::Acquire);
                let gained = position.saturating_sub(initial);
                let remaining = head.limit.load(Ordering::Acquire).saturating_sub(position);
                if elapsed >= Duration::from_secs(1) || gained == 0 { break; }
                let left = elapsed.as_secs_f64() * remaining as f64 / gained as f64;
                if elapsed.as_secs_f64() + left > 1.0 { break; }
                // Check shared capacity once, never on every body wakeup.
                if overlap.is_none() && footer.demand_end.load(Ordering::Acquire) > footer.start {
                    overlap = Some(self.can_overlap_opening_footer(footer, remaining, left));
                    if overlap == Some(true) { break; }
                }
            }
            if !self.wait(Duration::from_millis(10)) { return false; }
        }
        if began.elapsed() >= Duration::from_millis(200) {
            eprintln!("nvp: origin-header-reuse offset={} wait_ms={} head_pos={} demanded={} overlap={}",
                footer.start, began.elapsed().as_millis(), head.position.load(Ordering::Acquire),
                footer.demand_end.load(Ordering::Acquire) > footer.start, overlap == Some(true));
        }
        true
    }

    fn receive_stream(&self, region: Arc<crate::streaming::Region>,
        requested_at: std::time::Instant, generation: u64) {
        self.receive_stream_response(region, requested_at, None, generation);
    }

    fn withdraw_stream(&self, region: &crate::streaming::Region, position: u64, generation: u64) {
        // A cancelled optional lane never retires the working primary.
        // Nor may a pre-open with no client retire a future first GET.
        if !region.metadata && !region.supply_assist && self.owns_playhead(generation) {
            // A link swap or a replacement body can also cancel the old
            // token. Only the still-registered playback owner may retire
            // the client waiting on this particular admission.
            let regions = self.streams.regions.lock().expect("origin streams");
            if regions.iter().any(|r| std::ptr::eq(r.as_ref(), region))
                && (!region.cancel.cancelled() || !regions.iter().any(|r| !r.metadata && !r.supply_assist
                    && !std::ptr::eq(r.as_ref(), region) && active_lane(r) && r.pending(position))) {
                self.withdrawn_gen.fetch_max(generation, Ordering::Release);
            }
        }
        // Clear just this attempt. Other offsets have independent retry budgets.
        self.refetch.lock().expect("refetch guard").complete(position, position.saturating_add(1));
        region.cancel.cancel();
        self.signal();
    }

    fn wait_stream_retry(&self, retries: u32, obsolete: impl Fn() -> bool) -> bool {
        self.wait_retry_ms(idle_backoff_ms(retries), obsolete)
    }

    fn wait_retry_ms(&self, delay: u64, obsolete: impl Fn() -> bool) -> bool {
        let until = std::time::Instant::now() + std::time::Duration::from_millis(delay);
        loop {
            // Recheck even on the last wake. A replacement must never
            // donate its generation to the failed body's next Range.
            if obsolete() { return false; }
            let left = until.saturating_duration_since(std::time::Instant::now());
            if left.is_zero() { return true; }
            if !self.wait(left.min(std::time::Duration::from_millis(100))) { return false; }
        }
    }

    /// Pump one origin body into its region. `preopened` lets startup hand over
    /// the opening 206 it already has, so metadata is cut through without a
    /// second request. Metadata regions send a bounded Range; ordinary playback
    /// stays open-ended. Explicit far user seeks may start with a pooled slice.
    pub(crate) fn receive_stream_response(&self, region: Arc<crate::streaming::Region>,
        requested_at: std::time::Instant, preopened: Option<crate::metrics::Response>, generation: u64) {
        self.receive_stream_with_slice(region, requested_at, preopened, generation, false, None, None);
    }

    fn receive_stream_with_slice(&self, region: Arc<crate::streaming::Region>,
        requested_at: std::time::Instant, preopened: Option<crate::metrics::Response>, generation: u64,
        mut seek_slice: bool, assist: Option<AssistRequest<'_>>, mut opening_prefix: Option<u64>) {
        let assist_file = assist.map(|request| request.file);
        if region.metadata { crate::resources::utility(); } else { crate::resources::interactive(); }
        if self.inner.stop.load(Ordering::Acquire) || region.cancel.cancelled() { return; }
        let limit = region.limit.load(Ordering::Acquire).min(self.inner.total);
        if region.start >= limit {
            self.stream_failure(&region, "empty metadata span");
            region.cancel.cancel();
            return;
        }
        let span_key = metadata_span_part(region.start, limit);
        let mut metadata_bytes = Vec::new();
        if region.metadata {
            if self.metadata_valid.load(Ordering::Acquire) && !self.metadata_covers(region.start, limit) {
                if let Some(bytes) = head_cache_load_cues(&self.inner.dir, &self.inner.identity,
                    &span_key, region.start, limit - region.start, self.inner.total) {
                    self.retain_metadata_span(region.start, bytes);
                }
            }
            let limit = region.limit.load(Ordering::Acquire).min(self.inner.total);
            if limit > region.start && (self.metadata_covers(region.start, limit)
                || self.read_cached_span(region.start, limit - region.start).is_some()) {
                region.cancel.cancel();
                self.signal();
                return;
            }
        }
        let version = self.inner.link.version();
        let idle_ms = std::env::var("NVP_ORIGIN_IDLE_MS").ok()
            .and_then(|value| value.parse::<u64>().ok())
            .unwrap_or(8_000).clamp(1_000, 60_000);
        let bounded_head = preopened.is_some() && opening_prefix.is_some();
        let mut preopened = preopened;
        let mut position = region.start;
        let mut assembler = BlockAssembler::new(region.start, BLOCK);
        let prefix_end = ((region.start / BLOCK + 1) * BLOCK).min(self.inner.total);
        let mut prefix = if region.start.is_multiple_of(BLOCK) { Vec::new() }
            else { Vec::with_capacity((prefix_end - region.start) as usize) };
        let mut idle_retries = 0u32;
        let mut body_retries = 0u32;
        let mut transport_retries = 0u32;
        let mut server_retries = 0u32;
        loop {
            let mut retry_reason = None;
            if region.cancel.cancelled() || self.inner.stop.load(Ordering::Acquire)
                || self.inner.link.version() != version {
                self.refetch.lock().expect("refetch guard").clear();
                break;
            }
            let limit = region.limit.load(Ordering::Acquire).min(self.real_end());
            if position >= limit { break; }
            let slice = seek_slice && position < region.start.saturating_add(SEEK_BODY);
            let bounded_stream = slice || region.metadata
                || region.partition_end.load(Ordering::Acquire) != u64::MAX
                || generation == PARALLEL_GEN && limit < self.inner.total;
            let range_end = if slice { seek_slice_end(region.start, self.real_end()) - 1 }
                else if bounded_stream { limit - 1 }
                else { self.real_end().saturating_sub(1) };
            let remaining = range_end.saturating_sub(position) + 1;
            let response_start = position;
            // Serialize overlapping footer reads *before* they consume a
            // request. The opening head has its own gate and never holds
            // either gate while waiting for its (possibly warm) budget.
            let _footer_permit = if region.metadata && region.start != 0 && preopened.is_none() {
                let Some(permit) = self.metadata_permit(&region) else { return; };
                if self.metadata_covers(position, limit) || self.resident_end(position, limit) == limit {
                    region.cancel.cancel();
                    self.signal();
                    return;
                }
                Some(permit)
            } else { None };
            let mut route = match self.inner.routes.acquire(|| region.cancel.cancelled()
                || self.inner.stop.load(Ordering::Acquire) || self.inner.link.version() != version) {
                Ok(route) => route,
                Err(reason) => {
                    if reason != "origin route superseded" { self.stream_failure(&region, reason); }
                    region.cancel.cancel(); self.signal(); return;
                }
            };
            let url = route.url.clone();
            if assist_file.is_some_and(|file| !file.matches(&url, self.real_end()) || self.throttled()
                || now_secs() < self.cool_until.load(Ordering::Acquire)
                || !self.metadata_valid.load(Ordering::Acquire) || route.ticket.is_some()) {
                region.cancel.cancel();
                self.signal();
                return;
            }
            let node = url.parse::<ureq::http::Uri>().ok().map(|uri| crate::origin::key(&uri));
            let admitted = {
                let mut guard = self.refetch.lock().expect("refetch guard");
                guard.begin(position, remaining)
            };
            if !admitted {
                self.stream_failure(&region, "same origin range failed three times");
                region.cancel.cancel();
                return;
            }
            let attempt = Arc::new(crate::transport::Cancellation::default());
            let _bridge = CancelBridge::spawn_either(region.cancel.clone(),
                self.stop_cancel.clone(), attempt.clone());
            let _metadata_permit;
            let request_start = std::time::Instant::now();
            let priority = stream_request_priority(region.metadata, seek_slice, slice,
                crate::transport::priority());
            // A live body can span multiple adjacent GETs. Only adopt the
            // current owner for a continuation after delivering bytes. A
            // withdrawn setup must never retry under its replacement's id.
            let owner = if position > region.start && generation != PARALLEL_GEN {
                self.req_gen.load(Ordering::Acquire)
            } else { generation };
            let (origin_scope, origin_generation) = self.stream_admission(owner, region.metadata, priority);
            let playback_generation = if origin_scope == self.scope { origin_generation } else { 0 };
            let retry_obsolete = || region.cancel.cancelled() || self.stop_cancel.cancelled()
                || self.inner.stop.load(Ordering::Acquire) || self.inner.link.version() != version
                || !region.metadata && self.superseded(owner)
                || origin_generation != 0 && crate::origin::policy_for(origin_scope)
                    .is_superseded(origin_scope, origin_generation);
            let response = match preopened.take() {
                Some(response) => Ok(response),
                None => {
                    let range = if bounded_stream {
                        format!("bytes={}-{}", position, range_end)
                    } else {
                        format!("bytes={}-", position)
                    };
                    let agent = if priority > 0 { &self.seek_agent } else { &self.background_agent };
                    // A playing title's head and tail/Cues probe are foreground:
                    // mpv cannot demux anything, a resume included, before it
                    // has read the head. As background work the head queued
                    // behind the resume prefetch for the background budget
                    // (30.7 s on a resumed 28 GB remux) and mpv gave up.
                    // A Cues span may have arrived while this reader waited
                    // for route discovery or for a reusable head connection.
                    let _admission = region.metadata.then(crate::metrics::PreAdmission::begin);
                    if region.metadata {
                        if region.start != 0 && !self.wait_for_header_reuse(&region) { return; }
                        if self.metadata_covers(position, limit)
                            || self.read_cached_span(position, remaining).is_some() {
                            region.cancel.cancel();
                            self.signal();
                            return;
                        }
                        if let Some(node) = node {
                            let policy = crate::origin::policy_for(origin_scope);
                            let file = crate::origin::file_identity(&url);
                            if crate::transport::Priority::for_request(priority).admit(|level, changed|
                                policy.acquire(origin_scope, node, file, false, level == 0, level == 0, 0,
                                    || region.cancel.cancelled() || self.stop_cancel.cancelled() || changed()
                                        || self.metadata_covers(position, limit))
                            ).is_err() {
                                region.cancel.cancel();
                                self.signal();
                                return;
                            }
                        }
                        if region.start == 0 {
                            let Some(permit) = self.metadata_permit(&region) else { return; };
                            _metadata_permit = permit;
                        }
                        if self.metadata_covers(position, limit) {
                            region.cancel.cancel();
                            self.signal();
                            return;
                        }
                    }
                    let mut preadmit = region.metadata && node.is_some();
                    route.request(|url, discover| {
                        if region.cancel.cancelled() || self.stop_cancel.cancelled() {
                            return Err(ureq::Error::ConnectionFailed);
                        }
                        let mut builder = agent.get(url).header("Range", &range)
                            .header("Accept-Encoding", "identity")
                            .config().timeout_recv_response(Some(HEADER_TIMEOUT)).timeout_recv_body(None)
                            .timeout_global(None);
                        if discover || assist_file.is_some() { builder = builder.max_redirects(0); }
                        let request = builder.build();
                        let send = || crate::transport::scoped_priority(priority,
                            || crate::transport::scoped_scope(origin_scope,
                            || crate::transport::scoped_generation(origin_generation,
                                || crate::transport::without_seek_pause(
                                || crate::transport::owned(attempt.clone(),
                                    || crate::metrics::request_since(request, position, remaining, requested_at))))));
                        if std::mem::take(&mut preadmit) {
                            crate::transport::preadmitted_request(send)
                        } else { send() }
                    })
                }
            };
            let mut response = match response {
                Ok(response) => response,
                Err(ref error) if withdrawn_origin(error) || attempt.cancelled() || retry_obsolete() => {
                    // A seek_commit can leave req_gen unchanged. Do this before
                    // logging a retry, sleeping or acquiring another route.
                    let withdrawn = if self.inner.link.version() == version { playback_generation } else { 0 };
                    self.withdraw_stream(&region, position, withdrawn);
                    return;
                }
                Err(_) if assist_file.is_some() => {
                    // Give this optional range back without retrying
                    // connection setup in a loop.
                    region.cancel.cancel();
                    self.signal();
                    return;
                }
                Err(_) if !region.metadata && generation != PARALLEL_GEN
                    && !self.stream_survives_seek(&region, self.cursor.load(Ordering::Acquire)) => {
                    self.withdraw_stream(&region, position, 0);
                    return;
                }
                Err(_) => {
                    let blocked = node.and_then(|node| crate::origin::policy_for(origin_scope).status(node).0);
                    // ureq does not retry a pooled keep-alive socket the CDN
                    // already closed; that fails in ~1 ms with "Peer
                    // disconnected". Marking the origin down for it hung a
                    // resume's header read until the link changed. Retry on a
                    // fresh socket first; the refetch guard still bounds it.
                    if blocked.is_none() && transport_retries < 2 {
                        transport_retries += 1;
                        #[cfg(test)]
                        self.transport_retry_count.fetch_add(1, Ordering::Relaxed);
                        eprintln!("nvp: origin-transport-retry offset={position} try={transport_retries}");
                        let backoff = std::time::Duration::from_millis(150 * u64::from(transport_retries));
                        if !self.wait(backoff) { return; }
                        if attempt.cancelled() || retry_obsolete() {
                            self.withdraw_stream(&region, position, 0);
                            return;
                        }
                        continue;
                    }
                    let reason = blocked.unwrap_or("origin transport failed");
                    self.stream_failure(&region, reason);
                    route.failed(reason);
                    region.cancel.cancel();
                    return;
                }
            };
            if !route.current() || region.cancel.cancelled() || self.inner.link.version() != version {
                region.cancel.cancel(); self.signal(); return;
            }
            let status = response.status().as_u16();
            if self.provider_pressure(&response) {
                if assist_file.is_some() {
                    region.cancel.cancel();
                    self.signal();
                    return;
                }
                self.inner.link.notice_status(status);
                if attempt.cancelled() || retry_obsolete() {
                    self.withdraw_stream(&region, position, 0);
                    return;
                }
                self.refetch.lock().expect("refetch guard").complete(position, position.saturating_add(1));
                continue;
            }
            // A helper cannot correct the primary's length, repin the
            // route, or continue through a different response. Cancel
            // locally so a reader can reroute without waiting for a swap.
            if assist_file.is_some_and(|file| !file.accepts(&response, position, range_end + 1)
                || file.total != self.real_end() || !self.metadata_valid.load(Ordering::Acquire)) {
                region.cancel.cancel();
                self.signal();
                return;
            }
            // Setup may outlast the dip. Give an untouched range back now.
            // Once both bodies are active, only measured contention or a
            // failed/cancelled helper can revoke the provisional split.
            if let Some(primary) = assist.and_then(|r| r.primary).filter(|_| position == region.start) {
                let average = self.bitrate.load(Ordering::Relaxed).max(1) as f64 / 8.0;
                let index = self.index.lock().expect("index").clone();
                let required = buffer::scene_rate(index.as_deref(), primary.position.load(Ordering::Acquire), average);
                if recovered_before_body(primary, region.start, primary.speed(crate::origin::now_ms()), required) {
                    region.cancel.cancel();
                    self.signal();
                    eprintln!("nvp: origin-assist-cancel reason=recovered at={position} end={limit}");
                    return;
                }
            }
            if status != 206 && status != 200 {
                self.inner.link.notice_status(status);
                // Past the real end of a file whose size hint was wrong: learn
                // the size and end the stream there instead of failing it.
                if status == 416 {
                    if let Some(real) = range_total(&response) { self.learn_total(real); }
                    if let Some(reason) = *self.fatal_reason.lock().expect("fatal reason") { route.failed(reason); return; }
                    if position >= self.real_end() {
                        self.refetch.lock().expect("refetch guard").clear();
                        continue;
                    }
                }
                // An expired CDN token: drop the pin once, retry this range
                // through the redirector, and let that response re-pin.
                if attempt.cancelled() || retry_obsolete() {
                    self.withdraw_stream(&region, position, 0);
                    return;
                }
                if matches!(status, 403 | 410) && self.inner.unpin(&url) {
                    self.refetch.lock().expect("refetch guard").clear();
                    continue;
                }
                // A direct 403 expires just this signed URL. Never blacklist
                // a shared host needed to serve the renewed link.
                if let Some(delay) = transient_retry_ms(status, server_retries) {
                    server_retries += 1;
                    eprintln!("nvp: origin-status-retry status={status} offset={position} try={server_retries} delay_ms={delay}");
                    // Release the response and its socket before waiting.
                    drop(response);
                    if !self.wait_retry_ms(delay, || retry_obsolete() || !route.current()) {
                        self.withdraw_stream(&region, position, 0);
                        return;
                    }
                    continue;
                }
                self.stream_failure(&region, "origin did not return media");
                route.failed("origin did not return media");
                region.cancel.cancel();
                return;
            }
            self.origin_heals.store(0, Ordering::Relaxed);
            transport_retries = 0;
            server_retries = 0;
            if let Some(real) = range_total(&response) {
                self.learn_total(real);
            } else if opening_prefix.is_some() && position == 0 && status == 200
                && !response.headers().contains_key("content-encoding") {
                // A whole-file answer at zero can also reveal a placeholder.
                if let Some(real) = response.body().content_length() { self.learn_total(real); }
            }
            if let Some(reason) = *self.fatal_reason.lock().expect("fatal reason") { route.failed(reason); return; }
            if let Err(mismatch) = check_range(&response, position) {
                eprintln!("nvp: origin-range-mismatch {mismatch}");
                self.stream_failure(&region, "origin range mismatch");
                route.failed("origin range mismatch");
                region.cancel.cancel();
                return;
            }
            let declared = response.body().content_length().unwrap_or(remaining);
            if declared == 0 {
                self.stream_failure(&region, "empty origin body");
                region.cancel.cancel();
                return;
            }
            let capped = if opening_prefix.is_some() && position == 0 && status == 206
                && !bounded_stream && original_representation(response.headers()) {
                response.headers().get("content-range").and_then(|v| v.to_str().ok())
                    .and_then(|range| capped_opening_end(range, response.body().content_length(), self.real_end()))
            } else { None };
            let response_end = capped.unwrap_or_else(|| range_end.saturating_add(1));
            if !route.ready(&response) { region.cancel.cancel(); self.signal(); return; }
            let media = (!region.metadata && !region.supply_assist && !slice
                && (generation != PARALLEL_GEN || limit == self.inner.total))
                .then(|| AssistFile::verified_response(&response)).flatten()
                .filter(|file| file.total == self.real_end());
            let mut filling = false;
            let mut payload_rate = buffer::PayloadRate::default();
            let mut sample_setup = media.is_some() || assist_file.is_some();
            let mut completed = (bounded_stream && !region.metadata && declared == remaining
                && remaining <= PASSIVE_CHUNK && !region.supply_assist)
                .then(|| ResponseCapture::new(response_start, remaining));
            let mut body = response.reader();
            let last = Arc::new(AtomicU64::new(crate::origin::now_ms()));
            let (stop, stopped) = std::sync::mpsc::channel::<()>();
            let timed_out = Arc::new(AtomicBool::new(false));
            let reading = Arc::new(AtomicBool::new(false));
            let watchdog = {
                let parent = region.cancel.clone();
                let attempt = attempt.clone();
                let last = last.clone();
                let timed_out = timed_out.clone();
                let reading = reading.clone();
                std::thread::spawn(move || loop {
                    if parent.cancelled() { attempt.cancel(); return; }
                    if idle_expired(reading.load(Ordering::Acquire), crate::origin::now_ms(),
                        last.load(Ordering::Relaxed), idle_ms) {
                        timed_out.store(true, Ordering::Release);
                        eprintln!("nvp: origin-idle-shutdown permits_held={} live={}",
                            crate::origin::policy().held_connections(),
                            crate::transport::budget().live());
                        attempt.cancel();
                        return;
                    }
                    // Dropping the sender also wakes us on an early unwind.
                    if !matches!(stopped.recv_timeout(std::time::Duration::from_millis(100)),
                        Err(std::sync::mpsc::RecvTimeoutError::Timeout)) { return; }
                })
            };
            let mut output = [0u8; 65536];
            // If a split shortens a read already on the wire, preserve its
            // surplus until we know whether the split will be rolled back.
            let mut surplus = 0usize;
            let mut probe = assist.map(|request| request.probe).unwrap_or_default();
            let mut parked_at = u64::MAX;
            let mut park_logged = 0u64;
            let mut resume_starved = false;
            loop {
                if region.cancel.cancelled() || self.inner.stop.load(Ordering::Acquire)
                    || self.inner.link.version() != version { break; }
                let limit = region.limit.load(Ordering::Acquire).min(region.partition_end.load(Ordering::Acquire))
                    .min(response_end).min(self.real_end());
                if position >= limit {
                    if !region.metadata && !region.supply_assist && position < response_end
                        && position < self.real_end() && self.wait_at_split(&region, position) { continue; }
                    break;
                }
                let shared_playback = generation != PARALLEL_GEN || limit == self.inner.total;
                if !region.metadata && shared_playback && self.stream_is_stale(&region, position) {
                    eprintln!("nvp: origin-stale pos={position} cursor={}",
                        self.cursor.load(Ordering::Relaxed));
                    region.cancel.cancel();
                    self.signal();
                    break;
                }
                if !region.metadata && shared_playback {
                    let cursor = self.cursor.load(Ordering::Relaxed);
                    let target = self.pump_target(cursor, self.watch_ahead_blocks());
                    let demand = region.demand_end.load(Ordering::Acquire);
                    if pump_should_park(region.position.load(Ordering::Acquire), target, cursor, demand) {
                        // Steady playback re-parks every few hundred ms; one
                        // line per 10 s keeps an evening's log readable.
                        if parked_at != position
                            && crate::origin::now_ms().saturating_sub(park_logged) >= 10_000 {
                            park_logged = crate::origin::now_ms();
                            eprintln!("nvp: origin-park pos={position} target={target} cursor={cursor} ahead={}",
                                self.ahead_blocks.load(Ordering::Relaxed));
                        }
                        parked_at = position;
                        probe.reset();
                        payload_rate = buffer::PayloadRate::default();
                        region.forget_speed();
                        self.stop_measuring(&region, &mut filling);
                        sample_setup = false;
                        if !self.wait(std::time::Duration::from_millis(100)) { break; }
                        continue;
                    }
                    parked_at = u64::MAX;
                }
                if !self.startup.frame_seen() && !region.metadata && shared_playback {
                    let ahead = if self.request_span.load(Ordering::Relaxed) >= 8 * BLOCK {
                        8 * BLOCK
                    } else { 4 * BLOCK };
                    // A warm may start just before its estimated playhead.
                    // Count that prefix against the same pre-play byte limit.
                    let cursor = if generation == 0 && !self.read_started.load(Ordering::Acquire) {
                        region.start
                    } else { self.cursor.load(Ordering::Relaxed) };
                    let ceiling = region.start.max(cursor).saturating_add(ahead)
                        .max(self.demand_end.load(Ordering::Acquire))
                        .max(region.demand_end.load(Ordering::Acquire));
                    if position >= ceiling {
                        probe.reset();
                        payload_rate = buffer::PayloadRate::default();
                        region.forget_speed();
                        self.stop_measuring(&region, &mut filling);
                        sample_setup = false;
                        if !self.wait(std::time::Duration::from_millis(100)) { break; }
                        continue;
                    }
                }
                // An HTTP body can keep returning a few KiB per second forever.
                // Close only that body. The proxy, stream ring and partial block
                // stay alive, so the next Range starts at exactly this byte.
                // A lane of a split file crawls the same way; only the one under
                // the playhead passes `resume_starved_reader`.
                let lane = region.partition_end.load(Ordering::Acquire) != u64::MAX;
                if status == 206 && (!bounded_stream || lane) && !slice && !region.metadata
                    && generation != PARALLEL_GEN && position > response_start
                    && self.starvation.pending()
                    && self.resume_starved_reader(&url, position, limit)
                {
                    resume_starved = true;
                    break;
                }
                let want = output.len().min((limit - position) as usize);
                let first_payload = !filling;
                if first_payload {
                    if let Some(file) = &media {
                        self.start_measuring(&region, file.clone());
                        filling = true;
                    }
                }
                last.store(crate::origin::now_ms(), Ordering::Relaxed);
                reading.store(true, Ordering::Release);
                let result = if surplus > 0 { Ok(std::mem::take(&mut surplus)) } else {
                    crate::transport::owned(attempt.clone(), || body.read(&mut output[..want]))
                };
                reading.store(false, Ordering::Release);
                let amount = match result {
                    Ok(0) => {
                        if position <= range_end && !timed_out.load(Ordering::Acquire) {
                            retry_reason = Some("short origin body");
                        }
                        break;
                    }
                    Ok(amount) => amount,
                    Err(_) if region.cancel.cancelled() => break,
                    Err(error) if !timed_out.load(Ordering::Acquire)
                        && (withdrawn_io(&error) || attempt.cancelled() || retry_obsolete()) => {
                        self.withdraw_stream(&region, position, playback_generation);
                        break;
                    }
                    Err(_) => {
                        if !timed_out.load(Ordering::Acquire) {
                            retry_reason = Some("origin body failed");
                        }
                        break;
                    }
                };
                // A zero-delivery handoff may have retired this read while
                // it was blocked. Never publish across the new boundary.
                if region.cancel.cancelled() || self.inner.stop.load(Ordering::Acquire)
                    || self.inner.link.version() != version { break; }
                let received = amount;
                let amount = received.min(region.limit.load(Ordering::Acquire)
                    .min(region.partition_end.load(Ordering::Acquire)).min(self.real_end())
                    .saturating_sub(position) as usize);
                if amount == 0 { surplus = received; continue; }
                if sample_setup {
                    self.assist_ttfb_ms.store(request_start.elapsed().as_millis() as u64, Ordering::Relaxed);
                    sample_setup = false;
                }
                last.store(crate::origin::now_ms(), Ordering::Relaxed);
                if let Some(want) = opening_prefix {
                    let want = want.min(self.real_end());
                    let n = amount.min(want.saturating_sub(position) as usize);
                    if metadata_bytes.is_empty() { metadata_bytes.reserve_exact(want as usize); }
                    metadata_bytes.extend_from_slice(&output[..n]);
                    if metadata_bytes.len() as u64 == want {
                        opening_prefix = None;
                        let bytes = std::mem::take(&mut metadata_bytes);
                        if let Some(shared) = self.self_weak.get().and_then(std::sync::Weak::upgrade) {
                            shared.spawn_worker(move |s| {
                                crate::resources::utility();
                                if s.inner.link.version() == version { s.save_opening_head(&bytes); }
                            });
                        }
                    }
                } else if region.metadata && limit - region.start <= 8 * BLOCK {
                    if metadata_bytes.is_empty() {
                        metadata_bytes.reserve_exact((limit - region.start) as usize);
                    }
                    metadata_bytes.extend_from_slice(&output[..amount]);
                }
                if let Some(capture) = &mut completed { capture.prefix(&output[..amount]); }
                self.startup.mark(0);
                assembler.push_recycling(&output[..amount], |block, data| {
                    let bytes = Arc::new(data);
                    if let Some(capture) = &mut completed { capture.block(block, &bytes); }
                    self.insert_stream_block(block, bytes)
                });
                if region.start % BLOCK != 0 && position < prefix_end {
                    let prefix_amount = amount.min((prefix_end - position) as usize);
                    prefix.extend_from_slice(&output[..prefix_amount]);
                    if position + prefix_amount as u64 == prefix_end {
                        let bytes = Arc::new(std::mem::take(&mut prefix));
                        if !region.metadata {
                            // A shared-link successor also starts mid-block.
                            // Keep this one suffix readable after the ring
                            // rolls, including on a read-only disk.
                            let mut span = ResidentSpan::default();
                            span.push(bytes.clone());
                            self.retain_passive_span(region.start, span);
                        }
                        self.queue_span(region.start, bytes);
                    }
                }
                region.publish(position, &output[..amount]);
                if media.is_some() && first_payload {
                    self.note_first_payload(&region, crate::origin::now_ms());
                }
                self.refetch.lock().expect("refetch guard").complete(position, position + amount as u64);
                position += amount as u64;
                if media.is_some() && region.partition_end.load(Ordering::Acquire) == u64::MAX {
                    let now = crate::origin::now_ms();
                    if let Some(rate) = payload_rate.note(now, position) {
                        *self.primary_supply.lock().expect("primary supply") = Some(buffer::Supply {
                            stream: Arc::downgrade(&region), epoch: self.epoch.load(Ordering::Acquire),
                            at: now, rate,
                        });
                    }
                }
                if amount < received {
                    output.copy_within(amount..received, 0);
                    surplus = received - amount;
                }
                if slice && position > range_end {
                    region.awaiting_demand.store(true, Ordering::Release);
                    region.read_ahead_waiting.store(true, Ordering::Release);
                }
                idle_retries = 0;
                self.fetched.fetch_add(amount as u64, Ordering::Relaxed);
                self.signal();
                if let Some(request) = assist {
                    if let Some(primary) = request.primary {
                        let now = crate::origin::now_ms();
                        let front = primary.position.load(Ordering::Acquire);
                        if !active_lane(primary) || primary.awaiting_demand.load(Ordering::Acquire)
                            || primary.read_ahead_waiting.load(Ordering::Acquire) {
                            probe.reset();
                        } else if position < limit {
                            match probe.payload(now, front, region.start, position) {
                                buffer::AssistLink::Independent if priority > 0 => {
                                    self.confirm_independent(&region, request.epoch, probe);
                                }
                                buffer::AssistLink::Shared if primary.speed(now).is_some() && route.current() => {
                                    if let Some(host) = node {
                                        // Whole blocks are already hot or on disk. Pin just
                                        // the final partial block, never a helper-sized Vec.
                                        let edge = if !prefix.is_empty() { &prefix } else { &assembler.buf };
                                        let prefix = (!edge.is_empty()).then(|| {
                                            let mut span = ResidentSpan::default();
                                            span.push(Arc::new(edge.clone()));
                                            span
                                        });
                                        if self.cancel_shared_assist(&region, request.epoch, host,
                                            route.revision, now, prefix) {
                                            eprintln!("nvp: origin-assist-cancel reason=shared-link at={position} primary={front}");
                                            break;
                                        }
                                    }
                                }
                                _ => {}
                            }
                        }
                    }
                }
            }
            self.stop_measuring(&region, &mut filling);
            region.forget_speed();
            let drained = (bounded_stream || capped.is_some()) && position == response_end
                && declared == response_end.saturating_sub(response_start) && !region.cancel.cancelled()
                && !timed_out.load(Ordering::Acquire)
                && {
                    last.store(crate::origin::now_ms(), Ordering::Relaxed);
                    reading.store(true, Ordering::Release);
                    let result = crate::transport::owned(attempt.clone(), || body.read(&mut output[..1]));
                    reading.store(false, Ordering::Release);
                    result.is_ok_and(|amount| amount == 0)
                };
            drop(stop);
            if !drained { attempt.cancel(); }
            drop(body);
            drop(response);
            let _ = watchdog.join();
            // Publish before releasing the footer permit or scheduling any
            // disk work. A corrected listing is complete at the real end.
            if region.metadata && self.metadata_valid.load(Ordering::Acquire)
                && position == region.limit.load(Ordering::Acquire).min(self.real_end())
                && !region.cancel.cancelled() && self.inner.link.version() == version
                && !metadata_bytes.is_empty() && metadata_bytes.len() as u64 == position - region.start {
                let span = ResidentSpan::metadata(&self.hot, region.start, std::mem::take(&mut metadata_bytes));
                self.install_metadata_span(region.start, span.clone());
                self.persist_metadata(region.start, metadata_span_part(region.start, position), span, false);
            }
            if position.saturating_sub(response_start) == remaining {
                if let Some(span) = completed.and_then(|capture| capture.finish(&assembler.buf)) {
                    self.retain_passive_span(response_start, span);
                }
            }
            if region.cancel.cancelled() || self.inner.stop.load(Ordering::Acquire)
                || self.inner.link.version() != version {
                self.refetch.lock().expect("refetch guard").clear();
                break;
            }
            if !region.metadata && !slice && position == region.partition_end.load(Ordering::Acquire)
                && position == region.limit.load(Ordering::Acquire) && position < self.real_end()
                && (drained || !bounded_stream) && route.current() {
                // The opening split can be inside a block. Keep its exact
                // prefix readable when the completed primary leaves the
                // stream table. The helper owns and saves the suffix.
                if !region.supply_assist && !position.is_multiple_of(BLOCK) {
                    let edge = if prefix.is_empty() { &mut assembler.buf } else { &mut prefix };
                    if !edge.is_empty() {
                        let start = position - edge.len() as u64;
                        let mut span = ResidentSpan::default();
                        span.push(Arc::new(std::mem::take(edge)));
                        self.retain_passive_span(start, span);
                    }
                }
                // A bounded response has reached EOF and its socket is back
                // in the pool. An open-ended response cut at a provisional
                // split had to close first. Never wait here for the peer.
                if let Some(file) = assist_file.or(media.as_ref()) {
                    self.advance_partition(&region, file, route.revision, crate::origin::now_ms());
                }
                break;
            }
            if (resume_starved || retry_reason.is_some() || timed_out.load(Ordering::Acquire)
                || capped == Some(position) && !drained) && retry_obsolete() {
                self.withdraw_stream(&region, position, 0);
                return;
            }
            if resume_starved {
                eprintln!("nvp: origin-reopen reason=decoder-starved offset={position}");
                continue;
            }
            let completed_head = capped == Some(position);
            if completed_head && !drained { retry_reason = Some("invalid capped opening body"); }
            if completed_head && drained && !bounded_head { continue; }
            // A previously opened, bounded size probe can now be the
            // playback primary. It still needs explicit demand to spend
            // a second GET beyond its original end.
            if drained && (slice || bounded_head && completed_head) {
                region.awaiting_demand.store(true, Ordering::Release);
                region.read_ahead_waiting.store(true, Ordering::Release);
                self.signal();
                while region.demand_end.load(Ordering::Acquire) <= position {
                    if region.cancel.cancelled() || self.inner.stop.load(Ordering::Acquire)
                        || self.inner.link.version() != version { return; }
                    if !self.wait(std::time::Duration::from_millis(100)) { return; }
                }
                seek_slice = false;
                region.read_ahead_waiting.store(false, Ordering::Release);
                region.awaiting_demand.store(false, Ordering::Release);
                continue;
            }
            if assist.is_some_and(|request| request.primary.is_some())
                && (retry_reason.is_some() || timed_out.load(Ordering::Acquire)) {
                // Retrying a failed optional lane would strand the live
                // primary at its provisional boundary during backoff.
                region.cancel.cancel();
                self.finish_assist(&region);
                return;
            }
            if let Some(reason) = retry_reason {
                body_retries += 1;
                if body_retries >= 3 {
                    self.stream_failure(&region, reason);
                    region.cancel.cancel();
                    return;
                }
                eprintln!("nvp: origin-body-retry offset={position} reason={reason} try={body_retries}");
                if !self.wait_stream_retry(body_retries, retry_obsolete) {
                    self.withdraw_stream(&region, position, 0);
                    return;
                }
                continue;
            }
            if !timed_out.load(Ordering::Acquire) { break; }
            if position >= region.limit.load(Ordering::Acquire).min(self.real_end()) { break; }
            idle_retries += 1;
            if idle_retries >= 3 {
                self.stream_failure(&region, "origin idle timeout");
                region.cancel.cancel();
                return;
            }
            eprintln!("nvp: origin-idle-timeout offset={position} idle_ms={idle_ms}");
            if !self.wait_stream_retry(idle_retries, retry_obsolete) {
                self.withdraw_stream(&region, position, 0);
                return;
            }
        }
        assembler.finish(self.real_end(), |block, data| self.insert_block(block, Arc::new(data)));
        if region.metadata && region.start > 0 { self.startup.mark(1); }
        if position >= self.real_end() {
            self.fetch_ok.fetch_add(1, Ordering::Relaxed);
        } else {
            // A pump that stops short of the file end never restarts. Without
            // this, a limit extended just after it broke out (stream_can_advance)
            // left a live-looking region with no reader, and the waiter hung.
            // Resident ring bytes are still served: `pending` checks them first.
            region.cancel.cancel();
        }
        self.signal();
    }

    fn stream_failure(&self, region: &crate::streaming::Region, reason: &'static str) {
        if region.cancel.cancelled() || self.inner.stop.load(Ordering::Acquire) {
            self.signal();
            return;
        }
        region.fail(reason);
        if region.supply_assist && self.cursor.load(Ordering::Acquire) < region.start {
            // The ordinary playhead may still have bytes. An optional future
            // range failing should not terminate the user's working stream.
            // Any actual provider cooldown was already recorded by the caller.
            region.cancel.cancel();
            self.signal();
            return;
        }
        let first = self.origin_reason.lock().expect("origin reason").replace(reason).is_none();
        self.fetch_fail.fetch_add(1, Ordering::Relaxed);
        if first {
            eprintln!("nvp: origin_down reason={reason}");
            let heals = self.origin_heals.load(Ordering::Relaxed).min(4);
            let backoff = std::time::Duration::from_secs((2u64 << heals).min(30));
            *self.origin_heal_at.lock().expect("origin heal") = Some(std::time::Instant::now() + backoff);
            self.inner.link.origin_down(reason);
        }
        self.signal();
    }

    /// Where the file really ends. The app's size hint (videoSize) can belong
    /// to another file in a pack: a 16.96 GB file hinted as 91.8 GB made the
    /// stream run past the real end into a 416, which hung mpv's read.
    fn real_end(&self) -> u64 {
        self.real_total.load(Ordering::Relaxed).min(self.inner.total)
    }

    /// Record the origin's own length (Content-Range `/N`) and save it so the
    /// next open of this title starts with the right size.
    fn learn_total(&self, real: u64) {
        if self.size_hint.is_some_and(|hint| placeholder_size(real, hint)) {
            let first = self.fatal_reason.lock().expect("fatal reason")
                .replace(PLACEHOLDER_SOURCE).is_none();
            *self.origin_reason.lock().expect("origin reason") = Some(PLACEHOLDER_SOURCE);
            *self.origin_heal_at.lock().expect("origin heal") = None;
            self.streams.cancel(true);
            self.epoch.fetch_add(1, Ordering::Release);
            if first {
                eprintln!("nvp: source-size-rejected real={real} hinted={}", self.size_hint.unwrap());
                let info = Origin { len: real, ctype: self.inner.ctype.clone(),
                    unstable: false, measured: true, negative: Some(NegativeMeasurement::new(
                        self.inner.measurement_tag.lock().expect("measurement tag").clone())) };
                if let Ok(bytes) = serde_json::to_vec(&info) {
                    head_cache_save(&self.inner.dir, &self.inner.identity, "metadata-v2", &bytes);
                }
                self.inner.link.origin_down(PLACEHOLDER_SOURCE);
            }
            self.stop_session();
            return;
        }
        if real == 0 { return; }
        // Confirm only after the length itself is visible to other threads.
        if real == self.inner.total {
            if !self.size_confirmed.swap(true, Ordering::Release) { self.signal(); }
            return;
        }
        let earlier = self.real_total.swap(real, Ordering::Relaxed);
        if !self.size_confirmed.swap(true, Ordering::Release) { self.signal(); }
        if earlier == real { return; }
        // A wrong listing size does not change the file: every byte so far came
        // from this origin, so index spans inside the real length still hold.
        // Only a file that differs from its own earlier measurement is suspect.
        let changed = self.inner.measured || earlier != u64::MAX;
        if changed { self.metadata_valid.store(false, Ordering::Release); }
        self.metadata_spans.lock().expect("metadata spans").retain(|(start, span)|
            !changed && start.saturating_add(span.len() as u64) <= real);
        eprintln!("nvp: origin-size real={real} hinted={} keeps_index={}", self.inner.total, !changed as u8);
        let info = Origin { len: real, ctype: self.inner.ctype.clone(), unstable: changed, measured: true, negative: None };
        if let Ok(bytes) = serde_json::to_vec(&info) {
            head_cache_save(&self.inner.dir, &self.inner.identity, "metadata-v2", &bytes);
        }
        // The bitrate was sized from the hint (84 Mbps instead of 15.6): every
        // window, park target and time->byte guess was 5x too far.
        let duration_us = self.duration_us.load(Ordering::Relaxed);
        if real < self.inner.total && duration_us > 0 { self.set_duration(duration_us as f64 / 1e6); }
        self.signal();
    }

    /// Bytes missing from the end of the file: its own container header claims
    /// more than the origin confirmed. A listing size alone proves nothing.
    fn truncated_bytes(&self) -> u64 {
        if !self.size_confirmed.load(Ordering::Acquire) { return 0; }
        let real = match self.real_total.load(Ordering::Relaxed) {
            u64::MAX => self.inner.total,
            real => real,
        };
        // A header a few bytes off is sloppy muxing, not a broken download.
        let missing = self.declared_end.load(Ordering::Acquire).saturating_sub(real);
        if missing > 64 * 1024 { missing } else { 0 }
    }

    /// A refused read past the end used to be silent, which hid a resume that
    /// seeked into bytes the listing promised and the origin never had.
    fn unsatisfied_range(&self, out: &mut impl Write, range: Option<&str>, total: u64) -> Result<()> {
        let start = range.and_then(|v| v.strip_prefix("bytes="))
            .and_then(|v| v.split_once('-')).and_then(|(start, _)| start.trim().parse::<u64>().ok())
            .unwrap_or(total);
        eprintln!("nvp: client-416 start={start} real_end={total} advertised={total} missing={}",
            self.truncated_bytes());
        write!(out, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{total}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")?;
        Ok(())
    }

    /// One line per live media socket while the player is waiting for bytes.
    fn log_starved_lanes(&self, now: u64) {
        let mut supply = Some(0u64);
        let mut lanes = 0;
        // Never write to a pipe while readers may need the stream table.
        let live: Vec<_> = self.streams.regions.lock().expect("origin streams").iter()
            .filter(|lane| !lane.metadata && !lane.cancel.cancelled()).cloned().collect();
        for lane in live {
            let position = lane.position.load(Ordering::Acquire);
            // Waiting for the first byte of a new request is not throughput.
            // This diagnostic starts on the first underrun. The live ring
            // already has a full-second sample unless it just opened/parked.
            let rate = if position <= lane.start { None } else {
                lane.sample_rate(now, position).or_else(|| lane.speed(now))
            };
            lanes += 1;
            supply = supply.zip(rate).map(|(sum, rate)| sum.saturating_add(rate));
            eprintln!("nvp: starved-lane start={} at={position} limit={} assist={} Bps={}",
                lane.start, lane.limit.load(Ordering::Acquire), lane.supply_assist as u8,
                rate.map_or(-1, |rate| rate as i64));
        }
        // Before the first picture the wait includes the server's reply time,
        // which says nothing about throughput.
        if let Some(rate) = supply.filter(|_| lanes > 0 && self.startup.frame_seen()) {
            RECENT_SUPPLY.lock().expect("recent supply").note(now, rate.saturating_mul(8));
        }
    }

    /// The embedded player does not re-resolve on `origin_down`, and the app
    /// often gets the same link back, so nothing ever cleared the failure and
    /// a waiting read hung until mpv gave up. Lift it ourselves on a backoff;
    /// each lift costs at most three requests (the refetch guard).
    fn heal_origin(&self) {
        if self.fatal_reason.lock().expect("fatal reason").is_some() { return; }
        {
            let mut at = self.origin_heal_at.lock().expect("origin heal");
            if !at.is_some_and(|at| std::time::Instant::now() >= at) { return; }
            *at = None;
        }
        if self.origin_reason.lock().expect("origin reason").take().is_none() { return; }
        let heals = self.origin_heals.fetch_add(1, Ordering::Relaxed) + 1;
        eprintln!("nvp: origin-heal try={heals}");
        self.refetch.lock().expect("refetch guard").clear();
        self.inner.link.retry();
        self.signal();
    }

    fn wait_for_link(&self, version: u64, generation: Option<u64>,
        client: Option<&std::net::TcpStream>) -> Result<()> {
        if !self.inner.link.wait_for_swap_until(version, || self.inner.stop.load(Ordering::Acquire)
            || generation.is_some_and(|generation| self.superseded(generation))
            || client.is_some_and(client_gone)) {
            bail!("cache read cancelled");
        }
        Ok(())
    }

    fn read_live(&self, off: u64, output: &mut [u8], metadata: bool, retire: bool, generation: u64,
        client: Option<&std::net::TcpStream>) -> Result<usize> {
        if let Some(reason) = *self.fatal_reason.lock().expect("fatal reason") { bail!(reason); }
        if off >= self.real_end() || output.is_empty() { return Ok(0); }
        let epoch = self.epoch.load(Ordering::Relaxed);
        let mut reroutes = Reroutes::default();
        // Liveness: a region that failed, or a cancelled region with nothing
        // pending, cannot serve this offset. Re-dialling the same offset
        // forever left the client waiting with no request in flight.
        let mut dead = 0u32;
        loop {
            if let Some(reason) = *self.fatal_reason.lock().expect("fatal reason") { bail!(reason); }
            if self.inner.stop.load(Ordering::Acquire) || client.is_some_and(client_gone) {
                bail!("cache read cancelled");
            }
            if retire && (self.superseded(generation)
                || generation == PARALLEL_GEN && self.epoch.load(Ordering::Relaxed) != epoch) {
                bail!("cache read superseded");
            }
            let version = self.inner.link.version();
            if let Some(amount) = self.read_resident(off, output) {
                return Ok(amount);
            }
            if self.origin_reason.lock().expect("origin reason").is_some() {
                self.wait_for_link(version, (!metadata || retire).then_some(generation), client)?;
                continue;
            }
            if !metadata && self.superseded(generation) {
                return self.read_passive_coalesced(off, output, client, generation);
            }
            let region = match self.stream_at(off, metadata, generation) {
                Ok(region) => region,
                // A parallel reader never evicts playback. With every stream
                // slot taken it gets one bounded passive piece instead of an
                // error: a failed index read would break mpv's seeking. That
                // includes metadata: a refused 2.7 KB Matroska tail read made
                // mpv retry for 11 s at startup and then drop the Tags block.
                Err(error) if generation == PARALLEL_GEN
                    && error.to_string().contains("parallel stream budget busy") =>
                    return self.read_passive_coalesced(off, output, client, generation),
                Err(error) => return Err(error),
            };
            self.demand_stream(&region, off, output.len());
            loop {
                if self.inner.stop.load(Ordering::Acquire) || client.is_some_and(client_gone) {
                    bail!("cache read cancelled");
                }
                if retire && (self.superseded(generation)
                    || generation == PARALLEL_GEN && self.epoch.load(Ordering::Relaxed) != epoch) {
                    bail!("cache read superseded");
                }
                if !metadata && self.superseded(generation) {
                    return self.read_passive_coalesced(off, output, client, generation);
                }
                let amount = region.read(off, output);
                if amount > 0 { return Ok(amount); }
                // The reader may have fallen behind the ring and still find
                // its bytes assembled in hot/cold. Serve those first; only a
                // real miss starts a new origin stream below.
                if let Some(amount) = self.read_resident(off, output) {
                    return Ok(amount);
                }
                if region.error().is_some() {
                    dead += 1;
                    if dead > 2 { bail!("origin stream at {off} keeps failing"); }
                    self.wait_for_link(version, (!metadata || retire).then_some(generation), client)?;
                    break;
                }
                let pending = if metadata { region.pending(off) }
                    else { region.pending_window(off, self.reuse_ahead())
                        || stream_awaits_demand(&region, off, self.reuse_ahead()) };
                match empty_read(self.inner.stop.load(Ordering::Acquire),
                    region.cancel.cancelled(), pending) {
                    EmptyRead::Stop => bail!("cache stopped"),
                    EmptyRead::Wait => {
                        if !self.wait(std::time::Duration::from_millis(100)) { bail!("cache stopped"); }
                    }
                    EmptyRead::Reroute => {
                        dead += 1;
                        if dead > 4 { bail!("no origin stream can serve {off}"); }
                        if reroutes.miss() {
                            eprintln!("nvp: read-reresolve off={off}");
                            if !self.wait(std::time::Duration::from_millis(100)) { bail!("cache stopped"); }
                        }
                        break;
                    }
                }
            }
        }
    }

    fn read_passive_coalesced(&self, off: u64, output: &mut [u8],
        client: Option<&std::net::TcpStream>, generation: u64) -> Result<usize> {
        self.read_passive_inner(off, output, client, generation)
    }

    fn read_passive(&self, off: u64, output: &mut [u8], client: Option<&std::net::TcpStream>,
        generation: u64) -> Result<usize> {
        let amount = self.read_passive_inner(off, output, client, generation)?;
        self.served.fetch_add(amount as u64, Ordering::Relaxed);
        crate::metrics::served(amount as u64);
        Ok(amount)
    }

    fn read_passive_inner(&self, off: u64, output: &mut [u8], client: Option<&std::net::TcpStream>,
        generation: u64) -> Result<usize> {
        if let Some(reason) = *self.fatal_reason.lock().expect("fatal reason") { bail!(reason); }
        if off >= self.real_end() || output.is_empty() { return Ok(0); }
        let epoch = self.epoch.load(Ordering::Acquire);
        loop {
            if let Some(reason) = *self.fatal_reason.lock().expect("fatal reason") { bail!(reason); }
            if self.inner.stop.load(Ordering::Acquire) || client.is_some_and(client_gone) {
                bail!("cache read cancelled");
            }
            if self.epoch.load(Ordering::Acquire) != epoch
                || generation != 0 && self.withdrawn_gen.load(Ordering::Acquire) == generation {
                bail!("cache read superseded");
            }
            let version = self.inner.link.version();
            if let Some(amount) = self.read_resident(off, output) {
                self.signal();
                return Ok(amount);
            }
            if self.origin_reason.lock().expect("origin reason").is_some() {
                self.wait_for_link(version, None, client)?;
                continue;
            }
            // The timed wait exists to let the *current* owner's read-ahead
            // fill this block. After a seek the old offset is in no live
            // region, so the wait can only add 500 ms in front of a fetch
            // that is needed anyway.
            let active = self.streams.regions.lock().expect("origin streams").iter()
                .find(|region| !region.metadata && !region.cancel.cancelled()
                    && (region.pending_window(off, self.reuse_ahead())
                        || stream_awaits_demand(region, off, self.reuse_ahead()))).cloned();
            if let Some(region) = active {
                if region.awaiting_demand.load(Ordering::Acquire) {
                    let _ = self.stream_at(off, false, PARALLEL_GEN)?;
                }
                self.demand_stream(&region, off, output.len());
                let amount = region.read(off, output);
                if amount > 0 { return Ok(amount); }
                if !self.wait(std::time::Duration::from_millis(100)) { bail!("cache stopped"); }
                continue;
            }
            if output.len() < BLOCK as usize && off >= 2 * BLOCK
                && off.abs_diff(self.cursor.load(Ordering::Acquire))
                    <= seek_join_ahead(self.reuse_ahead()) {
                match self.stream_at(off, false, PARALLEL_GEN) {
                    Ok(region) => {
                        self.demand_stream(&region, off, output.len());
                        continue;
                    }
                    Err(error) if error.to_string().contains("parallel stream budget busy") => {}
                    Err(error) => return Err(error),
                }
            }
            if output.len() < BLOCK as usize {
                let length = (self.real_end() - off).min(BLOCK) as usize;
                let mut piece = vec![0; length];
                let got = self.read_bounded_origin(off, &mut piece, client, generation)?;
                let amount = got.min(output.len());
                output[..amount].copy_from_slice(&piece[..amount]);
                return Ok(amount);
            }
            let length = output.len().min(PASSIVE_CHUNK as usize)
                .min((self.real_end() - off) as usize);
            return self.read_bounded_origin(off, &mut output[..length], client, generation);
        }
    }

    fn read_bounded_origin(&self, off: u64, output: &mut [u8], client: Option<&std::net::TcpStream>,
        generation: u64) -> Result<usize> {
        let epoch = self.epoch.load(Ordering::Acquire);
        // Admit under the cache's current generation: a piece started by an
        // older range must not be rejected as superseded before its body,
        // which made it retry forever. A seek that lands later still advances
        // the generation and cancels it mid-body.
        let parallel = generation == PARALLEL_GEN;
        let generation = if parallel { generation }
            else { self.req_gen.load(Ordering::Relaxed).max(generation) };
        let (origin_scope, origin_generation) = self.origin_admission(generation);
        let len = output.len();
        // One passive origin fetch per file. Every old range queues here, and
        // the one that waited re-checks the tiers first: the fetch in front of
        // it inserted its blocks, so overlapping scrub-back ranges share one
        // request instead of each opening their own connection.
        let _gate = loop {
            if self.inner.stop.load(Ordering::Acquire) || client.is_some_and(client_gone)
                || self.epoch.load(Ordering::Acquire) != epoch {
                bail!("cache read cancelled");
            }
            match self.passive_gate.try_lock() {
                Ok(gate) => break gate,
                Err(std::sync::TryLockError::WouldBlock) => {
                    if !self.wait(std::time::Duration::from_millis(50)) { bail!("cache stopped"); }
                }
                Err(std::sync::TryLockError::Poisoned(_)) => panic!("passive gate"),
            }
        };
        if let Some(amount) = self.read_resident(off, output) {
            return Ok(amount);
        }
        let mut rewalled = false;
        let mut server_retries = 0;
        loop {
            if self.inner.stop.load(Ordering::Acquire) || client.is_some_and(client_gone)
                || self.epoch.load(Ordering::Acquire) != epoch {
                bail!("cache read cancelled");
            }
            let version = self.inner.link.version();
            let mut route = self.inner.routes.acquire(|| self.inner.stop.load(Ordering::Acquire)
                || self.epoch.load(Ordering::Acquire) != epoch || client.is_some_and(client_gone))
                .map_err(anyhow::Error::msg)?;
            let url = route.url.clone();
            let priority = 2;
            let cancel = Arc::new(crate::transport::Cancellation::default());
            let _bridge = CancelBridge::spawn_epoch(self.self_weak.get().cloned()
                .unwrap_or_default(), epoch, cancel.clone());
            match crate::transport::without_seek_pause(
                || crate::transport::scoped_priority(priority, || crate::transport::scoped_scope(origin_scope,
                || crate::transport::scoped_generation(origin_generation,
                || origin_range_into_with_agent(&self.seek_agent, &url, off, &mut output[..len],
                    || self.inner.stop.load(Ordering::Acquire)
                        || (!parallel && self.req_gen.load(Ordering::Relaxed) > generation),
                    |real| {
                        self.learn_total(real);
                        if let Some(reason) = *self.fatal_reason.lock().expect("fatal reason") {
                            bail!(reason);
                        }
                        Ok(())
                    },
                    cancel.clone(), client, Some(&mut route))))))? {
                RangePiece::Served(got) => {
                    eprintln!("nvp: passive-origin-cached off={off} len={got}");
                    self.cache_passive_blocks(off, &output[..got]);
                    self.fetched.fetch_add(got as u64, Ordering::Relaxed);
                    self.signal();
                    return Ok(got);
                }
                RangePiece::Status(status, throttled) => {
                    if matches!(status, 429 | 503) { self.stop_optional_transfers(); }
                    self.inner.link.notice_status(status);
                    if throttled { continue; }
                    // An expired CDN token: unpin once and re-walk through the
                    // redirector. That hop is what unblocks mpv, so it runs at
                    // foreground priority (2): at priority 0 it would yield to
                    // any waiting foreground request and queue behind the work
                    // this retry exists to get out of the way of.
                    if (status == 403 || status == 410) && !rewalled && self.inner.unpin(&url) {
                        rewalled = true;
                        continue;
                    }
                    if let Some(delay) = transient_retry_ms(status, server_retries) {
                        server_retries += 1;
                        if !self.wait_retry_ms(delay, || self.inner.link.version() != version
                            || self.epoch.load(Ordering::Acquire) != epoch || client.is_some_and(client_gone)
                            || !parallel && self.superseded(generation)) {
                            bail!("cache read superseded");
                        }
                        continue;
                    }
                    if matches!(status, 500 | 502 | 503 | 504) { bail!("origin HTTP {status}"); }
                    self.wait_for_link(version, None, client)?;
                }
            }
        }
    }

    fn read_passive_span(&self, off: u64, output: &mut [u8]) -> Option<usize> {
        let spans = self.passive_spans.lock().expect("passive spans");
        let (start, span) = spans.iter().find(|(start, span)|
            span.end_from(*start, off).is_some() && self.span_current(span))?;
        Some(span.read((off - *start) as usize, output))
    }

    fn span_current(&self, span: &ResidentSpan) -> bool {
        span.speculative.as_ref().is_none_or(|file| self.file_current(file))
    }

    fn cache_passive_blocks(&self, off: u64, mut data: &[u8]) {
        if data.is_empty() || data.len() > PASSIVE_CHUNK as usize { return; }
        let mut span = ResidentSpan::default();
        while !data.is_empty() {
            let offset = off + span.len() as u64;
            let length = data.len().min((BLOCK - offset % BLOCK) as usize);
            let (piece, rest) = data.split_at(length);
            let block = offset / BLOCK;
            let complete = offset.is_multiple_of(BLOCK) && complete_block(block, length, self.real_end());
            let cached = if complete {
                let existing = self.hot.lock().expect("hot").get(block);
                existing.filter(|bytes| bytes.as_slice() == piece)
            } else { None };
            let bytes = cached.unwrap_or_else(|| {
                let bytes = Arc::new(piece.to_vec());
                if complete { let _ = self.hot_insert(block, bytes.clone()); }
                bytes
            });
            span.push(bytes);
            data = rest;
        }
        self.retain_passive_span(off, span);
    }

    fn retain_passive_span(&self, off: u64, span: ResidentSpan) {
        let optional = span.speculative.is_some();
        let mut spans = self.passive_spans.lock().expect("passive spans");
        retain_resident(&mut spans, off, span);
        if optional { trim_speculation(&mut spans, &self.hot.lock().expect("hot")); }
    }

    fn window_bounds(&self, back_s: f64, ahead_s: f64) -> (u64, u64) {
        let index = self.index.lock().expect("index").clone();
        let cursor = self.cursor.load(Ordering::Relaxed);
        let seed = self.seed.load(Ordering::Relaxed).max(1) as f64 / 8.0;
        let rate = if self.duration_us.load(Ordering::Relaxed) > 0 { seed }
            else { self.media_rate.lock().expect("media rate").bytes_per_sec(now_secs(), seed) };
        let rate = rate.max(125_000.0); // Defensive 1 Mbps sizing floor, not a media-rate claim.
        let index = index.as_deref().filter(|_| seed >= 125_000.0);
        crate::media::bounds(index, cursor, self.inner.total, rate, back_s, ahead_s)
    }

    fn watch_ahead_blocks(&self) -> Option<u64> {
        let duration_us = self.duration_us.load(Ordering::Relaxed);
        if duration_us == 0 { return None; }
        let clean_ms = self.watch_progress.lock().expect("watch progress")
            .clean_ms(crate::origin::now_ms());
        let hot = self.hot_target.load(Ordering::Relaxed);
        let storage = if self.cold.file.is_some() {
            self.cold.budget.load(Ordering::Relaxed).saturating_add(hot.saturating_mul(BLOCK))
        } else { hot.saturating_sub(1).saturating_mul(BLOCK) };
        let ceiling = self.ahead_byte_ceiling.min(storage);
        let bytes = watch_window_bytes(self.seed.load(Ordering::Relaxed), duration_us, clean_ms, ceiling)?;
        let steady = self.steady_lead.load(Ordering::Relaxed).div_ceil(BLOCK).saturating_add(1)
            .min(ceiling / BLOCK);
        Some((bytes / BLOCK).max(steady).max(4)
            .min(self.inner.total.div_ceil(BLOCK)
                .saturating_sub(self.cursor.load(Ordering::Relaxed) / BLOCK).max(4)))
    }

    fn demand_ahead(&self, bitrate: u64) -> u64 {
        let clean_ms = self.watch_progress.lock().expect("watch progress")
            .clean_ms(crate::origin::now_ms());
        demand_ahead_bytes(bitrate, clean_ms)
    }

    fn write_limits(&self, cursor: u64) -> buffer::WriteLimits {
        buffer::write_limits(self.real_end(), cursor, self.seed.load(Ordering::Relaxed),
            self.cold.budget.load(Ordering::Relaxed), self.ahead_byte_ceiling)
    }

    fn cold_limit(&self, start: u64) -> u64 {
        let cursor = self.cursor.load(Ordering::Acquire);
        self.write_limits(cursor).for_span(start, cursor, self.ahead_byte_ceiling)
    }

    fn write_span(&self, start: u64, data: &[u8]) {
        // Re-evaluate on dequeue. A seek or a low-space tick can overtake
        // a queued append, and metadata uses this same write gate.
        if !self.cold.put_span_until(start, data, self.cold_limit(start))
            || !start.is_multiple_of(BLOCK) || !complete_block(start / BLOCK, data.len(), self.real_end()) {
            return;
        }
        // The cold index is published before its hot mirror can disappear.
        // A busy reader can leave this to the next control tick.
        if let Ok(mut hot) = self.hot.try_lock() {
            let block = start / BLOCK;
            let window = hot.hot_window(self.cursor.load(Ordering::Acquire), self.seed.load(Ordering::Relaxed));
            if !window.contains(&block) && hot.map.remove(&block).is_some() {
                hot.order.retain(|&b| b != block);
            }
        }
    }

    fn ahead_storage(&self) -> u64 {
        self.ahead_storage_at(self.cursor.load(Ordering::Acquire))
    }

    fn ahead_storage_at(&self, cursor: u64) -> u64 {
        self.cold.ahead_storage(&self.hot, cursor, self.hot_target.load(Ordering::Relaxed),
            self.write_limits(cursor).ahead, self.ahead_byte_ceiling)
    }

    /// Shared by the pump, parked-stream guards and the connection-health
    /// meter. Explicit demand still wins over every read-ahead limit.
    fn pump_target(&self, cursor: u64, watch_blocks: Option<u64>) -> u64 {
        self.playback_target(cursor, watch_blocks)
            .max(self.demand_end.load(Ordering::Acquire)).min(self.real_end())
    }

    fn playback_target(&self, cursor: u64, watch_blocks: Option<u64>) -> u64 {
        let block_end = |blocks: u64| (cursor / BLOCK).saturating_add(blocks).saturating_mul(BLOCK);
        let target = block_end(self.ahead_blocks.load(Ordering::Relaxed).max(4));
        let hard = watch_blocks.map(block_end).unwrap_or_else(|| self.window_bounds(0.0, 120.0).1);
        let mut target = park_target(target, hard, cursor)
            .min(cursor.saturating_add(self.ahead_storage_at(cursor)));
        if self.media_position.lock().expect("media position").is_none() {
            let startup = self.served.load(Ordering::Relaxed).saturating_mul(13) / 10;
            target = target.min(startup.max(cursor).saturating_add(4 * BLOCK));
        }
        if watch_blocks.is_some() && self.startup.frame_seen() {
            let earned = self.demand_ahead(self.seed.load(Ordering::Relaxed));
            let demand_lead = earned.min(self.playback_cap.load(Ordering::Relaxed))
                .max(self.steady_lead.load(Ordering::Relaxed));
            target = target.min(cursor.saturating_add(demand_lead));
        }
        target.min(self.real_end())
    }

    fn start_measuring(&self, primary: &Arc<crate::streaming::Region>, file: AssistFile) {
        let mut readers = self.assist_readers.lock().expect("assist readers");
        readers.retain(|r| r.stream.strong_count() > 0 && !r.owns(primary));
        readers.push(AssistReader {
            stream: Arc::downgrade(primary), file, sample: AssistSample::default(), has_payload: false,
        });
    }

    fn note_first_payload(&self, primary: &Arc<crate::streaming::Region>, now: u64) {
        let mut readers = self.assist_readers.lock().expect("assist readers");
        let Some(reader) = readers.iter_mut().find(|r| r.owns(primary)) else { return; };
        reader.has_payload = true;
        reader.sample = AssistSample {
            stream: Arc::downgrade(primary), epoch: self.epoch.load(Ordering::Acquire),
            since_ms: now, position: primary.position.load(Ordering::Acquire), ..Default::default()
        };
        drop(readers);
        let _wake = self.wake_generation.lock().expect("wake");
        self.sample_due_ms.store(now.saturating_add(URGENT_SAMPLE_MS), Ordering::Release);
        self.stop_wake.notify_all();
    }

    fn stop_measuring(&self, primary: &Arc<crate::streaming::Region>, filling: &mut bool) {
        if !std::mem::take(filling) { return; }
        self.assist_readers.lock().expect("assist readers").retain(|r| !r.owns(primary));
    }

    fn reset_assist_sample(&self) {
        for reader in self.assist_readers.lock().expect("assist readers").iter_mut() {
            reader.sample = AssistSample::default();
        }
    }

    fn filling_primary(&self, cursor: u64, opening: bool) -> Option<Arc<crate::streaming::Region>> {
        let primary = {
            let regions = self.streams.regions.lock().expect("origin streams");
            let mut active = regions.iter().filter(|r| active_lane(r) && !(opening && r.metadata));
            let first = active.next()?;
            if first.metadata || first.supply_assist || active.next().is_some() { return None; }
            first.clone()
        };
        // Another reader's explicit demand cannot make a parked connection
        // eligible. A continuation is relevant only across contiguous media.
        let target = self.playback_target(cursor, self.watch_ahead_blocks())
            .max(primary.demand_end.load(Ordering::Acquire));
        let position = primary.position.load(Ordering::Acquire);
        if position < cursor || position >= target
            || primary.read_ahead_waiting.load(Ordering::Acquire)
            || primary.awaiting_demand.load(Ordering::Acquire)
            || primary.start > cursor && self.cached_run_end(cursor).unwrap_or(cursor) < primary.start {
            return None;
        }
        Some(primary)
    }

    fn assist_fill(&self) {
        self.check_preheats();
        let Ok(_request) = self.request_gate.try_lock() else {
            // A reserve event can race the proxy's short ownership update.
            // Retry that observation promptly without blocking the proxy.
            if self.player_reserve.lock().expect("player reserve").is_some() {
                let _wake = self.wake_generation.lock().expect("wake");
                self.sample_due_ms.fetch_min(crate::origin::now_ms().saturating_add(25), Ordering::Release);
            }
            return;
        };
        self.assist_fill_at(crate::origin::now_ms());
    }

    fn assist_fill_at(&self, now: u64) {
        self.release_cancelled_assist(&self.streams.regions.lock().expect("origin streams"));
        let epoch = self.epoch.load(Ordering::Relaxed);
        let settle_until = self.settle_until.load(Ordering::Relaxed);
        let report = *self.player_reserve.lock().expect("player reserve");
        if self.opening_demand(report, now, epoch) {
            self.assist_opening(now, epoch, report.is_some());
            return;
        }
        if let Some(report) = report {
            self.assist_player_demand(report, now, epoch, settle_until);
            return;
        }
        let buffered = self.buffered_ahead_secs();
        if self.assist_epoch.load(Ordering::Relaxed) == epoch || self.throttled()
            || self.origin_reason.lock().expect("origin reason").is_some()
            || self.media_position.lock().expect("media position").is_none()
            || buffered >= 2.0 { self.reset_assist_sample(); return; }
        let bytes_per_sec = self.seed.load(Ordering::Relaxed).max(1) as f64 / 8.0;
        let cursor = self.cursor.load(Ordering::Relaxed);
        let watch_ahead = self.watch_ahead_blocks();
        if watch_ahead.is_some_and(|blocks| buffered >= blocks as f64 * BLOCK as f64 / bytes_per_sec) {
            return;
        }
        let target = if let Some(blocks) = watch_ahead {
            (cursor / BLOCK).saturating_add(blocks).saturating_mul(BLOCK).min(self.inner.total)
        } else { self.window_bounds(0.0, 120.0).1 };
        let target = if self.startup.frame_seen() {
            target.min(cursor.saturating_add(self.demand_ahead(
                self.seed.load(Ordering::Relaxed))))
        } else { target };
        let Some(region) = self.filling_primary(cursor, false) else {
            self.reset_assist_sample();
            return;
        };
        let (measured, file) = {
            let mut readers = self.assist_readers.lock().expect("assist readers");
            let Some(reader) = readers.iter_mut().find(|r| r.owns(&region)) else { return; };
            let Some(rate) = reader.sample.short_rate(epoch, now, settle_until, &region, bytes_per_sec)
                else { return; };
            (rate, reader.file.clone())
        };
        if region.speed(now).is_some_and(|rate| rate as f64 >= bytes_per_sec) { return; }
        let position = region.position.load(Ordering::Acquire);
        let stride = assist_stride(self.seed.load(Ordering::Relaxed));
        let split = ((cursor + target.saturating_sub(cursor) / 2) / BLOCK * BLOCK)
            .min(align_up(position.saturating_add(stride)));
        if split < position.saturating_add(BLOCK) || split >= self.real_end() { return; }
        let disk_end = cursor.saturating_add(self.ahead_storage());
        let Some(end) = assist_fill_end(target, split, disk_end, self.real_end()) else { return; };
        let end = end.min(split.saturating_add(2 * stride));
        let probe = buffer::AssistProbe::new(measured as u64, bytes_per_sec as u64);
        if self.assign_assist(region, file, split, end, epoch, AssistKind::Background, probe).is_some() {
            self.assist_epoch.store(epoch, Ordering::Relaxed);
            eprintln!("nvp: origin-assist split={split} target={target} fill_Bps={measured:.0}");
        }
    }

    fn assist_host(&self, uri: &ureq::http::Uri) -> bool {
        #[cfg(test)]
        if self.assist_loopback.load(Ordering::Relaxed) && uri.host() == Some("127.0.0.1") { return true; }
        crate::origin::policy_for(self.scope).is_media_host(uri)
    }

    /// The player explicitly reported that it is waiting for this epoch's
    /// bytes, recently, without being paused or seeking. mpv calls the whole
    /// wait for a first picture `seeking`, so that only counts after it.
    fn decoder_starved(&self, report: PlayerReserve, now: u64, epoch: u64) -> bool {
        !report.paused && (!report.seeking || !self.startup.frame_seen()) && report.epoch == epoch
            && now.saturating_sub(report.observed_ms) <= 5_000
            && self.decoder_need.lock().expect("decoder need").is_some_and(|(at_epoch, at)|
                at_epoch == epoch && now.saturating_sub(at) <= 5_000)
    }

    fn opening_playhead(&self, now: u64, epoch: u64) -> bool {
        epoch == 0 && self.resume_byte.load(Ordering::Acquire) == 0
            && self.read_started.load(Ordering::Acquire)
            && self.owns_playhead(self.req_gen.load(Ordering::Acquire))
            && self.last_seek.lock().expect("last seek").is_none()
            && self.committed_seek.lock().expect("committed seek").is_none()
            && now >= self.settle_until.load(Ordering::Acquire)
    }

    /// mpv reports seeking while waiting for its first picture, even on
    /// Play from zero. A real seek, an unattended warm or a paused/stale
    /// client must never turn that exception into speculative demand.
    fn opening_demand(&self, report: Option<PlayerReserve>, now: u64, epoch: u64) -> bool {
        if !self.opening_playhead(now, epoch) { return false; }
        let frame = self.startup.frame_seen();
        if frame && self.duration_us.load(Ordering::Acquire) > 0 && (report.is_some()
            || self.media_position.lock().expect("media position").is_some()
                && self.started.elapsed().as_secs() >= 60) {
            return false;
        }
        match report {
            Some(r) => self.decoder_starved(r, now, epoch)
                || r.playing(now, epoch) && r.ahead.is_some_and(|s| s <= 0.5),
            // No heartbeat yet. Require a live playback GET at the pump
            // frontier, never a header parser or a primed connection.
            None => self.owner_conn.load(Ordering::Acquire) != 0,
        }
    }

    fn assist_opening(&self, now: u64, epoch: u64, reported: bool) {
        if self.window_full.load(Ordering::Acquire) || self.throttled()
            || now_secs() < self.cool_until.load(Ordering::Acquire)
            || self.origin_reason.lock().expect("origin reason").is_some()
            || self.buffered_ahead_secs() >= 2.0 { return; }
        if self.assist_partition.lock().expect("assist partition").is_some() {
            if let Some(shared) = self.self_weak.get().and_then(std::sync::Weak::upgrade) {
                if let Some(job) = self.third_lane(now, epoch, 0.0, true) { shared.start_assist(job); }
            }
            return;
        }
        let cursor = self.cursor.load(Ordering::Acquire);
        let Some(primary) = self.filling_primary(cursor, true) else { return; };
        let position = primary.position.load(Ordering::Acquire);
        if position <= primary.start || primary.partition_end.load(Ordering::Acquire) != u64::MAX
            || !reported && position >= primary.demand_end.load(Ordering::Acquire)
                && position.saturating_sub(cursor) > 65_536 { return; }
        let known = self.duration_us.load(Ordering::Acquire) > 0;
        let bps = if known { self.seed.load(Ordering::Acquire) } else { self.bitrate.load(Ordering::Acquire) }.max(1);
        let setup = self.assist_ttfb_ms.load(Ordering::Relaxed);
        let (short, file) = {
            let mut readers = self.assist_readers.lock().expect("assist readers");
            let Some(reader) = readers.iter_mut().find(|r| r.owns(&primary) && r.has_payload) else { return; };
            let sample = &mut reader.sample;
            let tick = sample.last_tick.replace((now, position)).and_then(|(at, from)| {
                let ms = now.checked_sub(at)?;
                (250..=1_000).contains(&ms).then(|| position.saturating_sub(from).saturating_mul(1_000) / ms)
            });
            let Some(rate) = sample.shortage(epoch, now, 0, &primary, bps as f64 / 8.0,
                AssistDemand::Opening) else { return; };
            let Some(short) = buffer::opening_shortfall(rate, tick.max(primary.speed(now)),
                known.then_some(bps), setup) else { return; };
            (short, reader.file.clone())
        };
        // The current route must itself have proved an exact original 206.
        // A size hint, a successful HEAD or a resolved redirect is insufficient.
        if !self.validated_file().is_some_and(|v| v.file == file) { return; }
        let stride = assist_stride(bps);
        let stalled = short.rate == 0.0;
        let split = if stalled { position } else { position.saturating_add(short.tail_bytes.min(stride)) };
        // A sub-block trickle leaves the first helper feeding the decoder
        // alone until its entire range joins the third lane. Leave about
        // half a second of the usual two strides for decoder read-ahead.
        let span = if known && bps >= THIRD_LANE_BPS && !stalled && short.tail_bytes < BLOCK
            && !self.startup.frame_seen() {
            stride + stride / 2
        } else { short.helper_bytes(stride, setup) };
        let end = split.saturating_add(span).min(self.assist_ceiling(cursor, bps));
        let kind = if stalled { AssistKind::Handoff } else { AssistKind::Opening };
        let probe = buffer::AssistProbe::new(short.rate as u64, bps / 8);
        let Some(end) = self.assign_assist(primary, file, split, end, epoch, kind, probe) else { return; };
        self.supply_assists.fetch_add(1, Ordering::Relaxed);
        *self.last_supply_assist.lock().expect("last supply assist") = Some((epoch, now));
        eprintln!("nvp: origin-assist mode=opening split={split} end={end} fill_Bps={:.0}", short.rate);
    }

    /// A measured shortage at the decoder is playback demand. This lane
    /// takes only the next few seconds of the same file and still goes
    /// through the ordinary host, socket, shared-slot and Retry-After gates.
    fn assist_player_demand(&self, report: PlayerReserve, now: u64, epoch: u64, settle_until: u64) {
        let frame = self.startup.frame_seen();
        // An underrun, or a resume still waiting for its first picture, is the
        // strongest demand there is. Only a pause, a seek or lost reports may
        // take the second lane away.
        let starved = self.decoder_starved(report, now, epoch);
        if !report.playing(now, epoch) && !starved {
            // The first frame and the clearing of mpv's opening "seeking"
            // flag arrive in separate reports. Keep a proven pair through
            // that transition for at most one tick. Never admit a GET here.
            if report.seeking && !report.paused && report.ahead.is_none() && report.epoch == epoch
                && now.saturating_sub(report.observed_ms) < 500 && self.opening_playhead(now, epoch)
                && !self.throttled() && now_secs() >= self.cool_until.load(Ordering::Acquire)
                && self.media_position.lock().expect("media position").is_none_or(|(time, _)| time == 0.0)
                && self.assist_partition.lock().expect("assist partition").as_ref()
                    .is_some_and(|pair| pair.epoch == epoch && pair.independent.is_some()) {
                return;
            }
            self.reset_assist_sample();
            self.cancel_future_assists(report.idle_reason(now, epoch));
            return;
        }
        let full = self.window_full.load(Ordering::Relaxed);
        let throttled = self.throttled();
        let eligible = if starved {
            (frame || self.resume_byte.load(Ordering::Relaxed) > 0)
                && !full && !throttled
        } else { report.can_measure(now, epoch, frame, full, throttled) };
        if !eligible || self.origin_reason.lock().expect("origin reason").is_some()
            || self.duration_us.load(Ordering::Relaxed) == 0 {
            self.reset_assist_sample();
            return;
        }
        if self.assist_partition.lock().expect("assist partition").is_some() {
            if frame {
                if let Some(shared) = self.self_weak.get().and_then(std::sync::Weak::upgrade) {
                    if let Some(job) = self.third_lane(now, epoch, report.ahead.unwrap_or_default(), starved) {
                        shared.start_assist(job);
                    }
                }
            }
            return;
        }
        let cursor = self.cursor.load(Ordering::Acquire);
        let Some(primary) = self.filling_primary(cursor, false) else {
            self.reset_assist_sample();
            return;
        };
        let position = primary.position.load(Ordering::Acquire);
        let bps = self.bitrate.load(Ordering::Relaxed).max(1);
        let average = bps as f64 / 8.0;
        let index = self.index.lock().expect("index").clone();
        let required = buffer::scene_rate(index.as_deref(), position, average);
        let combined = self.buffered_ahead_secs() + report.ahead.unwrap_or_default();
        let recently_helped = recent_assist(*self.last_supply_assist.lock().expect("last supply assist"), epoch, now);
        let low = starved || report.can_assist(now, epoch, settle_until, frame, full, throttled);
        let setup_ms = self.assist_ttfb_ms.load(Ordering::Relaxed);
        let (decision, file, probe) = {
            let mut readers = self.assist_readers.lock().expect("assist readers");
            let Some(reader) = readers.iter_mut().find(|r| r.owns(&primary)) else { return; };
            let Some(decision) = reader.sample.player_shortage(&primary, AssistObservation {
                now, report, combined, required, average, low, starved, recently_helped,
                setup_ms,
            }) else { return; };
            (decision, reader.file.clone(), buffer::AssistProbe::new(reader.sample.before_split, required as u64))
        };
        let total = self.real_end();
        let old_limit = primary.limit.load(Ordering::Acquire);
        let stride = assist_stride(bps);
        // A completely blocked body has no useful tail.
        // Hand off at its exact first missing byte, without stranding a gap
        // behind the eight-second idle watchdog.
        let split = assist_split(&primary, position, total, stride, decision.predicted, decision.stalled);
        let ceiling = self.assist_ceiling(cursor, bps);
        let span = decision.predicted.filter(|_| old_limit == total)
            .map_or(2 * stride, |p| p.helper_bytes(stride, setup_ms));
        let end = split.saturating_add(span).min(total).min(ceiling);
        // A completed helper can share the trailing part of a crawling
        // partition when the next block after it is already present.
        let remaining = old_limit.saturating_sub(position);
        let (split, end) = if !decision.stalled && starved && old_limit < total && remaining >= 4 * BLOCK
            && self.is_covered(old_limit / BLOCK) {
            (align_up(position + remaining / 3), old_limit.min(total).min(ceiling))
        } else { (split, end) };
        let kind = if decision.stalled { AssistKind::Handoff } else { AssistKind::Playback };
        let Some(end) = self.assign_assist(primary, file, split, end, epoch, kind, probe) else { return; };
        self.supply_assists.fetch_add(1, Ordering::Relaxed);
        *self.last_supply_assist.lock().expect("last supply assist") = Some((epoch, now));
        eprintln!("nvp: origin-assist mode=player split={split} end={end} reserve_s={combined:.2} predicted={} starved={} frame={}",
            decision.predicted.is_some() as u8, starved as u8, frame as u8);
    }

    /// Advisory checks apply to every additional GET, including an already
    /// warm connection. Transport still performs the actual admission.
    fn assist_generation(&self, file: &AssistFile, epoch: u64, kind: AssistKind)
        -> Result<u64, &'static str> {
        let url = self.inner.url_now();
        let generation = self.req_gen.load(Ordering::Acquire);
        if self.inner.stop.load(Ordering::Acquire) { return Err("stopped"); }
        if self.epoch.load(Ordering::Acquire) != epoch { return Err("epoch"); }
        if self.superseded(generation) { return Err("superseded"); }
        if self.throttled() { return Err("provider-cooldown"); }
        if now_secs() < self.cool_until.load(Ordering::Acquire) {
            return Err("recent-provider-pressure");
        }
        if !self.size_confirmed.load(Ordering::Acquire) { return Err("unknown-length"); }
        if !self.metadata_valid.load(Ordering::Acquire) || !file.matches(&url, self.real_end()) {
            return Err("changed-file");
        }
        let uri = url.parse::<ureq::http::Uri>().map_err(|_| "invalid-url")?;
        let host = uri.host().ok_or("missing-host")?;
        let policy = crate::origin::policy_for(self.scope);
        let key = crate::origin::key(&uri);
        let file_id = crate::origin::file_identity(&url);
        // Handoff replaces a stalled body, so it remains eligible during
        // the shared-bandwidth latch. Actual provider cooldown always wins.
        let revision = self.inner.routes.state.lock().expect("origin route").revision;
        if kind != AssistKind::Handoff {
            let mut latch = self.assist_cooldown.lock().expect("assist cooldown");
            if let Some(cool) = latch.as_mut() {
                if cool.still_active(key, revision, crate::origin::now_ms(), network_signature) {
                    return Err("shared-link");
                }
                *latch = None;
            }
        }
        if policy.busy_connections() >= CONN_CAP { return Err("busy-sockets"); }
        if policy.busy_connections_for(key) >= CONN_CAP { return Err("busy-host"); }
        if kind == AssistKind::Preheat {
            if !self.assist_host(&uri) { return Err("unverified-media-host"); }
            if !policy.media_lane_ready(self.scope, key) { return Err("media-busy"); }
            // A checked-in seek socket already owns a shared lease. A
            // fresh background dial must leave a position for playback.
            if !policy.has_idle_socket(self.scope, &uri)
                && (policy.busy_connections() >= CONN_CAP - 1
                    || !policy.background_ready(self.scope, key, file_id, generation)) {
                return Err("background-admission");
            }
        } else if kind != AssistKind::Background {
            if !self.assist_host(&uri) { return Err("unverified-media-host"); }
            if !policy.can_reopen_media(self.scope, key, file_id) { return Err("media-admission"); }
        } else {
            if !policy.media_lane_ready(self.scope, key) { return Err("media-busy"); }
            if !policy.background_ready(self.scope, key, file_id, generation) {
                return Err("background-admission");
            }
        }
        if crate::transfer_slots::cooling_down(host) { return Err("shared-cooldown"); }
        if !crate::transfer_slots::room_for_assist_for_scope(self.scope, &uri) {
            return Err("shared-slots");
        }
        Ok(generation)
    }

    fn assist_ceiling(&self, cursor: u64, bps: u64) -> u64 {
        cursor.saturating_add(self.ahead_storage_at(cursor).min(self.ahead_byte_ceiling)
            .min(bytes_for_seconds(bps, ASSIST_AHEAD_S))).min(self.real_end())
    }

    /// The third media lane owns only the next unclaimed range. Do not cut
    /// either working response or infer capacity from process-wide traffic.
    fn third_lane(&self, now: u64, epoch: u64, player_ahead: f64, starved: bool) -> Option<AssistJob> {
        let bps = self.bitrate.load(Ordering::Acquire);
        if bps < THIRD_LANE_BPS || self.throttled() || now_secs() < self.cool_until.load(Ordering::Relaxed) {
            return None;
        }
        let (first, second, rate) = {
            let slot = self.assist_partition.lock().expect("assist partition");
            let pair = slot.as_ref().filter(|p| p.epoch == epoch && p.extra.is_none())?;
            (pair.primary.clone(), pair.helper.clone(), pair.independent?.pair_rate(now)?)
        };
        let cursor = self.cursor.load(Ordering::Acquire);
        let required = buffer::scene_rate(self.index.lock().expect("index").as_deref(),
            cursor, bps as f64 / 8.0);
        if rate as f64 >= required || !starved
            && self.buffered_ahead_secs() + player_ahead >= ASSIST_RESERVE_S {
            return None;
        }
        let validated = self.validated_file()?;
        let generation = self.assist_generation(&validated.file, epoch, AssistKind::Playback).ok()?;
        let ceiling = self.assist_ceiling(cursor, bps);
        let mut regions = self.streams.regions.lock().expect("origin streams");
        let mut slot = self.assist_partition.lock().expect("assist partition");
        let pair = slot.as_mut()?;
        if pair.extra.is_some() || !Arc::ptr_eq(&pair.primary, &first) || !Arc::ptr_eq(&pair.helper, &second)
            || !pair.current(&regions, epoch) || !self.file_current(&validated)
            || !pair.independent?.pair_rate(now).is_some_and(|v| (v as f64) < required)
            || [first.as_ref(), second.as_ref()].iter().any(|r| !active_lane(r)
                || r.position.load(Ordering::Acquire) <= r.start || r.awaiting_demand.load(Ordering::Acquire)
                || r.read_ahead_waiting.load(Ordering::Acquire))
            || !regions.iter().any(|r| Arc::ptr_eq(r, &second))
            || regions.iter().filter(|r| active_lane(r)).count() != 2 { return None; }
        let frontier = second.partition_end.load(Ordering::Acquire);
        if frontier != second.limit.load(Ordering::Acquire) || frontier >= ceiling { return None; }
        let split = self.resident_end(frontier, ceiling);
        let end = missing_assist_end(split, split.saturating_add(2 * assist_stride(bps)).min(ceiling),
            validated.file.total, |b| self.assist_block_present(b, split))?;
        let region = Arc::new(crate::streaming::Region::supply_partition(split, end));
        regions.retain(|r| active_lane(r));
        regions.push(region.clone());
        pair.extra = Some(region.clone());
        let mut probe = pair.independent?;
        probe.reset();
        self.supply_assists.fetch_add(1, Ordering::Relaxed);
        *self.last_supply_assist.lock().expect("last supply assist") = Some((epoch, now));
        eprintln!("nvp: origin-assist mode=third split={split} end={end} pair_Bps={rate} required_Bps={required:.0}");
        Some(AssistJob { region, primary: Some(second), file: validated.file,
            generation, epoch, probe, demand: true })
    }

    /// The caller holds request_gate. Admit just one bounded, missing
    /// partition. The transport still acquires the process-wide socket
    /// permit and the same four kernel leases as previews and downloads.
    fn assign_assist(&self, primary: Arc<crate::streaming::Region>, file: AssistFile,
        split: u64, end: u64, epoch: u64, kind: AssistKind, probe: buffer::AssistProbe) -> Option<u64> {
        let generation = self.assist_generation(&file, epoch, kind).ok()?;
        let total = self.real_end();
        let shared = self.self_weak.get()?.upgrade()?;
        let end = missing_assist_end(split, end, total, |block| self.assist_block_present(block, split))?;
        let handoff = kind == AssistKind::Handoff;
        let prefix = if handoff {
            handoff_prefix(&primary, self.cursor.load(Ordering::Acquire), split)?
        } else { None };
        let old_limit = primary.limit.load(Ordering::Acquire);
        let old_partition = primary.partition_end.load(Ordering::Acquire);
        let region = {
            let mut regions = self.streams.regions.lock().expect("origin streams");
            let readers = self.assist_readers.lock().expect("assist readers");
            let position = primary.position.load(Ordering::Acquire);
            // A park or retry can replace the sample during admission
            // without replacing the Region or changing the URL.
            if !readers.iter().any(|r| r.owns(&primary) && r.file == file
                && (kind != AssistKind::Opening || r.has_payload)
                && r.sample.stream.ptr_eq(&r.stream) && r.sample.epoch == epoch)
                || !active_lane(&primary) || !regions.iter().any(|r| Arc::ptr_eq(r, &primary))
                || regions.iter().filter(|r| active_lane(r)).count() >= CONN_CAP
                || regions.iter().any(|r| !Arc::ptr_eq(r, &primary) && active_lane(r)
                    && !(kind == AssistKind::Opening && r.metadata))
                || split > old_limit || (handoff && split != position)
                || (!handoff && split.saturating_sub(position) < 65_536) { return None; }
            if regions.len() >= CONN_CAP { regions.retain(|r| active_lane(r)); }
            if let Some((start, span)) = prefix { self.retain_passive_span(start, span); }
            let region = Arc::new(crate::streaming::Region::supply_partition(split, end));
            if !handoff {
                *self.assist_partition.lock().expect("assist partition") = Some(AssistPartition {
                    primary: primary.clone(), helper: region.clone(), old_limit, old_partition, epoch,
                    extra: None, independent: None,
                });
            }
            primary.partition_end.store(split, Ordering::Release);
            primary.limit.store(split, Ordering::Release);
            regions.push(region.clone());
            region
        };
        if handoff { primary.cancel.cancel(); }
        shared.start_assist(AssistJob { region, primary: (!handoff).then_some(primary),
            file, generation, epoch, probe, demand: kind != AssistKind::Background });
        Some(end)
    }

    fn start_assist(self: &Arc<Self>, job: AssistJob) {
        #[cfg(test)]
        if let Some(sink) = self.offline_assists.lock().unwrap().as_ref() {
            sink.send(job).expect("offline assist receiver");
            return;
        }
        self.spawn_worker(move |shared| {
            let AssistJob { region, primary, file, generation, epoch, probe, demand } = job;
            if !region.supply_assist {
                // A shared-link rollback has already reserved this exact
                // continuation in the table. Normal registration would
                // cancel the primary that is still feeding the seam.
                if shared.epoch.load(Ordering::Acquire) != epoch || shared.superseded(generation)
                    || !file.matches(&shared.inner.url_now(), shared.real_end()) {
                    region.cancel.cancel();
                    shared.signal();
                    return;
                }
                crate::transport::scoped_priority(2, || shared.receive_stream(
                    region, std::time::Instant::now(), generation));
                return;
            }
            let receive = || shared.receive_stream_with_slice(region.clone(),
                std::time::Instant::now(), None, generation, false,
                Some(AssistRequest { file: &file, primary: primary.as_deref(), epoch, probe }), None);
            if demand { crate::transport::scoped_priority(1, receive); }
            else { crate::transport::background(receive); }
            if primary.is_some() { shared.finish_assist(&region); }
            shared.wake_control();
        });
    }

    fn confirm_independent(&self, helper: &Arc<crate::streaming::Region>, epoch: u64,
        probe: buffer::AssistProbe) {
        let mut slot = self.assist_partition.lock().expect("assist partition");
        if let Some(pair) = slot.as_mut().filter(|a| a.epoch == epoch && Arc::ptr_eq(&a.helper, helper)) {
            let first = pair.independent.is_none();
            pair.independent = Some(probe);
            if first { self.signal(); }
            if pair.extra.is_none() { self.wake_control(); }
        }
    }

    fn advance_partition(&self, finished: &Arc<crate::streaming::Region>, file: &AssistFile,
        revision: u64, now: u64) {
        self.wake_control();
        let Some(shared) = self.self_weak.get().and_then(std::sync::Weak::upgrade) else { return; };
        let gate = self.request_gate.lock().expect("request gate");
        if let Some(job) = self.leapfrog(finished, file, revision, now) {
            drop(gate);
            eprintln!("nvp: origin-assist-next finished={} split={} end={}",
                finished.position.load(Ordering::Acquire), job.region.start, job.region.limit.load(Ordering::Acquire));
            shared.start_assist(job);
        } else if !finished.cancel.cancelled()
            && !self.streams.regions.lock().expect("origin streams").iter().any(|r| active_lane(r))
            && self.validated_file().is_some_and(|v| v.revision == revision && v.file == *file) {
            // A shared-cap cancellation left a verified prefix at this
            // seam. Start at its first hole, even for an unaligned tail.
            let at = finished.position.load(Ordering::Acquire);
            let generation = self.req_gen.load(Ordering::Acquire);
            if let Some(end) = self.cached_continuation(at, self.real_end().saturating_sub(at), generation) {
                let _ = crate::transport::scoped_priority(2, || self.start_stream(end, self.inner.total,
                    false, false, std::time::Instant::now(), generation));
            }
        }
    }

    /// Replace only a completed range. The request gate serializes adjacent
    /// completions, and the stream table protects all half-open boundaries.
    fn leapfrog(&self, finished: &Arc<crate::streaming::Region>, file: &AssistFile, revision: u64,
        now: u64) -> Option<AssistJob> {
        match self.next_partition(finished, file, revision, now) {
            Ok(job) => Some(job),
            Err(reason) => {
                eprintln!("nvp: origin-assist-refused reason={reason} finished={} epoch={}",
                    finished.position.load(Ordering::Acquire), self.epoch.load(Ordering::Acquire));
                None
            }
        }
    }

    fn next_partition(&self, finished: &Arc<crate::streaming::Region>, file: &AssistFile, revision: u64,
        now: u64) -> Result<AssistJob, &'static str> {
        let epoch = self.epoch.load(Ordering::Acquire);
        let report = *self.player_reserve.lock().expect("player reserve");
        if !self.opening_demand(report, now, epoch) {
            let report = report.ok_or("no-report")?;
            let starved = self.decoder_starved(report, now, epoch);
            if !self.startup.frame_seen() && !(starved && self.resume_byte.load(Ordering::Acquire) > 0) {
                return Err("before-frame");
            }
            if !starved && !report.playing(now, epoch) { return Err(report.idle_reason(now, epoch)); }
        }
        if self.window_full.load(Ordering::Acquire) { return Err("window-full"); }
        if self.origin_reason.lock().expect("origin reason").is_some() { return Err("origin-failure"); }
        if self.buffered_ahead_secs() + report.and_then(|r| r.ahead).unwrap_or_default() >= ASSIST_RESERVE_S {
            return Err("reserve-full");
        }
        // A refused GET must not orphan two already running responses when
        // the completed primary retires. Check admission outside the locks,
        // but let the survivors take ownership before returning a refusal.
        let admission = self.assist_generation(file, epoch, AssistKind::Playback);
        let validated = self.validated_file().ok_or("unverified-file")?;
        if validated.revision != revision || validated.file != *file { return Err("changed-route"); }
        let cursor = self.cursor.load(Ordering::Acquire);
        let bps = self.bitrate.load(Ordering::Relaxed);
        let ceiling = self.assist_ceiling(cursor, bps);
        let mut regions = self.streams.regions.lock().expect("origin streams");
        let mut slot = self.assist_partition.lock().expect("assist partition");
        let pair = slot.as_ref().ok_or("no-partition")?;
        if pair.epoch != epoch || self.epoch.load(Ordering::Acquire) != epoch { return Err("epoch"); }
        if !pair.owns(finished) { return Err("already-replaced"); }
        let mut probe = pair.independent.ok_or("unproven-bandwidth")?;
        let boundary = finished.partition_end.load(Ordering::Acquire);
        if finished.cancel.cancelled() { return Err("cancelled"); }
        if finished.error().is_some() { return Err("failed"); }
        if finished.position.load(Ordering::Acquire) != boundary
            || finished.limit.load(Ordering::Acquire) != boundary { return Err("incomplete"); }
        if !regions.iter().any(|r| Arc::ptr_eq(r, finished)) { return Err("detached"); }
        if regions.iter().any(|r| active_lane(r) && !pair.owns(r)) { return Err("other-owner"); }
        if !self.file_current(&validated) { return Err("changed-route"); }
        let mut peers: Vec<_> = regions.iter().filter(|r| active_lane(r) && pair.owns(r)).cloned().collect();
        peers.sort_unstable_by_key(|r| r.start);
        let peer = peers.first().ok_or("no-live-peer")?.clone();
        if peers.len() >= CONN_CAP { return Err("socket-cap"); }
        if peers.iter().all(|r| r.position.load(Ordering::Acquire) <= r.start) {
            return Err("waiting-for-peer-body");
        }
        // Every gap between the remaining lanes and the completed boundary
        // must already be readable. An isolated future island earns no credit.
        let mut frontier = boundary.min(peer.partition_end.load(Ordering::Acquire));
        for lane in &peers {
            let end = lane.partition_end.load(Ordering::Acquire);
            if lane.limit.load(Ordering::Acquire) != end || end == u64::MAX { return Err("unbounded-peer"); }
            if lane.awaiting_demand.load(Ordering::Acquire) || lane.read_ahead_waiting.load(Ordering::Acquire) {
                return Err("parked-peer");
            }
            if lane.start > frontier && self.resident_end(frontier, lane.start) != lane.start {
                return Err("gap-before-peer");
            }
            frontier = frontier.max(end);
        }
        if boundary > frontier && self.resident_end(frontier, boundary) != boundary {
            return Err("gap-after-peer");
        }
        frontier = frontier.max(boundary);
        if frontier >= ceiling { return Err("storage-or-lead-limit"); }
        let peer_end = peer.partition_end.load(Ordering::Acquire);
        if peers.len() == 2 {
            let required = buffer::scene_rate(self.index.lock().expect("index").as_deref(),
                cursor, bps as f64 / 8.0);
            let rate = peer.speed(now).zip(peers[1].speed(now))
                .filter(|&(a, b)| a > 0 && b > 0).map(|(a, b)| a.saturating_add(b))
                .or_else(|| probe.pair_rate(now));
            if admission.is_err() || bps < THIRD_LANE_BPS || rate.is_none_or(|v| v as f64 >= required) {
                // Both peers continue. If they prove a fresh shortfall the
                // normal controller may add the third lane again.
                probe.reset();
                *slot = Some(AssistPartition { primary: peer, helper: peers[1].clone(), extra: None,
                    old_limit: peer_end, old_partition: peer_end, epoch, independent: Some(probe) });
                let reason = if rate.is_some() { "pair-recovered" } else { "pair-unmeasured" };
                return Err(admission.err().unwrap_or(reason));
            }
        } else if peer.speed(now) == Some(0) {
            return Err("stalled-peer");
        }
        let generation = admission?;
        let split = self.resident_end(frontier, ceiling);
        let limit = split.saturating_add(2 * assist_stride(bps)).min(ceiling);
        let end = missing_assist_end(split, limit, file.total, |b| self.assist_block_present(b, split))
            .ok_or("no-missing-range")?;
        let region = Arc::new(crate::streaming::Region::supply_partition(split, end));
        regions.retain(|r| active_lane(r));
        regions.push(region.clone());
        let next_peer = peers.last().expect("active peer").clone();
        probe.reset();
        *slot = Some(AssistPartition { primary: peer, helper: peers.get(1).cloned().unwrap_or_else(|| region.clone()),
            extra: (peers.len() == 2).then(|| region.clone()), old_limit: peer_end,
            old_partition: peer_end, epoch, independent: Some(probe) });
        Ok(AssistJob { region, primary: Some(next_peer), file: file.clone(), generation, epoch, probe, demand: true })
    }

    fn finish_assist(&self, helper: &Arc<crate::streaming::Region>) {
        let regions = self.streams.regions.lock().expect("origin streams");
        let mut slot = self.assist_partition.lock().expect("assist partition");
        if let Some(pair) = slot.as_mut().filter(|a|
            a.extra.as_ref().is_some_and(|r| Arc::ptr_eq(r, helper))) {
            pair.extra = None;
            self.wake_control();
            return;
        }
        if slot.as_ref().is_some_and(|a| Arc::ptr_eq(helper, &a.helper)) {
            let assignment = slot.take().expect("assigned helper");
            if assignment.incomplete() {
                helper.cancel.cancel();
                assignment.restore(&regions, self.epoch.load(Ordering::Acquire));
            }
            self.signal();
            self.wake_control();
        }
    }

    fn cancel_shared_assist(&self, helper: &Arc<crate::streaming::Region>, epoch: u64,
        host: u64, revision: u64, now: u64, prefix: Option<ResidentSpan>) -> bool {
        let Some(shared) = self.self_weak.get().and_then(std::sync::Weak::upgrade) else { return false; };
        let mut regions = self.streams.regions.lock().expect("origin streams");
        let mut slot = self.assist_partition.lock().expect("assist partition");
        // A late sample cannot poison a new route or retire a replacement.
        let Some(assignment) = slot.as_ref().filter(|a| a.owns(helper) && !Arc::ptr_eq(&a.primary, helper))
            else { return false; };
        if self.epoch.load(Ordering::Acquire) != epoch || !active_lane(helper)
            || !self.metadata_valid.load(Ordering::Acquire)
            || self.inner.routes.state.lock().expect("origin route").revision != revision
            || !assignment.current(&regions, epoch)
            || !regions.iter().any(|r| Arc::ptr_eq(r, helper)) { return false; }
        let through = helper.position.load(Ordering::Acquire);
        if let Some(span) = prefix.filter(|s| s.len() as u64 <= through.saturating_sub(helper.start).min(BLOCK)) {
            self.retain_passive_span(through - span.len() as u64, span);
        }
        let seam = assignment.primary.partition_end.load(Ordering::Acquire);
        if assignment.extra.as_ref().is_some_and(|extra| Arc::ptr_eq(extra, helper)) {
            // Only the most recent lane contended. Both earlier owners
            // retain their fences and continue to feed the decoder.
            slot.as_mut().expect("assigned third lane").extra = None;
            *self.assist_cooldown.lock().expect("assist cooldown") =
                Some(AssistCooldown::new(host, revision, now));
            helper.cancel.cancel();
            self.signal();
            self.wake_control();
            return true;
        }
        let hole = self.resident_end(seam, through);
        let generation = self.req_gen.load(Ordering::Acquire);
        let mut continuation = None;
        if hole == seam && seam == helper.start && assignment.old_limit > seam {
            // Nothing has been committed beyond this primary. Release the
            // warm body's stop before shutting down the competing lane.
            if !assignment.restore(&regions, epoch) { return false; }
        } else if hole < self.real_end() {
            // An HTTP reader cannot seek across the retained prefix. Dial
            // its successor *now*, while the old socket and prefix are both
            // still playable. Never wait for advance_partition at the seam.
            let Some(validated) = self.validated_file().filter(|v| v.revision == revision)
                else { return false; };
            if !self.owns_playhead(generation) { return false; }
            let next = Arc::new(crate::streaming::Region::new(hole, self.real_end(), false));
            next.demand_end.store(hole.saturating_add(BLOCK).min(self.real_end()), Ordering::Release);
            if let Some(extra) = &assignment.extra { extra.cancel.cancel(); }
            regions.retain(|r| !Arc::ptr_eq(r, helper) && !r.cancel.cancelled());
            regions.push(next.clone());
            continuation = Some(AssistJob { region: next, primary: None, file: validated.file,
                generation, epoch, probe: buffer::AssistProbe::default(), demand: true });
        }
        slot.take();
        *self.assist_cooldown.lock().expect("assist cooldown") =
            Some(AssistCooldown::new(host, revision, now));
        self.assist_epoch.store(u64::MAX, Ordering::Relaxed);
        drop(slot);
        drop(regions);
        if let Some(job) = continuation {
            eprintln!("nvp: origin-assist-continuation seam={seam} first_missing={hole} held={}", hole - seam);
            shared.start_assist(job);
        }
        helper.cancel.cancel();
        self.signal();
        self.wake_control();
        true
    }

    fn release_cancelled_assist(&self, regions: &[Arc<crate::streaming::Region>]) {
        let mut slot = self.assist_partition.lock().expect("assist partition");
        if let Some(pair) = slot.as_mut() {
            if pair.epoch != self.epoch.load(Ordering::Acquire) || pair.primary.cancel.cancelled()
                || !regions.iter().any(|r| Arc::ptr_eq(r, &pair.primary)) {
                slot.take();
                return;
            }
            if pair.extra.as_ref().is_some_and(|r| r.cancel.cancelled() || r.error().is_some()) {
                pair.extra = None;
                self.wake_control();
            }
        }
        if slot.as_ref().is_some_and(|a| a.helper.cancel.cancelled() || a.helper.error().is_some()) {
            let assignment = slot.take().expect("cancelled helper");
            assignment.restore(regions, self.epoch.load(Ordering::Acquire));
            self.signal();
            self.wake_control();
        }
    }

    /// Do not throw away an open primary at a provisional boundary. If the
    /// helper is still in setup, let this socket take the range back now.
    /// Once the pair proves additive bandwidth there is no reason to park:
    /// the pump can request the next missing partition immediately.
    fn wait_at_split(&self, primary: &Arc<crate::streaming::Region>, position: u64) -> bool {
        {
            let regions = self.streams.regions.lock().expect("origin streams");
            let mut slot = self.assist_partition.lock().expect("assist partition");
            let Some(assignment) = slot.as_ref().filter(|a| Arc::ptr_eq(primary, &a.primary)
                && a.helper.start == position && a.old_limit > position) else {
                return primary.limit.load(Ordering::Acquire)
                    .min(primary.partition_end.load(Ordering::Acquire)) > position;
            };
            if !assignment.incomplete() { return false; }
            if assignment.helper.position.load(Ordering::Acquire) == position
                || assignment.helper.cancel.cancelled() || assignment.helper.error().is_some() {
                let restored = assignment.restore(&regions, self.epoch.load(Ordering::Acquire));
                slot.take();
                self.signal();
                return restored;
            }
            if assignment.independent.is_some() { return false; }
        }
        self.wait(std::time::Duration::from_millis(100))
    }

    fn assist_block_present(&self, block: u64, split: u64) -> bool {
        let base = block * BLOCK;
        let start = base.max(split);
        if self.hot.lock().expect("hot").map.contains_key(&block) { return true; }
        {
            let index = self.cold.index.lock().expect("cold index");
            if index.get(&block).is_some_and(|&(_, length, at)| at + length > start - base)
                || index.preheated_at(start).is_some()
                || index.preheated.range(start..base.saturating_add(BLOCK)).next().is_some() {
                return true;
            }
        }
        let overlaps = |(offset, span): &(u64, ResidentSpan)| *offset < base.saturating_add(BLOCK)
            && offset.saturating_add(span.len() as u64) > start;
        self.passive_spans.lock().expect("passive spans").iter()
            .any(|entry| overlaps(entry) && self.span_current(&entry.1))
            || self.metadata_spans.lock().expect("metadata spans").iter().any(overlaps)
    }

    fn hot_insert(&self, block: u64, data: Arc<Vec<u8>>)
        -> Option<(u64, Arc<Vec<u8>>, std::time::Instant)> {
        let cursor = self.cursor.load(Ordering::Relaxed);
        let limits = self.write_limits(cursor);
        let ram_only = self.cold.writable_until(limits.ahead) < BLOCK;
        let mut hot = self.hot.lock().expect("hot");
        let bitrate = self.seed.load(Ordering::Relaxed);
        if hot.len() >= hot.cap {
            hot.release_mirrors(&self.cold, cursor, bitrate);
        }
        let back_edge = if ram_only { cursor / BLOCK } else { hot.hot_window(cursor, bitrate).start };
        let ahead_edge = (cursor / BLOCK).saturating_add(if ram_only { hot.cap as u64 }
            else { self.ahead_byte_ceiling.div_ceil(BLOCK) });
        if ram_only { hot.make_room_for_unmirrored(&self.cold, cursor / BLOCK, block); }
        let evicted = hot.insert_window(block, data, back_edge, ahead_edge);
        // Playback takes the space back on the very next block. Never
        // wait on a span reader while holding hot (the usual order is
        // spans, then hot). The control tick also reconciles both tiers.
        if hot.cap.saturating_sub(hot.len()) < (PASSIVE_CHUNK / BLOCK) as usize {
            if let Ok(mut spans) = self.passive_spans.try_lock() {
                trim_speculation(&mut spans, &hot);
            }
        }
        evicted
    }

    fn observe_media(&self, time: f64) {
        if !time.is_finite() || time < 0.0 { return; }
        self.watch_progress.lock().expect("watch progress").observe(crate::origin::now_ms(), time);
        let mut previous = self.media_position.lock().expect("media position");
        let position = self.read_pos.load(Ordering::Relaxed);
        if let Some((first, first_byte)) = *previous {
            let seconds = time - first;
            if seconds > 0.0 && seconds <= 5.0 {
                self.media_rate.lock().expect("media rate").observe(now_secs(),
                    position.saturating_sub(first_byte), seconds);
            }
        }
        *previous = Some((time, position));
        drop(previous);
        self.signal();
    }

    fn signal(&self) {
        *self.wake_generation.lock().expect("wake") += 1;
        self.wake.notify_all();
    }

    fn wait(&self, duration: std::time::Duration) -> bool {
        thread_local! { static OBSERVED: std::cell::Cell<u64> = const { std::cell::Cell::new(u64::MAX) }; }
        let guard = self.wake_generation.lock().expect("wake");
        if self.inner.stop.load(Ordering::Acquire) { return false; }
        if OBSERVED.with(|observed| observed.replace(*guard) != *guard) { return true; }
        let _ = self.wake.wait_timeout(guard, duration).expect("wake");
        !self.inner.stop.load(Ordering::Acquire)
    }

    fn stop_timer(&self, duration: std::time::Duration) -> bool {
        let guard = self.wake_generation.lock().expect("wake");
        let _ = self.stop_wake.wait_timeout_while(guard, duration,
            |_| !self.inner.stop.load(Ordering::Acquire)).expect("stop wake");
        !self.inner.stop.load(Ordering::Acquire)
    }

    /// Only control events wake the scheduler. Body chunks still wake
    /// consumers through signal(), without turning the timer into a spin loop.
    fn wake_control(&self) {
        let _guard = self.wake_generation.lock().expect("wake");
        if !self.control_pending.swap(true, Ordering::AcqRel) { self.stop_wake.notify_all(); }
    }

    fn timer(&self, duration: std::time::Duration) -> bool {
        let until = std::time::Instant::now() + duration;
        let mut guard = self.wake_generation.lock().expect("wake");
        loop {
            if self.inner.stop.load(Ordering::Acquire) { return false; }
            let now = crate::origin::now_ms();
            let due = self.sample_due_ms.load(Ordering::Acquire);
            if now >= due { self.sample_due_ms.store(u64::MAX, Ordering::Release); }
            if self.control_pending.swap(false, Ordering::AcqRel) || now >= due { return true; }
            let remaining = until.saturating_duration_since(std::time::Instant::now())
                .min(std::time::Duration::from_millis(due - now));
            if remaining.is_zero() { return true; }
            guard = self.stop_wake.wait_timeout(guard, remaining).expect("control wake").0;
        }
    }

    fn park(&self) -> bool {
        thread_local! { static OBSERVED: std::cell::Cell<u64> = const { std::cell::Cell::new(u64::MAX) }; }
        let guard = self.wake_generation.lock().expect("wake");
        if self.inner.stop.load(Ordering::Acquire) { return false; }
        if OBSERVED.with(|observed| observed.replace(*guard) != *guard) { return true; }
        let _guard = self.wake.wait(guard).expect("wake");
        !self.inner.stop.load(Ordering::Acquire)
    }

    fn queue_cold(&self, block: u64, data: Arc<Vec<u8>>) {
        self.queue_span(block * BLOCK, data);
    }

    fn queue_span(&self, start: u64, data: Arc<Vec<u8>>) {
        if self.cold.writable_until(self.cold_limit(start)) < data.len() as u64 { return; }
        let sender = self.cold_tx.lock().expect("cold sender").clone();
        if let Some(sender) = sender {
            // Four blocks of bounded backpressure, in append order. Never
            // race a synchronous write against earlier queued blocks.
            let _ = sender.send((start, data));
        }
    }

    fn resident_hot_bytes(&self) -> u64 {
        let spans = self.passive_spans.lock().expect("passive spans");
        let hot = self.hot.lock().expect("hot");
        if spans.is_empty() {
            return hot.map.values().map(|(bytes, _)| bytes.len() as u64).sum();
        }
        let mut seen = std::collections::HashSet::with_capacity(hot.len() + spans.len());
        hot.map.values().map(|(bytes, _)| bytes)
            .chain(spans.iter().flat_map(|(_, span)| &span.chunks))
            .filter(|&bytes| seen.insert(Arc::as_ptr(bytes)))
            .map(|bytes| bytes.len() as u64).sum()
    }

    fn stats_json(&self) -> serde_json::Value {
        let hot_bytes = self.resident_hot_bytes() + self.hover_held();
        let mut stats = crate::metrics::counters().snapshot(self.buffered_ahead_secs(), hot_bytes);
        stats["cold_bytes"] = serde_json::json!(self.cold.resident.load(Ordering::Relaxed));
        stats["cold_budget_bytes"] = serde_json::json!(self.cold.budget.load(Ordering::Relaxed));
        stats["cold_session_written_bytes"] = serde_json::json!(self.cold.written.load(Ordering::Relaxed));
        stats["cold_read_hits"] = serde_json::json!(self.cold.hits());
        stats["steady_lead_bytes"] = serde_json::json!(self.steady_lead.load(Ordering::Relaxed));
        stats["active_media_lanes"] = serde_json::json!(self.streams.regions.lock().expect("origin streams")
            .iter().filter(|r| !r.metadata && active_lane(r)).count());
        stats["demand_assists"] = serde_json::json!(self.supply_assists.load(Ordering::Relaxed));
        stats["bitrate_bps"] = serde_json::json!(self.bitrate.load(Ordering::Relaxed));
        stats["origin_down"] = self.origin_reason.lock().expect("origin reason")
            .map(|reason| serde_json::json!({"reason": reason})).unwrap_or(serde_json::Value::Null);
        if let Some(bps) = RECENT_SUPPLY.lock().expect("recent supply").current(crate::origin::now_ms()) {
            stats["recent_supply_bps"] = serde_json::json!(bps);
        }
        let missing = self.truncated_bytes();
        if missing > 0 { stats["source_truncated_bytes"] = serde_json::json!(missing); }
        stats["origin_waits_observed"] = serde_json::json!(true);
        let host = self.inner.url_now().parse::<ureq::http::Uri>().ok().map(|uri| crate::origin::key(&uri));
        let (active_budget, active_throttle) = crate::origin::policy_for(self.scope).wait_remaining(self.scope, host);
        let (parallel_budget, parallel_throttle) = crate::origin::policy_for(self.parallel_scope)
            .wait_remaining(self.parallel_scope, None);
        if let Some(seconds) = active_budget.into_iter().chain(parallel_budget).min() {
            stats["origin_budget_wait_remaining_s"] = serde_json::json!(seconds);
        }
        if let Some(seconds) = active_throttle.into_iter().chain(parallel_throttle).max() {
            stats["origin_throttle_remaining_s"] = serde_json::json!(seconds);
        }
        stats["origin_conns"] = serde_json::json!(crate::transport::budget().live());
        stats["hot_cap"] = serde_json::json!(self.hot_target.load(Ordering::Relaxed) * BLOCK);
        let target_ms = self.ahead_target_ms.load(Ordering::Relaxed);
        stats["target_ahead_s"] = serde_json::json!(reported_target_ahead_s(target_ms));
        stats
    }

    /// The disk tier is append-only for the session: once its budget is
    /// spent it never frees. Bytes further behind the playhead than the whole
    /// budget could never be rewound to within it, so they must not spend it
    /// (a stray stream once filled all 3.2 GB with the file's first minutes
    /// while the viewer was 18 GB in). The file head stays eligible: every
    /// open and resume re-reads it.
    fn earns_disk(&self, b: u64) -> bool {
        let start = b * BLOCK;
        let budget = self.cold.budget.load(Ordering::Relaxed);
        start < DISK_HEAD_BYTES
            || start.saturating_add(budget) >= self.cursor.load(Ordering::Relaxed)
    }

    /// Promote a block into RAM and queue it for disk when it `earns_disk`,
    /// so a rewind or a seek back into fetched read-ahead is served locally.
    /// Whatever RAM evicts follows the same rule.
    fn insert_block(&self, b: u64, data: Arc<Vec<u8>>) {
        let _ = self.insert_stream_block(b, data);
    }

    /// After the bounded disk tier has stopped accepting writes, rotate
    /// each uniquely owned eviction straight back into the assembler.
    /// Data shared with a reader, a capture or a pending write is immutable.
    fn insert_stream_block(&self, b: u64, data: Arc<Vec<u8>>) -> Option<Vec<u8>> {
        if !complete_block(b, data.len(), self.real_end()) { return None; }
        let ram_only = self.cold.writable_until(self.write_limits(
            self.cursor.load(Ordering::Acquire)).ahead) < BLOCK;
        let persist = !ram_only && !self.cold.has_complete(b, data.len() as u64) && self.earns_disk(b);
        let pending = persist.then(|| data.clone());
        let evicted = self.hot_insert(b, data);
        if let Some(bytes) = pending { self.queue_cold(b, bytes); }
        self.signal();
        if let Some((old, bytes, when)) = evicted {
            if ram_only { return Arc::try_unwrap(bytes).ok(); }
            if old != b || !persist { self.tier_or_drop(old, bytes, when); }
        }
        self.spare_blocks.lock().expect("spare blocks").pop()
    }

    /// A block RAM evicted goes to disk if it is not there yet and still
    /// `earns_disk`; otherwise it is dropped and refetched if ever wanted.
    fn tier_or_drop(&self, old: u64, bytes: Arc<Vec<u8>>, _when: std::time::Instant) {
        if !self.cold.has_complete(old, bytes.len() as u64) && self.earns_disk(old) {
            // Both the queued and synchronous paths recheck the current
            // allowance before the append.
            self.queue_cold(old, bytes);
        }
    }

    /// Resize the hot window from measurement. Evicted blocks keep the same
    /// played-vs-read-ahead rule as a normal insert.
    fn resize_hot(&self, blocks: u64) {
        let evicted = self.hot.lock().expect("hot").set_cap(blocks as usize);
        self.trim_speculative_spans();
        for (b, data, when) in evicted {
            self.tier_or_drop(b, data, when);
        }
        self.hot_target.store(blocks, Ordering::Relaxed);
    }

    /// D5: give the window back to the OS. Called after five quiet minutes and
    /// when the session ends.
    fn drop_hot(&self) {
        self.spare_blocks.lock().expect("spare blocks").clear();
        self.passive_spans.lock().expect("passive spans").clear();
        let mut hot = self.hot.lock().expect("hot");
        *hot = Hot::new(hot.cap);
    }

    fn is_covered(&self, b: u64) -> bool {
        let length = self.real_end().saturating_sub(b.saturating_mul(BLOCK)).min(BLOCK);
        if length == 0 { return false; }
        let hot = self.hot.lock().expect("hot").map.get(&b)
            .is_some_and(|(data, _)| data.len() as u64 == length);
        hot || self.cold.has_complete(b, length)
    }

    fn throttled(&self) -> bool {
        now_secs() < self.throttle_until.load(Ordering::Relaxed)
    }

    fn cancel_future_assists(&self, reason: &str) {
        let cursor = self.cursor.load(Ordering::Acquire);
        let released: Vec<_> = self.streams.regions.lock().expect("origin streams").iter()
            .filter(|lane| lane.supply_assist && lane.start > cursor && active_lane(lane))
            .cloned().collect();
        for lane in released {
            lane.cancel.cancel();
            let at = lane.position.load(Ordering::Acquire);
            let end = lane.limit.load(Ordering::Acquire);
            eprintln!("nvp: origin-assist-cancel reason={reason} at={at} end={end}");
        }
        self.release_cancelled_assist(&self.streams.regions.lock().expect("origin streams"));
    }

    fn stop_optional_transfers(&self) {
        self.cool_until.fetch_max(now_secs().saturating_add(60), Ordering::Release);
        self.cancel_preheats();
        self.cancel_future_assists("provider-pressure");
    }

    /// request_since already charged the final response to the host policy
    /// and shared lease once. Mirror its deadline solely for the local pump.
    fn provider_pressure(&self, response: &crate::metrics::Response) -> bool {
        let status = response.status().as_u16();
        if !matches!(status, 429 | 503) { return false; }
        self.stop_optional_transfers();
        if !throttle_status(status, response.headers().contains_key("retry-after")) { return false; }
        let key = crate::origin::key(response.get_uri());
        if let Some(seconds) = crate::origin::policy_for(self.scope).wait_remaining(self.scope, Some(key)).1 {
            self.throttle_until.fetch_max(now_secs().saturating_add(seconds), Ordering::Relaxed);
        }
        true
    }

    /// Try to take a slot while keeping `ceil` reachable for demand.
    fn try_slot_ceil(&self, ceil: usize) -> bool {
        let mut n = self.slots.lock().expect("slots");
        if *n < ceil {
            *n += 1;
            self.conn_peak.fetch_max(*n, Ordering::Relaxed);
            return true;
        }
        false
    }

    fn release_slot(&self) {
        let mut n = self.slots.lock().expect("slots");
        *n = n.saturating_sub(1);
        self.slot_cvar.notify_all();
        self.signal();
    }

    /// A1: media time to byte. With the cue index this is exact; before it
    /// arrives the file is assumed CBR, which is good enough for a hover only.
    fn byte_for_time(&self, t: f64) -> u64 {
        let total = self.real_end();
        if let Some(idx) = self.index.lock().expect("index").clone() {
            return idx.byte_at(t);
        }
        let bps = self.seed.load(Ordering::Relaxed).max(1) as f64;
        let dur = (total as f64 * 8.0 / bps).max(1.0);
        ((t.max(0.0) / dur) * total as f64) as u64 % total.max(1)
    }

    /// An estimated resume can fall just beyond the cached header. Starting
    /// mid-block leaves a hole before the estimate: the opening read then
    /// cancels the warm response and requests the same bytes again. Bridge
    /// only the adjacent block of the bounded (at most 8 MiB) opening head.
    fn adjacent_warm_start(&self, byte: u64) -> u64 {
        let block = byte / BLOCK;
        if !(1..=8).contains(&block) || byte.is_multiple_of(BLOCK)
            || !self.startup.index_done() || self.index.lock().expect("index").is_some() {
            return byte;
        }
        let start = block * BLOCK;
        if !self.cold.has_byte(start) && self.cached_run_end(0) == Some(start) { start } else { byte }
    }

    /// A2: the cue at or before `t`, so a far seek can be snapped to the same
    /// cluster A1 prefetched instead of landing between cues.
    fn snap_time(&self, t: f64) -> (f64, u64) {
        if let Some(idx) = self.index.lock().expect("index").clone() {
            return idx.snap(t);
        }
        (t, self.byte_for_time(t))
    }

    /// A1/Y: bytes held by the hover queue. They count inside H, because each
    /// published byte is also installed as a hot block.
    fn hover_held(&self) -> u64 {
        self.hover
            .lock()
            .expect("hover")
            .iter()
            .map(|(_, d)| d.len() as u64)
            .sum()
    }

    fn trim_speculative_spans(&self) -> u64 {
        let mut spans = self.passive_spans.lock().expect("passive spans");
        spans.retain(|(_, span)| self.span_current(span));
        if spans.is_empty() { return 0; }
        trim_speculation(&mut spans, &self.hot.lock().expect("hot"))
    }

    /// A1: bytes already streamed for a hover span that starts at `off`.
    fn take_hover(&self, off: u64) -> Option<Vec<u8>> {
        let mut h = self.hover.lock().expect("hover");
        let i = h.iter().position(|(o, d)| *o == off && !d.is_empty())?;
        let (_, data) = h.remove(i)?;
        Some(data)
    }

    /// A1: queue one 2 MiB span at the cue. Returns the block-aligned start
    /// the player should actually seek to; superseding an older hover is just
    /// a newer generation, and the fetch loop drops the stale body.
    fn request_prefetch(&self, off: u64) -> u64 {
        self.request_prefetch_range(off, SEEK_BODY)
    }

    fn request_prefetch_range(&self, off: u64, bytes: u64) -> u64 {
        let total = self.inner.total;
        if total == 0 {
            return 0;
        }
        let start = (off / BLOCK) * BLOCK;
        let len = bytes.min(self.cap.load(Ordering::Relaxed)).min(total.saturating_sub(start));
        if len == 0 || self.blocks_local(start, len as usize) { return start; }
        let now = now_secs();
        {
            // At most six hovers per ten seconds: a scrub across a grid must
            // not turn into a fetch per cell.
            let mut stamps = self.prefetch_stamps.lock().expect("prefetch stamps");
            stamps.retain(|t| now.saturating_sub(*t) < 10);
            if stamps.len() >= 6 {
                return start;
            }
            stamps.push(now);
        }
        {
            // Eight spans is 16 MiB, and they all live inside the hot cap.
            let mut spans = self.prefetch_spans.lock().expect("prefetch spans");
            spans.retain(|s| *s != start);
            spans.push_back(start);
            while spans.len() > 8 {
                spans.pop_front();
            }
        }
        {
            let mut h = self.hover.lock().expect("hover");
            h.retain(|(o, _)| *o != start);
            h.push_front((start, Vec::new()));
            while h.len() > 8 {
                h.pop_back();
            }
        }
        let gen = self.prefetch_gen.fetch_add(1, Ordering::Relaxed) + 1;
        let replaced = self.prefetch.lock().expect("prefetch").replace(PrefetchJob {
            generation: gen, offset: start, length: len, predicted: false,
        });
        if replaced.is_some_and(|job| job.predicted) {
            self.prediction.lock().expect("prediction").finish(crate::origin::now_ms());
        }
        self.signal();
        start
    }

    fn prediction_ready(&self) -> bool {
        let now = crate::origin::now_ms();
        let cursor = self.cursor.load(Ordering::Relaxed);
        let healthy = self.window_full.load(Ordering::Relaxed)
            && !self.ahead_hold.load(Ordering::Relaxed)
            && self.media_position.lock().expect("media position").is_some()
            && now_secs().saturating_sub(self.last_activity.load(Ordering::Relaxed)) < 5
            && self.streams.regions.lock().expect("origin streams").iter().any(|region|
                !region.metadata && !region.cancel.cancelled() && region.error().is_none()
                && region.position.load(Ordering::Acquire) > region.start
                && region.position.load(Ordering::Acquire) >= cursor);
        let policy = crate::origin::policy_for(self.scope);
        prediction_permitted(self.startup.frame_seen(), healthy,
            now < self.settle_until.load(Ordering::Relaxed) || policy.background_paused(),
            self.throttled(), self.origin_reason.lock().expect("origin reason").is_some()
                || self.fail_run.load(Ordering::Relaxed) > 0
                || now_secs() < self.cool_until.load(Ordering::Relaxed))
            && !policy.foreground_waiting(self.scope, 0)
            && !self.inner.stop.load(Ordering::Acquire)
            && !self.prediction.lock().expect("prediction").failed
            && self.urgent.lock().expect("urgent").off == NO_URGENT
    }

    fn request_prediction(&self) {
        let target = self.resume_byte.load(Ordering::Relaxed);
        if target == 0 || target >= self.real_end() { return; }
        let start = target / BLOCK * BLOCK;
        let now = crate::origin::now_ms();
        if !self.prediction.lock().expect("prediction").eligible(now, start)
            || !self.prediction_ready() { return; }
        let length = SEEK_BODY.min(4 << 20).min(self.real_end().saturating_sub(start));
        if self.cap.load(Ordering::Relaxed) < length { return; }
        if self.streams.regions.lock().expect("origin streams").iter()
            .any(|region| !region.cancel.cancelled() && region.pending_window(start, self.reuse_ahead())) {
            return;
        }
        let mut pending = self.prefetch.lock().expect("prefetch");
        if pending.is_some() { return; }
        let mut stamps = self.prefetch_stamps.lock().expect("prefetch stamps");
        stamps.retain(|stamp| now_secs().saturating_sub(*stamp) < 10);
        if stamps.len() >= 6 { return; }
        if !self.prediction.lock().expect("prediction").claim(now, start, true,
            self.blocks_local(start, length as usize)) { return; }
        stamps.push(now_secs());
        let generation = self.prefetch_gen.fetch_add(1, Ordering::Relaxed) + 1;
        *pending = Some(PrefetchJob { generation, offset: start, length, predicted: true });
        drop(pending);
        self.signal();
    }

    fn receive_prediction(&self, job: PrefetchJob, region: Arc<crate::streaming::Region>) {
        let epoch = self.epoch.load(Ordering::Relaxed);
        let version = self.inner.link.version();
        let failures = self.fetch_fail.load(Ordering::Relaxed);
        let cancelled = || region.cancel.cancelled() || !self.prediction_ready()
            || self.epoch.load(Ordering::Relaxed) != epoch
            || self.inner.link.version() != version
            || self.fetch_fail.load(Ordering::Relaxed) != failures
            || self.prefetch_gen.load(Ordering::Relaxed) != job.generation;
        let stop = Arc::new(AtomicBool::new(false));
        let shared = self.self_weak.get().and_then(std::sync::Weak::upgrade);
        let Some(shared) = shared else { region.cancel.cancel(); return; };
        let owned = region.clone();
        let flag = stop.clone();
        let monitor = std::thread::spawn(move || {
            while !flag.load(Ordering::Acquire) && !owned.cancel.cancelled() {
                if !shared.prediction_ready() || shared.epoch.load(Ordering::Relaxed) != epoch
                    || shared.inner.link.version() != version
                    || shared.fetch_fail.load(Ordering::Relaxed) != failures
                    || shared.prefetch_gen.load(Ordering::Relaxed) != job.generation {
                    owned.cancel.cancel();
                    break;
                }
                std::thread::park_timeout(std::time::Duration::from_millis(25));
            }
        });
        let result = (|| -> Result<()> {
            if cancelled() { return Ok(()); }
            if self.inner.routes.discovering() { bail!("origin discovery pending"); }
            let url = self.inner.url_now();
            let request = ranged_request_with_agent(&self.background_agent, &url, job.offset, job.length)
                .config().max_redirects(0).build();
            let mut response = crate::transport::scoped_scope(self.scope,
                || crate::transport::scoped_generation(0,
                || crate::transport::background(
                || crate::transport::owned(region.cancel.clone(),
                || crate::metrics::request(request, job.offset, job.length)))))?;
            if cancelled() { return Ok(()); }
            let status = response.status().as_u16();
            if self.provider_pressure(&response) {
                self.prediction.lock().expect("prediction").failed = true;
                bail!("predicted origin throttled");
            }
            if status != 206 { bail!("predicted origin refused range"); }
            check_range(&response, job.offset)?;
            let mut body = response.reader();
            let mut assembler = BlockAssembler::new(job.offset, BLOCK);
            let mut position = job.offset;
            let end = job.offset + job.length;
            let mut output = [0u8; 65536];
            while position < end {
                if cancelled() { return Ok(()); }
                let amount = crate::transport::owned(region.cancel.clone(),
                    || body.read(&mut output[..(end - position).min(65536) as usize]))?;
                if amount == 0 { bail!("predicted origin short body"); }
                assembler.push_recycling(&output[..amount], |block, bytes|
                    self.insert_stream_block(block, Arc::new(bytes)));
                region.publish(position, &output[..amount]);
                position += amount as u64;
                self.fetched.fetch_add(amount as u64, Ordering::Relaxed);
                self.spec_hover.fetch_add(amount as u64, Ordering::Relaxed);
                self.signal();
            }
            assembler.finish(self.real_end(), |block, bytes|
                self.insert_block(block, Arc::new(bytes)));
            Ok(())
        })();
        if result.is_err() && !region.cancel.cancelled()
            && self.epoch.load(Ordering::Relaxed) == epoch
            && self.inner.link.version() == version {
            self.prediction.lock().expect("prediction").failed = true;
        }
        stop.store(true, Ordering::Release);
        region.cancel.cancel();
        monitor.thread().unpark();
        let _ = monitor.join();
        self.signal();
    }



    /// Credit contiguous media beyond the decoder cursor. A cached prefix
    /// or an isolated helper partition cannot bridge a missing block.
    fn buffered_ahead_secs(&self) -> f64 {
        let position = self.cursor.load(Ordering::Relaxed);
        let total = self.real_end();
        if position >= total { return 0.0; }
        let cursor = position / BLOCK;
        let want = self.ahead_blocks.load(Ordering::Relaxed).max(1);
        // The block under the playhead may be mid-flight: it is being handed
        // to the player from the region, not yet assembled into the cache. The
        // read-ahead starts at the next block boundary.
        let boundary = (cursor + 1).saturating_mul(BLOCK).min(total);
        let current_end = if self.is_covered(cursor) {
            boundary
        } else {
            let mut end = self.cold.span_end(position).unwrap_or(position).min(boundary);
            let mut probe = [0; 1];
            for region in self.streams.regions.lock().expect("origin streams").iter() {
                if region.read(position, &mut probe) > 0 {
                    end = end.max(region.position.load(Ordering::Relaxed).min(boundary));
                }
            }
            end
        };
        if current_end < boundary { return self.media_seconds_between(position, current_end); }
        let end_byte = {
            let hot = self.hot.lock().expect("hot");
            let index = self.cold.index.lock().expect("cold index");
            hot.complete_end(&index, boundary, cursor.saturating_add(want), total)
        };
        self.media_seconds_between(position, end_byte)
    }

    fn media_seconds_between(&self, position: u64, end_byte: u64) -> f64 {
        if let Some(index) = self.index.lock().expect("index").as_ref().filter(|i| i.len() >= 2) {
            return (index.media_time_at_byte(end_byte) - index.media_time_at_byte(position)).max(0.0);
        }
        let bps = self.bitrate.load(Ordering::Relaxed).max(1) as f64 / 8.0;
        end_byte.saturating_sub(position) as f64 / bps
    }

    /// A read of the container header during a resume, before the first
    /// frame: the first 2 MiB, or anything mpv's opening request reads below
    /// half the resume byte. Treating it as playback opened an unbounded
    /// stream that cancelled the resume fetch and pulled the whole gap.
    fn resume_head(&self, off: u64, generation: u64) -> bool {
        let resume = self.resume_byte.load(Ordering::Relaxed);
        if resume == 0 || self.startup.frame_seen() { return false; }
        let head = self.head_gen.load(Ordering::Relaxed);
        off < 2 * BLOCK || (head != 0 && generation == head && off < resume / 2)
    }

    /// A redirect was pinned, a direct media response was verified, or
    /// the head came from the local cache.
    fn head_walked(&self) -> bool {
        let walked = {
            let route = self.inner.routes.state.lock().expect("origin route");
            route.pinned.is_some() || route.direct && route.verified.is_some()
        };
        walked
            || self.cold.has_byte(0)
            || self.hot.lock().expect("hot").map.contains_key(&0)
    }

    /// Either the click or Cues can arrive first. Both attempt the same
    /// one-shot claim. Keep the token until dispatch so even a media GET
    /// at the estimated byte can take precedence while the worker waits.
    fn start_indexed_resume(self: &Arc<Self>) {
        let (request, resume) = {
            let mut slot = self.pending_resume.lock().expect("pending resume");
            let Some(request) = slot.as_mut().filter(|r| !r.scheduled) else { return; };
            let index = self.index.lock().expect("index");
            let Some(index) = index.as_ref().filter(|idx| !idx.is_empty()
                && idx.total == self.real_end()) else { return; };
            request.scheduled = true;
            (*request, index.byte_at(request.time).min(self.real_end().saturating_sub(1)))
        };
        self.spawn_worker(move |s| {
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(4);
            while !s.head_walked() && std::time::Instant::now() < deadline {
                if s.start_request.load(Ordering::Acquire) != request.request
                    || !s.wait(std::time::Duration::from_millis(50)) { return; }
            }
            let _gate = s.request_gate.lock().expect("request gate");
            let mut slot = s.pending_resume.lock().expect("pending resume");
            if slot.as_ref().is_none_or(|r| r.request != request.request) { return; }
            slot.take();
            drop(slot);
            if s.inner.stop.load(Ordering::Acquire) || s.startup.frame_seen()
                || !s.metadata_valid.load(Ordering::Acquire) || resume >= s.real_end()
                || s.start_request.load(Ordering::Acquire) != request.request
                || s.epoch.load(Ordering::Acquire) != request.epoch
                || s.inner.link.version() != request.version
                || s.resume_byte.load(Ordering::Acquire) != request.hint
                || s.cursor.load(Ordering::Acquire) != request.hint { return; }
            s.resume_byte.store(resume, Ordering::Release);
            s.cursor.store(resume, Ordering::Release);
            s.read_pos.store(resume, Ordering::Release);
            s.note_foreground();
            let start = s.resident_end(resume, resume.saturating_add(SEEK_BODY));
            if start < s.real_end() && start.saturating_sub(resume) < SEEK_BODY {
                let _ = s.start_stream(start, s.inner.total, false, false,
                    request.requested_at, s.req_gen.load(Ordering::Acquire));
            }
            s.signal();
        });
    }

    fn blocks_local(&self, off: u64, max: usize) -> bool {
        let end = off.saturating_add((max as u64).min(SEEK_BODY)).min(self.real_end());
        off < end && self.resident_end(off, end) == end
    }

    /// Decide what a GET does to the playhead and which generation it owns.
    ///
    /// C2.1: supersession follows intent, not arrival. A GET takes a new
    /// generation -- and so retires the reads already in flight -- only when it
    /// comes from the connection that owns the playhead (the player, whose next
    /// GET replaces its own) or when it is a real seek from a new connection. A
    /// probe, an index read or one of several parallel ranges keeps
    /// `PARALLEL_GEN`, so concurrent readers at other offsets are served
    /// normally instead of pushing each other into `read_passive`.
    #[cfg(test)]
    fn begin_request(&self, start: u64, conn: u64) -> (u64, SeekAction) {
        self.begin_ranged(start, conn, None)
    }

    fn seek_target(&self, seconds: Option<f64>, offset: Option<u64>) -> Option<SeekTarget> {
        let last = self.real_end().checked_sub(1)?;
        let window = |at: u64, radius: u64|
            (at.saturating_sub(radius), at.saturating_add(radius).min(last));
        if let Some(at) = offset.filter(|&at| at <= last) {
            return Some(SeekTarget { window: window(at, SEEK_WINDOW), landing: (at, at) });
        }
        let seconds = seconds.filter(|t| t.is_finite() && *t >= 0.0)?;
        let index = self.index.lock().expect("index").clone();
        if let Some(index) = index.filter(|i| i.len() >= 2 && i.len() == i.bytes.len()
            && i.total == self.real_end()) {
            // Include the keyframe before the target, adjacent VBR clusters
            // and small demuxer alignment reads around both endpoints.
            let preroll = (seconds - 2.0).max(0.0);
            let low = index.byte_at(preroll);
            let high = index.byte_after(seconds + 2.0);
            // A sparse cue before the preroll interval can be a whole
            // chapter away. Include it only if it is the target keyframe.
            let first = index.byte_after(preroll).min(index.byte_at(seconds));
            return Some(SeekTarget {
                window: (low.saturating_sub(SEEK_WINDOW), high.saturating_add(SEEK_WINDOW).min(last)),
                landing: (first, index.byte_at(seconds + 2.0)),
            });
        }
        let duration = self.duration_us.load(Ordering::Acquire) as f64 / 1e6;
        if duration <= 0.0 { return None; }
        let at = ((seconds / duration).min(1.0) * last as f64) as u64;
        // Without cues the estimate is less precise. Only reject a retry
        // near the previous cursor, never a new jump based on the estimate.
        let tolerance = bytes_for_seconds(self.seed.load(Ordering::Relaxed), 4);
        Some(SeekTarget { window: window(at, tolerance.max(SEEK_WINDOW)), landing: window(at, tolerance) })
    }

    // Called with request_gate held before the proxy claims a generation.
    fn reject_reconnect(&self, start: u64, bounded: Option<u64>, now: u64) -> bool {
        if bounded.is_some() || start == 0 || !self.startup.frame_seen() { return false; }
        let mut pending = self.committed_seek.lock().expect("committed seek");
        let Some(commit) = *pending else { return false; };
        let total = self.real_end();
        if start >= total.saturating_sub(TAIL_PROBE)
            && tail_metadata(start, total, bounded, true, self.index.lock().expect("index").as_deref()) {
            return false;
        }
        let generation = self.req_gen.load(Ordering::Acquire);
        let reject = commit.obsolete(now, generation, self.withdrawn_gen.load(Ordering::Acquire), start)
            && start.abs_diff(self.cursor.load(Ordering::Acquire)) <= SEEK_WINDOW;
        // An accepted GET consumes the command only when it takes the
        // playhead in begin_ranged. A parallel read cannot claim it.
        if reject && commit.target.is_none() { *pending = None; }
        if reject {
            eprintln!("nvp: client-obsolete-reconnect gen={generation} start={start} age_ms={} window={:?}",
                now.saturating_sub(commit.at_ms), commit.target.map(|t| t.window));
        }
        reject
    }

    /// `bounded` is the length of an explicit, closed Range (`bytes=a-b` ending
    /// before EOF); `None` for an open-ended read such as mpv's.
    fn begin_ranged(&self, start: u64, conn: u64, bounded: Option<u64>) -> (u64, SeekAction) {
        let cursor = self.cursor.load(Ordering::Relaxed);
        // Intent is judged on the playhead's terms first: any range further
        // than SEEK_WINDOW from it is a seek, whichever connection it is on.
        let total = self.real_end();
        let metadata = start > 0 && start >= total.saturating_sub(TAIL_PROBE)
            && tail_metadata(start, total, bounded, self.startup.frame_seen(),
                self.index.lock().expect("index").as_deref());
        let intent = seek_decision(start, cursor, metadata, true);
        if intent == SeekAction::Tail { return (PARALLEL_GEN, intent); }
        if !self.startup.frame_seen() && (self.resume_byte.load(Ordering::Acquire) == 0
            || start >= 2 * BLOCK) {
            self.pending_resume.lock().expect("pending resume").take();
        }
        let owner = self.owner_conn.load(Ordering::Relaxed);
        let parallel_range = bounded.is_some_and(|len| len <= PARALLEL_RANGE_MAX)
            && start >= self.demand_start.load(Ordering::Acquire)
            && start.abs_diff(cursor) <= seek_join_ahead(self.reuse_ahead());
        let near_owner = owner != 0 && owner != conn && bounded.is_none()
            && intent == SeekAction::Near
            && self.owner_activity.lock().expect("owner activity")
                .is_some_and(|at| at.elapsed() <= std::time::Duration::from_secs(1))
            && start.abs_diff(cursor) <= seek_join_ahead(self.reuse_ahead());
        if near_owner {
            self.demand_end.fetch_max(start.saturating_add(65536)
                .min(self.inner.total), Ordering::Release);
            self.signal();
            return (PARALLEL_GEN, SeekAction::Near);
        }
        if owner != 0 && owner != conn && parallel_range {
            self.demand_end.fetch_max(start.saturating_add(bounded.unwrap()), Ordering::Release);
            self.signal();
            return (PARALLEL_GEN, SeekAction::Near);
        }
        // A second gesture can arrive inside the one-second snap window,
        // even before the previous socket closes. Once the active reader
        // delivered two full 64 KiB reads, don't merge a new slow, cold
        // forward jump into it. A snap/index pair that hasn't served its
        // first response yet must still share the original connection.
        let progressed = self.read_pos.load(Ordering::Relaxed)
            .saturating_sub(self.demand_start.load(Ordering::Acquire)) >= 2 * 65536;
        let open_ahead = if intent == SeekAction::Seek && bounded.is_none() && progressed
            && start > cursor && !self.blocks_local(start, SEEK_BODY as usize) {
            self.open_seek_reach(start, cursor)
        } else { None };
        let demand_ahead = (self.duration_us.load(Ordering::Relaxed) > 0
            && (bounded.is_some() || owner == 0 && self.startup.frame_seen()))
            .then(|| self.demand_ahead(self.seed.load(Ordering::Relaxed)));
        let bounded_ahead = match (demand_ahead, open_ahead) {
            (Some(a), Some(b)) => Some(a.min(b)),
            _ => demand_ahead.or(open_ahead),
        };
        let joins_stream = self.streams.regions.lock().expect("origin streams").iter()
            .any(|region| self.stream_survives_seek(region, start)
                && bounded_ahead.is_none_or(|ahead|
                    start.saturating_sub(region.position.load(Ordering::Acquire)) <= ahead));
        let joins_owner = owner == conn && parallel_range
            && self.streams.regions.lock().expect("origin streams").iter()
                .any(|region| self.stream_survives_seek(region, start));
        let mut activity = self.owner_activity.lock().expect("owner activity");
        let idle = activity.is_some_and(|at| at.elapsed() > std::time::Duration::from_secs(1));
        if owner != 0 && owner != conn && idle {
            self.owner_conn.store(0, Ordering::Relaxed);
        }
        let owns = owner == 0 || owner == conn || idle;
        // A snapped seek and the index read that follows it are one gesture:
        // treating the second as a new seek cancelled the stream the first had
        // just opened.
        let coalesced = intent == SeekAction::Seek
            && (bounded_ahead.is_none() || joins_stream) && {
            let previous = *self.last_seek.lock().expect("last seek");
            previous.is_some_and(|get| seek_coalesces(
                crate::origin::now_ms().saturating_sub(get.at_ms), get.start, start,
                seek_join_ahead(self.reuse_ahead())))
        };
        // F2: a player with several range workers sends small closed ranges
        // ahead of its own playhead from other connections while the owner is
        // still active. They are read-ahead, not seeks: taking the playhead
        // cancelled the stream the owner had just opened and spent the origin
        // budget on replacements (the far seek then waited ~46 s). A real seek
        // is open-ended or lands outside the join window.
        if !owns && (intent != SeekAction::Seek || coalesced || parallel_range) {
            if let Some(length) = bounded {
                self.demand_end.fetch_max(start.saturating_add(length.min(PARALLEL_RANGE_MAX))
                    .min(self.inner.total), Ordering::Release);
                self.signal();
            }
            // A reader that is not seeking is served at its own offset and
            // leaves the generation, the cursor and every stream alone.
            return (PARALLEL_GEN, seek_decision(start, cursor, metadata, false));
        }
        self.owner_conn.store(conn, Ordering::Relaxed);
        *activity = Some(std::time::Instant::now());
        drop(activity);
        let gen = self.req_gen.fetch_add(1, Ordering::SeqCst) + 1;
        self.drop_stale_urgent(gen);
        if self.resume_byte.load(Ordering::Relaxed) > 0 && !self.startup.frame_seen() && start < 2 * BLOCK {
            self.head_gen.store(gen, Ordering::Relaxed);
            return (gen, SeekAction::Tail);
        }
        let startup_range = gen == 1 && parallel_range
            && self.resume_byte.load(Ordering::Relaxed) == 0;
        let action = if intent == SeekAction::Seek && (coalesced || joins_owner || startup_range) {
            SeekAction::Near
        } else { intent };
        // Consume a pre-GET command here, after excluding probes and parallel
        // reads. Its fence and first-start reservation are already in effect.
        let committed = bounded.is_none() && self.committed_seek.lock().expect("committed seek")
            .take().is_some_and(|commit| commit.generation == gen - 1
                && crate::origin::now_ms().saturating_sub(commit.at_ms) < SEEK_SETTLE_MS
                && commit.target.is_none_or(|target| target.matches(start)));
        if action == SeekAction::Seek {
            self.cancel_preheats();
            let playing = self.startup.frame_seen();
            *self.last_seek.lock().expect("last seek") = Some(SeekGet {
                start, at_ms: crate::origin::now_ms(),
                awaiting_commit: (bounded.is_none() && playing && !committed).then_some(gen),
            });
            // Even a completely resident click must wake the old budget
            // waiter. There may be no new GET to publish this generation.
            let policy = crate::origin::policy_for(self.scope);
            policy.supersede(self.scope, gen);
            if !committed {
                if playing { policy.note_seek(); } else { policy.note_startup_reposition(); }
            }
            self.note_foreground();
        }
        match action {
            SeekAction::Seek if self.blocks_local(start, SEEK_BODY as usize) => {
                if start.abs_diff(cursor) > seek_join_ahead(self.reuse_ahead()) {
                    self.seek_cancel(start, gen, None);
                }
                // Even behind the pump's ring, cached playback can catch up:
                // keep the pump and let cursor backpressure park it. Normal
                // continuation/miss registration replaces it only when it
                // cannot reach the next uncached byte, making it pointless.
                self.ahead_hold.store(false, Ordering::Relaxed);
                self.cursor.store(start, Ordering::Relaxed);
                self.read_pos.store(start, Ordering::Relaxed);
                self.signal();
            }
            SeekAction::Seek => {
                self.ahead_hold.store(false, Ordering::Relaxed);
                let gap = start.abs_diff(cursor);
                // Parallel ranges, the snapped seek + index pair and cached
                // playback have all been handled above. Only bound a genuine
                // open-ended seek that would otherwise drain a cold gap.
                let bounded_ahead = bounded_ahead.or_else(|| {
                    if bounded.is_none() && !progressed { self.open_seek_reach(start, cursor) } else { None }
                });
                let reuse = {
                    let regions = self.streams.regions.lock().expect("origin streams");
                    regions.iter().any(|region| self.stream_survives_seek(region, start)
                        && bounded_ahead.is_none_or(|ahead|
                            start.saturating_sub(region.position.load(Ordering::Acquire)) <= ahead))
                };
                eprintln!("nvp: seek-{} gap={gap}", if reuse { "reuse" } else { "new" });
                self.seek_cancel(start, gen, bounded_ahead);
                self.cursor.store(start, Ordering::Relaxed);
                self.read_pos.store(start, Ordering::Relaxed);
                self.ramp_from.store(now_secs(), Ordering::Relaxed);
                *self.watch_progress.lock().expect("watch progress") = WatchProgress::default();
                self.fill_stage.store(0, Ordering::Relaxed);
                self.whole.store(false, Ordering::Relaxed);
                self.window_full.store(false, Ordering::Relaxed);
                let (_, end) = self.window_bounds(0.0, 120.0);
                self.ahead_blocks.store(self.watch_ahead_blocks().unwrap_or_else(||
                    end.div_ceil(BLOCK).saturating_sub(start / BLOCK).max(4)),
                    Ordering::Relaxed);
                self.settle_until.store(crate::origin::now_ms() + SEEK_SETTLE_MS, Ordering::Relaxed);
                self.want_conns.store(1, Ordering::Relaxed);
                self.signal();
            }
            SeekAction::Near => {
                self.ahead_hold.store(false, Ordering::Relaxed);
                self.cursor.store(start, Ordering::Relaxed);
                self.read_pos.store(start, Ordering::Relaxed);
                self.signal();
            }
            // Metadata probes and parallel requests leave the playhead and
            // every in-flight transfer exactly as they are.
            _ => {}
        }
        let demand = start.saturating_add(bounded.unwrap_or(0).min(PARALLEL_RANGE_MAX))
            .min(self.inner.total);
        if action == SeekAction::Seek {
            self.demand_start.store(start, Ordering::Release);
            self.demand_end.store(demand, Ordering::Release);
        } else {
            self.demand_end.fetch_max(demand, Ordering::Release);
        }
        self.signal();
        (gen, action)
    }

    /// A new long media GET can arrive just before the old socket closes. Its
    /// headers correctly classified it as parallel at that instant. After it
    /// actually delivers bytes, let it inherit that abandoned playhead. Never
    /// revive a reader across an intervening GET or seek.
    fn inherit_reader(&self, conn: u64, parent: u64, epoch: u64, off: u64, remaining: u64) -> u64 {
        if self.owner_conn.load(Ordering::Acquire) != 0 { return PARALLEL_GEN; }
        let _request = self.request_gate.lock().expect("request gate");
        if self.owner_conn.load(Ordering::Relaxed) != 0
            || self.req_gen.load(Ordering::Relaxed) != parent
            || self.epoch.load(Ordering::Acquire) != epoch {
            return PARALLEL_GEN;
        }
        self.owner_conn.store(conn, Ordering::Release);
        *self.owner_activity.lock().expect("owner activity") = Some(std::time::Instant::now());
        let generation = self.req_gen.fetch_add(1, Ordering::SeqCst) + 1;
        self.drop_stale_urgent(generation);
        self.ahead_hold.store(false, Ordering::Relaxed);
        self.cursor.store(off, Ordering::Relaxed);
        self.read_pos.store(off, Ordering::Relaxed);
        self.request_span.store(remaining, Ordering::Relaxed);
        self.demand_start.store(off, Ordering::Release);
        self.demand_end.fetch_max(off, Ordering::Release);
        self.signal();
        eprintln!("nvp: reader-handoff gen={generation} off={off}");
        generation
    }

    /// A seek retired every piece of work for the old position. The epoch bump
    /// makes every in-flight worker drop its response on the next read (closing
    /// a socket the origin may still be writing to); the settle window keeps
    /// read-ahead from opening replacements until the urgent stream is moving.
    fn seek_cancel(&self, off: u64, gen: u64, bounded_ahead: Option<u64>) {
        let mut regions = self.streams.regions.lock().expect("origin streams");
        for region in regions.iter() {
            if self.stream_survives_seek(region, off) && bounded_ahead.is_none_or(|ahead|
                off.saturating_sub(region.position.load(Ordering::Acquire)) <= ahead) { continue; }
            if !region.metadata { region.cancel.cancel(); }
        }
        self.release_cancelled_assist(&regions);
        regions.retain(|region| !region.cancel.cancelled());
        drop(regions);
        self.epoch.fetch_add(1, Ordering::Relaxed);
        self.playback_cap.store(u64::MAX, Ordering::Relaxed);
        self.steady_lead.store(0, Ordering::Relaxed);
        self.inflight.lock().expect("inflight").clear();
        *self.urgent.lock().expect("urgent") = Urgent { off, gen };
    }

    /// A new GET supersedes any urgent stream owned by an older generation. If
    /// that seek request was abandoned before it could start streaming, the
    /// marker would otherwise block read-ahead forever.
    fn drop_stale_urgent(&self, gen: u64) {
        let mut urgent = self.urgent.lock().expect("urgent");
        if urgent.off != NO_URGENT && urgent.gen < gen {
            *urgent = Urgent::none();
        }
    }

    /// Serve a byte range into `out` from whichever tier holds each block. A
    /// failure after bytes have already been produced is a stalled origin, not
    /// a broken stream: hand back what we have and let mpv re-request.
    fn read_at(&self, off: u64, out: &mut [u8], generation: u64, metadata: bool, retire: bool,
        client: Option<&std::net::TcpStream>) -> Result<usize> {
        let amount = self.read_live(off, out, metadata, retire, generation, client)?;
        if amount > 0 && !metadata { self.touch_streams(off); }
        // The playhead follows what mpv has actually taken. Read-ahead parks
        // relative to the cursor; left at the request's start, a stream
        // parked 4 MiB in and the client sat on a silent socket until mpv's
        // 60 s network timeout re-requested (4 MB a minute on a resume).
        let _request = self.request_gate.lock().expect("request gate");
        if !metadata && amount > 0 && self.owns_playhead(generation) {
            *self.owner_activity.lock().expect("owner activity") = Some(std::time::Instant::now());
            let end = off + amount as u64;
            self.cursor.fetch_max(end, Ordering::Relaxed);
            self.read_pos.fetch_max(end, Ordering::Relaxed);
        }
        self.served.fetch_add(amount as u64, Ordering::Relaxed);
        crate::metrics::served(amount as u64);
        self.signal();
        Ok(amount)
    }

    fn read_at_stream(
        &self,
        off: u64,
        max: usize,
        gen: u64,
        tail: bool,
        unowned: bool,
        client: &std::net::TcpStream,
        sink: &mut dyn std::io::Write,
        buf: &mut [u8],
    ) -> StreamAttempt {
        // A tail probe is metadata: it finishes normally even when a newer
        // request exists, and it never becomes an urgent stream.
        if tail {
            return StreamAttempt { streamed: Streamed::NotUrgent, gen };
        }
        if self.superseded(gen) {
            return StreamAttempt { streamed: Streamed::Superseded, gen };
        }
        if self.owns_playhead(gen) { self.request_span.store(max as u64, Ordering::Relaxed); }
        let owned = {
            let urgent = self.urgent.lock().expect("urgent");
            urgent.off != NO_URGENT
                && urgent.gen == gen
                && urgent.off / BLOCK == off / BLOCK
        };
        if !owned && !unowned {
            return StreamAttempt { streamed: Streamed::NotUrgent, gen };
        }
        // A1: a hover prefetch may have delivered only its first block by the
        // time the seek lands. Serving that block from RAM and letting the
        // block loop fetch the rest is still a zero-TTFB seek; streaming the
        // whole response from the origin would throw the hover away.
        // Both blocks of the response must be here: one cached block followed
        // by a wait for the other is exactly the 300 ms this path exists to
        // avoid.
        let local = self.blocks_local(off, max.min(2 * BLOCK as usize));
        if local {
            // Nothing to stream: the seek already has its first block. Let
            // read-ahead resume at the normal window boundary. Only clear the
            // marker if it is still ours - a newer seek may have replaced it.
            let mut urgent = self.urgent.lock().expect("urgent");
            if urgent.gen == gen {
                *urgent = Urgent::none();
            }
            return StreamAttempt { streamed: Streamed::NotUrgent, gen };
        }
        let epoch = self.epoch.load(Ordering::Relaxed);
        let r = self.stream_from(off, max, gen, client, sink, buf);
        // One attempt resolves the seek either way: the normal block loop owns
        // the rest (including a retry after a throttled/failed stream). Clearing
        // conditionally keeps a newer seek's urgent marker intact.
        {
            let mut urgent = self.urgent.lock().expect("urgent");
            if urgent.gen == gen {
                *urgent = Urgent::none();
            }
        }
        let streamed = match r {
            Ok((n, _gone)) if self.superseded(gen)
                || gen == PARALLEL_GEN && self.epoch.load(Ordering::Relaxed) != epoch => {
                // Bytes already written stay written. The caller advances its
                // offset and switches to the passive path for the remainder;
                // discarding them here would duplicate them on the next read.
                if n > 0 {
                    Streamed::Bytes(n)
                } else {
                    Streamed::Superseded
                }
            }
            Ok((n, gone)) => {
                if gone {
                    Streamed::ClientGone
                } else {
                    Streamed::Bytes(n)
                }
            }
            Err(_) if self.superseded(gen)
                || gen == PARALLEL_GEN && self.epoch.load(Ordering::Relaxed) != epoch => Streamed::Superseded,
            Err(e) => Streamed::Failed(e),
        };
        StreamAttempt { streamed, gen }
    }

    /// One urgent range GET. Bytes are written to `sink` as they arrive (up to
    /// `max`, the client's remaining body length) and the tail of the response
    /// continues to fill the block assembler even after the client's range is
    /// satisfied, so the cache is warm when playback reaches it.
    ///
    /// Returns `(bytes_written, client_gone)`.
    fn stream_from(
        &self,
        off: u64,
        max: usize,
        gen: u64,
        client: &std::net::TcpStream,
        sink: &mut dyn std::io::Write,
        buf: &mut [u8],
    ) -> Result<(usize, bool)> {
        let mut written = 0;
        let epoch = self.epoch.load(Ordering::Relaxed);
        while written < max && off + (written as u64) < self.inner.total {
            if self.superseded(gen)
                || gen == PARALLEL_GEN && self.epoch.load(Ordering::Relaxed) != epoch {
                return Ok((written, true));
            }
            let want = buf.len().min(max - written);
            let amount = match self.read_at(off + written as u64, &mut buf[..want], gen, false, true, Some(client)) {
                Ok(amount) => amount,
                Err(_) if self.superseded(gen)
                    || gen == PARALLEL_GEN && self.epoch.load(Ordering::Relaxed) != epoch =>
                    return Ok((written, true)),
                Err(error) => return Err(error),
            };
            if amount == 0 { break; }
            if sink.write_all(&buf[..amount]).is_err() { return Ok((written, true)); }
            written += amount;
        }
        Ok((written, false))
    }
}

/// Reassembles a byte stream that starts at an arbitrary offset into whole
/// cache blocks. Bytes before the next block boundary are passed to the player
/// but cannot be cached; thereafter each complete block is handed to `insert`.
/// 1.5 s of measured fetch (the EWMA is bytes/s, so this is the equivalent
/// of bps/8 x 1.5 s), floored at 16 MiB while throughput is unknown.
/// Where a stream parks: never past its window, but never before the
/// block being read either, so a slow start cannot park inside the cursor.
fn park_target(target: u64, hard: u64, cursor: u64) -> u64 {
    target.min(hard.max(cursor.saturating_add(4 * BLOCK)))
}

fn pump_should_park(fetched: u64, target: u64, reader: u64, demand_end: u64) -> bool {
    fetched >= target && fetched > reader && fetched >= demand_end
}

fn reuse_gap_bytes(fetch_rate: u64) -> u64 {
    (16 << 20).max(fetch_rate.saturating_mul(3) / 2)
}

/// A seek may keep a live stream when the target is at or ahead of its start
/// and no further than the join window past the bytes it has published. A
/// locally cached block is not enough; a target far ahead is a real seek.
fn seek_joins_stream(metadata: bool, cancelled: bool, start: u64, got: u64,
    off: u64, ahead: u64) -> bool {
    !metadata && !cancelled && off >= start
        && off <= got.max(start).saturating_add(ahead)
}

fn stream_can_advance(region: &crate::streaming::Region, off: u64, ahead: u64) -> bool {
    let position = region.position.load(Ordering::Acquire);
    !region.metadata && !region.cancel.cancelled() && region.error().is_none()
        && !region.read_ahead_waiting.load(Ordering::Acquire)
        && position < region.limit.load(Ordering::Acquire)
        && off < region.partition_end.load(Ordering::Acquire)
        && off >= position && off <= position.saturating_add(ahead)
}

fn stream_awaits_demand(region: &crate::streaming::Region, off: u64, ahead: u64) -> bool {
    let fetched = region.position.load(Ordering::Acquire);
    !region.metadata && !region.cancel.cancelled() && region.error().is_none()
        && region.awaiting_demand.load(Ordering::Acquire)
        && off >= fetched && off < region.limit.load(Ordering::Acquire)
        && off <= fetched.saturating_add(ahead)
}

/// mpv follows a seek with an index read a few MiB later. Joining that read to
/// the stream the seek just opened is cheaper than cancelling and re-dialling.
fn seek_join_ahead(reuse: u64) -> u64 {
    reuse.max(32 << 20)
}

/// Two seeks under a second apart that land in the same join window are one
/// gesture: a snapped seek followed by mpv's index read. Treating the second
/// as a new seek cancelled the stream the first had just opened (served=0).
fn seek_coalesces(age_ms: u64, previous: u64, off: u64, ahead: u64) -> bool {
    age_ms < 1_000 && off.abs_diff(previous) <= ahead
}

/// What the network delivered, in bits per second, the last time a player had
/// to wait for it. Kept for the helper's lifetime so the next resume can start
/// with a small reserve. Opening traffic is too short to measure instead.
#[derive(Default)]
struct RecentSupply(Option<(u64, u64)>);

impl RecentSupply {
    const LIFETIME_MS: u64 = 10 * 60_000;
    /// Keeps the slowest rate of one stall, so a burst at its end cannot hide
    /// it. A dead connection counts as 1: slow, unlike "never measured".
    fn note(&mut self, now: u64, bps: u64) {
        let bps = match self.0 {
            Some((at, slowest)) if now.saturating_sub(at) <= 5_000 => bps.min(slowest),
            _ => bps,
        };
        self.0 = Some((now, bps.max(1)));
    }
    fn current(&self, now: u64) -> Option<u64> {
        self.0.filter(|(at, _)| now.saturating_sub(*at) <= Self::LIFETIME_MS).map(|(_, bps)| bps)
    }
}

static RECENT_SUPPLY: Mutex<RecentSupply> = Mutex::new(RecentSupply(None));

#[derive(Clone, Copy)]
struct PlayerReserve {
    epoch: u64, observed_ms: u64, ahead: Option<f64>, paused: bool, seeking: bool,
}

impl PlayerReserve {
    fn playing(self, now: u64, epoch: u64) -> bool {
        self.epoch == epoch && now.saturating_sub(self.observed_ms) <= 5_000
            && !self.paused && !self.seeking && self.ahead.is_some()
    }

    /// Why a report no longer justifies a second lane, for the log.
    fn idle_reason(self, now: u64, epoch: u64) -> &'static str {
        if self.epoch != epoch { "epoch" } else if self.paused { "paused" }
        else if self.seeking { "seeking" }
        else if now.saturating_sub(self.observed_ms) > 5_000 { "stale" } else { "no-demand" }
    }

    fn can_assist(self, now: u64, epoch: u64, settle: u64, frame: bool, full: bool, throttled: bool) -> bool {
        // Retain the low-reserve fallback for flat or sparse player
        // reports. A measured decline can qualify earlier via Drain.
        now >= settle && self.can_measure(now, epoch, frame, full, throttled)
            && self.ahead.is_some_and(|s| s <= 3.0)
    }

    fn can_measure(self, now: u64, epoch: u64, frame: bool, full: bool, throttled: bool) -> bool {
        self.playing(now, epoch) && self.ahead.is_some_and(|s| s.is_finite() && s >= 0.0)
            && frame && !full && !throttled
    }
}

/// Bind every extra range to the response that proved it was needed. A
/// signed query may rotate only with a matching strong validator. Without
/// one, require the exact same resolved URL as well as a measured length.
#[derive(Clone, Debug, PartialEq, Eq)]
struct AssistFile {
    identity: u64,
    total: u64,
    etag: Option<ureq::http::HeaderValue>,
}

impl AssistFile {
    fn strong_tag(headers: &ureq::http::HeaderMap) -> Option<ureq::http::HeaderValue> {
        headers.get("etag").filter(|tag| {
            let value = tag.as_bytes();
            value.len() >= 2 && value.starts_with(b"\"") && value.ends_with(b"\"")
                && value[1..value.len() - 1].iter().all(|&b| b == 0x21 || b >= 0x23 && b != 0x7f)
        }).cloned()
    }

    fn from_response(response: &ureq::http::Response<ureq::Body>) -> Option<Self> {
        if response.status().as_u16() != 206 { return None; }
        let total = range_total(response).filter(|n| *n > 0)?;
        let etag = Self::strong_tag(response.headers());
        let identity = assist_identity(&response.get_uri().to_string(), etag.is_some());
        Some(Self { identity, total, etag })
    }

    fn verified_response(response: &ureq::http::Response<ureq::Body>) -> Option<Self> {
        let file = Self::from_response(response)?;
        let headers = response.headers();
        (original_representation(headers) && headers.get("etag") == file.etag.as_ref()
            && headers.get("content-range").and_then(|v| v.to_str().ok()).is_some_and(|range|
                valid_original_range(range, file.total, response.body().content_length()))).then_some(file)
    }

    fn matches(&self, url: &str, total: u64) -> bool {
        self.total == total && self.identity == assist_identity(url, self.etag.is_some())
    }

    fn accepts(&self, response: &ureq::http::Response<ureq::Body>, start: u64, end: u64) -> bool {
        let range = response.headers().get("content-range").and_then(|v| v.to_str().ok());
        original_representation(response.headers())
            && range.is_some_and(|value| exact_assist_range(value, start, end, self.total,
            response.body().content_length()))
            && Self::from_response(response).as_ref() == Some(self)
    }
}

fn assist_identity(url: &str, strong_validator: bool) -> u64 {
    if strong_validator { crate::origin::file_identity(url) } else { crate::origin::file_key(url) }
}

fn exact_assist_range(value: &str, start: u64, end: u64, total: u64, length: Option<u64>) -> bool {
    let Some((unit, range)) = value.trim().split_once(' ') else { return false; };
    let Some((span, size)) = range.trim().split_once('/') else { return false; };
    let Some((first, last)) = span.split_once('-') else { return false; };
    unit.eq_ignore_ascii_case("bytes") && start < end && end <= total
        && [first, last, size].iter().all(|field| field.bytes().all(|c| c.is_ascii_digit()))
        && first.parse::<u64>() == Ok(start) && last.parse::<u64>() == Ok(end - 1)
        && size.parse::<u64>() == Ok(total) && length.is_none_or(|n| n == end - start)
}

// A streaming GET may have a provider-chosen end. Verify that even this
// initial file proof is a single, well-formed range of the stated length.
fn valid_original_range(value: &str, total: u64, length: Option<u64>) -> bool {
    let Some(start) = content_range_start(value) else { return false; };
    let Some(end) = value.split_once('-').and_then(|(_, rest)| rest.split_once('/'))
        .and_then(|(last, _)| last.parse::<u64>().ok()).and_then(|last| last.checked_add(1))
        else { return false; };
    exact_assist_range(value, start, end, total, length)
}

/// A pending transfer is tied to both the request that admitted it and
/// the actual resolved media response. Once published, bytes can outlive
/// a seek, but never a change of file, length, link or route.
#[derive(Clone, PartialEq, Eq)]
struct FileGeneration {
    version: u64,
    revision: u64,
    url: Arc<str>,
    file: AssistFile,
}

impl FileGeneration {
    fn matches(&self, route: &OriginRouteState, version: u64, total: u64) -> bool {
        self.version == version && self.revision == route.revision && self.file.total == total
            && route.pinned.as_deref().unwrap_or(&route.source) == self.url.as_ref()
            && route.verified.as_ref() == Some(&self.file)
    }

    fn accepts(&self, response: &ureq::http::Response<ureq::Body>, start: u64, end: u64) -> bool {
        self.accepts_range(response.status().as_u16(), &response.get_uri().to_string(),
            response.headers(), response.body().content_length(), start, end)
    }

    fn accepts_range(&self, status: u16, url: &str, headers: &ureq::http::HeaderMap,
        declared: Option<u64>, start: u64, end: u64) -> bool {
        status == 206 && url == self.url.as_ref() && self.file.matches(url, self.file.total)
            && original_representation(headers) && headers.get("etag") == self.file.etag.as_ref()
            && headers.get("content-range").and_then(|v| v.to_str().ok()).is_some_and(|range|
                exact_assist_range(range, start, end, self.file.total, declared))
            && headers.get("content-length").is_none_or(|v| v.to_str().ok()
                .and_then(|value| value.trim().parse::<u64>().ok()) == Some(end - start))
    }
}

fn original_representation(headers: &ureq::http::HeaderMap) -> bool {
    headers.get_all("content-range").iter().count() == 1
        && headers.get_all("content-length").iter().count() <= 1
        && headers.get_all("etag").iter().count() <= 1
        && headers.get_all("content-encoding").iter().count() <= 1
        && headers.get_all("transfer-encoding").iter().count() <= 1
        && headers.get("transfer-encoding").is_none_or(|v| !headers.contains_key("content-length")
            && v.to_str().is_ok_and(|s| s.trim().eq_ignore_ascii_case("chunked")))
        && headers.get_all("content-encoding").iter().all(|v|
            v.to_str().is_ok_and(|s| s.trim().eq_ignore_ascii_case("identity")))
        && headers.get_all("content-type").iter().all(|v|
            v.to_str().is_ok_and(|s| !s.trim().to_ascii_lowercase().starts_with("multipart/")))
}

impl Shared {
    fn validated_file(&self) -> Option<FileGeneration> {
        if !self.size_confirmed.load(Ordering::Acquire) || !self.metadata_valid.load(Ordering::Acquire)
            || self.inner.stop.load(Ordering::Acquire) { return None; }
        let route = self.inner.routes.state.lock().expect("origin route");
        let url = route.pinned.as_deref().unwrap_or(&route.source);
        let file = route.verified.as_ref()?;
        if route.leader.is_some() || !file.matches(url, self.real_end()) { return None; }
        Some(FileGeneration { version: self.inner.link.version(), revision: route.revision,
            url: Arc::from(url), file: file.clone() })
    }

    fn file_current(&self, file: &FileGeneration) -> bool {
        self.metadata_valid.load(Ordering::Acquire) && !self.inner.stop.load(Ordering::Acquire)
            && file.matches(&self.inner.routes.state.lock().expect("origin route"),
                self.inner.link.version(), self.real_end())
    }

    fn speculative_current(&self, file: &FileGeneration, epoch: u64, generation: u64,
        cancel: &crate::transport::Cancellation) -> bool {
        !cancel.cancelled() && !self.stop_cancel.cancelled()
            && self.epoch.load(Ordering::Acquire) == epoch
            && self.req_gen.load(Ordering::Acquire) == generation && self.file_current(file)
    }

    fn retain_original(&self, file: &FileGeneration, epoch: u64, generation: u64,
        cancel: &crate::transport::Cancellation, at: u64, bytes: &[u8]) {
        if bytes.is_empty() || bytes.len() as u64 > PASSIVE_CHUNK || cancel.cancelled()
            || at.checked_add(bytes.len() as u64).is_none_or(|end| end > file.file.total) { return; }
        let mut span = ResidentSpan::default();
        span.push(Arc::new(bytes.to_vec()));
        span.speculative = Some(file.clone());
        // Copy outside the request gate. Serialize the final generation
        // check and insertion with accepted seeks.
        let _gate = self.request_gate.lock().expect("request gate");
        if !self.speculative_current(file, epoch, generation, cancel) { return; }
        self.retain_passive_span(at, span);
        self.signal();
    }
}

struct AssistReader {
    stream: std::sync::Weak<crate::streaming::Region>,
    file: AssistFile,
    sample: AssistSample,
    has_payload: bool,
}

struct AssistJob {
    region: Arc<crate::streaming::Region>,
    primary: Option<Arc<crate::streaming::Region>>,
    file: AssistFile,
    generation: u64,
    epoch: u64,
    probe: buffer::AssistProbe,
    demand: bool,
}

#[derive(Clone, Copy)]
struct AssistRequest<'a> {
    file: &'a AssistFile,
    primary: Option<&'a crate::streaming::Region>,
    epoch: u64,
    probe: buffer::AssistProbe,
}

#[derive(Clone, Copy)]
struct AssistCooldown {
    host: u64,
    revision: u64,
    until: u64,
    network: Option<u64>,
    recheck: u64,
}

impl AssistCooldown {
    fn new(host: u64, revision: u64, now: u64) -> Self {
        Self { host, revision, until: now.saturating_add(60_000),
            network: network_signature(), recheck: now.saturating_add(2_000) }
    }

    fn active(self, host: u64, revision: u64, now: u64) -> bool {
        self.host == host && self.revision == revision && now < self.until
    }

    fn still_active(&mut self, host: u64, revision: u64, now: u64,
        network: impl FnOnce() -> Option<u64>) -> bool {
        if !self.active(host, revision, now) { return false; }
        if now < self.recheck { return true; }
        self.recheck = now.saturating_add(2_000);
        let Some(current) = network() else { return true; };
        *self.network.get_or_insert(current) == current
    }
}

/// Local interface addresses only. No DNS, network probe, background
/// polling or address logging. Checked on a shared-link incident and only
/// when a new assist would otherwise be refused during that minute.
fn network_signature() -> Option<u64> {
    use std::hash::{Hash, Hasher};
    let mut list = std::ptr::null_mut::<libc::ifaddrs>();
    let mut signature = 0u64;
    // SAFETY: getifaddrs owns the linked list until freeifaddrs. Each
    // non-null sockaddr is read as the concrete type indicated by its family.
    unsafe {
        if libc::getifaddrs(&mut list) != 0 || list.is_null() { return None; }
        let mut current = list;
        while let Some(entry) = current.as_ref() {
            current = entry.ifa_next;
            let Some(addr) = entry.ifa_addr.as_ref() else { continue; };
            let flags = entry.ifa_flags as i32;
            if flags & libc::IFF_UP == 0 || flags & libc::IFF_LOOPBACK != 0 { continue; }
            let mut hash = std::collections::hash_map::DefaultHasher::new();
            match i32::from(addr.sa_family) {
                libc::AF_INET => (*entry.ifa_addr.cast::<libc::sockaddr_in>()).sin_addr.s_addr.hash(&mut hash),
                libc::AF_INET6 => (*entry.ifa_addr.cast::<libc::sockaddr_in6>()).sin6_addr.s6_addr.hash(&mut hash),
                _ => continue,
            }
            signature = signature.wrapping_add(hash.finish());
        }
        libc::freeifaddrs(list);
    }
    Some(signature)
}

struct AssistPartition {
    primary: Arc<crate::streaming::Region>,
    helper: Arc<crate::streaming::Region>,
    extra: Option<Arc<crate::streaming::Region>>,
    old_limit: u64,
    old_partition: u64,
    epoch: u64,
    /// Proof of simultaneous, additive payload delivery. Every pair starts
    /// a fresh comparison clock, even when it inherits a proven split.
    independent: Option<buffer::AssistProbe>,
}

impl AssistPartition {
    fn incomplete(&self) -> bool {
        self.helper.position.load(Ordering::Acquire) < self.helper.limit.load(Ordering::Acquire)
    }

    fn owns(&self, region: &Arc<crate::streaming::Region>) -> bool {
        Arc::ptr_eq(region, &self.primary) || Arc::ptr_eq(region, &self.helper)
            || self.extra.as_ref().is_some_and(|r| Arc::ptr_eq(r, region))
    }

    /// An exact seam can still have a live HTTP body. When the farther
    /// lane finished first, cached bytes may separate the two owners.
    fn current(&self, regions: &[Arc<crate::streaming::Region>], epoch: u64) -> bool {
        let split = self.primary.partition_end.load(Ordering::Acquire);
        if self.epoch != epoch || !self.incomplete() || self.old_limit < split
            || split > self.helper.start || split < self.helper.start && self.independent.is_none()
            || self.primary.cancel.cancelled() || self.primary.error().is_some()
            || self.primary.position.load(Ordering::Acquire) > split
            || self.primary.limit.load(Ordering::Acquire) != split
            || !regions.iter().any(|r| Arc::ptr_eq(r, &self.primary))
            || regions.iter().any(|r| !r.metadata && !self.owns(r) && active_lane(r)) { return false; }
        true
    }

    fn restore(&self, regions: &[Arc<crate::streaming::Region>], epoch: u64) -> bool {
        // Never expand across a committed range. Restore the ordinary
        // limit before releasing the stricter partition fence.
        if !self.current(regions, epoch)
            || self.primary.partition_end.load(Ordering::Acquire) != self.helper.start { return false; }
        if let Some(extra) = &self.extra { extra.cancel.cancel(); }
        self.primary.limit.store(self.old_limit, Ordering::Release);
        self.primary.partition_end.store(self.old_partition, Ordering::Release);
        self.helper.cancel.cancel();
        true
    }
}

impl AssistReader {
    fn owns(&self, region: &Arc<crate::streaming::Region>) -> bool {
        self.stream.ptr_eq(&Arc::downgrade(region))
    }
}

#[derive(Default)]
struct AssistSample {
    stream: std::sync::Weak<crate::streaming::Region>,
    epoch: u64,
    since_ms: u64,
    position: u64,
    drain: buffer::Drain,
    last_tick: Option<(u64, u64)>,
    before_split: u64,
}

struct AssistObservation {
    now: u64,
    report: PlayerReserve,
    combined: f64,
    required: f64,
    average: f64,
    setup_ms: u64,
    low: bool,
    starved: bool,
    recently_helped: bool,
}

struct AssistDecision {
    predicted: Option<buffer::Shortfall>,
    stalled: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum AssistKind { Background, Opening, Playback, Handoff, Preheat }

/// A playing client may report the same low reserve across several control
/// ticks. Only an explicit decoder wait makes a one-second rate sample
/// sufficient on its own. Drain independently detects falling heartbeats.
#[derive(Clone, Copy, PartialEq, Eq)]
enum AssistDemand { Background, Opening, Playing, Starved }

impl AssistSample {
    /// Sample the current body even during seek settle. Only measured
    /// depletion or explicit decoder starvation may act during that window.
    fn player_shortage(&mut self, primary: &Arc<crate::streaming::Region>, input: AssistObservation)
        -> Option<AssistDecision> {
        let AssistObservation { now, report, combined, required, average, setup_ms,
            low, starved, recently_helped } = input;
        let position = primary.position.load(Ordering::Acquire);
        let demand = if starved { AssistDemand::Starved } else { AssistDemand::Playing };
        let measured = self.shortage(report.epoch, now, 0, primary, average, demand);
        let predicted = if starved {
            self.drain = buffer::Drain::default();
            None
        } else {
            self.drain.observe(now, report.observed_ms, position, combined, required, setup_ms)
        };
        // A rising half-second can veto an old slow average, never justify
        // splitting on its own. Also retain the socket's full-second proof.
        let need = if predicted.is_some() { required } else { average };
        let speed = primary.speed(now);
        let recovered = self.last_tick.replace((now, position)).is_some_and(|(at, from)| {
            let elapsed = now.saturating_sub(at);
            (250..=1_000).contains(&elapsed)
                && position.saturating_sub(from) as f64 * 1_000.0 >= need * elapsed as f64
        });
        if recovered || speed.is_some_and(|rate| rate as f64 >= need) { return None; }
        // Only a bounded remainder can inherit demand from a prior split.
        let continuing = starved && recently_helped
            && primary.partition_end.load(Ordering::Acquire) != u64::MAX;
        // A nearly level 80 Mbps stream can be a packet short on the
        // control tick. Without a falling reserve, require a material
        // sustained deficit before using the low-reserve fallback.
        let short = measured.is_some_and(|rate| starved || rate < average * 0.95);
        if predicted.is_none() && !(low && combined < 5.0
            && (continuing || starved && speed.is_some() || short)) { return None; }
        let stalled = starved && speed == Some(0) || predicted.map(|p| p.rate).or(measured) == Some(0.0)
            && speed.is_none_or(|rate| rate == 0);
        // A new body can hit a genuine dip inside the previous split's
        // ten-second settling window. Require both a falling heartbeat
        // and a current full second of deficient body delivery to rearm.
        // If the ring has no speed yet, two falling windows also suffice.
        let urgent = predicted.is_some_and(|p| p.urgent(combined, required, setup_ms))
            && speed.map_or_else(|| self.drain.sustained(), |rate| rate > 0 && (rate as f64) < required);
        if recently_helped && !starved && !stalled && !urgent { return None; }
        self.before_split = speed.filter(|&rate| rate > 0)
            .or_else(|| predicted.map(|p| p.rate).or(measured).map(|rate| rate as u64)).unwrap_or(0);
        Some(AssistDecision { predicted, stalled })
    }

    fn short_rate(&mut self, epoch: u64, now: u64, settle_until: u64,
        region: &Arc<crate::streaming::Region>, bytes_per_sec: f64) -> Option<f64> {
        self.shortage(epoch, now, settle_until, region, bytes_per_sec, AssistDemand::Background)
    }

    /// Keep the two-second baseline intact for ordinary playback. Taking a
    /// one-second sample on an unchanged report would split before Drain
    /// can size the tail, then rearm on a stale rate as the link recovers.
    fn shortage(&mut self, epoch: u64, now: u64, settle_until: u64,
        region: &Arc<crate::streaming::Region>, bytes_per_sec: f64, demand: AssistDemand) -> Option<f64> {
        let stream = Arc::downgrade(region);
        let position = region.position.load(Ordering::Acquire);
        if self.epoch != epoch || !self.stream.ptr_eq(&stream) || now < self.since_ms
            || now - self.since_ms > 5_000 || position < self.position {
            *self = Self { stream, epoch, since_ms: now, position, ..Self::default() };
            return None;
        }
        // Unconfirmed clients still need a byte. A confirmed player also
        // has explicit proof of an outstanding body read from AssistReader.
        if position <= region.start && demand == AssistDemand::Background {
            self.since_ms = now;
            self.position = position;
            return None;
        }
        let elapsed = now.saturating_sub(self.since_ms);
        let delivered = position.saturating_sub(self.position);
        if now < settle_until && demand == AssistDemand::Background { return None; }
        let enough = elapsed >= OPENING_SAMPLE_MS && (demand == AssistDemand::Opening || delivered >= 4 * BLOCK);
        let sustained = demand != AssistDemand::Background && elapsed >= 3_000;
        let urgent = demand == AssistDemand::Starved && elapsed >= URGENT_SAMPLE_MS
            && delivered > 0 && self.position > region.start;
        if !enough && !sustained && !urgent { return None; }
        let measured = delivered as f64 * 1_000.0 / elapsed as f64;
        self.since_ms = now;
        self.position = position;
        (measured < bytes_per_sec).then_some(measured)
    }
}

fn active_lane(region: &crate::streaming::Region) -> bool {
    !region.cancel.cancelled() && region.error().is_none()
        && region.position.load(Ordering::Acquire) < region.limit.load(Ordering::Acquire)
}

fn recovered_before_body(primary: &crate::streaming::Region, split: u64, speed: Option<u64>, required: f64) -> bool {
    active_lane(primary) && primary.partition_end.load(Ordering::Acquire) == split
        && speed.is_some_and(|rate| rate as f64 >= required)
}

/// Let a six-second partition, two setups and a fresh player heartbeat
/// settle before predicting another shortage. An actual underrun or a
/// blocked body remains eligible in the meantime.
fn recent_assist(last: Option<(u64, u64)>, epoch: u64, now: u64) -> bool {
    last.is_some_and(|(old, at)| old == epoch && now.saturating_sub(at) < 10_000)
}

fn align_up(position: u64) -> u64 {
    position.div_ceil(BLOCK).saturating_mul(BLOCK)
}

fn assist_stride(bps: u64) -> u64 {
    align_up(bytes_for_seconds(bps, 1).clamp(2 * BLOCK, 16 * BLOCK))
}

fn assist_split(primary: &crate::streaming::Region, position: u64, total: u64,
    stride: u64, predicted: Option<buffer::Shortfall>, stalled: bool) -> u64 {
    let old_limit = primary.limit.load(Ordering::Acquire);
    if stalled { return position; }
    if old_limit < total { return old_limit; }
    let tail = predicted.map_or(stride, |p| p.tail_bytes.clamp(65_536, 2 * stride));
    align_up(position.saturating_add(tail))
}

/// When the old body is silent partway through a block, only its ring
/// holds the unread prefix. Keep at most one block in the existing bounded
/// span cache. If that prefix has already rolled out, defer the handoff.
fn handoff_prefix(primary: &crate::streaming::Region, cursor: u64, split: u64)
    -> Option<Option<(u64, ResidentSpan)>> {
    let start = cursor.max(primary.start).max(split / BLOCK * BLOCK);
    if start >= split { return Some(None); }
    let mut bytes = vec![0; (split - start) as usize];
    if primary.read(start, &mut bytes) != bytes.len() { return None; }
    let mut span = ResidentSpan::default();
    span.push(Arc::new(bytes));
    Some(Some((start, span)))
}

/// Never jump over cached media to find another job. Stop at the first
/// covered block, including a partial span or a completed helper's cache.
fn missing_assist_end(split: u64, end: u64, total: u64, mut present: impl FnMut(u64) -> bool)
    -> Option<u64> {
    let end = if end >= total { total } else { end / BLOCK * BLOCK };
    if end <= split { return None; }
    let end = (split / BLOCK..end.div_ceil(BLOCK)).find(|&block| present(block))
        .map_or(end, |block| block * BLOCK);
    (end.saturating_sub(split) >= BLOCK).then_some(end)
}

/// The read-ahead helper stops at the smaller of the active window and the
/// disk budget. `None` means there is no room to start a second stream, so the
/// caller must leave the primary stream untouched.
fn assist_fill_end(target: u64, split: u64, disk_end: u64, total: u64) -> Option<u64> {
    let end = target.min(disk_end).min(total);
    (end > split).then_some(end)
}

/// Largest body one cache-only request returns; the side reader asks again.
const CACHE_ONLY_MAX: u64 = 4 << 20;

fn read_cached_block(hot: &Mutex<Hot>, cold: &Cold, off: u64, output: &mut [u8])
    -> Option<usize> {
    let block = off / BLOCK;
    let within = (off % BLOCK) as usize;
    if let Some(bytes) = hot.lock().expect("hot").get(block) {
        let amount = output.len().min(bytes.len().saturating_sub(within));
        if amount > 0 {
            output[..amount].copy_from_slice(&bytes[within..within + amount]);
            return Some(amount);
        }
    }
    cold.read_span(off, output)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SupersededAction { Stop, Passive }

/// A superseded connection gives up its playhead, not its client. An
/// open-ended response closes at the next chunk boundary because mpv has moved
/// on. A bounded response is finished from the tiers; only a tail of at most
/// 2 MiB is worth a passive origin request, and only if this response already
/// delivered something. Anything longer ends here and mpv re-requests what it
/// still needs, so a seek is paid for once instead of by every old range.
fn superseded_action(open_ended: bool, served: u64, remaining: u64) -> SupersededAction {
    if open_ended || served == 0 || remaining > 2 * BLOCK {
        SupersededAction::Stop
    } else {
        SupersededAction::Passive
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum EmptyRead { Stop, Reroute, Wait }

/// Classify an empty ring read. Only cache stop ends the client body; a
/// superseded region or an uncovered offset re-resolves the stream.
fn empty_read(stop: bool, cancelled: bool, pending: bool) -> EmptyRead {
    if stop { EmptyRead::Stop }
    else if cancelled || !pending { EmptyRead::Reroute }
    else { EmptyRead::Wait }
}

#[derive(Default)]
struct Reroutes { misses: u32 }

impl Reroutes {
    /// Returns true when two reroutes produced no progress and the caller
    /// should park before trying again.
    fn miss(&mut self) -> bool {
        self.misses += 1;
        if self.misses > 2 { self.misses = 0; true } else { false }
    }
}

fn idle_expired(reading: bool, now: u64, last: u64, idle_ms: u64) -> bool {
    reading && now.saturating_sub(last) >= idle_ms
}

fn idle_backoff_ms(retries: u32) -> u64 {
    (500u64 << retries.min(4)).min(8_000)
}

/// Keep an exact, possibly unaligned response readable after the ring rolls.
/// Whole blocks share ownership with the hot cache, including after eviction.
#[derive(Clone, Default)]
struct ResidentSpan {
    chunks: Vec<Arc<Vec<u8>>>,
    length: usize,
    // Only speculative original-file ranges carry a generation. Recheck
    // on use, including a signed URL renewal that leaves link.version alone.
    speculative: Option<FileGeneration>,
}

fn contiguous_end(mut off: u64, limit: u64, mut next: impl FnMut(u64) -> Option<u64>) -> u64 {
    while off < limit {
        let Some(end) = next(off).filter(|&end| end > off) else { break; };
        off = end.min(limit);
    }
    off
}

/// Grid and hover bytes borrow unused space in the existing bounded
/// response cache. They may evict each other, never a playback response.
fn retain_resident(spans: &mut VecDeque<(u64, ResidentSpan)>, off: u64, span: ResidentSpan) {
    let Some(end) = off.checked_add(span.len() as u64) else { return; };
    if end == off || span.len() > PASSIVE_CHUNK as usize { return; }
    spans.retain(|(start, held)| {
        (span.speculative.is_some() && held.speculative.is_none()) || *start < off
            || start.saturating_add(held.len() as u64) > end
    });
    spans.push_back((off, span));
    let mut held: usize = spans.iter().map(|(_, bytes)| bytes.len()).sum();
    while held > PASSIVE_CHUNK as usize || spans.len() > 256 {
        let victim = spans.iter().position(|(_, bytes)| bytes.speculative.is_some()).unwrap_or(0);
        let (_, evicted) = spans.remove(victim).expect("resident span");
        held -= evicted.len();
    }
}

/// Hover and grid spans can use spare hot slots, but cannot shrink the
/// playback window or its eight-block floor. A grid block shared by Arc
/// becomes chargeable only when its hot mirror is evicted.
fn trim_speculation(spans: &mut VecDeque<(u64, ResidentSpan)>, hot: &Hot) -> u64 {
    let spare = hot.cap.saturating_sub(hot.len().max(8)) as u64 * BLOCK;
    let charge = |(base, span): &(u64, ResidentSpan)| {
        if span.speculative.is_none() { return 0; }
        let mut at = *base;
        let mut bytes = 0;
        for piece in &span.chunks {
            if !hot.map.get(&(at / BLOCK)).is_some_and(|(held, _)| Arc::ptr_eq(held, piece)) {
                bytes += piece.len() as u64;
            }
            at += piece.len() as u64;
        }
        bytes
    };
    let mut borrowed: u64 = spans.iter().map(&charge).sum();
    if borrowed > spare {
        spans.retain(|entry| {
            if borrowed <= spare { return true; }
            let bytes = charge(entry);
            borrowed -= bytes;
            bytes == 0
        });
    }
    borrowed
}

/// A bounded response may start mid-block, including on a retry where the
/// assembler still has the previous response's prefix. Keep just the new
/// prefix, the assembler's complete blocks and the final uncommitted tail.
/// Never accumulate a second copy of the entire response.
struct ResponseCapture {
    start: u64,
    length: usize,
    prefix_left: usize,
    prefix: Vec<u8>,
    span: ResidentSpan,
}

impl ResponseCapture {
    fn new(start: u64, length: u64) -> Self {
        let prefix_left = ((BLOCK - start % BLOCK) % BLOCK).min(length) as usize;
        Self { start, length: length as usize, prefix_left,
            prefix: Vec::with_capacity(prefix_left), span: ResidentSpan::default() }
    }

    fn prefix(&mut self, data: &[u8]) {
        if self.prefix_left == 0 { return; }
        let length = self.prefix_left.min(data.len());
        self.prefix.extend_from_slice(&data[..length]);
        self.prefix_left -= length;
        if self.prefix_left == 0 {
            self.span.push(Arc::new(std::mem::take(&mut self.prefix)));
        }
    }

    fn block(&mut self, block: u64, bytes: &Arc<Vec<u8>>) {
        if block * BLOCK >= self.start { self.span.push(bytes.clone()); }
    }

    fn finish(mut self, tail: &[u8]) -> Option<ResidentSpan> {
        if self.prefix_left != 0 { return None; }
        let missing = self.length.checked_sub(self.span.len())?;
        if missing > 0 {
            if missing != tail.len() { return None; }
            self.span.push(Arc::new(tail.to_vec()));
        }
        Some(self.span)
    }
}

impl ResidentSpan {
    /// A warm title normally already owns the entire opening head as hot
    /// blocks. Keep those allocations alive for metadata instead of retaining
    /// another contiguous copy. A partial or different span keeps its bytes.
    fn metadata(hot: &Mutex<Hot>, off: u64, bytes: Vec<u8>) -> Self {
        let length = bytes.len();
        let cached = if off.is_multiple_of(BLOCK) && length >= BLOCK as usize {
            let hot = hot.lock().expect("hot");
            (0..length.div_ceil(BLOCK as usize))
                .map(|i| hot.get(off / BLOCK + i as u64))
                .collect::<Option<Vec<_>>>()
        } else { None };
        let chunks = cached.filter(|held| held.iter().zip(bytes.chunks(BLOCK as usize))
            .all(|(cached, piece)| cached.as_slice() == piece))
            .unwrap_or_else(|| vec![Arc::new(bytes)]);
        Self { chunks, length, speculative: None }
    }

    fn len(&self) -> usize { self.length }

    fn end_from(&self, start: u64, off: u64) -> Option<u64> {
        let end = start.checked_add(self.length as u64)?;
        (start <= off && off < end).then_some(end)
    }

    fn push(&mut self, bytes: Arc<Vec<u8>>) {
        self.length += bytes.len();
        self.chunks.push(bytes);
    }

    fn read(&self, mut skip: usize, output: &mut [u8]) -> usize {
        let mut written = 0;
        for bytes in &self.chunks {
            if skip >= bytes.len() {
                skip -= bytes.len();
                continue;
            }
            let amount = (bytes.len() - skip).min(output.len() - written);
            output[written..written + amount].copy_from_slice(&bytes[skip..skip + amount]);
            written += amount;
            if written == output.len() { break; }
            skip = 0;
        }
        written
    }
}

struct BlockAssembler {
    /// Next byte position in the file that `buf` will represent.
    pos: u64,
    block: u64,
    buf: Vec<u8>,
    /// The unaligned-head skip applies to the first read only. Recomputing
    /// `pos % block` on every push discarded every chunk that did not happen
    /// to land on a block boundary, so a 4 MiB body could assemble nothing.
    skip: u64,
}

impl BlockAssembler {
    fn new(start: u64, block: u64) -> Self {
        BlockAssembler {
            pos: start,
            block,
            buf: Vec::new(),
            skip: (block - start % block) % block,
        }
    }

    #[cfg(test)]
    fn push(&mut self, data: &[u8], mut emit: impl FnMut(u64, Vec<u8>)) {
        self.push_recycling(data, |b, bytes| { emit(b, bytes); None });
    }

    fn push_recycling(&mut self, mut data: &[u8], mut emit: impl FnMut(u64, Vec<u8>) -> Option<Vec<u8>>) {
        // Drop the head of an unaligned first read: those bytes are streamed to
        // the player but do not belong to a complete block. Only the first read
        // can be unaligned; later reads are contiguous with it.
        let skip = self.skip.min(data.len() as u64) as usize;
        self.pos += skip as u64;
        self.skip -= skip as u64;
        data = &data[skip..];
        // A read crossing a boundary must not double the capacity of the
        // completed block and leave that larger allocation in the hot tier.
        while !data.is_empty() {
            let remaining = self.block as usize - self.buf.len();
            let amount = remaining.min(data.len());
            if self.buf.is_empty() { self.buf.reserve_exact(self.block as usize); }
            self.buf.extend_from_slice(&data[..amount]);
            self.pos += amount as u64;
            data = &data[amount..];
            if amount == remaining {
                if let Some(mut spare) = emit(self.pos / self.block - 1, std::mem::take(&mut self.buf)) {
                    if spare.capacity() == self.block as usize {
                        spare.clear();
                        self.buf = spare;
                    }
                }
            }
        }
    }

    /// Emit the final short block when the response reached EOF. A partial block
    /// in the middle of a file is discarded: it will be completed by a later
    /// range.
    fn finish(&mut self, total: u64, emit: impl FnOnce(u64, Vec<u8>)) {
        if !self.buf.is_empty() && self.pos == total
            && (self.pos - self.buf.len() as u64).is_multiple_of(self.block) {
            let b = (self.pos - self.buf.len() as u64) / self.block;
            emit(b, std::mem::take(&mut self.buf));
        }
    }
}

impl Shared {
    fn preheat_ready(&self, epoch: u64, minimum: f64) -> Result<(), &'static str> {
        let now = crate::origin::now_ms();
        let report = (*self.player_reserve.lock().expect("player reserve")).ok_or("no-report")?;
        let urgent = self.urgent.lock().expect("urgent").off;
        if self.epoch.load(Ordering::Acquire) != epoch || report.seeking
            || now < self.settle_until.load(Ordering::Acquire)
            || self.ahead_hold.load(Ordering::Acquire)
            || (urgent != NO_URGENT && self.cursor.load(Ordering::Acquire) <= urgent)
            || self.committed_seek.lock().expect("committed seek").as_ref()
                .is_some_and(|seek| now.saturating_sub(seek.at_ms) < SEEK_SETTLE_MS) {
            return Err("seek-active");
        }
        if !self.startup.frame_seen() || !self.read_started.load(Ordering::Acquire)
            || !self.owns_playhead(self.req_gen.load(Ordering::Acquire)) || !report.playing(now, epoch)
            || self.decoder_starved(report, now, epoch) { return Err("not-playing"); }
        if self.throttled() || now_secs() < self.cool_until.load(Ordering::Acquire)
            || self.origin_reason.lock().expect("origin reason").is_some()
            || self.fail_run.load(Ordering::Acquire) > 0
            || crate::origin::policy_for(self.scope).background_paused() {
            return Err("provider-pressure");
        }
        // The demuxer and the contiguous bytes beyond its read cursor
        // are disjoint. Never count future islands or the target itself.
        let reserve = report.ahead.unwrap_or_default() + self.buffered_ahead_secs();
        if !reserve.is_finite() || reserve < minimum { return Err("low-reserve"); }
        Ok(())
    }

    fn preheat_missing(&self, start: u64, end: u64) -> Result<u64, &'static str> {
        if self.hover.lock().expect("hover").iter().any(|(at, bytes)|
            *at <= start && at.saturating_add(bytes.len() as u64) >= end) {
            return Err("already-cached");
        }
        let mut at = start;
        loop {
            at = self.resident_end(at, end);
            if at >= end { return Err("already-cached"); }
            // The very latest bytes can still be in the live ring. A
            // promise to fill the range is not a cache hit.
            let mut probe = [0; 1];
            let regions = self.streams.regions.lock().expect("origin streams");
            let next = regions.iter().filter(|r| r.read(at, &mut probe) == 1)
                .map(|r| r.position.load(Ordering::Acquire)).max().unwrap_or(at);
            if next > at {
                at = next.min(end);
                continue;
            }
            if regions.iter().any(|r| r.filling(at, end)) { return Err("in-flight"); }
            return Ok(at);
        }
    }

    fn preheat_limit(&self, start: u64) -> u64 {
        let cursor = self.cursor.load(Ordering::Acquire);
        let limits = self.write_limits(cursor);
        // Upcoming chapters may be outside the continuous read-ahead
        // window. Charge the same forward allowance, never extend it.
        if start >= cursor { limits.ahead } else { limits.history }
    }

    fn queue_preheat(&self, at_s: f64, duration_s: f64) -> Result<(), &'static str> {
        let index = self.index.lock().expect("index").clone();
        let grid = self.preview_index.get().or(index.as_deref())
            .filter(|grid| grid.total == self.real_end()).ok_or("no-index")?;
        let (start, end) = preheat_span(grid, at_s, duration_s).ok_or("invalid-target")?;
        let missing = self.preheat_missing(start, end)?;
        let _gate = self.request_gate.try_lock().map_err(|_| "playback-busy")?;
        let epoch = self.epoch.load(Ordering::Acquire);
        self.preheat_ready(epoch, PREHEAT_START_S)?;
        let file = self.validated_file().ok_or("unverified-file")?;
        let generation = self.assist_generation(&file.file, epoch, AssistKind::Preheat)?;
        let uri = file.url.parse().map_err(|_| "invalid-url")?;
        let mut queue = self.preheats.lock().expect("preheat queue");
        if queue.iter().any(|job| start < job.end && job.start < end) { return Err("in-flight"); }
        if queue.len() >= PREHEAT_TARGETS { return Err("queue-full"); }
        let pending: u64 = queue.iter().map(|job| job.end - job.start).sum();
        if self.cold.writable_until(self.preheat_limit(missing)) < pending + (end - missing) {
            return Err("disk-budget");
        }
        queue.push_back(Arc::new(Preheat {
            start, end, epoch, generation, file, uri, cancel: Arc::default(),
        }));
        drop(queue);
        self.signal();
        Ok(())
    }

    fn cancel_preheats(&self) {
        // Drop the queue lock before shutting down a blocked read or dial.
        let jobs = std::mem::take(&mut *self.preheats.lock().expect("preheat queue"));
        for job in jobs { job.cancel.cancel(); }
    }

    fn check_preheats(&self) {
        let active = self.preheats.lock().expect("preheat queue").front().cloned();
        let Some(job) = active else { return; };
        let policy = crate::origin::policy_for(self.scope);
        if !self.speculative_current(&job.file, job.epoch, job.generation, &job.cancel)
            || self.preheat_ready(job.epoch, PREHEAT_STOP_S).is_err()
            || !policy.media_lane_ready(self.scope, crate::origin::key(&job.uri))
            || crate::transfer_slots::cooling_down(job.uri.host().unwrap_or("")) {
            self.cancel_preheats();
        }
    }

    /// Run one target on the existing background worker. Keep the active
    /// target in the queue until completion, including while blocked in I/O.
    fn run_preheat(&self) -> bool {
        let active = self.preheats.lock().expect("preheat queue").front().cloned();
        let Some(job) = active else { return false; };
        // Background transport uses generation zero. The job still checks
        // its admitting generation without becoming a playhead waiter.
        crate::transport::scoped_scope(self.scope, || crate::transport::background(||
            crate::transport::owned(job.cancel.clone(), || self.fetch_preheat(&job))));
        let mut queue = self.preheats.lock().expect("preheat queue");
        if queue.front().is_some_and(|front| Arc::ptr_eq(front, &job)) { queue.pop_front(); }
        true
    }

    fn fetch_preheat(&self, job: &Preheat) {
        let current = || self.speculative_current(&job.file, job.epoch, job.generation, &job.cancel);
        if !current() || self.preheat_ready(job.epoch, PREHEAT_START_S).is_err()
            || self.assist_generation(&job.file.file, job.epoch, AssistKind::Preheat) != Ok(job.generation) {
            return;
        }
        let Ok(start) = self.preheat_missing(job.start, job.end) else { return; };
        let length = job.end - start;
        if length == 0 || length > PREHEAT_BYTES
            || self.cold.writable_until(self.preheat_limit(start)) < length { return; }
        let policy = crate::origin::policy_for(self.scope);
        let file = crate::origin::file_identity(&job.file.url);
        let request = ranged_request_with_agent(&self.seek_agent, &job.file.url, start, length)
            .config().max_redirects(0).build();
        // Charge once on the same thread that checks out the seek pool.
        // A pooled admission cannot silently turn into a fresh connection.
        if !current() || !policy.try_scene_preview(self.scope, &job.uri, file, job.generation) { return; }
        let Ok(mut response) = crate::transport::preadmitted(||
            crate::metrics::request(request, start, length)) else { return; };
        if self.provider_pressure(&response) || !current()
            || !job.file.accepts(&response, start, job.end) { return; }
        let mut bytes = vec![0; length as usize];
        let mut body = response.reader();
        let mut have = 0;
        while have < bytes.len() {
            if !current() { return; }
            let stop = (have + 65_536).min(bytes.len());
            let Ok(n) = body.read(&mut bytes[have..stop]) else { return; };
            if n == 0 { return; }
            have += n;
            self.fetched.fetch_add(n as u64, Ordering::Relaxed);
            self.spec_grid.fetch_add(n as u64, Ordering::Relaxed);
        }
        if !current() || !matches!(body.read(&mut [0; 1]), Ok(0)) { return; }
        drop(body);
        drop(response);
        self.install_preheat(job, start, &bytes);
    }

    fn install_preheat(&self, job: &Preheat, start: u64, bytes: &[u8]) {
        let current = || self.speculative_current(&job.file, job.epoch, job.generation, &job.cancel)
            && self.preheat_ready(job.epoch, PREHEAT_STOP_S).is_ok()
            && crate::origin::policy_for(self.scope).media_lane_ready(self.scope, crate::origin::key(&job.uri))
            && !crate::transfer_slots::cooling_down(job.uri.host().unwrap_or(""));
        let len = bytes.len() as u64;
        if len == 0 || len > PREHEAT_BYTES || start < job.start
            || start.checked_add(len) != Some(job.end) || !current() { return; }
        // Append once with no playback locks held. Publish all the exact
        // offsets atomically only if the seek and source still match.
        let disk = {
            let _writer = self.cold.writer.lock().expect("cold writer");
            let limit = self.preheat_limit(start);
            if job.cancel.cancelled() || self.cold.writable_until(limit) < len { return; }
            let Some(disk) = self.cold.append_locked(bytes, limit) else { return; };
            disk
        };
        let _gate = self.request_gate.lock().expect("request gate");
        if !current() { return; }
        self.cold.publish_preheat(start, job.end, disk);
        self.signal();
    }
}

fn prefetch_loop(s: Arc<Shared>) {
    speculative_loop(s);
}

fn speculative_loop(s: Arc<Shared>) {
    crate::resources::utility();
    loop {
        if s.inner.stop.load(Ordering::Relaxed) { return; }
        let job = s.prefetch.lock().expect("prefetch").take();
        let Some(job) = job else {
            if s.run_preheat() { continue; }
            if !s.park() { return; }
            continue;
        };
        let PrefetchJob { generation, offset, length, predicted } = job;
        if predicted {
            let _request = s.request_gate.try_lock().ok();
            if _request.is_some() && s.prediction_ready()
                && !s.blocks_local(offset, length as usize)
                && s.prefetch_gen.load(Ordering::Relaxed) == generation {
                if let Ok((region, created)) = s.register_stream_created(offset,
                    offset + length, true, true, false) {
                    drop(_request);
                    if created { s.receive_prediction(job, region); }
                }
            }
            s.prediction.lock().expect("prediction").finish(crate::origin::now_ms());
            continue;
        }
        if s.origin_reason.lock().expect("origin reason").is_some() { continue; }
        let end = offset.saturating_add(length).min(s.inner.total);
        let Ok(region) = s.start_stream(offset, end, true, true, std::time::Instant::now(), s.req_gen.load(Ordering::Relaxed)) else { continue; };
        let mut position = offset;
        let mut buffer = [0u8; 65536];
        while position < end && s.prefetch_gen.load(Ordering::Relaxed) == generation {
            let amount = region.read(position, &mut buffer[..(end - position).min(65536) as usize]);
            if amount == 0 {
                if region.cancel.cancelled() || region.error().is_some() { break; }
                if !s.park() { return; }
                continue;
            }
            let mut hover = s.hover.lock().expect("hover");
            if let Some((_, bytes)) = hover.iter_mut().find(|(start, _)| *start == offset) {
                bytes.extend_from_slice(&buffer[..amount]);
            } else {
                if hover.len() >= 4 { hover.pop_front(); }
                hover.push_back((offset, buffer[..amount].to_vec()));
            }
            position += amount as u64;
            s.spec_hover.fetch_add(amount as u64, Ordering::Relaxed);
        }
        region.cancel.cancel();
        s.signal();
    }
}

/// A1/A2 control plane: a Unix socket the app uses for `prefetch <t>` and
/// `seek <t>` before mpv issues the range request. One line in, one line out.
fn control_reply(s: &Shared, line: &str) -> String {
    let mut it = line.split_whitespace();
    match (it.next(), it.next()) {
        (Some("prefetch"), Some(t)) => match t.parse::<f64>() {
            Ok(t) => {
                let start = s.request_prefetch(s.byte_for_time(t));
                format!("prefetch {start}")
            }
            Err(_) => "err time".to_string(),
        },
        (Some("seek"), Some(t)) => match t.parse::<f64>() {
            Ok(t) => {
                let (st, byte) = s.snap_time(t);
                let start = s.request_prefetch(byte);
                format!("seek {st:.3} {start}")
            }
            Err(_) => "err time".to_string(),
        },
        (Some("stats"), _) => {
            let bps = s.bitrate.load(Ordering::Relaxed).max(1);
            let ahead_s = s.buffered_ahead_secs();
            let counters = s.stats_json();
            format!(
                "stats hot {} cached {} bps {} ahead {:.1} sockets {} peak {} written {} ahead_s {:.3} hot_bytes {} cold_bytes {} bitrate_bps {} counters {}",
                s.hot.lock().expect("hot").len(),
                s.served.load(Ordering::Relaxed),
                bps,
                ahead_s,
                crate::transport::budget().live(),
                crate::transport::budget().peak(),
                s.cold.written.load(Ordering::Relaxed),
                ahead_s,
                counters["hot_bytes"],
                counters["cold_bytes"],
                bps,
                counters,
            )
        }
        _ => "err op".to_string(),
    }
}

fn control_listener(s: Arc<Shared>, l: std::os::unix::net::UnixListener) {
    while !s.inner.stop.load(Ordering::Acquire) {
        let conn = match l.accept() {
            Ok((conn, _)) => conn,
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(std::time::Duration::from_millis(10));
                continue;
            }
            Err(_) => return,
        };
        if conn.set_nonblocking(false).is_err() { continue; }
        s.spawn_worker(move |s| {
            let _ = conn.set_read_timeout(Some(std::time::Duration::from_secs(2)));
            let _ = conn.set_write_timeout(Some(std::time::Duration::from_secs(2)));
            let mut line = String::new();
            if BufReader::new(&conn).read_line(&mut line).is_err() {
                return;
            }
            let reply = control_reply(&s, line.trim());
            let _ = writeln!(&conn, "{reply}");
        });
    }
}

/// X2: grid spacing. Grid prefetch may spend at most 3 % of the file, and the
/// span at each point is half a second of video plus one block. Wide files get
/// a wider grid so the budget holds.
/// Reserve three media seconds plus fixed headroom. The disk window and
/// measured network capacity never grow the resident page budget.
fn hot_ram_target(bytes_per_sec: f64) -> u64 {
    const MIB: f64 = 1024.0 * 1024.0;
    (bytes_per_sec * 3.0 + 16.0 * MIB).clamp(24.0 * MIB, 56.0 * MIB) as u64
}

/// The helper's byte budget includes the existing 12 MiB transient
/// allowance. Reserve a larger working set for remuxes and unknown rates.
/// A cache limit bounds media storage, not total process footprint.
struct HotBudget {
    ceiling: u64,
    helper: bool,
}

impl HotBudget {
    fn blocks(&self, bitrate: u64, planned: u64, hover: u64) -> u64 {
        let mut bytes = planned.min(self.ceiling).min(56 * BLOCK);
        if self.helper {
            let mib = if (1..=9_000_000).contains(&bitrate) { 24 } else { 56 };
            bytes = bytes.min(mib * BLOCK);
        }
        (bytes.saturating_sub(12 * BLOCK).saturating_sub(hover) / BLOCK).max(8)
    }
}

fn media_bitrate(total: u64, duration: f64) -> Option<u64> {
    if total == 0 || !duration.is_finite() || duration <= 0.0 { return None; }
    Some((total as f64 * 8.0 / duration).max(1.0) as u64)
}

fn bytes_for_seconds(bitrate: u64, seconds: u64) -> u64 {
    (u128::from(bitrate) * u128::from(seconds)).div_ceil(8).min(u64::MAX as u128) as u64
}

#[derive(Default)]
struct WatchProgress {
    last: Option<(u64, f64)>,
    clean_ms: u64,
}

impl WatchProgress {
    fn observe(&mut self, now_ms: u64, time: f64) {
        if let Some((previous_ms, previous_time)) = self.last {
            let wall_ms = now_ms.saturating_sub(previous_ms);
            let media_ms = (time - previous_time) * 1000.0;
            // Opus: a media-clock jump is a seek and restarts the ramp. A pause,
            // a stall or a sampling gap only stops it growing: shrinking the
            // window right when playback hitched would invite the next stall.
            if media_ms < 0.0 || media_ms > 5000.0 {
                self.clean_ms = 0;
            } else if wall_ms > 0 && wall_ms <= 5000 && media_ms > 0.0
                && media_ms >= wall_ms as f64 * 0.75 {
                self.clean_ms = self.clean_ms.saturating_add((media_ms as u64).min(wall_ms));
            }
        }
        self.last = Some((now_ms, time));
    }

    fn clean_ms(&self, _now_ms: u64) -> u64 { self.clean_ms }
}

fn watch_window_bytes(bitrate: u64, duration_us: u64, clean_ms: u64, ceiling: u64) -> Option<u64> {
    if bitrate == 0 || duration_us == 0 { return None; }
    // 90 s covers ordinary jitter without fetching minutes the viewer may skip;
    // 180 s is earned after two minutes of uninterrupted media-clock progress.
    // A new/far-seek position starts at 30 s and doubles every 10 s played.
    let seconds = if clean_ms >= 120_000 { 180 }
        else { (30u64 << (clean_ms / 10_000).min(2)).min(90) };
    Some(bytes_for_seconds(bitrate, seconds).max(32 << 20).min(ceiling))
}

/// Read-ahead the pump keeps past the playhead, in seconds of media: 1 s
/// after a seek, doubling every 10 s of clean playback to 32 s, then 60 s
/// after two minutes. It was capped at a flat 32 MiB, which left a 27 Mbps
/// remux 9.5 s of buffer, so every origin hiccup showed as a stall.
fn demand_ahead_seconds(clean_ms: u64) -> u64 {
    if clean_ms >= 120_000 { 60 } else { 1u64 << (clean_ms / 10_000).min(5) }
}

fn demand_ahead_bytes(bitrate: u64, clean_ms: u64) -> u64 {
    bytes_for_seconds(bitrate, demand_ahead_seconds(clean_ms)).clamp(BLOCK, DEMAND_AHEAD_MAX)
}

/// `target_ahead_s` as the app sees it: the enforced target, or the 120 s
/// floor before the first tick has computed one.
fn reported_target_ahead_s(target_ms: u64) -> f64 {
    if target_ms == 0 { 120.0 } else { target_ms as f64 / 1000.0 }
}

fn ahead_target_seconds(stage: usize, buffered: f64, elapsed: u64, maximum: f64) -> f64 {
    if stage == 0 || buffered < 120.0 {
        120.0
    } else {
        (120.0 * 2f64.powi((elapsed / 60).min(3) as i32)).min(maximum.clamp(120.0, 600.0))
    }
}

fn grid_step(total: u64) -> f64 {
    if total > 32u64 << 30 {
        60.0
    } else {
        120.0
    }
}

fn grid_span(bps: u64) -> u64 {
    ((bps / 2).max(BLOCK) + BLOCK).min(4 * BLOCK)
}

/// Keep the clipped first and last pieces at their true offsets. Only
/// aligned pieces emitted by the assembler may become whole cache blocks.
fn assemble_grid(off: u64, total: u64, data: &[u8]) -> Option<ResidentSpan> {
    let length = data.len() as u64;
    if length == 0 || length > 4 * BLOCK || off.checked_add(length)? > total { return None; }
    let mut assembler = BlockAssembler::new(off, BLOCK);
    let mut capture = ResponseCapture::new(off, length);
    capture.prefix(data);
    assembler.push_recycling(data, |block, bytes| {
        capture.block(block, &Arc::new(bytes));
        None
    });
    assembler.finish(total, |block, bytes| capture.block(block, &Arc::new(bytes)));
    capture.finish(&assembler.buf)
}

fn grid_length(off: u64, total: u64, span: u64, spent: u64) -> u64 {
    span.min(total.saturating_sub(off)).min((total / 33).saturating_sub(spent))
}

impl Shared {
    fn grid_idle(&self) -> bool {
        !self.throttled() && !crate::origin::policy_for(self.scope).background_paused()
            && self.window_full.load(Ordering::Acquire)
            && self.urgent.lock().expect("urgent").off == NO_URGENT
            && self.origin_reason.lock().expect("origin reason").is_none()
    }

    fn fetch_grid(&self, file: &FileGeneration, epoch: u64, generation: u64, off: u64, len: u64) {
        let total = file.file.total;
        let spent = self.spec_grid.load(Ordering::Relaxed);
        if len == 0 || len > 4 * BLOCK || grid_length(off, total, len, spent) != len { return; }
        let cancel = Arc::new(crate::transport::Cancellation::default());
        let _bridge = CancelBridge::spawn_epoch(self.self_weak.get().cloned().unwrap_or_default(),
            epoch, cancel.clone());
        let current = || self.speculative_current(file, epoch, generation, &cancel)
            && self.grid_idle() && self.spec_grid.load(Ordering::Relaxed) <= self.real_end() / 33;
        if !current() { return; }
        let request = ranged_request_with_agent(&self.background_agent, &file.url, off, len)
            .config().max_redirects(0).build();
        let Ok(mut response) = crate::transport::owned(cancel.clone(),
            || crate::metrics::request(request, off, len)) else { return; };
        if self.provider_pressure(&response) { return; }
        if !current() || !file.accepts(&response, off, off + len) { return; }
        let mut bytes = vec![0; len as usize];
        let mut have = 0;
        let mut body = response.reader();
        while have < bytes.len() {
            if !current() { return; }
            let end = (have + 65536).min(bytes.len());
            let Ok(n) = crate::transport::owned(cancel.clone(),
                || body.read(&mut bytes[have..end])) else { return; };
            if n == 0 { return; }
            have += n;
            // Count abandoned and short transfers against the same budget.
            self.spec_grid.fetch_add(n as u64, Ordering::Relaxed);
        }
        if !matches!(crate::transport::owned(cancel.clone(), || body.read(&mut [0; 1])), Ok(0)) { return; }
        drop(body);
        drop(response);
        self.publish_grid(file, off, len, &bytes, current);
    }

    fn publish_grid(&self, file: &FileGeneration, off: u64, len: u64, bytes: &[u8],
        valid: impl Fn() -> bool) {
        let total = file.file.total;
        let current = || valid() && self.spec_grid.load(Ordering::Acquire) <= total / 33;
        if bytes.len() as u64 != len || !current() { return; }
        let Some(mut span) = assemble_grid(off, total, bytes) else { return; };
        let mut start = off;
        for piece in &span.chunks {
            if start.is_multiple_of(BLOCK) && complete_block(start / BLOCK, piece.len(), total) {
                if !current() { return; }
                self.insert_block(start / BLOCK, piece.clone());
            }
            start += piece.len() as u64;
        }
        if current() && start == off + len {
            span.speculative = Some(file.clone());
            self.retain_passive_span(off, span);
            self.signal();
        }
    }
}

/// X2: blind far seeks land on grid points (the app snaps; nvp makes the bytes
/// local). Runs only on idle bandwidth: nothing urgent, no throttle, one
/// socket, and at most one span a minute. Six a minute was the whole origin
/// connection budget, which starved the seeks that grid exists to make fast.
fn grid_loop(s: Arc<Shared>, total: u64) {
    crate::resources::background();
    let mut next_t = grid_step(total);
    loop {
        if !s.stop_timer(std::time::Duration::from_secs(60)) { return; }
        if !s.grid_idle() { continue; }
        let epoch = s.epoch.load(Ordering::Acquire);
        let generation = s.req_gen.load(Ordering::Acquire);
        let Some(file) = s.validated_file() else { continue; };
        let total = file.file.total;
        let spent = s.spec_grid.load(Ordering::Relaxed);
        if spent >= total / 33 { return; }
        let bps = s.bitrate.load(Ordering::Relaxed).max(s.seed.load(Ordering::Relaxed));
        let dur = (total as f64 * 8.0 / bps.max(1) as f64).max(1.0);
        if next_t + grid_step(total) >= dur {
            return;
        }
        let requested = s.grid_requests.lock().expect("grid requests").pop_front();
        let (_, off) = s.snap_time(requested.unwrap_or(next_t));
        if requested.is_none() { next_t += grid_step(total); }
        let span = grid_length(off, total, grid_span(bps), spent);
        if span == 0 || s.blocks_local(off, span.min(2 * BLOCK) as usize) {
            continue;
        }
        // Lowest priority: only start when nothing else holds a socket, i.e.
        // the read-ahead window is genuinely full.
        if !s.try_slot_ceil(1) {
            continue;
        }
        crate::transport::scoped_scope(s.scope, || crate::transport::background(||
            s.fetch_grid(&file, epoch, generation, off, span)));
        s.release_slot();
    }
}

fn control_loop(s: Arc<Shared>, ahead_ceiling_blocks: u64, total_blocks: u64) {
    crate::resources::utility();
    let mut last_served = s.served.load(Ordering::Relaxed);
    let mut last_fetched = s.fetched.load(Ordering::Relaxed);

    let mut ewma_fetch = 0.0f64;
    let mut fill_rate = buffer::FillRate::default();
    let mut published = 0u64;
    let mut ticks = 0u64;
    let mut verdict = false;
    let mut last_ok = s.fetch_ok.load(Ordering::Relaxed);
    let mut last_fail = s.fetch_fail.load(Ordering::Relaxed);
    // An explicit NVP_AHEAD_SECS pins the window (tests/experiments); the
    // normal path adapts it from N/B every 5 s (D1).
    let fixed_ahead = std::env::var("NVP_AHEAD_SECS")
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        .map(|v| v.clamp(120, 600));
    let mut last_activity = s.last_activity.load(Ordering::Relaxed);
    let mut paused = false;
    let mut diag_tick = std::time::Instant::now();
    let interval = std::time::Duration::from_millis(500);
    let mut next_tick = std::time::Instant::now() + interval;
    loop {
        if s.inner.stop.load(Ordering::Relaxed) {
            return;
        }
        if !s.timer(next_tick.saturating_duration_since(std::time::Instant::now())) { return; }
        if std::time::Instant::now() < next_tick {
            // Event-driven admission never distorts the scheduled half-second
            // throughput sample, diagnostics or disk-space checks.
            s.assist_fill();
            continue;
        }
        next_tick = std::time::Instant::now() + interval;
        s.heal_origin();
        if crate::diag::enabled() && diag_tick.elapsed() >= std::time::Duration::from_millis(990) {
            diag_tick = std::time::Instant::now();
            eprintln!("nvp: tick {} bitrate_bps={} read_pos={} epoch={} want_conns={} live_conns={} fetch_ok={} fetch_fail={} throttled={}",
                s.stats_json(), s.bitrate.load(Ordering::Relaxed), s.read_pos.load(Ordering::Relaxed),
                s.epoch.load(Ordering::Relaxed), s.want_conns.load(Ordering::Relaxed),
                crate::transport::budget().live(), s.fetch_ok.load(Ordering::Relaxed),
                s.fetch_fail.load(Ordering::Relaxed), s.throttled());
        }
        // Recheck only while the unlinked file still accepts writes.
        // This runs on the existing control tick, never on the decoder.
        if ticks % 10 == 0 && s.cold.writable_bytes() > 0 {
            s.cold.set_budget(disk_write_limit(s.real_end(), free_mb(&s.inner.dir)));
        }
        if ticks % 60 == 0 {
            s.inner.link.check_age();
            eprintln!("nvp: stats {}", s.stats_json());
            // Debrid footprint: origin egress against what the viewer actually
            // consumed. Linear playback through the cache should sit near 1.0x
            // (the lead window is the only overhead); anything that drifts far
            // above it is a prefetch pattern a provider reads as abuse, so the
            // number is on the console rather than hidden in runtime state.
            // `served` counts every byte handed to the player, so seek-backs
            // re-served from cache can push it above true watch time - it is a
            // gauge for spotting runaway fetching, not an accounting ledger.
            let fb = s.fetched.load(Ordering::Relaxed);
            let wb = s.served.load(Ordering::Relaxed);
            if wb > 0 {
                println!(
                    "cache : origin footprint {} MB fetched / {} MB watched ({:.2}x)",
                    fb / 1048576,
                    wb / 1048576,
                    fb as f64 / wb as f64
                );
            }
        }
        let served = s.served.load(Ordering::Relaxed);
        let fetched = s.fetched.load(Ordering::Relaxed);
        let sr = served.saturating_sub(last_served) as f64 * 2.0;
        let fr = fetched.saturating_sub(last_fetched) as f64 * 2.0;
        let consumed = served != last_served;
        last_served = served;
        last_fetched = fetched;
        // D1: B is L/T, not what the client happens to be bulk-reading at this
        // instant. A demuxer draining a local cache can read at 5 MB/s from a
        // 1 Mbps file; sizing the window from that would prefetch minutes of
        // video the viewer never reaches.
        let seed_bps = s.seed.load(Ordering::Relaxed).max(1);
        let known_bitrate = s.duration_us.load(Ordering::Relaxed) > 0;
        let bitrate = (seed_bps as f64).max(1_000_000.0);
        if fr > 0.0 {
            ewma_fetch = if ewma_fetch == 0.0 { fr } else { ewma_fetch * 0.7 + fr * 0.3 };
        }
        s.bitrate.store(bitrate as u64, Ordering::Relaxed);
        s.fetch_rate.store(ewma_fetch as u64, Ordering::Relaxed);
        if known_bitrate && (s.fetch_fail.load(Ordering::Relaxed) > last_fail || s.throttled()) {
            *s.watch_progress.lock().expect("watch progress") = WatchProgress::default();
            s.playback_cap.store(u64::MAX, Ordering::Relaxed);
            s.steady_lead.store(0, Ordering::Relaxed);
            fill_rate = buffer::FillRate::default();
        }
        // D5: five quiet minutes is a pause. Consumed bytes only move while
        // the player is reading, so this needs no IPC and cannot misfire on a
        // slow origin (stalls during playback still serve re-reads).
        if consumed {
            last_activity = now_secs();
            s.last_activity.store(last_activity, Ordering::Relaxed);
            paused = false;
        } else if !paused && now_secs().saturating_sub(last_activity) > 300 {
            paused = true;
            s.drop_hot();
            println!("cache : no playback for 5 min, released the RAM window");
        }

        // D2: whole-file caching is earned by 30 s of stall-free playback on a
        // pipe that can sustain twice the media rate. It is never a decision
        // made from file size alone.
        let b_bytes = seed_bps as f64 / 8.0;
        if !s.whole.load(Ordering::Relaxed)
            && s.whole_candidate.load(Ordering::Relaxed)
            && s.started.elapsed() >= std::time::Duration::from_secs(30)
            && now_secs().saturating_sub(s.ramp_from.load(Ordering::Relaxed)) >= 30
            && s.fetch_fail.load(Ordering::Relaxed) == 0
            && ewma_fetch >= 2.0 * b_bytes
        {
            s.whole.store(true, Ordering::Relaxed);
            println!(
                "cache : 30 s clean at {:.0} MB/s, {}",
                ewma_fetch / 1e6,
                if known_bitrate { "keeping the watch-speed window" } else { "caching the whole file" }
            );
        }

        // The working set follows media rate only. Once the writer has
        // committed a page, the disk index can serve it beyond this window.
        let position = s.cursor.load(Ordering::Relaxed);
        let h_target = hot_ram_target(b_bytes);
        if let Ok(mut hot) = s.hot.try_lock() {
            hot.release_mirrors(&s.cold, position, seed_bps);
        }
        // Hover bytes are a second copy next to the hot blocks, so they come
        // out of H rather than sitting on top of it.
        let h_blocks = s.hot_budget.blocks(seed_bps, h_target, s.hover_held());
        let ahead_frame = fixed_ahead.map(|s| s as f64).unwrap_or(600.0);
        let buffered = s.buffered_ahead_secs();
        let watch_ahead = s.watch_ahead_blocks();
        let floor_s = watch_ahead.map(|blocks| blocks as f64 * BLOCK as f64 / b_bytes)
            .unwrap_or(120.0);
        let below_floor = buffered < 120.0;
        s.window_full.store(buffered >= floor_s, Ordering::Relaxed);
        s.request_prediction();
        if buffered >= 60.0 {
            s.fill_stage.fetch_max(1, Ordering::Relaxed);
        }
        let since_seek = now_secs().saturating_sub(s.ramp_from.load(Ordering::Relaxed));
        let ahead_s = if watch_ahead.is_some() { 0.0 } else {
            ahead_target_seconds(s.fill_stage.load(Ordering::Relaxed), buffered, since_seek, ahead_frame)
                .max(120.0)
        };
        let current_hot = s.hot_target.load(Ordering::Relaxed);
        if current_hot == 0
            || h_blocks.abs_diff(current_hot) * 5 > current_hot.max(1)
            || ticks % 10 == 0
        {
            s.resize_hot(h_blocks);
        } else {
            s.trim_speculative_spans();
        }
        let want = if let Some(blocks) = watch_ahead {
            blocks
        } else if s.whole.load(Ordering::Relaxed) {
            total_blocks
                .saturating_sub(s.cursor.load(Ordering::Relaxed) / BLOCK)
                .max(4)
        } else {
            // Y: the window is the media-seconds target, not H minus 10 s.
            let (_, end) = s.window_bounds(0.0, ahead_s);
            end.div_ceil(BLOCK).saturating_sub(position / BLOCK).saturating_add(1)
        };
        let disk_ceiling = if s.cold.file.is_some() {
            s.cold.budget.load(Ordering::Relaxed) / BLOCK + s.hot_target.load(Ordering::Relaxed)
        } else { ahead_ceiling_blocks };
        let ahead = want
            .max(4)
            .min(disk_ceiling.max(4))
            .min(total_blocks.saturating_sub(s.cursor.load(Ordering::Relaxed) / BLOCK).max(4));
        let ahead = ahead.max(4);
        s.ahead_blocks.store(ahead, Ordering::Relaxed);
        // Yield to an active seek. Never publish an old position's plan
        // across its epoch reset.
        if let Ok(_request) = s.request_gate.try_lock() {
            s.update_playback_cap(&mut fill_rate, crate::origin::now_ms(), position, buffered, watch_ahead);
        }
        // The watch window can be much larger than the actual pump lead.
        // Report the reachable endpoint on the same clock as ahead_s.
        let enforced_s = if watch_ahead.is_some() {
            s.media_seconds_between(position, s.pump_target(position, watch_ahead))
        } else { ahead_s };
        s.ahead_target_ms.store(((enforced_s * 1000.0) as u64).max(1), Ordering::Relaxed);
        s.signal();
        s.assist_fill();
        // Job size follows what a socket can actually do: about two seconds of
        // its own throughput, so the ~2 s connection setup is amortised without
        // making an abandoned seek expensive.
        if ewma_fetch > 0.0 {
            let per_conn = ewma_fetch / s.want_conns.load(Ordering::Relaxed).max(1) as f64;
            let chunk = ((per_conn * 2.0) as u64).clamp(2 * BLOCK, 32 * BLOCK);
            s.chunk.store(chunk, Ordering::Relaxed);
        }
        // Concurrency follows the stream. Sockets needed = bitrate with 30%
        // headroom / measured per-socket throughput, so the pool grows into a
        // remux that is draining and stays tiny for an episode. Growth only:
        // idle workers sleep on an empty window, which costs a thread and no
        // bandwidth, and re-spawning them on every dip would thrash.
        //
        // Failures invert the rule: a falling rate *with* failures is a bad
        // route, not congestion, and opening more sockets on it only deepens
        // the hole. There the pool halves.
        let ok = s.fetch_ok.load(Ordering::Relaxed).saturating_sub(last_ok);
        let fail = s.fetch_fail.load(Ordering::Relaxed).saturating_sub(last_fail);
        last_ok = s.fetch_ok.load(Ordering::Relaxed);
        last_fail = s.fetch_fail.load(Ordering::Relaxed);
        if ok + fail >= 4 && fail * 2 > ok + fail {
            let prev = s.want_conns.load(Ordering::Relaxed);
            let want = (prev / 2).max(2);
            if want < prev {
                s.want_conns.store(want, Ordering::Relaxed);
                // Keep a probe pair: the recovery has to be noticed in about a
                // second, not after every worker has finished a long backoff.
                s.fail_run.store(0, Ordering::Relaxed);
            }
        } else if ewma_fetch > 0.0 && now_secs() >= s.cool_until.load(Ordering::Relaxed) {
            let active = s.want_conns.load(Ordering::Relaxed).max(1) as f64;
            let per_conn = (ewma_fetch / active).max(125_000.0);
            // Follow what the client actually consumes (it can bulk-read),
            // never less than the media rate. D2: whole-file mode keeps one
            // background connection, lowest priority.
            let consumer = sr.max(b_bytes);
            let need = ((consumer * 1.3) / per_conn).ceil() as u64;
            let whole = s.whole.load(Ordering::Relaxed);
            let third = s.assist_partition.lock().expect("assist partition").as_ref()
                .is_some_and(|pair| pair.extra.as_ref().is_some_and(|r| active_lane(r)));
            let max = if whole { 1 } else if third { s.max_conns as u64 } else { 2 };
            let want = if whole {
                1.min(max)
            } else if below_floor {
                // Y-min: fill the 120 s floor with every socket the budget
                // allows before pacing down to what playback needs.
                max
            } else {
                need.clamp(2.min(max), max)
            };
            let want = if crate::origin::now_ms() < s.settle_until.load(Ordering::Relaxed) { 1 } else { want };
            s.want_conns.store(want, Ordering::Relaxed);
            // One verdict per session, once the numbers mean something: this is
            // the line that tells a 170 Mbps remux on a 120 Mbps pipe that it
            // will not hold, instead of letting it starve quietly.
            if !verdict && ticks >= 6 {
                verdict = true;
                let rate = ewma_fetch;
                // Bytes per second against bits per second is the whole reason
                // this comparison exists in one place: 8x, not 1x.
                let ratio = rate * 8.0 / bitrate.max(1.0);
                let msg = if ratio >= 1.5 {
                    "comfortable"
                } else if ratio >= 1.05 {
                    "tight"
                } else {
                    "SHORT - this file is too large for the pipe"
                };
                println!(
                    "cache : pipe {:.1} MB/s at {} conns vs stream {:.1} Mbps -> {} ({:.2}x)",
                    rate / 1e6,
                    want,
                    bitrate / 1e6,
                    msg,
                    ratio
                );
            }
        }
        ticks += 1;
        // Publish the bitrate for the player's own queue sizing, but only when
        // it moves: one env write per change rather than one per tick.
        let now = bitrate as u64;
        if published == 0 || now.abs_diff(published) * 20 > published {
            std::env::set_var("NVP_RATE_BPS", now.to_string());
            published = now;
        }
    }
}

struct OpeningServer {
    state: Arc<OpeningServerState>,
    port: u16,
    thread: Option<std::thread::JoinHandle<()>>,
}

struct OpeningServerState {
    result: Mutex<Option<Option<std::sync::Weak<Shared>>>>,
    ready: std::sync::Condvar,
    clients: Arc<Mutex<Vec<std::net::TcpStream>>>,
    stop: Arc<std::os::unix::net::UnixStream>,
}

fn opening_accept(listener: &std::net::TcpListener, stop: &std::os::unix::net::UnixStream)
    -> std::io::Result<Option<std::net::TcpStream>> {
    use std::os::fd::AsRawFd;
    loop {
        let mut descriptors = [
            libc::pollfd { fd: listener.as_raw_fd(), events: libc::POLLIN, revents: 0 },
            libc::pollfd { fd: stop.as_raw_fd(), events: libc::POLLIN, revents: 0 },
        ];
        if unsafe { libc::poll(descriptors.as_mut_ptr(), descriptors.len() as libc::nfds_t, -1) } < 0 {
            let error = std::io::Error::last_os_error();
            if error.kind() == std::io::ErrorKind::Interrupted { continue; }
            return Err(error);
        }
        if descriptors[1].revents != 0 { return Ok(None); }
        if descriptors[0].revents & libc::POLLIN == 0 {
            return Err(std::io::Error::other("proxy listener poll failed"));
        }
        match listener.accept() {
            Ok((conn, _)) => return Ok(Some(conn)),
            Err(error) if matches!(error.kind(), std::io::ErrorKind::WouldBlock
                | std::io::ErrorKind::Interrupted) => continue,
            Err(error) => return Err(error),
        }
    }
}

impl OpeningServer {
    fn start(listener: std::net::TcpListener) -> std::io::Result<Self> {
        let port = listener.local_addr()?.port();
        listener.set_nonblocking(true)?;
        let (stop, stopped) = std::os::unix::net::UnixStream::pair()?;
        let state = Arc::new(OpeningServerState {
            result: Mutex::new(None),
            ready: std::sync::Condvar::new(),
            clients: Arc::new(Mutex::new(Vec::new())),
            stop: Arc::new(stop),
        });
        let server = state.clone();
        let thread = std::thread::Builder::new().name("nvp-accept".into()).spawn(move || {
            use std::os::fd::AsRawFd;
            let mut workers: Vec<std::thread::JoinHandle<()>> = Vec::new();
            loop {
                let result = server.result.lock().expect("proxy opening").clone();
                match result {
                    Some(None) => break,
                    Some(Some(shared)) if shared.upgrade().is_none_or(|shared|
                        shared.inner.stop.load(Ordering::Acquire)) => break,
                    _ => {}
                }
                let conn = match opening_accept(&listener, &stopped) {
                    Ok(Some(conn)) => conn,
                    Ok(None) | Err(_) => break,
                };
                if conn.set_nonblocking(false).is_err() { continue; }
                let Ok(copy) = conn.try_clone() else { continue };
                let identity = copy.as_raw_fd();
                {
                    let mut clients = server.clients.lock().expect("proxy clients");
                    if server.result.lock().expect("proxy opening").as_ref()
                        .is_some_and(|result| result.as_ref().is_none_or(|shared|
                            shared.upgrade().is_none_or(|shared|
                                shared.inner.stop.load(Ordering::Acquire)))) { break; }
                    if clients.len() >= 8 { continue; }
                    clients.push(copy);
                }
                let mut index = 0;
                while index < workers.len() {
                    if workers[index].is_finished() { let _ = workers.swap_remove(index).join(); }
                    else { index += 1; }
                }
                let client_state = server.clone();
                workers.push(std::thread::spawn(move || {
                    let shared = {
                        let mut result = client_state.result.lock().expect("proxy opening");
                        while result.is_none() {
                            result = client_state.ready.wait(result).expect("proxy opening");
                        }
                        result.as_ref().and_then(Option::as_ref).and_then(std::sync::Weak::upgrade)
                    };
                    if let Some(shared) = shared {
                        crate::resources::interactive();
                        let _ = shared.serve(conn);
                    } else {
                        let mut conn = conn;
                        let _ = conn.set_read_timeout(Some(HEADER_TIMEOUT));
                        let _ = conn.set_write_timeout(Some(HEADER_TIMEOUT));
                        if let Ok(copy) = conn.try_clone() {
                            let mut request = BufReader::new(copy);
                            let mut line = String::new();
                            loop {
                                line.clear();
                                match request.read_line(&mut line) {
                                    Ok(0) | Err(_) => break,
                                    Ok(_) if line.trim_end().is_empty() => {
                                        let _ = write!(conn, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                                        break;
                                    }
                                    Ok(_) => {}
                                }
                            }
                        }
                    }
                    client_state.clients.lock().expect("proxy clients")
                        .retain(|client| client.as_raw_fd() != identity);
                }));
            }
            drop(listener);
            for worker in workers { let _ = worker.join(); }
        })?;
        Ok(Self { state, port, thread: Some(thread) })
    }

    fn finish(mut self, shared: &Arc<Shared>) -> std::thread::JoinHandle<()> {
        *self.state.result.lock().expect("proxy opening") = Some(Some(Arc::downgrade(shared)));
        self.state.ready.notify_all();
        self.thread.take().expect("proxy accept thread")
    }
}

impl Drop for OpeningServer {
    fn drop(&mut self) {
        if let Some(thread) = self.thread.take() {
            *self.state.result.lock().expect("proxy opening") = Some(None);
            self.state.ready.notify_all();
            let _ = self.state.stop.shutdown(std::net::Shutdown::Both);
            let _ = thread.join();
        }
    }
}

/// The proxy mpv talks to. Owning the fetch is what buys the fast seek: the
/// target block is already local, or it is one range request at the final CDN
/// URL rather than a re-walk of the 302/307 chain.
pub struct Cache {
    shared: Arc<Shared>,
    port: u16,
    threads: Vec<std::thread::JoinHandle<()>>,
}

/// Unlink the control socket only while it is still the inode this cache
/// bound: a newer process may already own the same path.
fn release_control(control: Option<(String, Option<crate::control::SocketId>)>) {
    if let Some((path, id)) = control {
        crate::control::unlink_if_ours(std::path::Path::new(&path), id);
    }
}

impl Drop for Cache {
    /// D5: a session ending returns the RAM window (the rest of the process is
    /// about to exit, but releasing here also stops the threads cleanly).
    fn drop(&mut self) {
        self.shared.stop_session();
        let control = self.shared.control_path.lock().expect("control path").take();
        release_control(control);
        self.shared.drop_hot();
        for thread in self.threads.drain(..) { let _ = thread.join(); }
        let workers = std::mem::take(&mut *self.shared.worker_threads.lock().expect("worker threads"));
        for thread in workers { let _ = thread.join(); }
        let streams = std::mem::take(&mut *self.shared.stream_threads.lock().expect("stream threads"));
        for thread in streams {
            let _ = thread.join();
        }
    }
}

impl Cache {
    pub fn start_bound(url: &str, cfg: Config, duration_s: Option<f64>,
        listener: std::net::TcpListener) -> Result<Cache> {
        Self::start_identity(url, cfg, duration_s, None, url, Some(listener), Default::default())
    }

    #[cfg(test)]
    pub fn start_key(url: &str, cfg: Config, duration_s: Option<f64>, size: Option<u64>, key: &str) -> Result<Cache> {
        Self::start_identity(url, cfg, duration_s, size, key, None, Default::default())
    }

    pub(crate) fn start_key_cancellable(url: &str, cfg: Config, duration_s: Option<f64>,
        size: Option<u64>, key: &str, cancel: Arc<crate::transport::Cancellation>, placeholder: PlaceholderCheck) -> Result<Cache> {
        if cancel.cancelled() { bail!("cache preparation superseded"); }
        let cache = crate::transport::owned(cancel.clone(),
            || Self::start_identity(url, cfg, duration_s, size, key, None, placeholder))?;
        if cancel.cancelled() { bail!("cache preparation superseded"); }
        Ok(cache)
    }

    fn start_identity(url: &str, cfg: Config, duration_s: Option<f64>, size: Option<u64>,
        identity: &str, listener: Option<std::net::TcpListener>, placeholder: PlaceholderCheck) -> Result<Cache> {
        let listener = match listener {
            Some(listener) => listener,
            None => std::net::TcpListener::bind("127.0.0.1:0")?,
        };
        let server = OpeningServer::start(listener)?;
        Self::start_opening(url, cfg, duration_s, size, identity, server, placeholder)
    }

    fn start_opening(url: &str, cfg: Config, duration_s: Option<f64>, size: Option<u64>,
        identity: &str, server: OpeningServer, placeholder: PlaceholderCheck) -> Result<Cache> {
        let opened = std::time::Instant::now();
        let proxy = proxy_list().first().map(String::as_str);
        // All readers share the production cap. In tests, each cache gets
        // its own budget so independent loopback sessions cannot preempt it.
        #[cfg(test)]
        let socket_budget = Arc::new(crate::transport::Budget::default());
        #[cfg(test)]
        let (seek_agent, background_agent) = (
            build_agent_with_budget(proxy, true, socket_budget.clone()),
            build_agent_with_budget(proxy, false, socket_budget.clone()),
        );
        #[cfg(not(test))]
        let (seek_agent, background_agent) =
            (build_agent_with_pool(proxy, true), agent_for(0).clone());
        let port = server.port;
        let duration_s = duration_s.filter(|duration| duration.is_finite() && *duration > 0.0)
            .or_else(|| std::env::var("NVP_DURATION").ok()?.parse::<f64>().ok()
                .filter(|duration| duration.is_finite() && *duration > 0.0));
        std::fs::create_dir_all(&cfg.dir)?;
        // The opening head response resolves redirects and establishes size.
        // Its first bytes reveal SeekHead so Cues can load while head drains.
        let head_len = std::env::var("NVP_HEAD_LEN")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(2 << 20)
            .clamp(BLOCK, 8 * BLOCK);
        // v2: v1 entries could hold a size copied from a stream label.
        let metadata_path = head_cache_dir(&cfg.dir).join(head_cache_key(identity, "metadata-v2"));
        let cached_info = std::fs::read(&metadata_path).ok()
            .filter(|bytes| bytes.len() <= 4096)
            .and_then(|bytes| serde_json::from_slice::<Origin>(&bytes).ok())
            .filter(|info| info.len > 0);
        let unstable = cached_info.as_ref().is_some_and(|info| info.unstable);
        let size_hint = size.or_else(|| identity.rsplit('/').next()
            .and_then(|size| size.parse::<u64>().ok())).filter(|size| *size > 0);
        let tag = placeholder.tag.unwrap_or_else(|| head_cache_key(url, "input"));
        let reprobe = cached_info.as_ref().is_some_and(|info|
            info.measured && size_hint.is_some_and(|hint| placeholder_size(info.len, hint))
            && (placeholder.force || !info.negative.as_ref().is_some_and(|stamp|
                stamp.tag == tag && stamp.expires.saturating_sub(now_secs()) > 0
                    && stamp.expires <= now_secs().saturating_add(300))));
        let (info, final_url, head_res) = match cached_info {
            Some(info) if !unstable && !reprobe => (info, None, None),
            _ => {
                // `size` must be the exact length (the app sends only
                // behaviorHints.videoSize). A rounded label size here made
                // Content-Range totals wrong and tail reads missed.
                let known = size.or_else(|| identity.rsplit('/').next().and_then(|size| size.parse::<u64>().ok()))
                    .filter(|size| *size > 0 && !unstable && !reprobe);
                let (mut info, final_url, response) = if let Some(len) = known {
                    (Origin { len, ctype: "application/octet-stream".to_string(), unstable: false, measured: false, negative: None }, None, None)
                } else {
                    let (mut info, response, final_url) = origin_open_with_agent(&seek_agent, url, head_len)?;
                    info.unstable = unstable;
                    (info, final_url, Some(response))
                };
                if info.measured && size_hint.is_some_and(|hint| placeholder_size(info.len, hint)) {
                    info.negative = Some(NegativeMeasurement::new(tag.clone()));
                }
                head_cache_save(&cfg.dir, identity, "metadata-v2", &serde_json::to_vec(&info)?);
                (info, final_url, response)
            }
        };
        if info.measured && size_hint.is_some_and(|hint| placeholder_size(info.len, hint)) {
            bail!(PLACEHOLDER_SOURCE);
        }
        crate::origin::policy().total(crate::origin::file_key(url), Some(info.len));
        let head_len = head_len.min(info.len);
        // Seed the rate from what the file claims to be, so the first seconds
        // are already sized correctly instead of ramping up from nothing. The
        // control loop replaces this with measurement as soon as bytes flow.
        let seed = duration_s.and_then(|duration| media_bitrate(info.len, duration)).unwrap_or(26_000_000);
        let ahead_ceiling = (cfg.ahead_mb * 1024 * 1024 / BLOCK).max(8);
        // D1: the RAM window is derived from the stream, not from a fixed
        // fraction of RAM. B is the seeded media bitrate (L/T), and the
        // initial window assumes the slowest adaptation tier (90 s) until the
        // control loop has measured N.
        let m_mb = ram_mb().unwrap_or(1024);
        let hot_budget = HotBudget {
            ceiling: cfg.hot_mb.min((m_mb / 16).max(32)).saturating_mul(BLOCK),
            // Standalone playback uses the URL as its identity. The daemon
            // always uses a validated, link-independent title key.
            helper: cfg!(target_os = "macos") && identity != url,
        };
        let b_bytes = seed as f64 / 8.0;
        let hot_blocks = hot_budget.blocks(seed, hot_ram_target(b_bytes), 0);
        let ahead_ceiling = ahead_ceiling.min(hot_blocks.saturating_sub(1)).max(4);
        // Two minutes behind, measured in *this stream's* bytes, capped by the
        // wear budget: a 5 Mbps episode keeps 75 MB, a 90 Mbps remux 1.3 GB,
        // and nothing can exceed what the user allowed the disk to take.
        let cold_secs: u64 = std::env::var("NVP_COLD_SECS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(420)
            .clamp(5, 3600);
        let ahead_secs: u64 = std::env::var("NVP_AHEAD_SECS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(120)
            .clamp(120, 600);
        let cold_target = bytes_for_seconds(seed, cold_secs + 600).max(4 * BLOCK);
        let ahead_floor = bytes_for_seconds(seed.max(1_000_000), 120).min(info.len);
        // ...but when the whole file fits the space the user allowed, there is
        // no reason to keep only a slice of it: cache all of it, and every seek
        // anywhere in the stream is local. This is the per-file-size part of
        // the policy — hours of a 90 GB remux get a window, a 2 GB episode gets
        // itself.
        // D2/D3: whole-file caching is allowed only for a small file on a
        // roomy disk, and even then only after the stream has proved it can
        // sustain it. The write cap is independent: played data may use at
        // most 4 GiB and never more than 5% of what is free.
        let free = free_mb(&cfg.dir);
        let d3_cap = disk_write_limit(info.len, free);
        let whole_candidate = whole_allowed(info.len, free.unwrap_or(0)) && d3_cap >= info.len;
        let cold_budget = if whole_candidate { info.len } else { cold_target.min(d3_cap) };
        // Y: the ahead window is served from the session file, so its ceiling
        // is the disk window (D3-capped), not the RAM tier. RAM only has to
        // cover the short working set; without a disk window the old
        // hot-RAM-bound ceiling still applies so nothing is fetched and
        // immediately dropped.
        let ahead_ceiling = if cold_budget > 8 * BLOCK {
            (cold_budget / BLOCK + hot_blocks).max(8)
        } else {
            ahead_ceiling
        };
        let whole = false;
        let total_blocks = info.len.div_ceil(BLOCK);
        // Hard per-file ceiling on origin GETs: head + urgent stream + direct
        // client demand + read-ahead.
        let max_conns = CONN_CAP;
        let cold = Arc::new(Cold::open(&cfg.dir, cold_budget));
        let (cold_tx, cold_rx) = std::sync::mpsc::sync_channel(4);
        let shared = Arc::new(Shared {
            scene_preview: Mutex::new(scene_preview::PreviewState::default()),
            preview_header: Mutex::new(scene_preview::HeaderCache::default()),
            lite_generation: AtomicU64::new(0),
            streams: crate::streaming::Streams::default(),
            seek_agent,
            background_agent,
            #[cfg(test)]
            socket_budget,
            #[cfg(test)]
            transport_retry_count: AtomicU64::new(0),
            #[cfg(test)]
            offline_assists: Mutex::new(None),
            stream_threads: Mutex::new(Vec::new()),
            worker_threads: Mutex::new(Vec::new()),
            stop_cancel: Arc::new(crate::transport::Cancellation::default()),
            self_weak: std::sync::OnceLock::new(),
            origin_reason: Mutex::new(None),
            fatal_reason: Mutex::new(None),
            size_hint,
            origin_heal_at: Mutex::new(None),
            origin_heals: std::sync::atomic::AtomicU32::new(0),
            real_total: AtomicU64::new(u64::MAX),
            opening_head_gate: Mutex::new(()),
            opening_choice: Mutex::new(None),
            metadata_gate: Mutex::new(()),
            metadata_spans: Mutex::new(Vec::new()),
            metadata_valid: AtomicBool::new(!info.unstable),
            passive_spans: Mutex::new(VecDeque::new()),
            passive_gate: Mutex::new(()),
            wake: std::sync::Condvar::new(),
            stop_wake: std::sync::Condvar::new(),
            control_pending: AtomicBool::new(false),
            sample_due_ms: AtomicU64::new(u64::MAX),
            wake_generation: Mutex::new(0),
            proxy_clients: server.state.clients.clone(),
            proxy_accept_stop: server.state.stop.clone(),
            listener_port: std::sync::atomic::AtomicU16::new(0),
            control_path: Mutex::new(None),
            refetch: Mutex::new(crate::refetch::Guard::default()),
            inner: Arc::new(Inner {
                measurement_tag: Mutex::new(tag),
                url: url.to_string(),
                identity: identity.to_string(),
                link: crate::link::Link::default(),
                routes: OriginRoutes::new(url, final_url, head_res.is_some()),
                total: info.len,
                measured: info.measured,
                ctype: info.ctype,
                dir: cfg.dir.clone(),
                stop: AtomicBool::new(false),
            }),
            hot: Mutex::new(Hot::new(hot_blocks as usize)),
            cold,
            cold_tx: Mutex::new(Some(cold_tx)),
            spare_blocks: Mutex::new(Vec::new()),
            whole: AtomicBool::new(whole),
            cursor: AtomicU64::new(0),
            req_gen: AtomicU64::new(0),
            withdrawn_gen: AtomicU64::new(0),
            committed_seek: Mutex::new(None),
            owner_conn: AtomicU64::new(0),
            owner_activity: Mutex::new(None),
            next_conn: AtomicU64::new(0),
            request_gate: Mutex::new(()),
            scope: NEXT_SCOPE.fetch_add(1, Ordering::Relaxed),
            parallel_scope: NEXT_SCOPE.fetch_add(1, Ordering::Relaxed),
            last_seek: Mutex::new(None),
            request_span: AtomicU64::new(0),
            demand_start: AtomicU64::new(0),
            demand_end: AtomicU64::new(0),
            epoch: AtomicU64::new(0),
            ahead_hold: AtomicBool::new(false),
            hot_budget,
            hot_target: AtomicU64::new(hot_blocks),
            whole_candidate: AtomicBool::new(whole_candidate),
            started: std::time::Instant::now(),
            last_activity: AtomicU64::new(now_secs()),
            read_pos: AtomicU64::new(0),
            // The head fetch is not a worker job; register its range so the
            // pool does not duplicate the same 8 MiB while it is in flight.
            inflight: Mutex::new(Vec::new()),
            cap: AtomicU64::new(u64::MAX),
            fetch_ok: AtomicU64::new(0),
            fetch_fail: AtomicU64::new(0),
            fail_run: AtomicU64::new(0),
            cool_until: AtomicU64::new(0),
            throttle_until: AtomicU64::new(0),
            urgent: Mutex::new(Urgent::none()),
            index: Mutex::new(None),
            preview_index: std::sync::OnceLock::new(),
            media_rate: Mutex::new(crate::media::Rate::default()),
            media_position: Mutex::new(None),
            served: AtomicU64::new(0),
            fetched: AtomicU64::new(0),
            bitrate: AtomicU64::new(seed),
            seed: AtomicU64::new(seed),
            ahead_byte_ceiling: cfg.ahead_mb.saturating_mul(BLOCK).min(4 << 30),
            watch_progress: Mutex::new(WatchProgress::default()),
            playback_cap: AtomicU64::new(u64::MAX),
            steady_lead: AtomicU64::new(0),
            steady_allowed: AtomicBool::new(false),
            primary_supply: Mutex::new(None),
            duration_us: AtomicU64::new(duration_s.filter(|duration| duration.is_finite() && *duration > 0.0)
                .map(|duration| (duration * 1e6) as u64).unwrap_or(0)),
            assist_epoch: AtomicU64::new(u64::MAX),
            player_reserve: Mutex::new(None),
            starvation: starvation::Recovery::default(),
            preview_progress: AtomicBool::new(false),
            decoder_need: Mutex::new(None),
            declared_end: AtomicU64::new(0),
            size_confirmed: AtomicBool::new(info.measured),
            #[cfg(test)]
            assist_loopback: AtomicBool::new(false),
            supply_assists: AtomicU64::new(0),
            last_supply_assist: Mutex::new(None),
            assist_readers: Mutex::new(Vec::new()),
            assist_partition: Mutex::new(None),
            assist_cooldown: Mutex::new(None),
            assist_ttfb_ms: AtomicU64::new(1_000),
            startup: crate::startup::Startup::opened(opened),
            resume_byte: AtomicU64::new(0),
            start_request: AtomicU64::new(0),
            pending_resume: Mutex::new(None),
            head_gen: AtomicU64::new(0),
            fetch_rate: AtomicU64::new(0),
            ahead_blocks: AtomicU64::new(ahead_floor.div_ceil(BLOCK).max(4)),
            chunk: AtomicU64::new(cfg.chunk_mb * 1024 * 1024),
            want_conns: AtomicU64::new(1),
            max_conns,
            slots: Mutex::new(0),
            slot_cvar: std::sync::Condvar::new(),
            read_started: AtomicBool::new(false),
            conn_peak: AtomicUsize::new(0),
            ramp_from: AtomicU64::new(now_secs()),
            settle_until: AtomicU64::new(0),
            fill_stage: AtomicUsize::new(0),
            ahead_target_ms: AtomicU64::new(0),
            window_full: AtomicBool::new(false),
            spec_hover: AtomicU64::new(0),
            spec_grid: AtomicU64::new(0),
            prefetch: Mutex::new(None),
            preheats: Mutex::new(VecDeque::new()),
            prediction: Mutex::new(Prediction::default()),
            grid_requests: Mutex::new(VecDeque::new()),
            prefetch_gen: AtomicU64::new(0),
            prefetch_stamps: Mutex::new(Vec::new()),
            prefetch_spans: Mutex::new(VecDeque::new()),
            hover: Mutex::new(VecDeque::new()),
        });
        let _ = shared.self_weak.set(Arc::downgrade(&shared));
        // An offline fixture supplies no TCP accept thread. Use the same
        // cache construction without any listeners, origin pumps or timers.
        #[cfg(test)]
        if server.thread.is_none() {
            shared.cold_tx.lock().expect("cold sender").take();
            return Ok(Cache { shared, port, threads: Vec::new() });
        }
        if let Some(cancel) = crate::transport::current_cancellation() {
            shared.watch_preparation(cancel);
        }
        std::env::set_var("NVP_RATE_BPS", seed.to_string());
        if let Some(blocks) = shared.watch_ahead_blocks() {
            shared.ahead_blocks.store(blocks, Ordering::Relaxed);
        }
        // Start before restoring the opening head, which can itself exceed
        // the bounded queue. No send holds the sender or hot-index mutex.
        let mut threads = Vec::new();
        let cold_owner = Arc::downgrade(&shared);
        threads.push(std::thread::spawn(move || {
            crate::resources::background();
            for (start, data) in cold_rx {
                let Some(owner) = cold_owner.upgrade() else { break; };
                if owner.inner.stop.load(Ordering::Acquire) { break; }
                owner.write_span(start, &data);
                if let Ok(data) = Arc::try_unwrap(data) {
                    if data.capacity() == BLOCK as usize {
                        let mut spare = owner.spare_blocks.lock().expect("spare blocks");
                        if spare.len() < 2 { spare.push(data); }
                    }
                }
            }
        }));
        let saved_head = if info.unstable || reprobe { None } else { head_cache_load(&cfg.dir, identity, "head", info.len, head_len) };
        if let Some(head) = saved_head {
            for (index, bytes) in head.chunks(BLOCK as usize).enumerate() {
                if bytes.len() as u64 == BLOCK || (index as u64 * BLOCK + bytes.len() as u64) == info.len {
                    shared.insert_block(index as u64, Arc::new(bytes.to_vec()));
                }
            }
            let remainder = (head.len() as u64 % BLOCK) as usize;
            if remainder != 0 && (head.len() as u64) < info.len {
                let offset = head.len() - remainder;
                shared.retain_metadata_span(offset as u64, head[offset..].to_vec());
            }
        }
        println!(
            "cache : {:.1} GB at {:.0} Mbps, {} | RAM {} MB, disk budget {} MB",
            info.len as f64 / 1e9,
            seed as f64 / 1e6,
            if shared.duration_us.load(Ordering::Relaxed) > 0 {
                "disk lead up to 120s on measured supply".to_string()
            } else if whole_candidate {
                format!(
                    "whole-file candidate ({} MB) after 30 s clean playback; RAM {} MB",
                    info.len / 1024 / 1024,
                    hot_blocks
                )
            } else {
                format!(
                    "window {}s ahead (RAM {} MB) / {}s behind (disk)",
                    ahead_secs,
                    hot_blocks,
                    cold_secs
                )
            },
            hot_blocks,
            cold_budget / 1024 / 1024
        );
        shared.listener_port.store(port, Ordering::Relaxed);
        let priority = crate::transport::Priority::current();
        let opening = if head_len > 0 && shared.read_cached_span(0, head_len).is_none() {
            let region = shared.register_stream(0, head_len, true, true)?;
            // Unknown sizes arrive with a bounded 206 already in hand.
            // Only a fully verified prefix may join the same zero-start
            // path as an open-ended response. It never redials byte zero.
            let must_stay_bounded = head_res.as_ref().is_some_and(|res|
                res.body().content_length() != Some(head_len)
                    || !AssistFile::verified_response(res).is_some_and(|file|
                        file.total == info.len && file.accepts(res, 0, head_len)));
            let choice = can_grow_opening(&priority, must_stay_bounded,
                !info.unstable && !reprobe && (info.measured || size_hint == Some(info.len)),
                head_len, info.len).then(|| {
                let (selected, receiver) = std::sync::mpsc::channel();
                *shared.opening_choice.lock().expect("opening choice") = Some(OpeningChoice {
                    bounded: region.clone(), selected,
                });
                // Session::load or the first GET normally resolves this
                // immediately. An unattended probe still gets its bounded head.
                let managed = crate::transport::current_cancellation().is_some();
                (receiver, std::time::Duration::from_millis(if managed { 1000 } else { 10 }))
            });
            Some((region, choice))
        } else { None };
        threads.push(server.finish(&shared));
        let si = shared.clone();
        threads.push(std::thread::spawn(move || {
            crate::resources::utility();
            let opening_region = opening.map(|(bounded, choice)| {
                let region = if let Some((receiver, timeout)) = choice {
                    receiver.recv_timeout(timeout).unwrap_or_else(|_| {
                        si.select_opening(false);
                        receiver.recv().unwrap_or(bounded)
                    })
                } else { bounded };
                let head = region.clone();
                si.spawn_worker(move |s| {
                    let growing = !head.metadata;
                    priority.run(|| s.receive_stream_with_slice(head, opened, head_res,
                        0, false, None, growing.then_some(head_len)));
                    if !growing {
                        if let Some(bytes) = s.read_cached_span(0, head_len) {
                            s.save_opening_head(&bytes);
                        }
                    }
                });
                region
            });
            load_index(&si, opening_region, head_len);
            si.startup.mark(1);
            si.startup.finish_index();
            si.signal();
        }));
        let s = shared.clone();
        threads.push(std::thread::spawn(move || control_loop(s, ahead_ceiling, total_blocks)));
        let g = shared.clone();
        threads.push(std::thread::spawn(move || grid_loop(g, info.len)));
        let sp = shared.clone();
        threads.push(std::thread::spawn(move || prefetch_loop(sp)));
        // A1: the app talks to the cache here (hover prefetch, snapped seeks).
        let default_control = if identity == url { "control.sock".to_string() }
            else { head_cache_key(identity, "sock") };
        let ctl = std::env::var("NVP_CTL")
            .ok()
            .filter(|p| !p.is_empty())
            .unwrap_or_else(|| format!("{}/{}", cfg.dir, default_control));
        let ctl = crate::control::resolved(&ctl);
        crate::control::remove_stale_socket(std::path::Path::new(&ctl));
        match std::os::unix::net::UnixListener::bind(&ctl) {
            Ok(l) => {
                if l.set_nonblocking(true).is_err() {
                    let cache = Cache { shared, port, threads };
                    drop(cache);
                    bail!("control socket nonblocking setup failed");
                }
                let id = crate::control::SocketId::of(std::path::Path::new(&ctl));
                *shared.control_path.lock().expect("control path") = Some((ctl.clone(), id));
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(&ctl, std::fs::Permissions::from_mode(0o600));
                println!("cache : control {ctl}");
                let sc = shared.clone();
                threads.push(std::thread::spawn(move || control_listener(sc, l)));
            }
            Err(e) => eprintln!("cache : control socket {ctl} unavailable ({e})"),
        }
        let cache = Cache { shared, port, threads };
        let fatal = *cache.shared.fatal_reason.lock().expect("fatal reason");
        if let Some(reason) = fatal { bail!(reason); }
        Ok(cache)
    }

    /// Refine the rate estimate once the probe knows the duration. The cache
    /// starts before the probe — it *is* the probe's transport when the origin
    /// is only reachable through a proxy — so the estimate is corrected here
    /// rather than passed to the constructor.
    pub fn seed_rate(&self, duration_s: f64) {
        self.shared.set_duration(duration_s);
    }

    /// The URL to hand mpv.
    pub fn url(&self) -> String {
        format!("http://127.0.0.1:{}/stream", self.port)
    }

    pub fn port(&self) -> u16 { self.port }

    pub fn stats_json(&self) -> serde_json::Value { self.shared.stats_json() }

    pub(crate) fn commit_seek(&self, fence: u64, seconds: Option<f64>, offset: Option<u64>) {
        let s = &self.shared;
        let _request = s.request_gate.lock().expect("request gate");
        s.cancel_preheats();
        let target = s.seek_target(seconds, offset);
        let now = crate::origin::now_ms();
        let generation = s.req_gen.load(Ordering::Acquire);
        let previous = s.cursor.load(Ordering::Acquire);
        // The proxy may already have published this seek and parked its
        // origin request. A second fence would withdraw that very request
        // and arm reconnect rejection against the new playhead.
        let paired = s.last_seek.lock().expect("last seek")
            .is_some_and(|get| get.matches(now, generation, previous, target))
            && s.owner_conn.load(Ordering::Acquire) != 0 && s.owns_playhead(generation);
        if !paired {
            // A queued mpv event can already be older than the GET's fence.
            // Leave both the live GET and any newer pending command intact.
            if !crate::origin::policy_for(s.scope).commit_seek(s.scope, fence) { return; }
            *s.committed_seek.lock().expect("committed seek") = Some(CommittedSeek {
                at_ms: now, generation, previous, target,
            });
        }
        // A genuine new command also ends the pairing opportunity, even
        // before its own replacement GET takes the playhead.
        if let Some(get) = s.last_seek.lock().expect("last seek").as_mut() { get.awaiting_commit = None; }
    }

    pub fn player_reserve(&self, ahead: Option<f64>, paused: bool, seeking: bool, progressing: bool,
                          extra_fill: bool) {
        let mut report = self.shared.player_reserve.lock().expect("player reserve");
        let allow = extra_fill && !paused && !seeking;
        self.shared.steady_allowed.store(allow, Ordering::Release);
        if !allow { self.shared.steady_lead.store(0, Ordering::Relaxed); }
        self.shared.preview_progress.store(progressing, Ordering::Relaxed);
        let next = PlayerReserve {
            epoch: self.shared.epoch.load(Ordering::Acquire), observed_ms: crate::origin::now_ms(),
            ahead: ahead.filter(|s| s.is_finite() && *s >= 0.0), paused, seeking,
        };
        let wake = report.is_none_or(|old| old.epoch != next.epoch || old.paused != paused
            || old.seeking != seeking || next.ahead < old.ahead || old.ahead.is_none());
        *report = Some(next);
        drop(report);
        self.shared.check_preheats();
        if wake { self.shared.wake_control(); }
    }

    /// Set before `player_reserve` and clear after it, so a control tick
    /// between the two never sees an unknown reserve without its reason.
    pub fn decoder_need(&self, waiting: bool) {
        let now = crate::origin::now_ms();
        *self.shared.decoder_need.lock().expect("decoder need") = waiting.then(||
            (self.shared.epoch.load(Ordering::Acquire), now));
        if waiting {
            self.shared.cancel_preheats();
            self.shared.wake_control();
            self.shared.log_starved_lanes(now);
        }
    }

    /// If the addon had no exact byte count, the normal opening range
    /// obtains it. Never promote a hint or a changed file to a measurement.
    pub fn measured_packet_length(&self) -> Option<u64> {
        let s = &self.shared;
        (s.inner.measured && s.inner.total > 0 &&
            s.real_total.load(Ordering::Relaxed) == u64::MAX).then_some(s.inner.total)
    }

    /// When no full block can be appended for the current scene, let the
    /// player keep its packet reserve. Later scenes may earn fresh room.
    pub fn ram_only_ahead(&self) -> bool {
        let cursor = self.shared.cursor.load(Ordering::Acquire);
        self.shared.cold.writable_until(self.shared.write_limits(cursor).ahead) < BLOCK
    }

    /// Piggyback on the existing playback heartbeat. This is contiguous
    /// coverage *beyond* the bytes served to the demuxer, not a target or a
    /// filesystem capacity estimate. A partial block cannot prove rewind.
    pub fn packet_reserve(&self) -> (f64, bool) {
        let s = &self.shared;
        let epoch = s.epoch.load(Ordering::Acquire);
        if !s.startup.frame_seen() || s.throttled() || s.duration_us.load(Ordering::Relaxed) == 0 ||
            s.real_total.load(Ordering::Relaxed) != u64::MAX {
            return (0.0, false);
        }
        let cursor = s.cursor.load(Ordering::Relaxed);
        let rewind = s.window_bounds(18.0, 0.0).0;
        let limit = s.ahead_blocks.load(Ordering::Relaxed);
        let (end, mirrored) = {
            let Ok(hot) = s.hot.try_lock() else { return (0.0, false); };
            hot.packet_coverage(&s.cold, rewind, cursor, limit, s.inner.total)
        };
        let ahead = s.media_seconds_between(cursor, end);
        if epoch != s.epoch.load(Ordering::Acquire) || !ahead.is_finite() {
            return (0.0, false);
        }
        (ahead.max(0.0), mirrored)
    }

    pub fn observe_media(&self, time: f64) { self.shared.observe_media(time); }

    pub fn first_frame(&self) { self.shared.startup.frame(); self.shared.signal(); }

    pub fn prime_resume(&self, time: f64) {
        let shared = &self.shared;
        let _gate = shared.request_gate.lock().expect("request gate");
        let request = shared.start_request.fetch_add(1, Ordering::AcqRel) + 1;
        shared.pending_resume.lock().expect("pending resume").take();
        shared.select_opening(time == 0.0);
        if !time.is_finite() || time <= 0.0 {
            // Play from the beginning after a warm at the saved position.
            if !shared.read_started.load(Ordering::Relaxed)
                && shared.resume_byte.swap(0, Ordering::Relaxed) > 0 {
                shared.cursor.store(0, Ordering::Relaxed);
                shared.read_pos.store(0, Ordering::Relaxed);
            }
            return;
        }
        if shared.inner.stop.load(Ordering::Acquire) { return; }
        shared.note_foreground();
        // A bitrate estimate classifies mpv's header reads only. The
        // pending start is allowed to spend a GET solely on an indexed cue.
        let hint = shared.byte_for_time(time).min(shared.real_end().saturating_sub(1));
        shared.resume_byte.store(hint, Ordering::Release);
        shared.cursor.store(hint, Ordering::Release);
        shared.read_pos.store(hint, Ordering::Release);
        *shared.pending_resume.lock().expect("pending resume") = Some(PendingResume {
            request, time, hint, epoch: shared.epoch.load(Ordering::Acquire),
            version: shared.inner.link.version(), requested_at: std::time::Instant::now(), scheduled: false,
        });
        shared.start_indexed_resume();
        shared.signal();
    }

    /// Warm a title before Play. The open already walked the redirect,
    /// pinned the CDN and fetched the head and Cues; this waits (at most 20 s)
    /// for the index so the byte is the cluster mpv will seek to, then opens
    /// one stream there. It parks a few MB ahead and, being parked rather
    /// than reading, keeps its CDN connection open: the click's open reuses
    /// that region instead of a new connection and a new TTFB.
    #[cfg(test)]
    pub fn warm(&self, at: f64) { self.warm_at(at, false); }

    /// Quick-start upgrade: the picked source warms at `at` while another
    /// title plays. `background` runs its stream on the background budget, so it
    /// yields to the playing title's requests and stands down after its seeks.
    pub fn warm_at(&self, at: f64, background: bool) {
        if !at.is_finite() || at < 0.0 { return; }
        let shared = &self.shared;
        let request = {
            let _gate = shared.request_gate.lock().expect("request gate");
            shared.select_opening(false);
            shared.pending_resume.lock().expect("pending resume").take();
            shared.start_request.fetch_add(1, Ordering::AcqRel) + 1
        };
        shared.spawn_worker(move |shared| {
            // A guess made while the index is still loading was 195 MB off on a
            // remux. It spent a connection on bytes nobody reads and the click
            // then needed another one. Wait for the exact cluster instead. An
            // unindexed file finishes its header early and still estimates.
            let started = std::time::Instant::now();
            while !shared.startup.index_done() || !shared.head_walked() {
                if shared.inner.stop.load(Ordering::Acquire)
                    || shared.start_request.load(Ordering::Acquire) != request
                    || shared.read_started.load(Ordering::Relaxed) { return; }
                if at <= 0.0 && started.elapsed() >= WARM_START_WAIT { break; }
                if started.elapsed() >= WARM_INDEX_WAIT {
                    eprintln!("nvp: warm-skip reason=index-pending waited_ms={}", started.elapsed().as_millis());
                    return;
                }
                if !shared.wait(std::time::Duration::from_millis(20)) { return; }
            }
            let total = shared.inner.total;
            let _request = shared.request_gate.lock().expect("request gate");
            if shared.inner.stop.load(Ordering::Acquire) || total == 0
                || shared.start_request.load(Ordering::Acquire) != request
                || shared.startup.frame_seen() || shared.read_started.load(Ordering::Relaxed) { return; }
            let byte = if at > 0.0 {
                let resume = shared.byte_for_time(at).min(total.saturating_sub(1));
                shared.resume_byte.store(resume, Ordering::Relaxed);
                resume
            } else {
                // From the start the head is already local; warm what follows.
                (2 * BLOCK).min(total.saturating_sub(1))
            };
            shared.cursor.store(byte, Ordering::Relaxed);
            shared.read_pos.store(byte, Ordering::Relaxed);
            if !shared.cold.has_byte(byte) && !shared.hot.lock().expect("hot").map.contains_key(&(byte / BLOCK)) {
                let start = if at > 0.0 && !background { shared.adjacent_warm_start(byte) } else { byte };
                eprintln!("nvp: warm at={at:.1} byte={byte} background={background} start={start}");
                let _ = shared.start_stream(start, total, false, true,
                    std::time::Instant::now(), shared.req_gen.load(Ordering::Relaxed));
            }
            shared.signal();
        });
    }

    /// Quick-start switch gate: the index is read and the cluster mpv will start
    /// from at `at` seconds (plus the following block) is already local.
    pub fn ready_at(&self, at: f64) -> bool {
        let shared = &self.shared;
        if !at.is_finite() || at < 0.0 || !shared.startup.index_done() { return false; }
        let byte = shared.byte_for_time(at).min(shared.inner.total.saturating_sub(1));
        shared.blocks_local(byte, 2 * BLOCK as usize)
    }

    /// The file's own duration (Segment Info), 0 when not known yet.
    pub fn duration_s(&self) -> f64 {
        self.shared.duration_us.load(Ordering::Relaxed) as f64 / 1e6
    }

    /// The link this cache was opened with (before any pin or swap).
    pub fn rejected_placeholder(&self) -> bool {
        *self.shared.fatal_reason.lock().expect("fatal reason") == Some(PLACEHOLDER_SOURCE)
    }

    pub fn set_measurement_tag(&self, tag: String) {
        *self.shared.inner.measurement_tag.lock().expect("measurement tag") = tag;
    }

    pub fn origin_url(&self) -> &str { &self.shared.inner.url }

    fn reset_route_failure(&self, previous: &str, url: &str) {
        let s = &self.shared;
        s.cancel_preheats();
        let key = |target: &str| target.parse::<ureq::http::Uri>().ok().map(|uri| crate::origin::key(&uri));
        let (old, new) = (key(previous), key(url));
        let policy = crate::origin::policy_for(s.scope);
        // A redirector can lead straight back to the old CDN. The transport
        // block is disposable, but a provider's Retry-After always survives.
        if let Some(host) = new { policy.clear_block(host); }
        if old != new {
            if let Some(host) = old { policy.clear_block(host); }
            s.cool_until.store(0, Ordering::Relaxed);
            s.throttle_until.store(0, Ordering::Relaxed);
        }
        *s.assist_cooldown.lock().expect("assist cooldown") = None;
        *s.primary_supply.lock().expect("primary supply") = None;
        *s.origin_heal_at.lock().expect("origin heal") = None;
        s.origin_heals.store(0, Ordering::Relaxed);
        s.fail_run.store(0, Ordering::Relaxed);
        s.refetch.lock().expect("refetch").clear();
    }

    pub fn swap_url(&self, url: &str) {
        if self.shared.fatal_reason.lock().expect("fatal reason").is_some() { return; }
        let previous = self.shared.inner.url_now();
        *self.shared.inner.measurement_tag.lock().expect("measurement tag") = head_cache_key(url, "input");
        if !self.shared.inner.routes.replace(url) {
            if self.shared.origin_reason.lock().expect("origin reason").take().is_some() {
                eprintln!("nvp: origin-retry same link");
                self.reset_route_failure(&previous, url);
                self.shared.inner.link.retry();
                self.shared.signal();
            }
            return;
        }
        self.shared.streams.cancel(true);
        self.reset_route_failure(&previous, url);
        *self.shared.assist_partition.lock().expect("assist partition") = None;
        self.shared.playback_cap.store(u64::MAX, Ordering::Relaxed);
        self.shared.steady_lead.store(0, Ordering::Relaxed);
        self.shared.assist_epoch.store(u64::MAX, Ordering::Relaxed);
        self.shared.assist_ttfb_ms.store(1_000, Ordering::Relaxed);
        *self.shared.last_supply_assist.lock().expect("last supply assist") = None;
        self.shared.assist_readers.lock().expect("assist readers").clear();
        *self.shared.origin_reason.lock().expect("origin reason") = None;
        self.shared.inner.link.swapped();
        self.shared.signal();
    }

    /// Proactive renewal of the same file: the old link still works, so keep
    /// every response body that is already streaming. Only new requests use
    /// the fresh link (the route revision changes; a stream still waiting
    /// for headers retries through the pump). A link that already failed
    /// takes the full swap, which also wakes reads parked on the failure.
    /// Returns false when the cache refuses links for good (fatal source).
    pub fn renew_url(&self, url: &str) -> bool {
        if self.shared.fatal_reason.lock().expect("fatal reason").is_some() { return false; }
        if self.shared.origin_reason.lock().expect("origin reason").is_some() {
            self.swap_url(url);
            return true;
        }
        *self.shared.inner.measurement_tag.lock().expect("measurement tag") = head_cache_key(url, "input");
        let previous = self.shared.inner.url_now();
        if self.shared.inner.routes.replace(url) {
            self.reset_route_failure(&previous, url);
            eprintln!("nvp: origin-renew");
        }
        self.shared.inner.link.renewed();
        self.shared.signal();
        true
    }

    pub fn subscribe_link(&self, key: String,
        sender: std::sync::mpsc::SyncSender<crate::daemon::Message>) {
        self.shared.inner.link.subscribe(key, sender);
        let fatal = *self.shared.fatal_reason.lock().expect("fatal reason");
        if let Some(reason) = fatal {
            self.shared.inner.link.origin_down(reason);
        }
    }

    pub fn prefetch(&self, at: f64, bytes: u64) {
        self.shared.request_prefetch_range(self.shared.byte_for_time(at), bytes);
    }

    pub(crate) fn preheat_range(&self, at_s: f64, duration_s: f64) -> Result<(), &'static str> {
        self.shared.queue_preheat(at_s, duration_s)
    }

    pub fn grid(&self, times: &[f64]) {
        let mut pending = self.shared.grid_requests.lock().expect("grid requests");
        pending.clear();
        for &time in times.iter().take(256) {
            if time.is_finite() && time >= 0.0 {
                pending.push_back(time);
            }
        }
        drop(pending);
        self.shared.signal();
    }

    /// One log line: what the tiers did, what the session cost the disk, and
    /// what rates the control loop settled on.
    pub fn stats(&self) -> String {
        let s = &self.shared;
        let hot = s.hot.lock().expect("hot").len();
        let cold = &s.cold;
        format!(
            "hot {} blocks, cold {} blocks, {} MB written to disk, {} cold hits, \
             rate {:.1} Mbps, origin {:.1} MB/s, ahead {} MB, conn peak {}, \
             spec hover {} MB grid {} MB ({:.2}%), disk {:.1} MB/h, ahead {} s, rss {} MB",
            hot,
            cold.blocks(),
            cold.written_mb().round() as u64,
            cold.hits(),
            s.bitrate.load(Ordering::Relaxed) as f64 / 1e6,
            s.fetch_rate.load(Ordering::Relaxed) as f64 / 1e6,
            s.ahead_blocks.load(Ordering::Relaxed) * BLOCK / (1024 * 1024),
            crate::transport::budget().peak(),
            s.spec_hover.load(Ordering::Relaxed) >> 20,
            s.spec_grid.load(Ordering::Relaxed) >> 20,
            100.0 * (s.spec_hover.load(Ordering::Relaxed)
                + s.spec_grid.load(Ordering::Relaxed)) as f64
                / (s.fetched.load(Ordering::Relaxed).max(1)) as f64,
            cold.written_mb() / (s.started.elapsed().as_secs_f64() / 3600.0).max(1.0 / 3600.0),
            (s.ahead_blocks.load(Ordering::Relaxed) * BLOCK) as f64
                / (s.bitrate.load(Ordering::Relaxed).max(1) as f64 / 8.0),
            rss_mb().unwrap_or(0),
        )
    }
}

/// Y gate: total nvp RSS <= 270 MB. Read from procfs; None where the platform
/// does not expose it (the compare harness samples the process instead).
fn rss_mb() -> Option<u64> {
    #[cfg(target_os = "linux")]
    {
        let status = std::fs::read_to_string("/proc/self/status").ok()?;
        let line = status.lines().find(|l| l.starts_with("VmRSS:"))?;
        let kb: u64 = line.split_whitespace().nth(1)?.parse().ok()?;
        return Some(kb / 1024);
    }
    #[allow(unreachable_code)]
    None
}

/// `bytes=START-[END]`, or `bytes=-SUFFIX` for the last N bytes — mp4 index
/// reads do use the suffix form. Resolved to an inclusive range.
fn parse_range(v: &str, total: u64) -> Option<(u64, u64)> {
    if total == 0 { return None; }
    let s = v.strip_prefix("bytes=")?;
    let (a, b) = s.split_once('-')?;
    let (a, b) = (a.trim(), b.trim());
    if a.is_empty() {
        let n: u64 = b.parse().ok()?;
        if n == 0 { return None; }
        let n = n.min(total);
        return Some((total.saturating_sub(n), total.saturating_sub(1)));
    }
    let start: u64 = a.parse().ok()?;
    let end = if b.is_empty() {
        total.saturating_sub(1)
    } else {
        b.parse::<u64>().ok()?.min(total.saturating_sub(1))
    };
    if start > end {
        return None;
    }
    Some((start, end))
}

/// Releases playhead ownership when the owning client connection goes away, so
/// a player that reconnects (mpv does after a socket error) takes it again on
/// its next GET instead of being treated as a parallel reader forever.
struct ConnOwner<'a> {
    shared: &'a Shared,
    conn: u64,
}

impl Drop for ConnOwner<'_> {
    fn drop(&mut self) {
        let _ = self.shared.owner_conn.compare_exchange(
            self.conn, 0, Ordering::Relaxed, Ordering::Relaxed);
    }
}

impl Shared {
    /// A pack hint can be much larger than the selected movie. Let the
    /// opening GET publish its Content-Range before the demuxer caches EOF.
    /// Never wait for a missing pump, a cached prefix, or the body to finish.
    fn wait_for_opening_size(&self, client: &std::net::TcpStream) -> bool {
        use std::time::{Duration, Instant};
        if self.size_confirmed.load(Ordering::Acquire) || self.startup.frame_seen() { return true; }
        let opening = self.streams.regions.lock().expect("origin streams").iter()
            .find(|r| r.start == 0 && active_lane(r)).cloned();
        let deadline = Instant::now() + HEADER_TIMEOUT;
        while !self.size_confirmed.load(Ordering::Acquire)
            && opening.as_ref().is_some_and(|r| r.position.load(Ordering::Acquire) == 0 && active_lane(r)) {
            if self.inner.stop.load(Ordering::Acquire) || client_gone(client) { return false; }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() || self.origin_reason.lock().expect("origin reason").is_some() { break; }
            if !self.wait(left.min(Duration::from_millis(100))) { return false; }
        }
        !self.inner.stop.load(Ordering::Acquire) && self.fatal_reason.lock().expect("fatal reason").is_none()
    }

    /// Minimal HTTP/1.1 range server. It answers exactly one URL, so the request
    /// is parsed for the method and the Range header and nothing else — but
    /// anything unrecognised still gets a valid response rather than a hang,
    /// because a confused mpv is worse than a simple one. Connections are kept
    /// alive: mpv re-reads the index and then the media cluster after a seek,
    /// and those are separate requests on the same socket.
    pub fn serve(&self, conn: std::net::TcpStream) -> Result<()> {
        use std::io::{BufRead, BufReader, Write};
        // One id per accepted connection: a GET replaces the reads of the
        // connection that owns the playhead, and nothing else (C2.1).
        let conn_id = self.next_conn.fetch_add(1, Ordering::Relaxed) + 1;
        let _owner = ConnOwner { shared: self, conn: conn_id };
        let mut rd = BufReader::new(conn.try_clone()?);
        let client = conn.try_clone()?;
        let mut w = conn;
        // One buffer for the lifetime of the client, including cache-only
        // probes and cold seeks across keep-alive requests.
        let mut buf = vec![0u8; CLIENT_READ_BYTES];
        loop {
            let mut line = String::new();
            if rd.read_line(&mut line)? == 0 {
                return Ok(());
            }
            let mut it = line.split_whitespace();
            let method = it.next().unwrap_or("").to_string();
            if method.is_empty() {
                return Ok(());
            }
            let path = it.next().unwrap_or("");
            let mut range_header = None;
            let mut close = false;
            let mut cache_only = false;
            loop {
                let mut h = String::new();
                if rd.read_line(&mut h)? == 0 {
                    return Ok(());
                }
                let t = h.trim_end();
                if t.is_empty() {
                    break;
                }
                let low = t.to_ascii_lowercase();
                if low.starts_with("range:") {
                    range_header = Some(low);
                } else if low.starts_with("connection:") && low.contains("close") {
                    close = true;
                } else if let Some(v) = low.strip_prefix("x-nvp-cache-only:") {
                    cache_only = v.trim() == "1";
                }
            }
            if method == "GET" && path.starts_with("/scene-preview/") {
                return self.serve_scene_preview(path, &client, &mut w);
            }
            let head = method == "HEAD";
            let range = range_header.as_deref().and_then(|h| h.strip_prefix("range:")).map(str::trim);
            let suffix_range = range.and_then(|v| v.strip_prefix("bytes="))
                .is_some_and(|interval| interval.trim_start().starts_with('-'));
            let bounds = |total: u64| match range {
                _ if head => Some((0, total.saturating_sub(1))),
                Some(value) => parse_range(value, total),
                None => total.checked_sub(1).map(|end| (0, end)),
            };
            // A suffix needs the measured end even to choose its first byte.
            // Release the already reserved head before waiting. A HEAD or
            // cache-only reader must never start a fetch or take ownership.
            if !cache_only && !self.size_confirmed.load(Ordering::Acquire)
                && (head || method == "GET" && suffix_range && bounds(self.real_end()).is_some()) {
                if !head { self.select_opening(false); }
                if !self.wait_for_opening_size(&client) { return Ok(()); }
            }
            let total = self.real_end();
            let Some((start, end)) = bounds(total) else {
                return self.unsatisfied_range(&mut w, range, total);
            };
            // A side reader (local skip detection) sees resident bytes only. It
            // never takes a generation, moves the playhead, starts a stream or
            // read-ahead, or opens an origin request. A miss is a 416, and a
            // partial hit is an honest short 206 the reader re-requests past.
            if cache_only && !head {
                let stop = self.resident_end(start, end.saturating_add(1).min(start.saturating_add(CACHE_ONLY_MAX)));
                if stop == start {
                    write!(w, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{total}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")?;
                    return Ok(());
                }
                let last = stop - 1;
                let hdr = format!(
                    "HTTP/1.1 206 Partial Content\r\nContent-Type: {}\r\nContent-Length: {}\r\n\
                     Accept-Ranges: bytes\r\nContent-Range: bytes {start}-{last}/{total}\r\n{}",
                    self.inner.ctype, stop - start,
                    if close { "Connection: close\r\n\r\n" } else { "Connection: keep-alive\r\n\r\n" });
                if w.write_all(hdr.as_bytes()).is_err() { return Ok(()); }
                let mut at = start;
                while at < stop {
                    let want = buf.len().min((stop - at) as usize);
                    // A concurrent eviction can shorten the run. Close the
                    // response on a miss without ever invoking the origin.
                    let Some(n) = self.read_resident(at, &mut buf[..want]) else { return Ok(()); };
                    if w.write_all(&buf[..n]).is_err() { return Ok(()); }
                    at += n as u64;
                }
                if close { return Ok(()); }
                continue;
            }
            // The seek decision belongs to the request headers, exactly once.
            // Only this generation may advance the cursor while serving;
            // metadata and older connections leave the playhead untouched.
            let (gen, action, parent_gen, request_epoch) = if method == "GET" {
                let _request = self.request_gate.lock().expect("request gate");
                if self.inner.stop.load(Ordering::Acquire) { return Ok(()); }
                // C2.1: `begin_request` decides whether this GET takes a
                // generation (a seek, or a replacement on the playhead's own
                // connection) or arrives as a parallel read at `PARALLEL_GEN`.
                let bounded = (suffix_range || end.saturating_add(1) < total)
                    .then(|| end.saturating_add(1).saturating_sub(start));
                if self.reject_reconnect(start, bounded, crate::origin::now_ms()) {
                    drop(_request);
                    // A 4xx ends playback. An immediate EOF can make FFmpeg
                    // retry the old offset before mpv interrupts that read.
                    // Stay silent on this socket only. A peer close or cache
                    // shutdown wakes the blocking peek without polling.
                    let since = std::time::Instant::now();
                    let end = match client.set_read_timeout(Some(OBSOLETE_RECONNECT_GRACE))
                        .and_then(|_| client.peek(&mut [0u8; 1])) {
                        Ok(0) => "peer-close",
                        Ok(_) => "peer-input",
                        Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock
                            | std::io::ErrorKind::TimedOut) => "timeout",
                        Err(_) => "socket-error",
                    };
                    eprintln!("nvp: client-obsolete-closed start={start} end={end} wait_ms={}",
                        since.elapsed().as_millis());
                    return Ok(());
                }
                self.select_opening(start == 0 && !suffix_range && end.saturating_add(1) == total);
                self.read_started.store(true, Ordering::Relaxed);
                let (gen, action) = self.begin_ranged(start, conn_id, bounded);
                self.signal();
                (gen, action, self.req_gen.load(Ordering::Relaxed), self.epoch.load(Ordering::Acquire))
            } else {
                (self.req_gen.load(Ordering::Relaxed), SeekAction::Tail, 0, 0)
            };
            let tail = action == SeekAction::Tail;
            let req_started = std::time::Instant::now();
            if !head && !tail && start > 0 && self.resume_byte.load(Ordering::Relaxed) > 0 {
                self.startup.mark(6);
            }
            {
                let _request = self.request_gate.lock().expect("request gate");
                let dispatch = !head && (tail || self.owns_playhead(gen))
                    && self.origin_reason.lock().expect("origin reason").is_none();
                if let Some(missing) = dispatch.then(|| self.eager_start(start,
                    end.saturating_add(1), tail, gen)).flatten() {
                    let limit = if tail { end.saturating_add(1) } else { self.inner.total };
                    // An EOF-spanning read on a verified media node continues as
                    // one foreground HTTP response. Splitting it imposed a
                    // second RTT and used two request admissions per seek.
                    let continuing_media = action == SeekAction::Seek && end >= total.saturating_sub(1)
                        && self.inner.url_now().parse::<ureq::http::Uri>().ok()
                            .is_some_and(|uri| self.assist_host(&uri));
                    let seek_slice = !continuing_media && seek_slice_for_request(action, self.startup.frame_seen(),
                        end >= total.saturating_sub(1), end.saturating_sub(start) + 1,
                        self.bitrate.load(Ordering::Relaxed));
                    let _ = self.start_stream_with_slice(missing, limit, tail, false, req_started,
                        gen, seek_slice && missing == start);
                }
            }
            // Dispatch first, including selection of the bounded resume head.
            // Never hold the request gate across an origin admission wait.
            if method == "GET" && start == 0 && !suffix_range
                && !self.wait_for_opening_size(&client) { return Ok(()); }
            let response_total = self.real_end();
            let span = if response_total == total { Some((start, end)) } else { bounds(response_total) };
            let Some((start, end)) = span else {
                return self.unsatisfied_range(&mut w, range, response_total);
            };
            let total = response_total;
            let status = if range.is_some() && !head {
                "206 Partial Content"
            } else {
                "200 OK"
            };
            let body_len = if head || range.is_none() { total } else { end - start + 1 };
            eprintln!("nvp: client-req gen={gen} {method} {start}-{end} len={body_len} action={action:?} pos_s={:.1}",
                start as f64 * 8.0 / self.bitrate.load(Ordering::Relaxed).max(1) as f64);
            let open_ended = range.is_none() || end >= total.saturating_sub(1);
            let mut superseded = false;
            let mut passive_buf: Vec<u8> = Vec::new();
            let mut hdr = format!(
                "HTTP/1.1 {status}\r\nContent-Type: {}\r\nContent-Length: {body_len}\r\n\
                 Accept-Ranges: bytes\r\n",
                self.inner.ctype
            );
            if status.starts_with("206") {
                hdr += &format!("Content-Range: bytes {start}-{end}/{total}\r\n");
            }
            hdr += if close { "Connection: close\r\n\r\n" } else { "Connection: keep-alive\r\n\r\n" };
            if w.write_all(hdr.as_bytes()).is_err() {
                return Ok(());
            }
            if !head {
                let mut off = start;
                let mut left = body_len;
                // After a seek, do not wait for a worker to assemble a block:
                // stream one range from the exact offset straight to mpv and
                // tee it into the cache. Subsequent chunks use the block loop.
                // A near request that is not local gets the same treatment:
                // otherwise it waits for whichever single worker chunk happens
                // to cover it, which is 2 MiB on one 4 MB/s socket.
                // Z1: cut-through on every miss, not only backwards scrubs.
                // A cold first read must pay the origin TTFB once, never a
                // block assembly or the Cues probe.
                let near_stream = action == SeekAction::Near
                    && off < total
                    && !self.blocks_local(off, (left as usize).min(2 * BLOCK as usize));
                // A1/A2: a snapped seek that a hover already prefetched is
                // answered from the partial span before any origin request.
                if !tail {
                    if let Some(data) = self.take_hover(off) {
                        let n = (data.len() as u64).min(left);
                        if n > 0 && w.write_all(&data[..n as usize]).is_err() {
                            return Ok(());
                        }
                        self.served.fetch_add(n, Ordering::Relaxed);
                        crate::metrics::served(n);
                        off += n;
                        left -= n;
                    }
                }
                // An EOF-spanning media reader can outlive the socket that
                // owned playback when its request arrived. Service it in the
                // chunk loop so it can observe that close between writes.
                // Short workers and bounded ranges ending before EOF never inherit ownership.
                let can_inherit = gen == PARALLEL_GEN && !tail && open_ended
                    && body_len > PARALLEL_RANGE_MAX;
                let attempt = if can_inherit {
                    StreamAttempt { streamed: Streamed::NotUrgent, gen }
                } else { self.read_at_stream(
                    off,
                    left as usize,
                    gen,
                    tail,
                    near_stream,
                    &client,
                    &mut w,
                    &mut buf,
                ) };
                let mut gen = attempt.gen;
                let stream_ms = req_started.elapsed().as_millis();
                match attempt.streamed {
                    Streamed::Bytes(n) => {
                        off += n as u64;
                        left -= n as u64;
                        self.startup.mark(2);
                        if off >= self.resume_byte.load(Ordering::Relaxed) && self.resume_byte.load(Ordering::Relaxed) > 0 {
                            self.startup.mark(3);
                        }
                    }
                    Streamed::NotUrgent => {}
                    Streamed::ClientGone => {
                        eprintln!("nvp: client-done gen={gen} start={start} served={} ms={} end=client-gone",
                            off - start, req_started.elapsed().as_millis());
                        return Ok(());
                    }
                    Streamed::Superseded => {
                        let served = off - start;
                        if superseded_action(open_ended, served, left) == SupersededAction::Stop {
                            eprintln!("nvp: client-done gen={gen} start={start} served={served} ms={} end=superseded-unbounded served={served}",
                                req_started.elapsed().as_millis());
                            return Ok(());
                        }
                        eprintln!("nvp: superseded-passive gen={gen} start={start} served={} len={}",
                            served, body_len);
                        superseded = true;
                    }
                    Streamed::Failed(e) => {
                        eprintln!("nvp: cache stream at {off}: {e}");
                        return Err(e);
                    }
                }
                // A seek can land in the middle of a cached island; the client
                // then reads it fast and stalls at the edge. Open the
                // continuation at the run's end while there is still time.
                self.continue_from_cache(off, left, gen);
                let mut maintained = std::time::Instant::now();
                while left > 0 {
                    if can_inherit && gen == PARALLEL_GEN && off - start >= 65536 {
                        gen = self.inherit_reader(conn_id, parent_gen, request_epoch, off, left);
                    }
                    if superseded && self.epoch.load(Ordering::Acquire) != request_epoch {
                        return Ok(());
                    }
                    // The origin's file ended before the hinted size: close
                    // the response here so mpv sees EOF instead of waiting.
                    if off >= self.real_end() {
                        eprintln!("nvp: client-done gen={gen} start={start} served={} end=real-eof", off - start);
                        return Ok(());
                    }
                    // Once a newer generation owns the playhead, a bounded
                    // range keeps serving from the tiers or 2 MiB Policy-gated
                    // origin pieces. It never moves the playhead or opens a
                    // stream. Open-ended responses stop at this boundary.
                    if !superseded && (!tail || open_ended) && (self.superseded(gen)
                        || gen == PARALLEL_GEN && self.epoch.load(Ordering::Relaxed) != request_epoch) {
                        let served = off - start;
                        if superseded_action(open_ended, served, left) == SupersededAction::Stop {
                            eprintln!("nvp: client-done gen={gen} start={start} served={served} ms={} end=superseded-unbounded served={served}",
                                req_started.elapsed().as_millis());
                            return Ok(());
                        }
                        superseded = true;
                        if self.epoch.load(Ordering::Acquire) != request_epoch { return Ok(()); }
                    }
                    let want = left.min(buf.len() as u64) as usize;
                    let waited = std::time::Instant::now();
                    // Coalesce only actual origin misses on a superseded
                    // range. Local scrub-back reads use the client buffer.
                    let output = if superseded && self.resident_end(off, off + 1) == off {
                        let fetch = passive_request_len(left);
                        passive_buf.resize(fetch, 0);
                        passive_buf.as_mut_slice()
                    } else { &mut buf[..want] };
                    let read = if superseded {
                        self.read_passive(off, output, Some(&client), gen)
                    } else {
                        self.read_at(off, output, gen, tail, open_ended, Some(&client))
                    };
                    let wait_ms = waited.elapsed().as_millis();
                    if wait_ms >= 20 {
                        eprintln!("nvp: client-wait gen={gen} off={off} ms={wait_ms}");
                    }
                    let n = match read {
                        Ok(0) => break,
                        Ok(n) => n,
                        Err(e) => {
                            eprintln!("nvp: cache read at {off}: {e}");
                            return Err(e);
                        }
                    };
                    if w.write_all(&output[..n]).is_err() { return Ok(()); }
                    off += n as u64;
                    left -= n as u64;
                    if maintained.elapsed() >= std::time::Duration::from_millis(250) {
                        maintained = std::time::Instant::now();
                        if !superseded && !tail { self.continue_from_cache(off, left, gen); }
                    }
                }
                let _ = w.flush();
                eprintln!("nvp: client-done gen={gen} start={start} served={} left={left} ms={} stream_ms={stream_ms}",
                    off - start, req_started.elapsed().as_millis());
                if left > 0 { return Err(anyhow::anyhow!("incomplete cached response at {off}")); }
                if !tail && self.owns_playhead(gen) {
                    self.read_pos.fetch_max(off, Ordering::Relaxed);
                }
            }
            if close {
                return Ok(());
            }
        }
    }
}

/// Absolute session cap. Respect all three bounds even when a minute
/// of compressed video would exceed the storage available to us.
fn disk_write_limit(len: u64, free_mb: Option<u64>) -> u64 {
    let Some(free) = free_mb else { return 0; };
    let unit = 1_u64 << 20;
    let fraction = free.saturating_mul(unit) / 20;
    let above_floor = free.saturating_sub(MIN_FREE_MB).saturating_mul(unit) / 2;
    len.min(4_u64 << 30).min(fraction).min(above_floor)
}

/// D2: a file may be cached whole only when it is small in absolute terms and
/// also small next to the space the disk actually has (5%). The measured-rate
/// and clean-playback conditions are checked later, at activation.

fn whole_allowed(len: u64, free_mb: u64) -> bool {
    len <= 2 * 1024 * 1024 * 1024 && len <= free_mb.saturating_mul(1024 * 1024) / 20
}

fn complete_block(block: u64, length: usize, total: u64) -> bool {
    block.checked_mul(BLOCK).is_some_and(|start| start < total
        && length as u64 == BLOCK.min(total - start))
}

#[cfg(test)]
#[path = "renewal_handover_tests.rs"]
mod renewal_handover_tests;

#[cfg(test)]
mod playback_regressions {
    use super::*;
    use crate::streaming::Region;
    use crate::transport::{Cancellation, Priority};

    // No HTTP listener, DNS resolution, timers, or origin work. Supply
    // only the disconnected shutdown handle required by Shared.
    fn offline(check: impl FnOnce(&Cache)) {
        offline_sized("offline://media/title.mkv", 128 * BLOCK, 32, check);
    }

    pub(super) fn offline_sized(url: &str, total: u64, budget: u64, check: impl FnOnce(&Cache)) {
        offline_owned(url, total, budget, |cache| {
            check(&cache);
            assert!(cache.shared.stream_threads.lock().unwrap().is_empty(), "unexpected origin pump");
        });
    }

    pub(super) fn offline_owned(url: &str, total: u64, budget: u64, check: impl FnOnce(Cache)) {
        let id = NEXT_SCOPE.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("nvp-offline-{}-{id}", std::process::id()));
        std::fs::create_dir(&dir).unwrap();
        let (stop, _peer) = std::os::unix::net::UnixStream::pair().unwrap();
        let server = OpeningServer {
            port: 0, thread: None,
            state: Arc::new(OpeningServerState {
                result: Mutex::new(None), ready: std::sync::Condvar::new(),
                clients: Arc::new(Mutex::new(Vec::new())), stop: Arc::new(stop),
            }),
        };
        let cfg = Config { dir: dir.to_string_lossy().into_owned(), hot_mb: budget, ahead_mb: budget, chunk_mb: 2 };
        let cache = Cache::start_opening(url, cfg, Some(128.0), Some(total), url,
            server, Default::default()).unwrap();
        let s = &cache.shared;
        s.learn_total(total);
        {
            let mut route = s.inner.routes.state.lock().unwrap();
            route.direct = true;
            route.verified = Some(AssistFile { identity: assist_identity(url, false), total, etag: None });
        }
        check(cache);
        std::fs::remove_dir_all(dir).unwrap();
    }

    impl Cache {
        pub(crate) fn with_preheat_fixture(url: &str, check: impl FnOnce(Cache)) {
            offline_owned(url, 128 * BLOCK, 64, |cache| {
                let s = &cache.shared;
                let scope = s.scope;
                crate::origin::install_test_policy(scope, crate::origin::real_test_policy());
                s.assist_loopback.store(true, Ordering::Release);
                s.read_started.store(true, Ordering::Release);
                s.req_gen.store(1, Ordering::Release);
                s.startup.frame();
                *s.index.lock().unwrap() = Some(Arc::new(SeekIndex {
                    times: (0..64).map(|cue| (cue * 2) as f64).collect(),
                    bytes: (0..64).map(|cue| cue * 2 * BLOCK + 17).collect(),
                    total: s.real_end(), duration_s: Some(128.0),
                }));
                check(cache);
                crate::origin::remove_test_policy(scope);
            });
        }
    }

    pub(super) fn reserve_head(s: &Shared) -> std::sync::mpsc::Receiver<Arc<Region>> {
        let bounded = s.register_stream(0, 2 * BLOCK, true, true).unwrap();
        let (selected, receiver) = std::sync::mpsc::channel();
        *s.opening_choice.lock().unwrap() = Some(OpeningChoice { bounded, selected });
        receiver
    }

    #[test]
    fn a_cached_seek_and_a_pre_get_commit_withdraw_only_the_playhead_waiter() {
        use std::time::{Duration, Instant};
        for before_get in [true, false] {
            offline(|cache| {
                let s = &cache.shared;
                let policy = crate::origin::real_test_policy();
                crate::origin::install_test_policy(s.scope, policy.clone());
                crate::origin::install_test_policy(s.parallel_scope, policy.clone());
                let captured = crate::origin::playback_scope(|| { let _ = cache.stats_json(); });
                assert_eq!(captured, Some(s.scope));
                let initial = if before_get { 0 } else { s.begin_request(0, 1).0 };
                let (scope, generation) = s.stream_admission(initial, false, 2);
                assert_eq!((scope, generation), (s.scope, 1));
                assert_eq!(s.stream_admission(3, true, 2), (scope, 0));
                assert_eq!(s.stream_admission(3, false, 0), (scope, 0));
                assert_eq!(s.stream_admission(PARALLEL_GEN, false, 2), (s.parallel_scope, 1));
                // Fill the four-start window on an isolated, frozen clock.
                // No socket or advancing timer can release the fifth GET.
                for _ in 0..4 {
                    policy.acquire_with_pacing(scope, 7, 9, false, false, false,
                        generation, true, || false).unwrap();
                }
                let p = policy.clone();
                let (tx, rx) = std::sync::mpsc::channel();
                let waiter = std::thread::spawn(move || {
                    let result = p.acquire_with_pacing(scope, 7, 9, false, false, false,
                        generation, true, || false);
                    tx.send(result.is_err()).unwrap();
                });
                let deadline = Instant::now() + Duration::from_secs(2);
                while policy.wait_remaining(scope, None).0.is_none() {
                    assert!(Instant::now() < deadline, "media waiter never reached its budget");
                    std::thread::yield_now();
                }
                if before_get {
                    let playback = captured.unwrap();
                    crate::origin::policy_for(playback).commit_seek(playback, crate::origin::new_seek_fence());
                    assert_eq!(s.req_gen.load(Ordering::Acquire), 0);
                } else {
                    let target = 64 * BLOCK;
                    s.retain_metadata_span(target, vec![7; SEEK_BODY as usize]);
                    assert!(s.blocks_local(target, SEEK_BODY as usize));
                    assert_eq!(s.begin_request(target, 1), (2, SeekAction::Seek));
                    assert!(policy.is_superseded(scope, generation));
                    assert!(!policy.is_superseded(scope, 2));
                }
                assert!(rx.recv_timeout(Duration::from_secs(2)).expect("seek left a sleeping waiter"));
                waiter.join().unwrap();
                assert_eq!(policy.wait_remaining(scope, None), (None, None));
                assert!(!policy.is_superseded(s.parallel_scope, 1));
                assert_eq!(policy.held_connections(), 0);
                crate::origin::remove_test_policy(s.parallel_scope);
                crate::origin::remove_test_policy(scope);
            });
        }
    }

    #[test]
    fn opening_demuxer_jumps_retire_reads_without_delaying_another_title() {
        offline_sized("offline://media/opening.mkv", 107_000_000_000, 32, |cache| {
            let s = &cache.shared;
            let policy = crate::origin::real_test_policy();
            crate::origin::install_test_policy(s.scope, policy.clone());
            let other = NEXT_SCOPE.fetch_add(1, Ordering::Relaxed);
            let warm = || policy.pace(other, 7, 9, crate::origin::Start::TryDial { request: true },
                true, true, 0, false, || false).unwrap();
            let (initial, _) = s.begin_request(0, 1);
            let mut jumps = 0;
            for step in 1..=4 {
                let (gen, action) = s.begin_request(step * 15_000_000, 1);
                if action == SeekAction::Seek { jumps += 1; }
                assert!(policy.is_superseded(s.scope, initial));
                assert!(s.owns_playhead(gen));
                assert!(!policy.background_paused());
            }
            assert!(jumps >= 2);
            assert!(warm(), "startup probes paused an unrelated warm");
            cache.first_frame();
            assert_eq!(s.begin_request(500_000_000, 2).1, SeekAction::Seek);
            assert!(policy.background_paused());
            assert!(!warm(), "a genuine playback seek must still pause background admission");
            crate::origin::remove_test_policy(s.scope);
        });
    }

    #[test]
    fn short_tail_moov_keeps_its_duration_and_only_publishes_a_preview_grid() {
        let movie = crate::index::preview_movie_fixture(0, false);
        let mut head = b"\0\0\0\x0cftypisom".to_vec();
        let tail = head.len() as u64 + 4 * BLOCK;
        head.extend_from_slice(&((4 * BLOCK) as u32).to_be_bytes());
        head.extend_from_slice(b"mdat");
        let total = tail + movie.len() as u64;
        offline_sized("offline://media/short.mp4", total, 32, |cache| {
            let s = &cache.shared;
            s.duration_us.store(0, Ordering::Release);
            s.retain_metadata_span(0, head.clone());
            head_cache_save(&s.inner.dir, &s.inner.identity, &format!("cues-{tail}-{}", movie.len()), &movie);
            load_index(s, None, head.len() as u64);
            let preview = s.preview_index.get().expect("five cues can still serve hover");
            assert_eq!(preview.times, [0.0, 2.0, 3.5, 4.0, 5.0]);
            assert_eq!(preview.duration_s, Some(6.0));
            assert_eq!(cache.duration_s(), 6.0);
            assert!(s.index.lock().unwrap().is_none());
            assert_eq!(s.socket_budget.peak(), 0);
        });
    }

    #[test]
    fn a_fast_reader_builds_a_deep_disk_run_and_releases_played_mirrors() {
        // Small synthetic title keeps disk I/O bounded while exercising
        // all four skip distances with the actual pump and storage limits.
        offline_sized("offline://media/deep.mkv", 32 * BLOCK, 2048, |cache| {
            let s = &cache.shared;
            let bps = 2 * BLOCK;
            s.startup.frame();
            *s.media_position.lock().unwrap() = Some((1.0, 0));
            let region = s.register_stream(0, s.real_end(), false, false).unwrap();
            region.position.store(128 * 1024, Ordering::Release);
            s.ahead_blocks.store(32, Ordering::Relaxed);
            let mut sample = buffer::FillRate::default();
            for (now, seconds) in [(2_000, 20), (10_000, 60), (22_000, 120)] {
                *s.watch_progress.lock().unwrap() = WatchProgress {
                    last: Some((now, now as f64 / 1000.0)), clean_ms: now,
                };
                *s.primary_supply.lock().unwrap() = Some(buffer::Supply {
                    stream: Arc::downgrade(&region), epoch: 0, at: now, rate: BLOCK,
                });
                s.update_playback_cap(&mut sample, now, 0, 1.0, Some(32));
                assert_eq!(s.pump_target(0, Some(32)), bytes_for_seconds(bps, seconds) + SEEK_BODY);
            }
            for block in 0..32 {
                let bytes = Arc::new(vec![block as u8; BLOCK as usize]);
                s.insert_block(block, bytes.clone());
                s.write_span(block * BLOCK, &bytes);
            }
            assert_eq!(s.cold.index.lock().unwrap().runs.len(), 1);
            assert_eq!(s.cold.written.load(Ordering::Acquire), 32 * BLOCK);
            assert_eq!(s.buffered_ahead_secs(), 128.0);
            assert!(s.hot.lock().unwrap().len() <= 4);
            for seconds in [10, 30, 60, 120] {
                let at = bytes_for_seconds(bps, seconds);
                assert_eq!(s.eager_start(at, s.real_end(), false, 1), None);
                let mut bytes = [0; 64];
                assert_eq!(s.cold.read_span(at, &mut bytes), Some(bytes.len()));
                assert_eq!(bytes, [((at / BLOCK) as u8); 64]);
            }
            s.cursor.store(12 * BLOCK, Ordering::Release);
            let mut hot = s.hot.lock().unwrap();
            hot.release_mirrors(&s.cold, 12 * BLOCK, bps);
            assert_eq!(hot.len(), 0, "played bytes remain on cold disk");
            assert_eq!(s.cold.get(1, BLOCK).unwrap()[0], 1);
        });
    }

    #[test]
    fn cold_runs_merge_across_out_of_order_helpers_but_stop_at_partial_blocks() {
        let mut index = ColdIndex::default();
        for b in [5, 6, 8, 9] { index.insert(b, (0, BLOCK, 0)); }
        index.insert(7, (0, BLOCK - 1, 1));
        assert_eq!(index.run_end(4), 4);
        assert_eq!(index.run_end(5), 7);
        assert_eq!(index.run_end(7), 7);
        assert_eq!(index.run_end(8), 10);
        index.insert(7, (0, BLOCK, 0));
        assert_eq!(index.run_end(5), 10);
        assert_eq!(index.runs.len(), 1);
    }

    pub(super) fn loopback_media_get(start: u64) -> (std::net::TcpStream, std::net::TcpStream) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut client = std::net::TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        client.set_read_timeout(Some(std::time::Duration::from_secs(3))).unwrap();
        let (server, _) = listener.accept().unwrap();
        write!(client, "GET /stream HTTP/1.1\r\nRange: bytes={start}-\r\nConnection: close\r\n\r\n").unwrap();
        (client, server)
    }

    #[test]
    fn a_late_seek_event_belongs_to_one_live_get_at_its_original_offset() {
        offline(|cache| {
            let s = &cache.shared;
            cache.first_frame();
            let queued = crate::origin::new_seek_fence();
            let start = 40 * BLOCK;
            let (gen, action) = s.begin_request(start, 1);
            assert_eq!(action, SeekAction::Seek);
            let get = s.last_seek.lock().unwrap().unwrap();
            let at = get.at_ms;
            let target = s.seek_target(None, Some(start));
            assert!(get.matches(at + 12, gen, start, None));
            assert!(!get.matches(at + 12, gen, start + 1, None));
            assert!(!get.matches(at + UNTARGETED_SEEK_MS, gen, start, None));
            assert!(get.matches(at + 1_500, gen, start + 12 * BLOCK, target));
            assert!(!get.matches(at + SEEK_SETTLE_MS, gen, start, target));
            assert!(!get.matches(at + 12, gen + 1, start, target));
            assert!(get.matches(at + 12, gen, start, s.seek_target(Some(40.), None)));
            assert!(!get.matches(at + 12, gen, start, s.seek_target(Some(47.), None)));

            // A sparse VBR index can put separate scenes inside one
            // reconnect window. Only the requested cue matches this GET.
            *s.index.lock().unwrap() = Some(Arc::new(SeekIndex {
                times: vec![0., 40., 80., 120.], bytes: vec![0, start, start + BLOCK, 120 * BLOCK],
                total: s.real_end(), duration_s: Some(128.),
            }));
            assert!(!get.matches(at + 12, gen, start, s.seek_target(Some(80.), None)));
            assert_eq!(s.begin_request(s.real_end() - 1024, 2), (PARALLEL_GEN, SeekAction::Tail));
            assert_eq!(s.begin_ranged(start + BLOCK, 3, Some(65536)), (PARALLEL_GEN, SeekAction::Near));
            cache.commit_seek(queued, Some(80.), None);
            assert!(s.committed_seek.lock().unwrap().is_none(), "older event armed reconnect rejection");

            let cursor = start + 12 * BLOCK;
            s.cursor.store(cursor, Ordering::Release);
            cache.commit_seek(crate::origin::new_seek_fence(), Some(40.), None);
            assert!(s.committed_seek.lock().unwrap().is_none());
            // Returning to the same byte after pairing is a new command.
            cache.commit_seek(crate::origin::new_seek_fence(), None, Some(start));
            assert!(s.reject_reconnect(cursor, None, crate::origin::now_ms()));
            assert!(s.reject_reconnect(cursor, None, crate::origin::now_ms()));
        });
    }

    #[test]
    fn a_committed_target_rejects_an_old_near_reconnect_before_claiming_any_origin_work() {
        let origin = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        origin.set_nonblocking(true).unwrap();
        let url = format!("http://{}/media", origin.local_addr().unwrap());
        offline_sized(&url, 1024 * BLOCK, 32, |cache| {
            let s = &cache.shared;
            s.startup.frame();
            let previous = 799_923_466;
            let owner = s.next_conn.fetch_add(1, Ordering::Relaxed) + 1;
            let (generation, action) = s.begin_request(previous, owner);
            assert_eq!(action, SeekAction::Seek);
            s.withdrawn_gen.store(generation, Ordering::Release);
            cache.commit_seek(crate::origin::new_seek_fence(), Some(20.0), None);
            let commit = s.committed_seek.lock().unwrap().unwrap();
            assert!(commit.obsolete(commit.at_ms + 1_000, generation, generation, previous));
            assert!(!commit.obsolete(commit.at_ms + 3_000, generation, generation, previous));
            assert!(!commit.obsolete(commit.at_ms + 1_000, generation + 1, generation, previous));
            assert!(!s.reject_reconnect(previous, Some(64 * 1024), commit.at_ms));
            assert!(!s.reject_reconnect(s.real_end() - 1024, None, commit.at_ms));
            // A client that never interrupts must see neither an immediate
            // disconnect nor an HTTP status. The read deadline guards a hang.
            let (mut client, server) = loopback_media_get(previous);
            let proxy = s.clone();
            let started = std::time::Instant::now();
            let worker = std::thread::spawn(move || proxy.serve(server));
            let mut reply = Vec::new();
            client.read_to_end(&mut reply).unwrap();
            assert!(started.elapsed() >= OBSOLETE_RECONNECT_GRACE / 2);
            worker.join().unwrap().unwrap();
            assert!(reply.is_empty(), "obsolete GET returned {} bytes", reply.len());
            assert_eq!(s.req_gen.load(Ordering::Acquire), generation);
            assert_eq!(s.cursor.load(Ordering::Acquire), previous);
            assert_eq!(s.owner_conn.load(Ordering::Acquire), owner);
            assert!(!s.read_started.load(Ordering::Acquire));
            assert!(s.streams.regions.lock().unwrap().is_empty());
            assert_eq!(s.socket_budget.peak(), 0);
            assert_eq!(origin.accept().unwrap_err().kind(), std::io::ErrorKind::WouldBlock);
            let previous = 160 * BLOCK;
            assert!(!s.reject_reconnect(previous, None, commit.at_ms + 1_100));
            let (current, action) = s.begin_request(previous, owner);
            assert_eq!((current, action), (generation + 1, SeekAction::Seek));
            assert!(s.committed_seek.lock().unwrap().is_none());
            assert!(s.last_seek.lock().unwrap().unwrap().awaiting_commit.is_none());
            cache.commit_seek(crate::origin::new_seek_fence(), None, Some(previous + BLOCK));
            assert!(!s.reject_reconnect(previous, None, crate::origin::now_ms()));
            s.withdrawn_gen.store(current, Ordering::Release);
            cache.commit_seek(crate::origin::new_seek_fence(), None, None);
            assert!(s.reject_reconnect(previous, None, crate::origin::now_ms()));
            assert!(!s.reject_reconnect(previous, None, crate::origin::now_ms()));
        });
    }

    #[test]
    fn a_valid_seek_runs_while_the_obsolete_socket_waits_for_the_peer_to_cancel() {
        use std::time::{Duration, Instant};
        offline(|cache| {
            let s = &cache.shared;
            s.startup.frame();
            let previous = 40 * BLOCK;
            let target = s.real_end() - 1024;
            // A known last cluster is a media seek, even inside the footer.
            *s.index.lock().unwrap() = Some(Arc::new(SeekIndex {
                times: vec![0.0, 40.0, 120.0, 127.0], bytes: vec![0, previous, 120 * BLOCK, target],
                total: s.real_end(), duration_s: Some(128.0),
            }));
            s.cache_passive_blocks(target, &[7; 1024]);
            let owner = s.next_conn.fetch_add(1, Ordering::Relaxed) + 1;
            let (generation, _) = s.begin_request(previous, owner);
            cache.commit_seek(crate::origin::new_seek_fence(), Some(127.0), None);
            let (mut stale, server) = loopback_media_get(previous);
            let (mut current, valid) = loopback_media_get(target);
            // Socket options are shared by clones. Wait for the stale GET
            // to enter its grace period without sleeping or guessing timing.
            let probe = server.try_clone().unwrap();
            let proxy = s.clone();
            let worker = std::thread::spawn(move || proxy.serve(server));
            let deadline = Instant::now() + Duration::from_secs(2);
            while probe.read_timeout().unwrap().is_none() {
                assert!(Instant::now() < deadline && !worker.is_finished(), "no silent hold");
                std::thread::yield_now();
            }
            drop(probe);
            assert!(s.request_gate.try_lock().is_ok(), "stale GET blocked the next seek");
            assert_eq!(s.req_gen.load(Ordering::Acquire), generation);
            assert!(s.committed_seek.lock().unwrap().is_some());
            s.serve(valid).unwrap();
            let mut reply = Vec::new();
            current.read_to_end(&mut reply).unwrap();
            assert!(reply.starts_with(b"HTTP/1.1 206 Partial Content\r\n"));
            assert!(reply.ends_with(&[7; 1024]));
            assert_eq!(s.req_gen.load(Ordering::Acquire), generation + 1);
            assert_eq!(s.cursor.load(Ordering::Acquire), s.real_end());
            assert!(s.committed_seek.lock().unwrap().is_none());
            // A half-close models the interrupt while keeping the read side
            // available to detect any stray headers or payload.
            stale.shutdown(std::net::Shutdown::Write).unwrap();
            assert_eq!(stale.read_to_end(&mut Vec::new()).unwrap(), 0);
            worker.join().unwrap().unwrap();
            assert_eq!(s.socket_budget.peak(), 0);
        });
    }

    #[test]
    fn transient_http_status_retries_are_bounded_by_the_same_offset_guard() {
        for status in [500, 502, 503, 504] {
            let mut guard = crate::refetch::Guard::default();
            for (attempt, expected) in [(0, Some(150)), (1, Some(400)), (2, None)] {
                assert!(guard.begin(42, BLOCK));
                assert_eq!(transient_retry_ms(status, attempt), expected);
            }
            assert!(!guard.begin(42, BLOCK / 2));
            guard.complete(42, 43);
            assert!(guard.begin(42, 1));
        }
        for status in [200, 206, 403, 416, 429, 501] {
            assert_eq!(transient_retry_ms(status, 0), None);
        }
        assert!(throttle_status(503, true), "Retry-After takes precedence");
    }

    #[test]
    fn transient_responses_retry_the_identical_range_before_healing() {
        use std::time::{Duration, Instant};
        let total = 128 * BLOCK;
        let start = total - 65_536;
        for statuses in [[500, 502, 206], [503, 504, 500]] {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            listener.set_nonblocking(true).unwrap();
            let url = format!("http://{}/media", listener.local_addr().unwrap());
            let origin = std::thread::spawn(move || {
                let mut times = Vec::new();
                for status in statuses {
                    let deadline = Instant::now() + Duration::from_secs(5);
                    let mut socket = loop {
                        match listener.accept() {
                            Ok((socket, _)) => break socket,
                            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock && Instant::now() < deadline =>
                                std::thread::sleep(Duration::from_millis(1)),
                            Err(e) => panic!("missing HTTP {status} request: {e}"),
                        }
                    };
                    socket.set_nonblocking(false).unwrap();
                    socket.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
                    let mut reader = BufReader::new(&socket);
                    let mut headers = String::new();
                    while !headers.ends_with("\r\n\r\n") {
                        assert!(reader.read_line(&mut headers).unwrap() > 0);
                    }
                    assert!(headers.to_ascii_lowercase().contains(&format!("range: bytes={start}-\r\n")));
                    times.push(Instant::now());
                    if status == 206 {
                        write!(socket, "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {start}-{}/{total}\r\nContent-Length: 65536\r\nConnection: close\r\n\r\n", total - 1).unwrap();
                        socket.write_all(&[7; 65_536]).unwrap();
                    } else {
                        write!(socket, "HTTP/1.1 {status} Transient\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
                    }
                }
                times
            });
            offline_sized(&url, total, 32, |cache| {
                let s = &cache.shared;
                s.req_gen.store(1, Ordering::Release);
                s.cursor.store(start, Ordering::Release);
                let region = s.register_stream(start, total, false, false).unwrap();
                s.receive_stream(region.clone(), Instant::now(), 1);
                let times = origin.join().unwrap();
                assert!(times[1].duration_since(times[0]) >= Duration::from_millis(150));
                assert!(times[2].duration_since(times[1]) >= Duration::from_millis(400));
                assert_eq!(region.position.load(Ordering::Acquire), if statuses[2] == 206 { total } else { start });
                assert_eq!(s.origin_heal_at.lock().unwrap().is_some(), statuses[2] != 206);
                assert_eq!(s.fetch_fail.load(Ordering::Acquire), u64::from(statuses[2] != 206));
                assert_eq!(s.transport_retry_count.load(Ordering::Acquire), 0);
            });
        }
    }

    #[test]
    fn cache_uses_the_host_deadline_without_a_local_429_floor_or_a_second_charge() {
        let policy = crate::origin::real_test_policy();
        for (host, retry, expected) in [(1, Some(2), 2), (2, None, 2), (3, Some(0), 1), (4, Some(7200), 300)] {
            policy.throttle(host, retry);
            policy.throttle(host, retry);
            assert_eq!(policy.wait_remaining(1, Some(host)), (None, Some(expected)));
            policy.clear_block(host);
            assert_eq!(policy.wait_remaining(1, Some(host)), (None, Some(expected)));
        }
    }

    #[test]
    fn cancelled_before_send_is_terminal_but_a_broken_keep_alive_can_retry() {
        use std::io::{Error, ErrorKind};
        for (kind, message) in [(ErrorKind::Interrupted, "cancelled-before-send"),
            (ErrorKind::Interrupted, "interrupted"), (ErrorKind::Other, "cache read superseded"),
            (ErrorKind::Other, "cancelled-before-send"), (ErrorKind::Other, "cancelled_before_send")] {
            assert!(withdrawn_origin(&ureq::Error::Io(Error::new(kind, message))));
        }
        assert!(!withdrawn_origin(&ureq::Error::Io(Error::new(
            ErrorKind::UnexpectedEof, "Peer disconnected"))));
        assert!(!withdrawn_origin(&ureq::Error::ConnectionFailed));
    }

    #[test]
    fn seek_commit_or_cancel_during_admission_never_retries_the_obsolete_offset() {
        use std::time::{Duration, Instant};
        let offset = 99_904_047;
        // Even when two reconnect windows overlap, distinct explicit byte
        // destinations must supersede one another before the next GET.
        for target in [Some(8 * BLOCK), Some(offset - BLOCK), None] {
            offline(|cache| {
                let s = &cache.shared;
                let policy = crate::origin::real_test_policy();
                crate::origin::install_test_policy(s.scope, policy.clone());
                // A numeric address requires no DNS. The frozen policy stops
                // the real stream pump before it can reserve or open a socket.
                let url = "http://127.0.0.1:9/media";
                let host = crate::origin::key(&url.parse().unwrap());
                s.inner.routes.replace(url);
                s.startup.frame();
                let (generation, action) = s.begin_request(offset, 1);
                assert_eq!(action, SeekAction::Seek);
                let region = s.register_stream(offset, s.real_end(), false, false).unwrap();
                policy.throttle(host, Some(120));
                let (tx, rx) = std::sync::mpsc::channel();
                let reader = region.clone();
                let worker = s.clone();
                let pump = std::thread::spawn(move || {
                    worker.receive_stream(reader, Instant::now(), generation);
                    tx.send(()).unwrap();
                });
                let deadline = Instant::now() + Duration::from_secs(2);
                while policy.wait_remaining(s.scope, None).1.is_none() {
                    assert!(Instant::now() < deadline, "pump never reached admission");
                    std::thread::yield_now();
                }
                if let Some(target) = target {
                    let waiting = s.clone();
                    let (tx, rx) = std::sync::mpsc::channel();
                    let client = std::thread::spawn(move || {
                        tx.send(waiting.read_live(offset, &mut [0], false, true, generation, None).is_err()).unwrap();
                    });
                    while region.demand_end.load(Ordering::Acquire) <= offset {
                        assert!(Instant::now() < deadline, "client never joined the pending region");
                        std::thread::yield_now();
                    }
                    cache.commit_seek(crate::origin::new_seek_fence(), None, Some(target));
                    assert!(rx.recv_timeout(Duration::from_secs(2)).expect("client did not wake"));
                    client.join().unwrap();
                } else {
                    region.cancel.cancel();
                    policy.wake();
                }
                rx.recv_timeout(Duration::from_secs(2)).expect("obsolete pump rejoined admission");
                pump.join().unwrap();
                assert!(region.cancel.cancelled());
                assert_eq!(region.position.load(Ordering::Acquire), offset);
                assert_eq!(s.transport_retry_count.load(Ordering::Relaxed), 0);
                assert_eq!(s.fetched.load(Ordering::Relaxed), 0);
                assert_eq!(s.fetch_fail.load(Ordering::Relaxed), 0);
                assert!(s.origin_reason.lock().unwrap().is_none());
                assert_eq!(policy.wait_remaining(s.scope, None), (None, None));
                assert_eq!(policy.wait_remaining(s.scope, Some(host)), (None, Some(120)));
                assert_eq!(policy.charged_connections(host), 0);
                assert_eq!(s.socket_budget.peak(), 0);
                // The proxy has not even received the next GET yet.
                assert_eq!(s.req_gen.load(Ordering::Acquire), generation);
                assert!(!policy.is_superseded(s.scope, generation));
                assert!(s.superseded(generation));
                assert!(s.read_live(offset, &mut [0], false, true, generation, None).is_err());
                assert!(s.read_live(offset, &mut [0], false, false, generation, None).is_err());
                let (fresh, _) = s.begin_request(target.unwrap_or(8 * BLOCK), 1);
                assert!(s.owns_playhead(fresh));
                crate::origin::remove_test_policy(s.scope);
            });
        }
    }

    #[test]
    fn confirmed_zero_start_has_one_demand_owned_body_across_the_head_boundary() {
        assert!(can_grow_opening(&Priority::PLAYBACK, false, true, SEEK_BODY, 80 * BLOCK));
        for (preopened, stable, len, total) in [(true, true, SEEK_BODY, 80 * BLOCK),
            (false, false, SEEK_BODY, 80 * BLOCK), (false, true, 0, BLOCK),
            (false, true, BLOCK, BLOCK)] {
            assert!(!can_grow_opening(&Priority::PLAYBACK, preopened, stable, len, total));
        }
        let warm = Priority::warm();
        assert!(!can_grow_opening(&warm, false, true, BLOCK, 80 * BLOCK));
        warm.promote();
        assert!(!can_grow_opening(&warm, false, true, BLOCK, 80 * BLOCK));
        offline(|cache| {
            let s = &cache.shared;
            let receiver = reserve_head(s);
            cache.prime_resume(0.0);
            let head = receiver.try_recv().unwrap();
            assert!(!head.metadata);
            assert_eq!(head.limit.load(Ordering::Acquire), s.inner.total);
            assert_eq!(head.demand_end.load(Ordering::Acquire), SEEK_BODY);
            let (generation, action) = s.begin_request(0, 1);
            assert_eq!(action, SeekAction::Near);
            assert!(s.owns_playhead(generation));
            let bytes = vec![37; BLOCK as usize];
            for block in 0..4 {
                let at = block * BLOCK;
                let (reader, created) = s.register_stream_created(at, s.inner.total, false, false, false).unwrap();
                assert!(!created && Arc::ptr_eq(&head, &reader));
                head.publish(at, &bytes);
                s.insert_block(block, Arc::new(bytes.clone()));
            }
            assert_eq!(s.streams.regions.lock().unwrap().len(), 1);
            assert_eq!(s.read_cached_span(0, SEEK_BODY).unwrap(), vec![37; SEEK_BODY as usize]);
            assert!(pump_should_park(4 * BLOCK, 4 * BLOCK, 0, head.demand_end.load(Ordering::Acquire)));
            s.demand_stream(&head, 4 * BLOCK, 65_536);
            assert!(!pump_should_park(4 * BLOCK, 4 * BLOCK, 0, head.demand_end.load(Ordering::Acquire)));
        });
    }

    #[test]
    fn only_a_complete_provider_capped_opening_can_skip_the_short_body_backoff() {
        let total = 128 * BLOCK;
        let range = format!("bytes 0-{}/{total}", SEEK_BODY - 1);
        assert_eq!(capped_opening_end(&range, Some(SEEK_BODY), total), Some(SEEK_BODY));
        assert_eq!(capped_opening_end(&range, Some(SEEK_BODY - 1), total), None);
        assert_eq!(capped_opening_end(&range, None, total), None);
        assert_eq!(capped_opening_end(&range, Some(SEEK_BODY), total - 1), None);
        assert_eq!(capped_opening_end("bytes 1-7/12", Some(7), 12), None);
        assert_eq!(capped_opening_end("bytes 0-11/12", Some(12), 12), None);
        assert_eq!(capped_opening_end("bytes 0-1/*", Some(2), 12), None);
    }

    #[test]
    fn resume_and_unconfirmed_opens_keep_the_bounded_header() {
        for time in [Some(64.0), None] {
            offline(|cache| {
                let s = &cache.shared;
                let receiver = reserve_head(s);
                if let Some(time) = time { cache.prime_resume(time); } else { s.select_opening(false); }
                s.select_opening(true);
                let head = receiver.try_recv().unwrap();
                assert!(head.metadata);
                assert_eq!(head.limit.load(Ordering::Acquire), SEEK_BODY);
                assert!(!head.pending(SEEK_BODY));
                assert!(receiver.try_recv().is_err());
                if time.is_some() {
                    let (generation, action) = s.begin_request(0, 1);
                    assert_eq!(action, SeekAction::Tail);
                    assert_eq!(s.eager_start(0, s.real_end(), true, generation), None);
                }
            });
        }
    }

    #[test]
    fn only_a_demanded_large_opening_footer_can_cut_short_extended_socket_reuse() {
        let total = 107_000_000_000;
        offline_sized("offline://127.0.0.1/open.mkv", total, 32, |cache| {
            let s = &cache.shared;
            crate::origin::install_test_policy(s.scope, crate::origin::real_test_policy());
            let policy = crate::origin::policy_for(s.scope);
            let host = crate::origin::key(&s.inner.url_now().parse().unwrap());
            s.assist_loopback.store(true, Ordering::Release);
            s.read_started.store(true, Ordering::Release);
            let head = s.register_stream(0, 2 * BLOCK, true, true).unwrap();
            let off = total - 2_512_092;
            let cues = s.register_stream(off, total, true, true).unwrap();
            // A bursty head has delivered 1.25 MiB in 594 ms. The original
            // estimate (950 ms total) would still extend the reuse wait.
            head.position.store(5 * BLOCK / 4, Ordering::Release);
            let gained = head.position.load(Ordering::Acquire);
            let left = head.limit.load(Ordering::Acquire) - gained;
            let eta = 0.594 * left as f64 / gained as f64;
            assert!(!s.can_overlap_opening_footer(&cues, left, eta));
            let client = s.stream_at(off, true, PARALLEL_GEN).unwrap();
            assert!(Arc::ptr_eq(&client, &cues));
            s.demand_stream(&client, off, 65_536);
            assert!(s.can_overlap_opening_footer(&cues, left, eta));
            assert!(!s.can_overlap_opening_footer(&cues, left, 0.1));
            assert!(!s.can_overlap_opening_footer(&cues, 64 * 1024, eta));
            let small = Region::new(total - 16_384, total, true);
            s.demand_stream(&small, small.start, 16_384);
            assert!(!s.can_overlap_opening_footer(&small, left, eta));
            s.assist_loopback.store(false, Ordering::Release);
            assert!(!s.can_overlap_opening_footer(&cues, left, eta));
            s.assist_loopback.store(true, Ordering::Release);
            let held: Vec<_> = (0..CONN_CAP - 1).map(|_|
                policy.acquire_connection(s.scope, host, 1, 1, || false).unwrap()).collect();
            assert!(!s.can_overlap_opening_footer(&cues, left, eta));
            drop(held);
            assert!(s.can_overlap_opening_footer(&cues, left, eta));
            policy.note_pressure(host);
            assert!(!s.can_overlap_opening_footer(&cues, left, eta));
            let _gate = s.opening_head_gate.lock().unwrap();
            cues.cancel.cancel();
            assert!(!s.wait_for_header_reuse(&cues));
            assert_eq!(s.socket_budget.peak(), 0);
            assert_eq!(s.streams.regions.lock().unwrap().len(), 2);
            crate::origin::remove_test_policy(s.scope);
        });
    }

    fn resume_index(total: u64) -> SeekIndex {
        SeekIndex { times: vec![0.0, 60.0, 90.0], bytes: vec![17, 55 * BLOCK + 17, 84 * BLOCK],
            total, duration_s: Some(128.0) }
    }

    #[test]
    fn preheat_snaps_mkv_and_mp4_to_exact_keyframes_and_clips_duration_and_eof() {
        let grid = SeekIndex {
            times: vec![0., 10., 12., 20.],
            bytes: vec![17, 10 * BLOCK + 17, 11 * BLOCK + 17, 27 * BLOCK + 17],
            total: 28 * BLOCK + 17, duration_s: Some(21.0),
        };
        let start = 10 * BLOCK + 17;
        assert_eq!(preheat_span(&grid, 10.5, 1.5), Some((start, start + BLOCK)));
        assert_eq!(preheat_span(&grid, 10.5, 2.5), Some((start, start + 3 * BLOCK)));
        assert_eq!(preheat_span(&grid, 10.5, 500.0), Some((start, start + PREHEAT_BYTES)));
        assert_eq!(preheat_span(&grid, 20.9, 2.5), Some((27 * BLOCK + 17, grid.total)));
        for (at, span) in [(-1.0, 1.0), (21.0, 1.0), (0.0, 0.0), (f64::NAN, 1.0), (2.0, f64::INFINITY)] {
            assert_eq!(preheat_span(&grid, at, span), None);
        }
        let base = 5u64 << 30;
        let moov = index::preview_movie_fixture(base, false);
        let HeadPlan::Index(mp4) = index::parse_head(&moov, base + 10_000) else { panic!("no sync samples") };
        assert_eq!(preheat_span(&mp4, 3.25, 0.75), Some((base + 1021, base + 4027)));
        assert_eq!(preheat_span(&mp4, 5.2, 2.5), Some((base + 8016, base + 10_000)));
    }

    #[test]
    fn preheat_rejects_missing_proof_low_reserve_seeks_and_every_provider_hold() {
        for case in ["index", "file", "host", "reserve", "seek", "settle", "paused", "429", "503", "local", "disk"] {
            Cache::with_preheat_fixture("offline://127.0.0.1/preheat.mkv", |cache| {
                let s = &cache.shared;
                let policy = crate::origin::policy_for(s.scope);
                let host = crate::origin::key(&s.inner.url_now().parse().unwrap());
                cache.player_reserve(Some(if case == "reserve" { 14.999 } else { 15.0 }),
                    case == "paused", case == "seek", true, true);
                match case {
                    "index" => *s.index.lock().unwrap() = None,
                    "file" => s.inner.routes.state.lock().unwrap().verified = None,
                    "host" => s.assist_loopback.store(false, Ordering::Release),
                    "settle" => s.settle_until.store(u64::MAX, Ordering::Release),
                    "429" => { policy.throttle(host, Some(120)); }
                    "503" => policy.note_pressure(host),
                    "local" => s.cool_until.store(u64::MAX, Ordering::Release),
                    "disk" => s.cold.set_budget(1),
                    _ => {}
                }
                assert!(cache.preheat_range(40.0, 2.5).is_err(), "{case}");
                assert!(s.preheats.lock().unwrap().is_empty());
                assert!(!s.run_preheat());
                assert_eq!(s.socket_budget.peak(), 0);
                assert_eq!(s.cold.written.load(Ordering::Acquire), 0);
            });
        }
    }

    #[test]
    fn preheat_counts_active_work_and_aborts_the_whole_queue_on_loss_of_headroom() {
        for case in ["seek", "commit", "reserve", "buffering", "pressure", "stop"] {
            Cache::with_preheat_fixture("offline://127.0.0.1/preheat.mkv", |cache| {
                let s = &cache.shared;
                cache.player_reserve(Some(15.0), false, false, true, true);
                for at in [30., 50., 70.] { cache.preheat_range(at, 2.5).unwrap(); }
                assert_eq!(cache.preheat_range(30.2, 2.5), Err("in-flight"));
                assert_eq!(cache.preheat_range(90., 2.5), Err("queue-full"));
                let targets = s.preheats.lock().unwrap().clone();
                assert_eq!(targets.len(), PREHEAT_TARGETS);
                cache.player_reserve(Some(10.0), false, false, true, true);
                assert!(targets.iter().all(|job| !job.cancel.cancelled()));
                match case {
                    "seek" => { assert_eq!(s.begin_request(80 * BLOCK, 1).1, SeekAction::Seek); }
                    "commit" => cache.commit_seek(crate::origin::new_seek_fence(), Some(30.), None),
                    "reserve" => cache.player_reserve(Some(9.999), false, false, true, true),
                    "buffering" => cache.decoder_need(true),
                    "pressure" => s.stop_optional_transfers(),
                    "stop" => s.stop_session(),
                    _ => unreachable!(),
                }
                assert!(targets.iter().all(|job| job.cancel.cancelled()), "{case}");
                assert!(s.preheats.lock().unwrap().is_empty());
                assert!(!s.run_preheat());
                let stale = &targets[0];
                s.install_preheat(stale, stale.start, &vec![7; (stale.end - stale.start) as usize]);
                assert!(!s.cold.has_byte(stale.start));
                assert_eq!(s.cold.written.load(Ordering::Acquire), 0);
                assert_eq!(s.socket_budget.peak(), 0);
            });
        }
    }

    #[test]
    fn preheat_credits_only_contiguous_local_lead_and_skips_ram_or_disk_hits() {
        Cache::with_preheat_fixture("offline://127.0.0.1/preheat.mkv", |cache| {
            let s = &cache.shared;
            let block = Arc::new(vec![23; BLOCK as usize]);
            cache.player_reserve(Some(3.0), false, false, true, true);
            for b in 40..43 { s.hot.lock().unwrap().insert(b, block.clone(), 0, 64); }
            assert_eq!(cache.preheat_range(40.0, 2.5), Err("already-cached"));
            assert_eq!(cache.preheat_range(60.0, 2.5), Err("low-reserve"));
            for b in 0..12 { assert!(s.cold.put(b, &block)); }
            // The first cue starts 17 bytes into this 1 MiB/s fixture.
            // The combined reserve is still just below the 15 s gate.
            let lead = s.buffered_ahead_secs();
            assert!((lead - (12.0 - 17.0 / BLOCK as f64)).abs() < 1e-9);
            assert_eq!(cache.preheat_range(4.0, 2.5), Err("already-cached"));
            assert_eq!(cache.preheat_range(60.0, 2.5), Err("low-reserve"));
            cache.player_reserve(Some(3.001), false, false, true, true);
            cache.preheat_range(60.0, 2.5).unwrap();
            let job = s.preheats.lock().unwrap().front().unwrap().clone();
            // The foreground pump caught up between admission and dispatch.
            for b in 60..63 { assert!(s.cold.put(b, &block)); }
            assert!(s.run_preheat());
            assert_eq!(cache.preheat_range(60.0, 2.5), Err("already-cached"));
            assert_eq!(s.socket_budget.peak(), 0);
            assert_eq!(s.resident_end(job.start, job.end), job.end);
        });
    }

    #[test]
    fn cues_claim_the_pending_resume_once_even_after_mpvs_header_and_footer() {
        offline(|cache| {
            let s = &cache.shared;
            cache.prime_resume(64.0);
            assert_eq!(s.resume_byte.load(Ordering::Acquire), 64 * BLOCK);
            assert!(s.worker_threads.lock().unwrap().is_empty());
            assert_eq!(s.begin_request(0, 1).1, SeekAction::Tail);
            assert_eq!(s.begin_request(s.real_end() - 150, 2).1, SeekAction::Tail);
            let index = resume_index(s.real_end());
            let cue = index.byte_at(64.0);
            let region = s.register_stream(cue, s.real_end(), false, false).unwrap();
            let gate = s.request_gate.lock().unwrap();
            *s.index.lock().unwrap() = Some(Arc::new(index));
            s.start_indexed_resume();
            s.start_indexed_resume();
            let workers = std::mem::take(&mut *s.worker_threads.lock().unwrap());
            assert_eq!(workers.len(), 1);
            drop(gate);
            for thread in workers { thread.join().unwrap(); }
            assert_eq!(s.cursor.load(Ordering::Acquire), cue);
            assert_eq!(s.resume_byte.load(Ordering::Acquire), cue);
            assert!(s.pending_resume.lock().unwrap().is_none());
            assert!(!region.cancel.cancelled());
            s.start_indexed_resume();
            assert!(s.worker_threads.lock().unwrap().is_empty());
        });
    }

    #[test]
    fn late_index_cannot_move_a_new_start_or_an_actual_media_get() {
        for play in [true, false] {
            offline(|cache| {
                let s = &cache.shared;
                cache.prime_resume(64.0);
                if play { cache.prime_resume(0.0); }
                else { s.begin_request(64 * BLOCK, 1); }
                *s.index.lock().unwrap() = Some(Arc::new(resume_index(s.real_end())));
                s.start_indexed_resume();
                assert!(s.worker_threads.lock().unwrap().is_empty());
                assert_eq!(s.cursor.load(Ordering::Acquire), if play { 0 } else { 64 * BLOCK });
            });
        }
    }

    #[test]
    fn validated_cues_and_tags_bypass_metadata_admission_and_preserve_the_longer_span() {
        offline(|cache| {
            let s = &cache.shared;
            let end = s.real_end();
            let start = end - 777;
            s.retain_metadata_span(start, vec![7; 777]);
            s.retain_metadata_span(start, vec![7; 700]);
            assert!(s.metadata_covers(start + 16, end));
            assert!(!s.metadata_covers(start - 1, end));
            assert_eq!(s.eager_start(start, end, true, PARALLEL_GEN), None);
            let footer = s.register_stream(start, end, true, false).unwrap();
            s.receive_stream(footer.clone(), std::time::Instant::now(), 0);
            assert!(footer.cancel.cancelled());
            assert_eq!(s.read_cached_span(start, 777).unwrap(), vec![7; 777]);
            assert!(s.origin_reason.lock().unwrap().is_none());
            s.metadata_valid.store(false, Ordering::Release);
            assert!(!s.metadata_covers(start, end));
            assert_eq!(s.eager_start(start, end, true, PARALLEL_GEN), Some(start));
        });
    }

    #[test]
    fn cues_published_while_admission_is_asleep_abort_the_get_without_a_socket() {
        use std::time::{Duration, Instant};
        offline(|cache| {
            let s = &cache.shared;
            let policy = crate::origin::real_test_policy();
            crate::origin::install_test_policy(s.scope, policy.clone());
            let uri = s.inner.url_now().parse::<ureq::http::Uri>().unwrap();
            let host = crate::origin::key(&uri);
            policy.throttle(host, Some(120));
            let start = s.real_end() - 337;
            let footer = s.register_stream(start, s.real_end(), true, false).unwrap();
            let reader = footer.clone();
            let shared = s.clone();
            let (done, finished) = std::sync::mpsc::channel();
            let worker = std::thread::spawn(move || {
                shared.receive_stream(reader, Instant::now(), 0);
                done.send(()).unwrap();
            });
            let deadline = Instant::now() + Duration::from_secs(2);
            while policy.wait_remaining(s.scope, None).1.is_none() {
                assert!(Instant::now() < deadline, "footer did not reach admission");
                std::thread::yield_now();
            }
            s.retain_metadata_span(start, vec![8; 337]);
            finished.recv_timeout(Duration::from_secs(2)).expect("parked Cues reader missed publication");
            worker.join().unwrap();
            assert!(footer.cancel.cancelled());
            assert_eq!(policy.wait_remaining(s.scope, None), (None, None));
            assert_eq!(policy.wait_remaining(s.scope, Some(host)), (None, Some(120)));
            assert!(policy.test_priorities().is_empty());
            assert!(s.origin_reason.lock().unwrap().is_none());
            crate::origin::remove_test_policy(s.scope);
        });
    }

    #[test]
    fn control_events_are_latched_and_do_not_wake_on_every_chunk() {
        offline(|cache| {
            use std::time::Duration;
            let s = &cache.shared;
            s.signal();
            assert!(!s.control_pending.load(Ordering::Acquire));
            cache.player_reserve(Some(4.0), false, false, true, true);
            assert!(s.control_pending.load(Ordering::Acquire));
            assert!(s.timer(Duration::ZERO));
            assert!(!s.control_pending.load(Ordering::Acquire));
            let worker = s.clone();
            let (send, receive) = std::sync::mpsc::channel();
            let handle = std::thread::spawn(move || {
                send.send(worker.timer(Duration::from_secs(10))).unwrap();
            });
            cache.player_reserve(Some(2.0), false, false, true, true);
            assert!(receive.recv_timeout(Duration::from_secs(1)).expect("lost control wake"));
            handle.join().unwrap();
            cache.decoder_need(true);
            assert!(s.control_pending.load(Ordering::Acquire));
        });
    }

    #[test]
    fn shared_link_cooldown_expires_and_does_not_follow_a_new_route() {
        let cooldown = AssistCooldown::new(42, 3, 10_000);
        assert!(cooldown.active(42, 3, 69_999));
        assert!(!cooldown.active(42, 3, 70_000));
        assert!(!cooldown.active(42, 4, 10_000));
        assert!(!cooldown.active(99, 3, 10_000));
        let mut latch = AssistCooldown { network: Some(11), ..cooldown };
        assert!(latch.still_active(42, 3, 11_000, || panic!("too early to query interfaces")));
        assert!(latch.still_active(42, 3, 12_000, || Some(11)));
        assert!(!latch.still_active(42, 3, 14_000, || Some(12)));
    }

    #[test]
    fn shared_link_restores_the_original_response_and_cools_only_the_measured_route() {
        offline(|cache| {
            let s = &cache.shared;
            let primary = s.register_stream(0, s.real_end(), false, false).unwrap();
            let split = 16 * BLOCK;
            let helper = Arc::new(Region::supply_partition(split, split + 4 * BLOCK));
            primary.partition_end.store(split, Ordering::Release);
            primary.limit.store(split, Ordering::Release);
            s.streams.regions.lock().unwrap().push(helper.clone());
            *s.assist_partition.lock().unwrap() = Some(AssistPartition {
                primary: primary.clone(), helper: helper.clone(), old_limit: s.real_end(),
                old_partition: u64::MAX, epoch: 0, extra: None, independent: None,
            });
            let mut probe = buffer::AssistProbe::new(5_750_000, 10_000_000);
            assert!(!probe.observe(1_000, 0, split));
            let chunk = vec![1; 1_437_500];
            primary.publish(0, &chunk);
            helper.publish(split, &chunk);
            assert!(probe.observe(1_500, primary.position.load(Ordering::Acquire),
                helper.position.load(Ordering::Acquire)));
            assert!(!s.cancel_shared_assist(&helper, 1, 42, 0, 1_500, None));
            assert!(!s.cancel_shared_assist(&helper, 0, 42, 1, 1_500, None));
            assert!(!helper.cancel.cancelled());
            assert!(s.cancel_shared_assist(&helper, 0, 42, 0, 1_500, None));
            assert!(helper.cancel.cancelled());
            assert!(!primary.cancel.cancelled());
            assert_eq!(primary.limit.load(Ordering::Acquire), s.real_end());
            assert_eq!(primary.partition_end.load(Ordering::Acquire), u64::MAX);
            assert!(s.assist_cooldown.lock().unwrap().is_some_and(|c| c.active(42, 0, 2_500)));
            s.finish_assist(&helper);
            assert!(!s.cancel_shared_assist(&helper, 0, 42, 0, 2_500, None));
        });
    }

    #[test]
    fn failed_or_partial_assist_returns_the_seam_to_the_same_primary_body() {
        offline(|cache| {
            let s = &cache.shared;
            for (filled, at_seam) in [(0, false), (0, true), (113, true), (113, false)] {
                s.streams.cancel(true);
                let old_limit = 44 * BLOCK;
                let primary = s.register_stream(40 * BLOCK, old_limit, false, false).unwrap();
                let split = primary.start + 128;
                let helper = Arc::new(Region::supply_partition(split, split + BLOCK));
                let old_partition = if filled == 0 { u64::MAX } else { old_limit };
                primary.partition_end.store(split, Ordering::Release);
                primary.limit.store(split, Ordering::Release);
                let mut lanes = s.streams.regions.lock().unwrap();
                lanes.push(helper.clone());
                drop(lanes);
                *s.assist_partition.lock().unwrap() = Some(AssistPartition {
                    primary: primary.clone(), helper: helper.clone(), old_limit, old_partition, epoch: 0,
                    extra: None, independent: None,
                });
                primary.publish(primary.start, &vec![1; if at_seam { 128 } else { 64 }]);
                if filled > 0 { helper.publish(split, &vec![2; filled]); }
                if at_seam && filled == 0 {
                    assert!(s.wait_at_split(&primary, split), "lost the body at the seam");
                } else {
                    helper.cancel.cancel();
                    s.finish_assist(&helper);
                }
                assert!(helper.cancel.cancelled());
                assert_eq!(primary.limit.load(Ordering::Acquire), old_limit);
                assert_eq!(primary.partition_end.load(Ordering::Acquire), old_partition);
                let (reader, created) = s.register_stream_created(split, old_limit, false, false, false).unwrap();
                assert!(!created && Arc::ptr_eq(&reader, &primary));
                let from = primary.position.load(Ordering::Acquire);
                primary.publish(from, &vec![1; (split + 128 - from) as usize]);
                let mut bytes = [0; 256];
                assert_eq!(primary.read(primary.start, &mut bytes), bytes.len());
                assert_eq!(bytes, [1; 256]);
            }
        });
    }

    #[test]
    fn a_failed_adjacent_helper_also_clears_the_temporary_partition_end() {
        let primary = Arc::new(Region::new(0, 16, false));
        primary.partition_end.store(16, Ordering::Release);
        let helper = Arc::new(Region::supply_partition(16, 32));
        let assignment = AssistPartition { primary: primary.clone(), helper: helper.clone(),
            old_limit: 16, old_partition: u64::MAX, epoch: 7, extra: None, independent: None };
        assert!(assignment.restore(&[primary.clone(), helper.clone()], 7));
        assert!(helper.cancel.cancelled());
        assert_eq!(primary.limit.load(Ordering::Acquire), 16);
        assert_eq!(primary.partition_end.load(Ordering::Acquire), u64::MAX);
        assert!(!primary.cancel.cancelled());
    }

    #[test]
    fn a_completed_or_superseded_partition_never_expands_a_stale_primary() {
        let primary = Arc::new(Region::new(0, 16, false));
        let helper = Arc::new(Region::supply_partition(16, 32));
        primary.partition_end.store(16, Ordering::Release);
        let assignment = AssistPartition { primary: primary.clone(), helper: helper.clone(),
            old_limit: 64, old_partition: u64::MAX, epoch: 7, extra: None, independent: None };
        let lanes = [primary.clone(), helper.clone()];
        assert!(!assignment.restore(&lanes, 8));
        assert!(!assignment.restore(&[], 7));
        helper.publish(16, &[2; 16]);
        assert!(!assignment.restore(&lanes, 7));
        assert_eq!(primary.limit.load(Ordering::Acquire), 16);
        assert_eq!(primary.partition_end.load(Ordering::Acquire), 16);
    }

    #[test]
    fn click_reuses_unaligned_hover_through_the_first_gap_without_an_origin_start() {
        offline(|cache| {
            let s = &cache.shared;
            let file = s.validated_file().unwrap();
            let cancel = Cancellation::default();
            let start = 41 * BLOCK + 17;
            let len = BLOCK + 37;
            let end = start + len;
            let input: Vec<u8> = (0..len).map(|p| ((p + start) % 251) as u8).collect();
            s.retain_original(&file, 0, 0, &cancel, start, &input[..99]);
            s.retain_original(&file, 0, 0, &cancel, start + 80, &input[80..]);
            s.retain_original(&file, 0, 0, &cancel, end + 1, &[19; 128]);
            assert_eq!(s.resident_end(start - 1, end), start - 1);
            let (generation, action) = s.begin_request(start, 1);
            assert_eq!(action, SeekAction::Seek);
            assert_eq!(s.epoch.load(Ordering::Acquire), 1);
            assert_eq!(s.cached_run_end(start), Some(end));
            assert_eq!(s.eager_start(start, end, false, generation), None);
            assert_eq!(s.eager_start(start + 50, s.real_end(), false, generation), Some(end));
            assert_eq!(s.lowest_stream_gap(end), end);
            s.continue_from_cache(start, len, generation);
            assert!(s.streams.regions.lock().unwrap().is_empty());
            let next = s.register_stream(end, s.real_end(), false, false).unwrap();
            s.continue_from_cache(start, s.real_end() - start, generation);
            assert_eq!(s.streams.regions.lock().unwrap().len(), 1);
            assert!(!next.cancel.cancelled());
            let mut output = vec![0; len as usize];
            let mut have = 0;
            while have < output.len() {
                let n = s.read_at(start + have as u64, &mut output[have..], generation, false, false, None).unwrap();
                assert!(n > 0);
                have += n;
            }
            assert_eq!(output, input);
            assert_eq!(s.cursor.load(Ordering::Acquire), end);
            assert_eq!(s.fetched.load(Ordering::Acquire), 0);
        });
    }

    #[test]
    fn a_near_click_does_not_rewind_the_continuation_across_a_verified_prefix() {
        offline(|cache| {
            let s = &cache.shared;
            let start = 41 * BLOCK + 17;
            let end = start + 113;
            s.cursor.store(40 * BLOCK, Ordering::Release);
            s.demand_start.store(40 * BLOCK, Ordering::Release);
            let file = s.validated_file().unwrap();
            s.retain_original(&file, 0, 0, &Cancellation::default(), start, &[13; 113]);
            let (generation, action) = s.begin_ranged(start, 1, Some(65_536));
            assert_eq!(action, SeekAction::Near);
            assert!(s.demand_start.load(Ordering::Acquire) < start);
            assert_eq!(s.eager_start(start, start + 65_536, false, generation), Some(end));
            assert_eq!(s.lowest_stream_gap(end), end);
        });
    }

    #[test]
    fn unaligned_grid_publication_rechecks_the_ticket_and_only_promotes_absolute_blocks() {
        offline(|cache| {
            let s = &cache.shared;
            let file = s.validated_file().unwrap();
            let cancel = Cancellation::default();
            let off = 40 * BLOCK + 17;
            let len = 2 * BLOCK;
            let input: Vec<_> = (off..off + len).map(|p| (p % 251) as u8).collect();
            let current = || s.speculative_current(&file, 0, 0, &cancel);
            s.publish_grid(&file, off, len, &input[..input.len() - 1], current);
            s.publish_grid(&file, off, len, &input, || false);
            s.spec_grid.store(s.real_end() / 33 + 1, Ordering::Release);
            s.publish_grid(&file, off, len, &input, current);
            assert_eq!(s.hot.lock().unwrap().len(), 0);
            assert_eq!(s.resident_end(off, off + len), off);
            s.spec_grid.store(len, Ordering::Release);
            s.publish_grid(&file, off, len, &input, current);
            assert_eq!(s.read_cached_span(off, len).unwrap(), input);
            let hot = s.hot.lock().unwrap();
            assert!(hot.get(40).is_none());
            assert!(hot.get(42).is_none());
            assert_eq!(hot.get(41).unwrap().as_slice(),
                &input[BLOCK as usize - 17..2 * BLOCK as usize - 17]);
            drop(hot);
            assert_eq!(s.trim_speculative_spans(), BLOCK, "shared grid block was charged twice");
            cancel.cancel();
            s.publish_grid(&file, off + 8 * BLOCK, len, &input, current);
            assert_eq!(s.hot.lock().unwrap().len(), 1);
        });
    }

    #[test]
    fn obsolete_cancelled_or_out_of_bounds_speculation_is_never_playable() {
        offline(|cache| {
            let s = &cache.shared;
            let file = s.validated_file().unwrap();
            let cancel = Cancellation::default();
            let stopped = Cancellation::default();
            stopped.cancel();
            s.retain_original(&file, 0, 0, &stopped, 17, &[7]);
            s.retain_original(&file, 1, 0, &cancel, 17, &[7]);
            s.retain_original(&file, 0, 1, &cancel, 17, &[7]);
            s.retain_original(&file, 0, 0, &cancel, file.file.total, &[7]);
            assert!(s.passive_spans.lock().unwrap().is_empty());
            s.retain_original(&file, 0, 0, &cancel, 17, &[7; 10]);
            assert_eq!(s.resident_end(17, 100), 27);
            s.inner.routes.replace("offline://media/renewed");
            assert!(!s.speculative_current(&file, 0, 0, &cancel));
            assert_eq!(s.resident_end(17, 100), 17);
            assert!(s.read_passive_span(17, &mut [0]).is_none());
            assert_eq!(s.trim_speculative_spans(), 0);
            assert!(s.passive_spans.lock().unwrap().is_empty());
        });
    }

    #[test]
    fn playback_reclaims_a_borrowed_hover_slot_before_evicting_any_hot_block() {
        offline(|cache| {
            let s = &cache.shared;
            let file = s.validated_file().unwrap();
            let cancel = Cancellation::default();
            let block = Arc::new(vec![3; BLOCK as usize]);
            s.resize_hot(9);
            s.retain_original(&file, 0, 0, &cancel, 40 * BLOCK, &block);
            assert_eq!(s.trim_speculative_spans(), BLOCK);
            for b in 0..9 {
                assert!(s.hot_insert(b, block.clone()).is_none());
            }
            assert_eq!(s.hot.lock().unwrap().len(), 9);
            assert!(s.passive_spans.lock().unwrap().is_empty());
            s.retain_original(&file, 0, 0, &cancel, 40 * BLOCK, &[3]);
            assert!(s.passive_spans.lock().unwrap().is_empty());
            assert!(s.hot.lock().unwrap().get(0).is_some());
        });
    }

    #[test]
    fn speculation_borrows_space_but_cannot_evict_a_playback_span() {
        offline(|cache| {
            let s = &cache.shared;
            let file = s.validated_file().unwrap();
            let cancel = Cancellation::default();
            let mut playback = ResidentSpan::default();
            let block = Arc::new(vec![3; BLOCK as usize]);
            for _ in 0..15 { playback.push(block.clone()); }
            s.retain_passive_span(17, playback);
            s.retain_original(&file, 0, 0, &cancel, 30 * BLOCK, &block);
            s.retain_original(&file, 0, 0, &cancel, 40 * BLOCK, &block);
            assert_eq!(s.read_passive_span(17, &mut [0]), Some(1));
            assert_eq!(s.read_passive_span(30 * BLOCK, &mut [0]), None);
            assert_eq!(s.read_passive_span(40 * BLOCK, &mut [0]), Some(1));
            let mut more = ResidentSpan::default();
            more.push(block);
            s.retain_passive_span(60 * BLOCK, more);
            assert_eq!(s.read_passive_span(40 * BLOCK, &mut [0]), None);
            assert_eq!(s.read_passive_span(17, &mut [0]), Some(1));
            assert_eq!(s.passive_spans.lock().unwrap().iter().map(|(_, span)| span.len()).sum::<usize>(),
                PASSIVE_CHUNK as usize);
        });
    }
}

#[cfg(test)]
mod reserve_policy_tests {
    use super::*;
    use super::playback_regressions::{offline_sized, reserve_head};
    use crate::streaming::Region;

    const MOVIE: u64 = 80_000_000;
    const STEP_MS: u64 = 100;
    const SETUP_MS: u64 = 1_000;

    // Exercise the real control tick and range reservation. Intercept only
    // the final delivery to a worker, so these tests cannot issue a GET.
    fn offline_dip(check: impl FnOnce(&Shared, AssistFile, std::sync::mpsc::Receiver<AssistJob>)) {
        offline_sized("offline://127.0.0.1/dip.mkv", 919_928_688, 96, |cache| {
            let s = &cache.shared;
            crate::origin::install_test_policy(s.scope, crate::origin::real_test_policy());
            s.assist_loopback.store(true, Ordering::Relaxed);
            s.req_gen.store(1, Ordering::Release);
            s.seed.store(MOVIE, Ordering::Relaxed);
            s.bitrate.store(MOVIE, Ordering::Relaxed);
            s.resize_hot(64);
            s.startup.frame();
            *s.media_position.lock().unwrap() = Some((6.0, 0));
            let (send, receive) = std::sync::mpsc::channel();
            *s.offline_assists.lock().unwrap() = Some(send);
            check(s, s.validated_file().unwrap().file, receive);
            assert!(s.worker_threads.lock().unwrap().is_empty());
            assert_eq!(s.socket_budget.peak(), 0);
            crate::origin::remove_test_policy(s.scope);
        });
    }

    fn playing_at(now: u64, ahead: f64) -> PlayerReserve {
        PlayerReserve { epoch: 0, observed_ms: now, ahead: Some(ahead), paused: false, seeking: false }
    }

    fn offline_opening(check: impl FnOnce(&Cache, Arc<Region>, std::sync::mpsc::Receiver<AssistJob>)) {
        offline_sized("offline://127.0.0.1/open.mkv", 1_179_200_000, 96, |cache| {
            let s = &cache.shared;
            crate::origin::install_test_policy(s.scope, crate::origin::real_test_policy());
            s.assist_loopback.store(true, Ordering::Relaxed);
            let (send, receive) = std::sync::mpsc::channel();
            *s.offline_assists.lock().unwrap() = Some(send);
            let opening = reserve_head(s);
            cache.prime_resume(0.0);
            let primary = opening.try_recv().unwrap();
            assert!(!primary.metadata && !s.startup.frame_seen());
            s.read_started.store(true, Ordering::Release);
            assert_eq!(s.begin_request(0, 1), (1, SeekAction::Near));
            assert_eq!(s.epoch.load(Ordering::Acquire), 0);
            assert!(s.media_position.lock().unwrap().is_none() && s.index.lock().unwrap().is_none());
            s.start_measuring(&primary, s.validated_file().unwrap().file);
            check(cache, primary, receive);
            assert_eq!(s.socket_budget.peak(), 0);
            assert!(s.worker_threads.lock().unwrap().is_empty());
            crate::origin::remove_test_policy(s.scope);
        });
    }

    fn opening_tick(s: &Shared, primary: &Region, ms: u64, rate: u64, report: bool) {
        let now = 10_000 + ms;
        if report {
            *s.player_reserve.lock().unwrap() = Some(PlayerReserve {
                ahead: None, seeking: true, ..playing_at(now, 0.0)
            });
            *s.decoder_need.lock().unwrap() = Some((0, now));
        }
        let position = 16_384 + rate * ms / 1_000;
        primary.position.store(position, Ordering::Release);
        s.cursor.store(position, Ordering::Release);
        s.assist_fill_at(now);
    }

    #[test]
    fn zero_start_trickle_uses_the_body_clock_before_frame_duration_or_cues() {
        for (report, known) in [(true, true), (true, false), (false, true), (false, false)] {
            offline_opening(|cache, primary, jobs| {
                let s = &cache.shared;
                if !known {
                    s.duration_us.store(0, Ordering::Release);
                    s.bitrate.store(26_000_000, Ordering::Release);
                }
                // A long wait for headers, or an outstanding first read,
                // is not a slow body and cannot justify another connection.
                for now in [1_000, 4_000, 9_999] { s.assist_fill_at(now); }
                assert!(jobs.try_recv().is_err());
                primary.position.store(16_384, Ordering::Release);
                s.note_first_payload(&primary, 10_000);
                let footer = s.register_stream(s.real_end() - BLOCK, s.real_end(), true, true).unwrap();
                for ms in [0, 500, 1_000, 1_500, 1_999] {
                    opening_tick(s, &primary, ms, 80_000, report);
                    assert!(jobs.try_recv().is_err());
                }
                opening_tick(s, &primary, 2_000, 80_000, report);
                let second = jobs.try_recv().expect("0.64 Mbps should split two seconds after payload");
                let split = second.region.start;
                assert!(second.demand && second.region.supply_assist && !footer.cancel.cancelled());
                assert_eq!(primary.partition_end.load(Ordering::Acquire), split);
                assert_eq!(split - primary.position.load(Ordering::Acquire), 240_000);
                assert_eq!(s.streams.regions.lock().unwrap().len(), CONN_CAP);
                footer.cancel.cancel();
                second.region.position.store(split + 1, Ordering::Release);
                opening_tick(s, &primary, 2_500, 80_000, report);
                assert!(jobs.try_recv().is_err(), "no unproven third socket");
                if known {
                    let mut probe = second.probe;
                    let front = primary.position.load(Ordering::Acquire);
                    assert_eq!(probe.payload(12_500, front, split, split + 1), buffer::AssistLink::Unknown);
                    let end = split + 1 + 3_000_000;
                    second.region.position.store(end, Ordering::Release);
                    assert_eq!(probe.payload(13_500, front + 80_000, split, end), buffer::AssistLink::Independent);
                    s.confirm_independent(&second.region, 0, probe);
                    opening_tick(s, &primary, 3_500, 80_000, report);
                    let third = jobs.try_recv().expect("additive pair still below the 73.7 Mbps movie");
                    assert_eq!(third.region.start, second.region.limit.load(Ordering::Acquire));
                    opening_tick(s, &primary, 4_000, 80_000, report);
                    assert!(jobs.try_recv().is_err());
                    assert_eq!(s.streams.regions.lock().unwrap().len(), CONN_CAP);
                }
            });
        }
    }

    #[test]
    fn opening_trickle_keeps_both_fast_lanes_ahead_of_the_decoder_after_first_frame() {
        offline_opening(|cache, primary, jobs| {
            let s = &cache.shared;
            s.resize_hot(64);
            s.seed.store(MOVIE, Ordering::Release);
            s.bitrate.store(MOVIE, Ordering::Release);
            s.assist_ttfb_ms.store(125, Ordering::Release);
            // Opening 206 at 0.64 Mbps, in 32 KiB bursts. Times are relative
            // to a nonzero clock. Only the worker dispatch is intercepted.
            let seeking = |now| PlayerReserve { seeking: true, ahead: None, ..playing_at(now, 0.0) };
            primary.position.store(1_024, Ordering::Release);
            s.note_first_payload(&primary, 10_141);
            *s.player_reserve.lock().unwrap() = Some(seeking(12_113));
            *s.decoder_need.lock().unwrap() = Some((0, 12_113));
            primary.position.store(164_864, Ordering::Release);
            s.cursor.store(164_864, Ordering::Release);
            s.assist_fill_at(12_525);
            let second = jobs.try_recv().expect("verified opening trickle");
            let split = second.region.start;
            assert_eq!(split, 336_676);
            let rate = 45_000_000u64 / 8;
            let mut probe = second.probe;
            assert_eq!(probe.payload(12_651, 197_632, split, split + 1_024), buffer::AssistLink::Unknown);
            let at = split + rate * 771 / 1_000;
            primary.position.store(263_168, Ordering::Release);
            second.region.position.store(at, Ordering::Release);
            assert_eq!(probe.payload(13_422, 263_168, split, at), buffer::AssistLink::Independent);
            s.confirm_independent(&second.region, 0, probe);
            s.assist_fill_at(13_422);
            let third = jobs.try_recv().expect("the additive pair still falls short of 80 Mbps");
            assert_eq!(third.region.start, second.region.limit.load(Ordering::Acquire));

            // At the first seam admission is busy. No new request is legal,
            // but the two fast bodies must retain their existing ownership.
            let policy = crate::origin::policy_for(s.scope);
            let host = crate::origin::key(&s.inner.url_now().parse().unwrap());
            let held: Vec<_> = (0..CONN_CAP).map(|_|
                policy.acquire_connection(s.scope, host, 1, 1, || false).unwrap()).collect();
            primary.position.store(split, Ordering::Release);
            second.region.position.store(11_609_892, Ordering::Release);
            third.region.position.store(third.region.start + 6_226_944, Ordering::Release);
            s.cursor.store(split, Ordering::Release);
            let revision = s.validated_file().unwrap().revision;
            assert_eq!(s.next_partition(&primary, &second.file, revision, 14_646).err(), Some("busy-sockets"));
            primary.cancel.cancel();
            drop(held);
            s.cursor.store(11_609_892, Ordering::Release);
            *s.player_reserve.lock().unwrap() = Some(seeking(14_698));
            *s.decoder_need.lock().unwrap() = None;
            s.assist_fill_at(14_698);
            cache.first_frame();
            s.assist_fill_at(14_698);
            assert!(active_lane(&second.region) && active_lane(&third.region));
            *s.player_reserve.lock().unwrap() = Some(playing_at(14_699, 0.708));
            cache.observe_media(0.0);
            s.assist_fill_at(14_699);
            assert!(jobs.try_recv().is_err(), "the restart must not split again");

            // Charge the decoder 0.5 s of lookahead plus 80 Mbps since
            // restart. The previous 20 MiB boundary missed this deadline.
            let needed = |ms: u64| (ms - 14_698 + 500) * MOVIE / 8_000;
            let finish = |start_ms: u64, bytes: u64| start_ms + (bytes * 1_000).div_ceil(rate);
            let old_end = 20 * BLOCK;
            assert!(needed(finish(12_651, old_end - split)) > old_end);
            let (mut lane, mut peer) = (second.region, third.region);
            let (mut started, mut other_started) = (12_651, 13_549);
            for _ in 0..4 {
                let end = lane.limit.load(Ordering::Acquire);
                let now = finish(started, end - lane.start);
                assert!(needed(now) < end, "decoder starved before {end} at {now} ms");
                lane.position.store(end, Ordering::Release);
                peer.position.store(peer.start + (now - other_started) * rate / 1_000, Ordering::Release);
                s.cursor.store(end, Ordering::Release);
                *s.player_reserve.lock().unwrap() = Some(playing_at(now, (end - needed(now)) as f64 / 10e6));
                s.advance_partition(&lane, &second.file, revision, now);
                let next = jobs.try_recv().expect("reuse the completed lane at the first unclaimed byte");
                assert_eq!(next.region.start, peer.limit.load(Ordering::Acquire));
                assert!(jobs.try_recv().is_err());
                lane.cancel.cancel();
                s.finish_assist(&lane);
                (lane, peer) = (peer, next.region);
                (started, other_started) = (other_started, now + 120);
            }
            assert_eq!(s.supply_assists.load(Ordering::Acquire), 2);
        });
    }

    #[test]
    fn opening_seek_grace_expires_and_yields_to_pause_seek_pressure_and_shared_bandwidth() {
        for case in ["timeout", "pause", "seek", "pressure", "shared"] {
            offline_opening(|cache, primary, jobs| {
                let s = &cache.shared;
                primary.position.store(16_384, Ordering::Release);
                s.note_first_payload(&primary, 10_000);
                opening_tick(s, &primary, 2_000, 80_000, true);
                let second = jobs.try_recv().unwrap();
                let split = second.region.start;
                let front = primary.position.load(Ordering::Acquire);
                let mut probe = second.probe;
                assert_eq!(probe.payload(12_000, front, split, split + 1), buffer::AssistLink::Unknown);
                let (main, extra) = if case == "shared" { (80_000, 80_000) } else { (160_000, 11_250_000) };
                primary.position.store(front + main, Ordering::Release);
                second.region.position.store(split + 1 + extra, Ordering::Release);
                let link = probe.payload(14_000, front + main, split, split + 1 + extra);
                if case == "shared" {
                    assert_eq!(link, buffer::AssistLink::Shared);
                    let host = crate::origin::key(&s.inner.url_now().parse().unwrap());
                    let revision = s.validated_file().unwrap().revision;
                    assert!(s.cancel_shared_assist(&second.region, 0, host, revision, crate::origin::now_ms(), None));
                    assert_eq!(primary.limit.load(Ordering::Acquire), s.real_end());
                } else {
                    assert_eq!(link, buffer::AssistLink::Independent);
                    s.confirm_independent(&second.region, 0, probe);
                    cache.first_frame();
                    *s.decoder_need.lock().unwrap() = None;
                    *s.player_reserve.lock().unwrap() = Some(PlayerReserve {
                        seeking: true, paused: case == "pause", ahead: None, ..playing_at(14_000, 0.0)
                    });
                    if case == "seek" { cache.commit_seek(crate::origin::new_seek_fence(), Some(15.0), None); }
                    if case == "pressure" { s.stop_optional_transfers(); }
                }
                s.assist_fill_at(14_000);
                if case == "timeout" {
                    assert!(!second.region.cancel.cancelled());
                    s.assist_fill_at(14_500);
                }
                assert!(second.region.cancel.cancelled(), "{case}");
                assert!(!primary.cancel.cancelled() && jobs.try_recv().is_err(), "{case}");
                assert_eq!(s.supply_assists.load(Ordering::Acquire), 1, "{case}");
            });
        }
    }

    #[test]
    fn opening_never_splits_healthy_unverified_parked_or_pressured_supply() {
        for case in ["healthy", "429", "503", "cooldown", "host", "file", "parked", "paused", "warm"] {
            offline_opening(|cache, primary, jobs| {
                let s = &cache.shared;
                let policy = crate::origin::policy_for(s.scope);
                let host = crate::origin::key(&s.inner.url_now().parse().unwrap());
                let rate = if case == "healthy" { 11_055_000 } else { 80_000 };
                match case {
                    "429" => { policy.throttle(host, Some(120)); }
                    "503" => policy.note_pressure(host),
                    "cooldown" => s.cool_until.store(u64::MAX, Ordering::Relaxed),
                    "host" => s.assist_loopback.store(false, Ordering::Relaxed),
                    "file" => s.inner.routes.state.lock().unwrap().verified = None,
                    "parked" => primary.read_ahead_waiting.store(true, Ordering::Release),
                    "warm" => s.read_started.store(false, Ordering::Release),
                    "paused" => *s.player_reserve.lock().unwrap() = Some(PlayerReserve {
                        paused: true, ..playing_at(10_000, 0.0)
                    }),
                    _ => {}
                }
                primary.position.store(16_384, Ordering::Release);
                s.note_first_payload(&primary, 10_000);
                for ms in (0..=60_000).step_by(500) {
                    opening_tick(s, &primary, ms, rate, case != "paused");
                    assert!(jobs.try_recv().is_err(), "{case} split at {ms} ms");
                }
                assert_eq!(primary.limit.load(Ordering::Acquire), s.real_end());
            });
        }
    }

    #[test]
    fn active_drain_rearms_before_starvation_inside_the_previous_assist_window() {
        for (rate, full) in [(46_000_000, false), (MOVIE, false), (90_000_000, false), (46_000_000, true)] {
            offline_dip(|s, file, jobs| {
                let start = 53_477_376;
                let primary = s.register_stream(start, s.real_end(), false, false).unwrap();
                s.start_measuring(&primary, file);
                s.window_full.store(full, Ordering::Relaxed);
                *s.last_supply_assist.lock().unwrap() = Some((0, 3_000));
                let mut started = None;
                for now in (6_000..=12_000).step_by(500) {
                    let position = start + 1 + (now - 6_000) * rate / 8_000;
                    // The diagnostic has no baseline until an underrun.
                    // Two real player heartbeats must suffice on their own.
                    primary.position.store(position, Ordering::Release);
                    s.cursor.store(position, Ordering::Release);
                    let report_at = now / 2_000 * 2_000;
                    let ahead = 2.6 - (report_at - 6_000) as f64 / 1_000.0
                        * (1.0 - rate as f64 / MOVIE as f64);
                    *s.player_reserve.lock().unwrap() = Some(playing_at(report_at, ahead));
                    s.assist_fill_at(now);
                    if let Ok(job) = jobs.try_recv() {
                        assert!(job.primary.as_ref().is_some_and(|p| Arc::ptr_eq(p, &primary)));
                        assert_eq!(job.region.start, primary.partition_end.load(Ordering::Acquire));
                        assert!(job.region.start > position);
                        assert!(job.region.limit.load(Ordering::Acquire) > job.region.start);
                        assert!(ahead > 0.0 && now + SETUP_MS + 120 < 12_214);
                        assert!(s.decoder_need.lock().unwrap().is_none());
                        started = Some(now);
                        break;
                    }
                }
                assert_eq!(started.is_some(), rate < MOVIE && !full, "rate={rate} full={full}");
                assert_eq!(s.supply_assists.load(Ordering::Acquire), u64::from(started.is_some()));
            });
        }
    }

    fn dip_pair(s: &Shared, split: u64, end: u64) -> (Arc<Region>, Arc<Region>) {
        let primary = s.register_stream(0, s.real_end(), false, false).unwrap();
        let helper = Arc::new(Region::supply_partition(split, end));
        primary.partition_end.store(split, Ordering::Release);
        primary.limit.store(split, Ordering::Release);
        s.streams.regions.lock().unwrap().push(helper.clone());
        *s.assist_partition.lock().unwrap() = Some(AssistPartition {
            primary: primary.clone(), helper: helper.clone(), old_limit: s.real_end(),
            old_partition: u64::MAX, epoch: 0, extra: None, independent: None,
        });
        (primary, helper)
    }

    #[test]
    fn starvation_and_measured_depletion_can_split_one_second_into_seek_settle() {
        for starved in [true, false] {
            offline_dip(|s, file, jobs| {
                let primary = s.register_stream(0, s.real_end(), false, false).unwrap();
                s.start_measuring(&primary, file);
                s.settle_until.store(4_000, Ordering::Release);
                primary.position.store(65_536, Ordering::Release);
                s.note_first_payload(&primary, 1_000);
                let report = |now, reserve| PlayerReserve {
                    ahead: (!starved).then_some(reserve), ..playing_at(now, reserve)
                };
                *s.decoder_need.lock().unwrap() = starved.then_some((0, 1_000));
                *s.player_reserve.lock().unwrap() = Some(report(1_000, 2.5));
                s.assist_fill_at(1_000);
                primary.position.store(65_536 + 5_740_000, Ordering::Release);
                s.assist_fill_at(1_999);
                assert!(jobs.try_recv().is_err(), "never split on a partial second");
                primary.position.store(65_536 + 5_750_000, Ordering::Release);
                *s.player_reserve.lock().unwrap() = Some(report(2_000, 1.5));
                s.assist_fill_at(2_000);
                let job = jobs.try_recv().expect("eligible before the speculative settle deadline");
                assert_eq!(job.region.start, primary.limit.load(Ordering::Acquire));
                assert!(job.demand && job.region.supply_assist);
            });
        }
    }

    #[test]
    fn third_lane_requires_proof_deficit_and_a_clean_host_then_yields_before_the_primary() {
        offline_dip(|s, _, jobs| {
            let split = 12 * BLOCK;
            let end = 30 * BLOCK;
            let (primary, helper) = dip_pair(s, split, end);
            let rate = 46_000_000 / 8;
            let mut probe = buffer::AssistProbe::new(rate, 120_000_000 / 8);
            primary.publish(rate / 2, &[1]);
            helper.publish(split + rate / 2, &[1]);
            *s.player_reserve.lock().unwrap() = Some(playing_at(1_500, 2.0));
            s.bitrate.store(120_000_000, Ordering::Release);
            s.assist_fill_at(1_500);
            assert!(jobs.try_recv().is_err(), "two sockets without proof");
            assert_eq!(probe.payload(1_000, 1, split, split + 1), buffer::AssistLink::Unknown);
            assert_eq!(probe.payload(1_500, 1 + rate / 2, split, split + 1 + rate / 2),
                buffer::AssistLink::Independent);
            s.confirm_independent(&helper, 0, probe);
            s.bitrate.store(MOVIE, Ordering::Release);
            s.assist_fill_at(1_500);
            assert!(jobs.try_recv().is_err(), "92 Mbps already covers 80 Mbps");
            s.bitrate.store(120_000_000, Ordering::Release);
            s.cool_until.store(u64::MAX, Ordering::Release);
            s.assist_fill_at(1_500);
            assert!(jobs.try_recv().is_err(), "recent pressure");
            s.cool_until.store(0, Ordering::Release);
            s.assist_fill_at(1_500);
            let third = jobs.try_recv().expect("measured 92 Mbps cannot cover 120 Mbps");
            assert_eq!(third.region.start, end);
            assert_eq!(primary.limit.load(Ordering::Acquire), split);
            assert_eq!(helper.limit.load(Ordering::Acquire), end);
            s.assist_fill_at(1_600);
            assert!(jobs.try_recv().is_err(), "no fourth media lane");
            assert_eq!(s.streams.regions.lock().unwrap().len(), CONN_CAP);
            let metadata = s.register_stream(110 * BLOCK, 111 * BLOCK, true, false).unwrap();
            assert!(metadata.metadata && third.region.cancel.cancelled());
            assert!(!primary.cancel.cancelled() && !helper.cancel.cancelled());
            assert_eq!(s.streams.regions.lock().unwrap().len(), CONN_CAP);
        });
    }

    #[test]
    fn independent_46_mbps_bodies_alternate_immediately_for_an_eleven_second_dip() {
        offline_dip(|s, file, jobs| {
            let split = 113_246_208;
            let (mut finished, mut peer) = dip_pair(s, split, 134_217_728);
            let rate = 46_000_000 / 8;
            let mut probe = buffer::AssistProbe::new(rate, MOVIE / 8);
            let first = split + 1;
            let front = split - 4_290_000;
            assert_eq!(probe.payload(13_799, front, split, first), buffer::AssistLink::Unknown);
            assert_eq!(probe.payload(14_299, front + rate / 2, split, first + rate / 2),
                buffer::AssistLink::Independent);
            s.confirm_independent(&peer, 0, probe);
            let mut now = 14_546;
            let mut overlap = 0;
            let mut hops = 0;
            peer.position.store(first + rate * 747 / 1_000, Ordering::Release);
            while now < 14_546 + 11_000 {
                let at = finished.partition_end.load(Ordering::Acquire);
                finished.position.store(at, Ordering::Release);
                s.cursor.store(at, Ordering::Release);
                *s.player_reserve.lock().unwrap() = Some(playing_at(now, 1.0));
                assert!(!s.wait_at_split(&finished, at), "idle at {at}");
                let next = peer.limit.load(Ordering::Acquire);
                let remaining = next - peer.position.load(Ordering::Acquire);
                let until_peer = remaining * 1_000 / rate;
                if hops == 0 { assert!((2_890..=2_910).contains(&until_peer)); }
                s.advance_partition(&finished, &file, 0, now);
                let job = jobs.try_recv().expect("next range must be issued at the seam");
                assert_eq!(job.region.start, next);
                assert_eq!(job.region.limit.load(Ordering::Acquire), next + 20 * BLOCK);
                assert!(job.primary.as_ref().is_some_and(|p| Arc::ptr_eq(p, &peer)));
                assert!(s.leapfrog(&finished, &file, 0, now).is_none(), "duplicate claim");
                assert_eq!(s.streams.regions.lock().unwrap().iter().filter(|r| active_lane(r)).count(), 2);
                // Conservatively charge the interrupted open-ended response
                // one cold setup. Subsequent ranges reach EOF and pay one RTT.
                let setup = if hops == 0 { SETUP_MS + 120 } else { 120 };
                assert!(until_peer > setup);
                let elapsed = until_peer.min(14_546 + 11_000 - now);
                overlap += elapsed.saturating_sub(setup);
                job.region.position.store(next + (until_peer - setup) * rate / 1_000, Ordering::Release);
                finished.cancel.cancel();
                s.finish_assist(&finished);
                finished = peer;
                peer = job.region;
                now += until_peer;
                hops += 1;
            }
            assert!(hops >= 5 && overlap >= 9_000, "hops={hops} overlap={overlap}");
            let at = finished.partition_end.load(Ordering::Acquire);
            finished.position.store(at, Ordering::Release);
            s.cursor.store(at, Ordering::Release);
            *s.player_reserve.lock().unwrap() = Some(playing_at(now, ASSIST_RESERVE_S));
            assert_eq!(s.next_partition(&finished, &file, 0, now).err(), Some("reserve-full"));
            *s.player_reserve.lock().unwrap() = Some(playing_at(now, 6.0));
            assert!(s.leapfrog(&finished, &file, 1, now).is_none(), "changed route");
            assert!(s.leapfrog(&finished, &file, 0, now).is_some(), "six seconds still needs filling");
            s.epoch.store(1, Ordering::Release);
            assert!(s.leapfrog(&finished, &file, 0, now).is_none(), "changed seek");
        });
    }

    #[test]
    fn a_helper_finishing_first_needs_a_resident_bridge_and_never_reopens_it() {
        offline_dip(|s, file, jobs| {
            let split = 40 * BLOCK;
            let end = split + BLOCK;
            let (primary, helper) = dip_pair(s, split, end);
            primary.position.store(split - 1, Ordering::Release);
            helper.position.store(end, Ordering::Release);
            s.cursor.store(split - 1, Ordering::Release);
            *s.player_reserve.lock().unwrap() = Some(playing_at(5_000, 1.0));
            s.confirm_independent(&helper, 0, buffer::AssistProbe::new(5_750_000, MOVIE / 8));
            assert!(s.leapfrog(&helper, &file, 0, 5_000).is_none(), "must not jump a hole");
            let mut committed = ResidentSpan::default();
            committed.push(Arc::new(vec![3; BLOCK as usize]));
            s.retain_passive_span(split, committed);
            let next = s.leapfrog(&helper, &file, 0, 5_000).unwrap().region;
            assert_eq!(next.start, end);
            helper.cancel.cancel();
            s.finish_assist(&helper);
            let mut prefix = ResidentSpan::default();
            prefix.push(Arc::new(vec![4; 65_536]));
            next.publish(end, &[4; 65_536]);
            assert!(s.cancel_shared_assist(&next, 0, 42, 0, 5_500, Some(prefix)));
            assert_eq!(primary.partition_end.load(Ordering::Acquire), split);
            let successor = jobs.try_recv().expect("handover must overlap the old primary");
            assert_eq!(successor.region.start, end + 65_536);
            assert!(!successor.region.supply_assist);
            assert_eq!(s.cached_continuation(split, s.real_end() - split, 1), None);
        });
    }

    #[test]
    fn a_drained_partition_reuses_the_same_connection_for_its_next_range() {
        use std::time::{Duration, Instant};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/movie", listener.local_addr().unwrap());
        let total = 128 * BLOCK;
        let split = 8 * BLOCK;
        let server = std::thread::spawn(move || {
            let (socket, _) = listener.accept().unwrap();
            drop(listener); // A reconnect cannot possibly satisfy the test.
            socket.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            socket.set_write_timeout(Some(Duration::from_secs(5))).unwrap();
            let mut reader = BufReader::new(socket);
            for (start, end) in [(split, 9 * BLOCK), (9 * BLOCK, 13 * BLOCK)] {
                let mut headers = String::new();
                while !headers.ends_with("\r\n\r\n") {
                    assert!(reader.read_line(&mut headers).unwrap() > 0);
                }
                assert!(headers.to_ascii_lowercase().contains(&format!("range: bytes={start}-{}\r\n", end - 1)));
                write!(reader.get_mut(), "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {start}-{}/{total}\r\nContent-Length: {}\r\nConnection: keep-alive\r\n\r\n",
                    end - 1, end - start).unwrap();
                for _ in 0..(end - start) / 65_536 {
                    reader.get_mut().write_all(&[7; 65_536]).unwrap();
                }
            }
        });
        offline_sized(&url, total, 32, |cache| {
            let s = &cache.shared;
            let policy = crate::origin::real_test_policy();
            crate::origin::install_test_policy(s.scope, policy.clone());
            s.assist_loopback.store(true, Ordering::Relaxed);
            s.req_gen.store(1, Ordering::Release);
            s.cursor.store(split - 1, Ordering::Release);
            s.startup.frame();
            let (send, receive) = std::sync::mpsc::channel();
            *s.offline_assists.lock().unwrap() = Some(send);
            let (primary, helper) = dip_pair(s, split, 9 * BLOCK);
            primary.position.store(split - 1, Ordering::Release);
            let probe = buffer::AssistProbe::new(BLOCK / 2, BLOCK);
            s.confirm_independent(&helper, 0, probe);
            let run = |job: AssistJob, ahead| {
                *s.player_reserve.lock().unwrap() = Some(playing_at(crate::origin::now_ms(), ahead));
                crate::transport::scoped_priority(1, || s.receive_stream_with_slice(job.region.clone(),
                    Instant::now(), None, job.generation, false, Some(AssistRequest { file: &job.file,
                        primary: job.primary.as_deref(), epoch: job.epoch, probe: job.probe }), None));
                assert_eq!(job.region.position.load(Ordering::Acquire), job.region.limit.load(Ordering::Acquire));
                s.finish_assist(&job.region);
            };
            run(AssistJob { region: helper, primary: Some(primary), file: s.validated_file().unwrap().file,
                generation: 1, epoch: 0, probe, demand: true }, 1.0);
            let next = receive.try_recv().expect("a completed helper should also advance");
            assert_eq!(next.region.start, 9 * BLOCK);
            run(next, ASSIST_RESERVE_S);
            assert!(receive.try_recv().is_err());
            assert_eq!(policy.charged_connections(crate::origin::key(&url.parse().unwrap())), 1);
            assert_eq!(s.fetched.load(Ordering::Acquire), 5 * BLOCK);
            assert_eq!(s.transport_retry_count.load(Ordering::Acquire), 0);
            crate::origin::remove_test_policy(s.scope);
        });
        server.join().unwrap();
    }

    #[test]
    fn shared_cap_keeps_all_5_047_296_bytes_including_the_partial_block() {
        offline_dip(|s, _, jobs| {
            let split = 49_283_072;
            let (primary, helper) = dip_pair(s, split, 70_254_592);
            let bytes: Vec<_> = (0..5_047_296).map(|i| (i % 251) as u8).collect();
            let through = split + bytes.len() as u64;
            let mut assembler = BlockAssembler::new(split, BLOCK);
            let mut at = split;
            for chunk in bytes.chunks(65_536) {
                assembler.push(chunk, |block, data| {
                    let bytes = Arc::new(data);
                    let _ = s.hot.lock().unwrap().insert(block, bytes, split / BLOCK, 64);
                });
                helper.publish(at, chunk);
                at += chunk.len() as u64;
            }
            let mut prefix = ResidentSpan::default();
            prefix.push(Arc::new(assembler.buf));
            assert_eq!(prefix.len() as u64, through % BLOCK);
            assert!(s.cancel_shared_assist(&helper, 0, 42, 0, 6_104, Some(prefix)));
            let successor = jobs.try_recv().expect("reserve the successor before the old body ends");
            assert!(!successor.region.supply_assist);
            assert!(!primary.cancel.cancelled());
            assert!(primary.position.load(Ordering::Acquire) < split);
            assert_eq!(successor.region.start, through);
            assert!(successor.region.demand_end.load(Ordering::Acquire) > through);
            s.finish_assist(&helper);
            assert!(helper.cancel.cancelled());
            assert_eq!(primary.partition_end.load(Ordering::Acquire), split);
            assert!(!primary.pending_window(split, 128 * BLOCK));
            assert_eq!(s.cached_run_end(split), Some(through));
            assert_eq!(s.resident_end(through, through + BLOCK), through);
            assert_eq!(s.read_cached_span(split, through - split).unwrap(), bytes);
            s.cursor.store(split, Ordering::Release);
            primary.position.store(split, Ordering::Release);
            assert!(!s.wait_at_split(&primary, split));
            assert_eq!(s.cached_continuation(split, s.real_end() - split, 1), None);
            assert_eq!(s.lowest_stream_gap(through), through);
            assert_eq!(s.eager_start(through - 1, through + BLOCK, false, 1), Some(through));
            let (next, created) = s.register_stream_created(through, s.real_end(), false, false, false).unwrap();
            assert!(!created && Arc::ptr_eq(&next, &successor.region));
            assert!(s.cached_continuation(split, s.real_end() - split, 1).is_none());
            assert!(jobs.try_recv().is_err());
            let cool = s.assist_cooldown.lock().unwrap().unwrap();
            assert!(cool.active(42, 0, 66_103));
            assert!(!cool.active(42, 0, 66_104));
        });
    }

    #[derive(Clone, Copy, PartialEq, Eq)]
    enum Trial { Single, LowThreshold, Forecast }

    #[derive(Debug, Default)]
    struct Trace {
        first_assist: Option<(u64, f64)>,
        assists: usize,
        peak: usize,
        setups: usize,
        stalls: usize,
        wait_ms: u64,
        lowest_ms: u64,
        transferred: u64,
    }

    /// Simulated clock, no sockets or sleeps. An independently rate-limited
    /// helper can add bandwidth. It contributes no playable bytes until the
    /// primary reaches the split. Charge setup both for the bounded helper
    /// and for the next ordinary response after the two ranges finish.
    fn trace(reserve_ms: u64, dip: bool, trial: Trial) -> Trace {
        let total = 2_000 * BLOCK;
        let initial = MOVIE / 8 * reserve_ms / 1_000;
        let mut result = Trace { lowest_ms: reserve_ms, peak: 1, setups: 1, ..Trace::default() };
        let mut primary = Arc::new(crate::streaming::Region::new(0, total, false));
        let mut sample = AssistSample::default();
        let mut helper: Option<(u64, u64, u64)> = None; // ready, position, exclusive end
        let mut last_assist = None;
        let mut ready = 0;
        let mut position = initial;
        let mut played = 0;
        let mut missed = 0;
        let mut stalled = false;
        let mut report = PlayerReserve {
            epoch: 1, observed_ms: 0, ahead: None, paused: false, seeking: false,
        };
        for now in (0..18_000).step_by(STEP_MS as usize) {
            let rate = if dip && (2_000..13_000).contains(&now) { 46_000_000 } else { MOVIE };
            let bytes = rate * STEP_MS / 8_000;
            let mut limit = primary.limit.load(Ordering::Acquire);
            let contiguous = if position == limit { helper.unwrap().1 } else { position };
            if now % 2_000 == 0 {
                report.observed_ms = now;
                report.ahead = Some((contiguous - played) as f64 / (MOVIE / 8) as f64);
            }
            if trial != Trial::Single && helper.is_none() && now >= ready && now % 500 == 0 {
                primary.position.store(position, Ordering::Release);
                let ahead = report.ahead.unwrap();
                let low = report.can_assist(now, 1, 0, true, false, false);
                let decision = if trial == Trial::LowThreshold {
                    // Former admission rule: start the rate window only
                    // after the player drops to three seconds.
                    if low {
                        sample.short_rate(1, now, 0, &primary, 10e6)
                            .map(|_| AssistDecision { predicted: None, stalled: false })
                    } else { sample = AssistSample::default(); None }
                } else {
                    sample.player_shortage(&primary, AssistObservation {
                        now, report, combined: ahead, average: 10e6, required: 10e6, setup_ms: SETUP_MS,
                        low, starved: false, recently_helped: recent_assist(last_assist, 1, now),
                    })
                };
                if let Some(decision) = decision {
                    let stride = assist_stride(MOVIE);
                    limit = assist_split(&primary, position, total, stride, decision.predicted, decision.stalled);
                    let end = (limit + 2 * stride).min(position + bytes_for_seconds(MOVIE, ASSIST_AHEAD_S));
                    let end = missing_assist_end(limit, end, total, |_| false).unwrap();
                    assert!(position < limit && limit < end);
                    primary.limit.store(limit, Ordering::Release);
                    result.first_assist.get_or_insert((now, ahead));
                    last_assist = Some((1, now));
                    result.assists += 1;
                    result.setups += 1;
                    result.peak = result.peak.max(2);
                    helper = Some((now + SETUP_MS, limit, end));
                }
            }
            if now >= ready {
                let amount = bytes.min(limit - position);
                position += amount;
                result.transferred += amount;
            }
            if let Some((at, offset, end)) = &mut helper {
                if now >= *at {
                    let amount = bytes.min(*end - *offset);
                    *offset += amount;
                    result.transferred += amount;
                }
                if position == limit && *offset == *end {
                    position = *end;
                    primary = Arc::new(crate::streaming::Region::new(position, total, false));
                    helper = None;
                    sample = AssistSample::default();
                    ready = now + STEP_MS + SETUP_MS;
                    result.setups += 1;
                }
            }
            let through = if position == limit { helper.unwrap().1 } else { position };
            let consumed = (through - played).min(MOVIE * STEP_MS / 8_000);
            let wait = MOVIE * STEP_MS / 8_000 - consumed;
            if wait > 0 && !stalled { result.stalls += 1; }
            stalled = wait > 0;
            missed += wait;
            played += consumed;
            result.lowest_ms = result.lowest_ms.min((through - played) * 8_000 / MOVIE);
        }
        assert!(helper.is_none(), "useful work must finish before the end of the trace");
        assert_eq!(initial + result.transferred, position, "overlap or a missing range");
        result.wait_ms = missed * 8_000 / MOVIE;
        result
    }

    #[test]
    fn eleven_second_80_46_80_dip_with_a_one_second_setup() {
        let single = trace(4_000, true, Trial::Single);
        let late = trace(4_000, true, Trial::LowThreshold);
        let helped = trace(4_000, true, Trial::Forecast);
        assert_eq!(single.stalls, 1);
        assert_eq!(single.wait_ms, 675);
        let (at, reserve) = helped.first_assist.unwrap();
        assert_eq!(at, 4_000, "first complete heartbeat of the dip");
        assert!(reserve > 3.0, "start before the old player threshold");
        assert_eq!(late.first_assist.unwrap().0, at + 4_000);
        assert!(late.wait_ms > helped.wait_ms);
        assert_eq!((helped.stalls, helped.wait_ms), (0, 0), "{helped:?}");
        assert!(helped.lowest_ms > 0);
        assert_eq!((helped.assists, helped.peak, helped.setups), (1, 2, 3));
    }

    #[test]
    fn a_single_slow_second_with_flat_reserve_waits_for_a_measured_drain() {
        for observed in [2_000, 3_000] {
            let primary = Arc::new(Region::new(0, 512 * BLOCK, false));
            let mut sample = AssistSample::default();
            let mut tick = |now, report_at, position, ahead| {
                primary.position.store(position, Ordering::Release);
                sample.player_shortage(&primary, AssistObservation {
                    now, report: playing_at(report_at, ahead), combined: ahead,
                    average: 10e6, required: 10e6, setup_ms: SETUP_MS, low: true,
                    starved: false, recently_helped: false,
                })
            };
            assert!(tick(2_000, 2_000, 40_000_000, 2.0).is_none());
            // Neither reusing the last heartbeat nor a new, unchanged
            // heartbeat constitutes a decoder wait.
            assert!(tick(3_000, observed, 45_750_000, 2.0).is_none());
            let decision = tick(4_000, 4_000, 51_500_000, 1.15).expect("falling reserve");
            let forecast = decision.predicted.expect("use the measured tail instead of a fixed stride");
            assert_eq!(forecast.rate, 5_750_000.0);
            assert!(forecast.tail_bytes > assist_stride(MOVIE));
        }
    }

    #[test]
    fn shorter_starting_reserves_reduce_wait_without_repeated_splits() {
        for start in [2_000, 2_500, 3_000, 3_500] {
            let single = trace(start, true, Trial::Single);
            let helped = trace(start, true, Trial::Forecast);
            assert!(helped.wait_ms < single.wait_ms, "{start}: {single:?} vs {helped:?}");
            assert!(helped.stalls <= single.stalls);
            assert_eq!(helped.assists, 1);
            assert_eq!(helped.setups, 3, "{start}: {helped:?}");
            assert!(helped.transferred > single.transferred, "{start}: {single:?} vs {helped:?}");
        }
        assert!(recent_assist(Some((1, 0)), 1, 9_999));
        assert!(!recent_assist(Some((1, 0)), 1, 10_000));
        assert!(!recent_assist(Some((1, 0)), 2, 1));
    }

    #[test]
    fn healthy_or_well_buffered_playback_keeps_its_one_connection() {
        for (start, dip) in [(2_000, false), (10_000, false), (20_000, true), (30_000, true)] {
            let result = trace(start, dip, Trial::Forecast);
            assert_eq!(result.wait_ms, 0);
            assert_eq!((result.assists, result.peak, result.setups), (0, 1, 1));
            assert_eq!(result.lowest_ms, start - if dip { 4_675 } else { 0 });
        }
    }

    #[test]
    fn a_stalled_first_body_hands_off_at_the_first_missing_byte() {
        let start = 40 * BLOCK + 17;
        let total = 256 * BLOCK;
        let region = Arc::new(crate::streaming::Region::new(start, total, false));
        let mut sample = AssistSample::default();
        assert!(sample.shortage(1, 3_000, 0, &region, 10e6, AssistDemand::Starved).is_none());
        assert_eq!(sample.shortage(1, 6_000, 0, &region, 10e6, AssistDemand::Starved), Some(0.0));
        assert_eq!(assist_split(&region, start, total, assist_stride(MOVIE), None, true), start);
        let mut unconfirmed = AssistSample::default();
        for now in [3_000, 6_000, 9_000] {
            assert!(unconfirmed.short_rate(1, now, 0, &region, 10e6).is_none());
        }
        let payload = vec![37; 65_536];
        region.publish(start, &payload);
        let split = start + payload.len() as u64;
        let now = crate::origin::now_ms() + 1_100;
        let report = PlayerReserve { epoch: 1, observed_ms: now, ahead: None, paused: false, seeking: false };
        let decision = AssistSample::default().player_shortage(&region, AssistObservation {
            now, report, combined: 0.0, required: 10e6, average: 10e6, setup_ms: SETUP_MS,
            low: true, starved: true, recently_helped: false,
        }).unwrap();
        assert!(decision.stalled, "an explicit wait plus a silent second has no useful tail");
        assert_eq!(assist_split(&region, split, total, assist_stride(MOVIE), None, true), split);
        let (from, span) = handoff_prefix(&region, start + 11, split).unwrap().unwrap();
        assert_eq!(from, start + 11);
        assert_eq!(from + span.len() as u64, split);
        let mut bytes = vec![0; span.len()];
        assert_eq!(span.read(0, &mut bytes), bytes.len());
        assert_eq!(bytes, &payload[11..]);
        assert!(handoff_prefix(&region, split, split).unwrap().is_none());
        assert!(handoff_prefix(&region, start, split + 1).is_none(), "unpublished byte");
    }

    #[test]
    fn ranges_stop_before_the_first_cached_span_and_preserve_fixed_ownership() {
        let total = 256 * BLOCK + 7;
        let start = 40 * BLOCK;
        let split = 52 * BLOCK;
        let primary = crate::streaming::Region::new(start, total, false);
        primary.limit.store(split, Ordering::Release);
        assert_eq!(assist_split(&primary, start + BLOCK, total, assist_stride(MOVIE), None, false), split);
        let end = |at, last| missing_assist_end(at, last, total, |b| (56..=58).contains(&b));
        assert_eq!(end(split, 70 * BLOCK), Some(56 * BLOCK));
        assert_eq!(end(56 * BLOCK, 70 * BLOCK), None, "never skip a cached island");
        assert_eq!(end(split, split + BLOCK - 1), None);
        assert_eq!(end(split, split + BLOCK + 7), Some(split + BLOCK));
        assert_eq!(end(250 * BLOCK, u64::MAX), Some(total));
        assert_eq!(end(total, u64::MAX), None);
        assert_eq!(align_up(u64::MAX), u64::MAX);
    }

    #[test]
    fn only_a_verified_file_and_exact_range_can_feed_a_partition() {
        let url = "https://cdn.invalid/media/a?signature=first";
        let fresh = "https://cdn.invalid/media/a?signature=second";
        assert_ne!(assist_identity(url, false), assist_identity(fresh, false));
        assert_eq!(assist_identity(url, true), assist_identity(fresh, true));
        assert_ne!(assist_identity(url, true), assist_identity("https://cdn.invalid/media/b", true));
        assert!(exact_assist_range("bytes 32-63/128", 32, 64, 128, Some(32)));
        assert!(exact_assist_range("BYTES 32-63/128", 32, 64, 128, None));
        for bad in ["bytes 31-63/128", "bytes 32-64/128", "bytes 32-63/129",
            "bytes 32-63/*", "bytes 32-63/1/128", "bytes */128", "items 32-63/128"] {
            assert!(!exact_assist_range(bad, 32, 64, 128, Some(32)), "{bad}");
        }
        assert!(!exact_assist_range("bytes 32-63/128", 32, 64, 128, Some(31)));
        assert!(!exact_assist_range("bytes 32-63/48", 32, 64, 48, Some(32)));
        assert!(!exact_assist_range("bytes 0-0/128", 0, 0, 128, None));
    }

    #[test]
    fn full_player_empty_helper_and_recovery_never_split_a_healthy_body() {
        let region = Arc::new(crate::streaming::Region::new(0, 512 * BLOCK, false));
        let mut sample = AssistSample::default();
        let mut check = |now, player, helper, position| {
            region.position.store(position, Ordering::Release);
            let report = PlayerReserve { epoch: 1, observed_ms: now, ahead: Some(player),
                paused: false, seeking: false };
            sample.player_shortage(&region, AssistObservation {
                now, report, combined: player + helper, average: 10e6, required: 10e6,
                setup_ms: SETUP_MS, low: report.can_assist(now, 1, 0, true, false, false),
                starved: false, recently_helped: false,
            }).is_some()
        };
        for now in (0..=8_000).step_by(500) {
            assert!(!check(now, 10.0, 0.0, BLOCK));
        }
        assert!(!check(10_000, 2.0, 8.0, BLOCK));
        assert!(!check(11_500, 2.0, 6.0, BLOCK));
        // The last half-second delivered at the movie's rate. The older
        // two-second window still looks slow and the reserve is low.
        assert!(!check(12_000, 1.0, 0.0, BLOCK + 5_000_000));
        assert_eq!(region.limit.load(Ordering::Acquire), 512 * BLOCK);
    }

    #[test]
    fn setup_loses_to_a_recovered_primary_only_while_it_can_still_continue() {
        let split = 8 * BLOCK;
        let region = crate::streaming::Region::new(0, 256 * BLOCK, false);
        region.partition_end.store(split, Ordering::Release);
        region.limit.store(split, Ordering::Release);
        region.position.store(BLOCK, Ordering::Release);
        assert!(recovered_before_body(&region, split, Some(10_000_000), 10e6));
        assert!(!recovered_before_body(&region, split, None, 10e6));
        assert!(!recovered_before_body(&region, split, Some(5_750_000), 10e6));
        assert!(!recovered_before_body(&region, split + BLOCK, Some(20_000_000), 10e6));
        region.position.store(split, Ordering::Release);
        assert!(!recovered_before_body(&region, split, Some(20_000_000), 10e6));
    }

    #[test]
    fn brief_silence_recovers_but_a_sustained_scene_deficit_qualifies_early() {
        let region = Arc::new(crate::streaming::Region::new(0, 512 * BLOCK, false));
        let mut sample = AssistSample::default();
        let mut tick = |now, position, combined, required| {
            region.position.store(position, Ordering::Release);
            let report = PlayerReserve { epoch: 1, observed_ms: now, ahead: Some(combined),
                paused: false, seeking: false };
            sample.player_shortage(&region, AssistObservation {
                now, report, combined, average: 10e6, required, setup_ms: SETUP_MS,
                low: report.can_assist(now, 1, 0, true, false, false),
                starved: false, recently_helped: false,
            })
        };
        assert!(tick(0, 0, 4.5, 10e6).is_none());
        assert!(tick(500, 0, 4.0, 10e6).is_none());
        assert!(tick(1_000, 10_000_000, 4.5, 10e6).is_none());
        // The socket sustains the movie average, but the next scene
        // needs 128 Mbps and the playable reserve is falling.
        let decision = tick(3_000, 30_000_000, 3.75, 16e6).unwrap();
        assert!(decision.predicted.is_some() && !decision.stalled);
    }

    #[test]
    fn exhausted_append_allowance_counts_only_usable_unplayed_blocks() {
        let dir = std::env::temp_dir().join(format!("nvp-dip-cold-{}", std::process::id()));
        let cold = Cold::open(dir.to_str().unwrap(), 4 * BLOCK);
        let hot = Mutex::new(Hot::new(52));
        let bytes = Arc::new(vec![7; BLOCK as usize]);
        let capacity = |b| cold.ahead_storage(&hot, b * BLOCK, 52, 4 * BLOCK, 384 * BLOCK);
        assert_eq!(capacity(40), 55 * BLOCK);
        assert!(!cold.put_span_until(3 * BLOCK, &bytes, 0), "denied history");
        assert_eq!(cold.writable_bytes(), 4 * BLOCK, "denial did not spend the tier");
        assert!(cold.put(3, &bytes));
        assert!(!cold.has_complete(3, BLOCK / 2));
        assert!(cold.has_complete(3, BLOCK));
        assert!(!cold.put_span_until(4 * BLOCK, &bytes, BLOCK));
        assert_eq!(cold.writable_until(BLOCK), 0);
        assert_eq!(cold.writable_bytes(), 3 * BLOCK);
        assert!(hot.lock().unwrap().insert(41, bytes.clone(), 40, 100).is_none());
        for block in [42, 43, 45] {
            assert!(cold.put(block, &bytes));
        }
        assert_eq!(cold.writable_bytes(), 0);
        assert!(!cold.put(46, &bytes));
        assert_eq!(cold.written.load(Ordering::Relaxed), 4 * BLOCK);
        assert_eq!(capacity(40), 53 * BLOCK, "history and the island after the hole are excluded");
        assert!(hot.lock().unwrap().insert(42, bytes.clone(), 40, 100).is_none());
        assert_eq!(capacity(40), 53 * BLOCK, "a RAM mirror adds no extra disk credit");
        assert!(hot.lock().unwrap().insert(44, bytes, 40, 100).is_none());
        assert_eq!(capacity(40), 54 * BLOCK, "the gap has closed");
        assert_eq!(capacity(50), 51 * BLOCK, "five seconds of RAM after passing the disk run");
        let mut tight = Hot::new(4);
        for b in 40..44 {
            assert!(tight.insert(b, Arc::new(vec![7; BLOCK as usize]), 40, 4).is_none());
        }
        tight.make_room_for_unmirrored(&cold, 40, 44);
        assert!(tight.insert_window(44, Arc::new(vec![8; BLOCK as usize]), 40, 44).is_none());
        assert_eq!(tight.len(), 4);
        assert!(tight.get(40).is_some() && tight.get(41).is_some() && tight.get(44).is_some());
        assert!(tight.get(43).is_none() && cold.has(43));
        cold.set_budget(2 * BLOCK);
        cold.set_budget(16 * BLOCK);
        assert_eq!(cold.writable_bytes(), 0);
        assert_eq!(cold.budget.load(Ordering::Relaxed), 2 * BLOCK);
        assert_eq!(hot.lock().unwrap().cap, 52);
        drop(cold);
        std::fs::remove_dir(dir).unwrap();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Write};

    include!("confirmed_length_tests.rs");

    #[test]
    fn a_seek_get_and_its_player_commit_share_one_admission_in_either_order() {
        check_seek_admission(false);
    }

    #[test]
    fn seek_commit_while_waiting_for_a_shared_transfer_slot() {
        // The transfer directory and admission counters are process-wide.
        // Isolate the real kernel locks from every other test in this binary.
        if std::env::var_os("NVP_SEEK_SLOT_TEST_CHILD").is_some() {
            return check_seek_admission(true);
        }
        let root = std::env::temp_dir().join(format!("nvp-seek-slots-{}", std::process::id()));
        std::fs::create_dir(&root).unwrap();
        let output = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "cache::tests::seek_commit_while_waiting_for_a_shared_transfer_slot", "--nocapture"])
            .env("NVP_SEEK_SLOT_TEST_CHILD", "1").env("NVP_TRANSFER_SLOT_DIR", &root)
            .env_remove("NVP_ORIGIN_PROXY").output().unwrap();
        let ran = root.join("playback-waiting").is_file();
        std::fs::remove_dir_all(root).unwrap();
        assert!(ran && output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    }

    fn check_seek_admission(shared_slots: bool) {
        use super::playback_regressions::{loopback_media_get, offline_owned};
        use std::time::{Duration, Instant};
        // The 92-second reproduction and a VBR cue over a GiB from
        // the proportional estimate in the long playback trace.
        let (total, duration, target, start) = if shared_slots {
            (920_000_000, 92.0, 76.0_f64, 760_000_000)
        } else {
            (100 * 1024 * BLOCK, 10_606.944, 2145.429, 20_615_193_075)
        };
        let cue = target.floor();
        for commit_first in [false, true] {
            let origin = VirtualOrigin::start(total, Duration::ZERO, 8 * BLOCK);
            let url = format!("http://127.0.0.1:{}/media.mkv", origin.port);
            offline_owned(&url, total, 32, |cache| {
                let s = &cache.shared;
                let policy = crate::origin::real_test_policy();
                crate::origin::install_test_policy(s.scope, policy.clone());
                cache.seed_rate(duration);
                *s.index.lock().unwrap() = Some(Arc::new(SeekIndex {
                    times: vec![0., 6., 12., cue - 3., cue, cue + 4., duration - 8., duration - 4.],
                    bytes: vec![0, 60 * BLOCK, 120 * BLOCK, start - 24 * BLOCK, start,
                        start + 40 * BLOCK, total - 72 * BLOCK, total - 36 * BLOCK],
                    total, duration_s: Some(duration),
                }));
                let owner = s.next_conn.fetch_add(1, Ordering::Relaxed) + 1;
                assert_eq!(s.begin_request(0, owner).0, 1);
                assert_eq!(s.begin_request(BLOCK, owner).0, 2);
                s.cursor.store(120 * BLOCK, Ordering::Release);
                s.read_pos.store(120 * BLOCK, Ordering::Release);
                cache.first_frame();

                // Park the real pump after its fence snapshot and before a dial.
                let host = crate::origin::key(&url.parse().unwrap());
                let mut leases = Vec::new();
                let mut permits = Vec::new();
                for _ in 0..4 {
                    if shared_slots {
                        leases.push(crate::transfer_slots::acquire(crate::transport::Priority::PLAYBACK,
                            || false).unwrap().unwrap());
                    } else {
                        permits.push(policy.acquire_connection(s.scope, host, 2, 2, || false).unwrap());
                    }
                }
                let before = crate::origin::seek_fence();
                let commit = || cache.commit_seek(crate::origin::new_seek_fence(), Some(target), None);
                if commit_first { commit(); }
                let (client, server) = loopback_media_get(start);
                let proxy = s.clone();
                let worker = std::thread::spawn(move || proxy.serve(server));
                let mut reply = BufReader::new(client);
                let mut headers = String::new();
                while !headers.ends_with("\r\n\r\n") {
                    assert!(reply.read_line(&mut headers).unwrap() > 0);
                }
                assert!(headers.starts_with("HTTP/1.1 206 Partial Content\r\n"));
                // A shared-slot waiter holds the exclusive playback-waiting
                // marker. The marker replaces a timing guess after the 206.
                let waiting = || if shared_slots { !crate::transfer_slots::room_with_idle(true) }
                    else { policy.foreground_waiting(s.scope, 2) };
                let deadline = Instant::now() + Duration::from_secs(2);
                while s.socket_budget.live() == 0 || !waiting() {
                    assert!(Instant::now() < deadline, "generation 3 never reached slot admission");
                    std::thread::yield_now();
                }
                assert_eq!(s.req_gen.load(Ordering::Acquire), 3);
                assert_eq!(policy.charged_connections(host), 0);
                assert_eq!(policy.held_connections_for(host), if shared_slots { 1 } else { 4 });
                // Only the isolated process can assert a global fence delta.
                if shared_slots { assert_eq!(crate::origin::seek_fence(), before + 1); }
                if !commit_first { commit(); }
                if shared_slots { drop(leases.pop()); } else { drop(permits.pop()); }
                let mut body = [0; 65536];
                reply.read_exact(&mut body).expect("premature EOF on the only live seek GET");
                assert!(body.iter().enumerate().all(|(i, b)| *b == ((start + i as u64) % 251) as u8));
                assert!(s.owns_playhead(3));
                assert!(s.committed_seek.lock().unwrap().is_none());
                if shared_slots { assert_eq!(cache.stats_json()["origin_cancelled_before_send"], 0); }
                assert_eq!(policy.charged_connections(host), 1);
                assert_eq!(origin.fetches().iter().map(|f| f.1).collect::<Vec<_>>(), [start]);

                // Only a subsequent real seek should end the open response.
                {
                    let _gate = s.request_gate.lock().unwrap();
                    assert_eq!(s.begin_request(total / 2, 3), (4, SeekAction::Seek));
                }
                std::io::copy(&mut reply, &mut std::io::sink()).unwrap();
                worker.join().unwrap().unwrap();
                crate::origin::remove_test_policy(s.scope);
            });
        }
    }

    #[test]
    fn preheated_unaligned_chapter_serves_two_local_requests_without_a_second_get() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 1_000_000_000);
        let url = format!("http://127.0.0.1:{}/chapters.mp4", origin.port);
        Cache::with_preheat_fixture(&url, |cache| {
            let s = &cache.shared;
            cache.player_reserve(Some(15.0), false, false, true, true);
            let start = 40 * BLOCK + 17;
            let len = 2 * BLOCK + 3 * BLOCK / 4;
            let end = start + len;
            assert!(s.cold.put_span(start - 17, &[42; 9]));
            cache.preheat_range(40.25, 2.5).unwrap();
            assert!(s.run_preheat());
            assert!(!s.run_preheat());
            let fetches = origin.fetches();
            assert_eq!(fetches.len(), 1);
            assert_eq!((fetches[0].1, fetches[0].2), (start, len));
            assert_eq!(s.cold.written.load(Ordering::Acquire), len + 9);
            assert_eq!(s.hot.lock().unwrap().len(), 0);
            assert_eq!(s.resident_end(start, total), end);
            assert!(s.cold.has_byte(start - 17), "unrelated partial page was lost");
            assert!(!s.cold.has_byte(start - 1) && !s.cold.has_byte(end));
            assert_eq!(cache.preheat_range(40.25, 2.5), Err("already-cached"));
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let mut reader = BufReader::new(std::net::TcpStream::connect(listener.local_addr().unwrap()).unwrap());
            reader.get_ref().set_read_timeout(Some(std::time::Duration::from_secs(5))).unwrap();
            let (conn, _) = listener.accept().unwrap();
            std::thread::scope(|scope| {
                let server = scope.spawn(|| s.serve(conn));
                for (offset, headers) in [(0, "X-Nvp-Cache-Only: 1"), (31, "Connection: close")] {
                    let at = start + offset;
                    write!(reader.get_mut(), "GET /stream HTTP/1.1\r\nHost: local\r\nRange: bytes={at}-{}\r\n{headers}\r\n\r\n",
                        end - 1).unwrap();
                    let (status, range, body) = read_http_response(&mut reader);
                    assert!(status.contains("206"));
                    assert_eq!(range, Some(format!("bytes {at}-{}/{total}", end - 1)));
                    assert_eq!(body.len() as u64, end - at);
                    assert!(body.iter().enumerate().all(|(i, &v)| v == ((at + i as u64) % 251) as u8));
                }
                server.join().unwrap().unwrap();
            });
            assert!(s.cold.hits() >= 2 * (len / CLIENT_READ_BYTES as u64));
            assert_eq!(origin.fetches().len(), 1);
            assert!(s.stream_threads.lock().unwrap().is_empty());
        });
    }

    #[test]
    fn one_client_buffer_reads_many_noncontiguous_disk_pages_byte_for_byte() {
        super::playback_regressions::offline_sized("offline://media/read.mkv", 64 * BLOCK, 32, |cache| {
            let s = &cache.shared;
            let pattern = |at: u64| ((at ^ (at >> 17)) % 251) as u8;
            for block in [7, 5, 6, 8] {
                let bytes: Vec<u8> = (0..BLOCK).map(|i| pattern(block * BLOCK + i)).collect();
                assert!(s.cold.put(block, &bytes));
            }
            let mut buf = vec![0; CLIENT_READ_BYTES];
            let allocation = buf.as_ptr();
            let mut at = 5 * BLOCK + 111;
            let end = 9 * BLOCK - 13;
            let mut pieces = 0;
            while at < end {
                let want = buf.len().min((end - at) as usize);
                let n = s.read_at(at, &mut buf[..want], 0, false, false, None).unwrap();
                assert!(n > 0 && n <= want);
                assert_eq!(buf.as_ptr(), allocation);
                assert!(buf[..n].iter().enumerate().all(|(i, &v)| v == pattern(at + i as u64)));
                at += n as u64;
                pieces += 1;
            }
            assert!(pieces > 12);
            assert_eq!(s.cold.hits(), pieces);
            assert_eq!(s.socket_budget.peak(), 0);
        });
    }

    #[test]
    fn preheat_interrupts_a_blocked_body_and_discards_short_or_pressured_responses() {
        use std::time::{Duration, Instant};
        for case in ["commit", "reserve", "short", "429", "503", "wrong-range"] {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let url = format!("http://{}/preheat", listener.local_addr().unwrap());
            listener.set_nonblocking(true).unwrap();
            Cache::with_preheat_fixture(&url, |cache| {
                let s = &cache.shared;
                cache.player_reserve(Some(18.0), false, false, true, true);
                cache.preheat_range(30.0, 2.5).unwrap();
                let job = s.preheats.lock().unwrap().front().unwrap().clone();
                let (done, finished) = std::sync::mpsc::channel();
                std::thread::scope(|scope| {
                    scope.spawn(|| done.send(s.run_preheat()).unwrap());
                    let deadline = Instant::now() + Duration::from_secs(3);
                    let mut stream = loop {
                        match listener.accept() {
                            Ok((stream, _)) => break stream,
                            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                                assert!(Instant::now() < deadline, "missing preheat GET for {case}");
                                std::thread::yield_now();
                            }
                            Err(e) => panic!("preheat listener: {e}"),
                        }
                    };
                    stream.set_nonblocking(false).unwrap();
                    stream.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
                    let mut rd = BufReader::new(stream.try_clone().unwrap());
                    loop {
                        let mut line = String::new();
                        assert_ne!(rd.read_line(&mut line).unwrap(), 0);
                        if line == "\r\n" { break; }
                    }
                    if matches!(case, "429" | "503") {
                        write!(stream, "HTTP/1.1 {case} Busy\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
                    } else {
                        let start = job.start + u64::from(case == "wrong-range");
                        write!(stream, "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes {start}-{}/{}\r\nConnection: close\r\n\r\nx",
                            job.end - job.start, job.end - 1, s.real_end()).unwrap();
                        if matches!(case, "commit" | "reserve") {
                            let deadline = Instant::now() + Duration::from_secs(3);
                            while s.fetched.load(Ordering::Acquire) == 0 {
                                assert!(Instant::now() < deadline, "body did not start");
                                std::thread::yield_now();
                            }
                            if case == "commit" {
                                cache.commit_seek(crate::origin::new_seek_fence(), Some(50.), None);
                            } else { cache.player_reserve(Some(9.5), false, false, true, true); }
                            assert!(job.cancel.cancelled());
                        } else { let _ = stream.shutdown(std::net::Shutdown::Write); }
                    }
                    assert!(finished.recv_timeout(Duration::from_secs(2)).expect("blocked preheat did not stop"));
                });
                if matches!(case, "429" | "503") {
                    assert!(s.cool_until.load(Ordering::Acquire) >= now_secs() + 55);
                    assert!(job.cancel.cancelled());
                    assert!(cache.preheat_range(70., 2.5).is_err());
                }
                assert!(s.preheats.lock().unwrap().is_empty());
                assert_eq!(s.cold.written.load(Ordering::Acquire), 0);
                assert!(!s.cold.has_byte(job.start));
                assert!(s.origin_reason.lock().unwrap().is_none());
            });
        }
    }

    fn read_http_response(reader: &mut BufReader<std::net::TcpStream>)
        -> (String, Option<String>, Vec<u8>) {
        use std::io::Read as _;
        let mut status = String::new();
        assert!(reader.read_line(&mut status).unwrap() > 0, "response status");
        let (mut length, mut content_range) = (0usize, None);
        loop {
            let mut line = String::new();
            assert!(reader.read_line(&mut line).unwrap() > 0, "response header");
            let trimmed = line.trim_end();
            if trimmed.is_empty() { break; }
            let low = trimmed.to_ascii_lowercase();
            if let Some(value) = low.strip_prefix("content-length:") {
                length = value.trim().parse().unwrap();
            } else if let Some(value) = low.strip_prefix("content-range:") {
                content_range = Some(value.trim().to_string());
            }
        }
        let mut body = vec![0; length];
        reader.read_exact(&mut body).unwrap();
        (status.trim_end().to_string(), content_range, body)
    }

    #[test]
    fn cache_only_reads_serve_resident_bytes_without_origin_or_playhead() {
        let total = 400 * BLOCK;
        let (cache, origin, dir) = hang_regression_cache("cache-only", total);
        let shared = &cache.shared;
        let pattern = |at: u64| (at % 251) as u8;
        for block in [100u64, 101] {
            let bytes: Vec<u8> = (0..BLOCK).map(|i| pattern(block * BLOCK + i)).collect();
            shared.hot.lock().unwrap().insert(block, Arc::new(bytes), 0, 128);
        }
        // Let any open-time probes settle so the count below is only ours.
        let mut requests = origin.requests.lock().unwrap().len();
        for _ in 0..20 {
            std::thread::sleep(std::time::Duration::from_millis(50));
            let now = origin.requests.lock().unwrap().len();
            if now == requests { break; }
            requests = now;
        }
        let generation = shared.req_gen.load(Ordering::Relaxed);
        let cursor = shared.cursor.load(Ordering::Relaxed);
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        std::thread::scope(|scope| {
            let server = scope.spawn(|| {
                let (conn, _) = listener.accept().unwrap();
                shared.serve(conn).unwrap();
            });
            let stream = std::net::TcpStream::connect(address).unwrap();
            stream.set_read_timeout(Some(std::time::Duration::from_secs(5))).unwrap();
            let mut reader = BufReader::new(stream);
            let ask = |reader: &mut BufReader<std::net::TcpStream>, first: u64, last: u64| {
                write!(reader.get_mut(), "GET /media HTTP/1.1\r\nHost: x\r\nRange: bytes={first}-{last}\r\n\
                    X-Nvp-Cache-Only: 1\r\n\r\n").unwrap();
                reader.get_mut().flush().unwrap();
                read_http_response(reader)
            };

            let first = 100 * BLOCK + 10;
            let (status, range, body) = ask(&mut reader, first, first + 999);
            assert!(status.contains("206"), "{status}");
            assert_eq!(range.as_deref(), Some(format!("bytes {first}-{}/{total}", first + 999).as_str()));
            assert!(body.len() == 1000 && body.iter().enumerate()
                .all(|(i, byte)| *byte == pattern(first + i as u64)));

            // Resident through the end of block 101 only: an honest short 206.
            let first = 102 * BLOCK - 100;
            let (status, range, body) = ask(&mut reader, first, 102 * BLOCK + 500);
            assert!(status.contains("206"), "{status}");
            assert_eq!(range.as_deref(), Some(format!("bytes {first}-{}/{total}", 102 * BLOCK - 1).as_str()));
            assert!(body.len() == 100 && body.iter().enumerate()
                .all(|(i, byte)| *byte == pattern(first + i as u64)));

            let (status, _, body) = ask(&mut reader, 200 * BLOCK, 200 * BLOCK + 65535);
            assert!(status.contains("416"), "{status}");
            assert!(body.is_empty());
            server.join().unwrap();
        });
        assert_eq!(shared.req_gen.load(Ordering::Relaxed), generation, "generation untouched");
        assert_eq!(shared.cursor.load(Ordering::Relaxed), cursor, "playhead untouched");
        std::thread::sleep(std::time::Duration::from_millis(200));
        assert_eq!(origin.requests.lock().unwrap().len(), requests, "no origin requests");
        drop(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn hang_three_park_uses_published_cursor_and_waiting_reader() {
        let logged_position = 6_874_937_063;
        let target = 6_874_931_890;
        let fetched = 6_872_684_230;
        let reader = 6_873_415_680;
        assert!(logged_position >= target);
        assert!(!pump_should_park(fetched, target, reader, reader + 65536));
        assert!(!pump_should_park(logged_position, target, reader, logged_position + 65536));
        assert!(pump_should_park(logged_position, target, reader, reader + 65536));
        assert!(!pump_should_park(logged_position, target, logged_position, logged_position));
    }

    #[test]
    fn near_read_at_completed_seek_slice_reuses_demand_owned_region() {
        let region = crate::streaming::Region::new(40 * BLOCK, 128 * BLOCK, false);
        region.publish(region.start, &[7; 65536]);
        region.awaiting_demand.store(true, Ordering::Release);
        region.read_ahead_waiting.store(true, Ordering::Release);
        let fetched = region.position.load(Ordering::Acquire);
        assert!(stream_awaits_demand(&region, fetched + BLOCK, 16 * BLOCK));
        assert!(!stream_awaits_demand(&region, region.start - 1, 16 * BLOCK));
        assert!(!stream_awaits_demand(&region, fetched + 17 * BLOCK, 16 * BLOCK));
        region.cancel.cancel();
        assert!(!stream_awaits_demand(&region, fetched, 16 * BLOCK));
    }

    fn hang_regression_cache(name: &str, total: u64) -> (Cache, VirtualOrigin, String) {
        let origin = VirtualOrigin::start(total, std::time::Duration::from_millis(20), 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-hang-{name}-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(total as f64 / 1_000_000.0),
            Some(total), &url).unwrap();
        (cache, origin, dir)
    }

    #[test]
    fn shared_link_successor_delivers_before_the_original_primary_reaches_its_fence() {
        use crate::streaming::Region;
        use std::time::{Duration, Instant};
        let total = 128 * BLOCK;
        let seam = total - BLOCK;
        let through = seam + 73_111;
        let origin = VirtualOrigin::start(total, Duration::from_millis(20), 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        super::playback_regressions::offline_sized(&url, total, 32, |cache| {
            let s = &cache.shared;
            s.req_gen.store(1, Ordering::Release);
            s.cursor.store(seam - 65_536, Ordering::Release);
            s.startup.frame();
            let primary = s.register_stream(0, total, false, false).unwrap();
            primary.publish(seam - 131_072, &[9; 65_536]);
            primary.limit.store(seam, Ordering::Release);
            primary.partition_end.store(seam, Ordering::Release);
            let helper = Arc::new(Region::supply_partition(seam, total));
            let held: Vec<u8> = (seam..through).map(|p| (p % 251) as u8).collect();
            helper.publish(seam, &held);
            let mut prefix = ResidentSpan::default();
            prefix.push(Arc::new(held));
            s.streams.regions.lock().unwrap().push(helper.clone());
            *s.assist_partition.lock().unwrap() = Some(AssistPartition {
                primary: primary.clone(), helper: helper.clone(), old_limit: total, old_partition: u64::MAX,
                epoch: 0, extra: None, independent: None,
            });
            let host = crate::origin::key(&url.parse().unwrap());
            assert!(s.cancel_shared_assist(&helper, 0, host, 0, crate::origin::now_ms(), Some(prefix)));
            let next = s.streams.regions.lock().unwrap().iter().find(|r| r.start == through)
                .expect("successor registered synchronously").clone();
            let deadline = Instant::now() + Duration::from_secs(3);
            while next.position.load(Ordering::Acquire) < total {
                assert!(Instant::now() < deadline, "successor waited for the original body to close");
                assert!(s.wait(Duration::from_millis(10)));
            }
            assert!(active_lane(&primary) && helper.cancel.cancelled());
            assert_eq!(primary.position.load(Ordering::Acquire), seam - 65_536);
            let ranges = origin.fetches();
            assert_eq!(ranges.len(), 1);
            assert_eq!((ranges[0].1, ranges[0].2), (through, total - through));
            let data = s.read_cached_span(seam, BLOCK).expect("no hole between held and new bytes");
            assert!(data.iter().zip(seam..).all(|(&v, offset)| v == (offset % 251) as u8));
        });
    }

    #[test]
    fn a_direct_403_and_renewed_url_on_the_same_server_retry_immediately() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media?token=expired", origin.port);
        super::playback_regressions::offline_sized(&url, total, 32, |cache| {
            let s = &cache.shared;
            let start = total - BLOCK;
            s.cursor.store(start, Ordering::Release);
            s.req_gen.store(1, Ordering::Release);
            origin.refuse_next();
            let first = s.register_stream(start, total, false, false).unwrap();
            s.receive_stream(first, std::time::Instant::now(), 1);
            let host = crate::origin::key(&url.parse().unwrap());
            let policy = crate::origin::policy_for(s.scope);
            assert!(s.origin_reason.lock().unwrap().is_some());
            assert_eq!(policy.status(host), (None, 0), "403 is scoped to the signed URL");
            policy.block(host, "connection refused");
            policy.block(host, "connection refused");
            cache.swap_url(&format!("http://127.0.0.1:{}/media?token=renewed", origin.port));
            assert_eq!(policy.status(host), (None, 0));
            assert!(s.origin_reason.lock().unwrap().is_none());
            assert!(s.origin_heal_at.lock().unwrap().is_none());
            assert_eq!(s.origin_heals.load(Ordering::Relaxed), 0);
            let second = s.register_stream(start, total, false, false).unwrap();
            s.receive_stream(second.clone(), std::time::Instant::now(), 1);
            assert_eq!(second.position.load(Ordering::Acquire), total);
            assert_eq!(origin.requests_in_a_minute(), 2);
            assert_eq!(origin.fetches()[0].1, start);
        });
    }

    #[test]
    fn renew_url_keeps_streaming_bodies_and_restarts_the_expiry_clock() {
        let (cache, origin, dir) = hang_regression_cache("renew-gentle", 256 * BLOCK);
        let version = cache.shared.inner.link.version();
        let fresh = format!("http://127.0.0.1:{}/media?renewed=1", origin.port);
        assert!(cache.renew_url(&fresh));
        assert_eq!(cache.shared.inner.url_now(), fresh, "new requests use the fresh link");
        assert_eq!(cache.shared.inner.link.version(), version,
            "a proactive renewal must not break bodies streaming on the old link");
        assert!(cache.shared.inner.link.age() < std::time::Duration::from_secs(5));
        // The same link again changes nothing.
        assert!(cache.renew_url(&fresh));
        assert_eq!(cache.shared.inner.link.version(), version);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn renew_url_on_a_failing_link_takes_the_full_swap_and_clears_the_failure() {
        let (cache, origin, dir) = hang_regression_cache("renew-failed", 256 * BLOCK);
        *cache.shared.origin_reason.lock().unwrap() = Some("origin did not return media");
        let version = cache.shared.inner.link.version();
        let fresh = format!("http://127.0.0.1:{}/media?renewed=2", origin.port);
        assert!(cache.renew_url(&fresh));
        assert!(cache.shared.inner.link.version() > version, "parked reads must wake on a dead link");
        assert!(cache.shared.origin_reason.lock().unwrap().is_none());
        assert_eq!(cache.shared.inner.url_now(), fresh);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn renew_url_is_refused_for_a_fatal_source() {
        let (cache, origin, dir) = hang_regression_cache("renew-fatal", 256 * BLOCK);
        let before = cache.shared.inner.url_now();
        *cache.shared.fatal_reason.lock().unwrap() = Some(PLACEHOLDER_SOURCE);
        assert!(!cache.renew_url(&format!("http://127.0.0.1:{}/media?renewed=3", origin.port)));
        assert_eq!(cache.shared.inner.url_now(), before);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn target_ahead_s_reports_the_enforced_target() {
        assert_eq!(reported_target_ahead_s(0), 120.0);
        assert_eq!(reported_target_ahead_s(480_000), 480.0);
        assert_eq!(reported_target_ahead_s(600_000), 600.0);
        let (cache, origin, dir) = hang_regression_cache("target-ahead", 64 * BLOCK);
        let reported = cache.stats_json()["target_ahead_s"].as_f64().unwrap();
        assert!(reported.is_finite() && reported > 0.0, "target_ahead_s must be a real target: {reported}");
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn hang_five_completed_unaligned_body_serves_sequential_64k_reads_once() {
        let (cache, origin, dir) = hang_regression_cache("completed-body", 8_000 * BLOCK);
        let shared = &cache.shared;
        let start = 6_155_452_551;
        let (older, action) = shared.begin_request(start, 1);
        assert_eq!(action, SeekAction::Seek);
        let (newer, _) = shared.begin_request(start, 1);
        assert!(newer > older && shared.superseded(older));
        let policy = crate::origin::real_test_policy();
        crate::origin::install_test_policy(shared.scope, policy.clone());
        let uri: ureq::http::Uri = shared.inner.url.parse().unwrap();
        let mut completed = vec![0; BLOCK as usize];
        assert_eq!(shared.read_bounded_origin(start, &mut completed, None, older).unwrap(),
            BLOCK as usize);
        assert!(completed.iter().enumerate().all(|(index, byte)|
            *byte == ((start + index as u64) % 251) as u8));
        let reader = shared.clone();
        let (sender, receiver) = std::sync::mpsc::sync_channel(1);
        let worker = std::thread::spawn(move || {
            let mut output = [0; 65536];
            let mut offset = start;
            while offset < start + BLOCK {
                let amount = reader.read_at(offset, &mut output, older, false, false, None)?;
                anyhow::ensure!(amount == output.len(), "completed body lost bytes");
                anyhow::ensure!(output.iter().enumerate().all(|(index, byte)|
                    *byte == ((offset + index as u64) % 251) as u8), "cached body changed");
                offset += amount as u64;
            }
            let _ = sender.send(());
            Ok::<(), anyhow::Error>(())
        });
        let completed_reads = receiver.recv_timeout(std::time::Duration::from_secs(2)).is_ok();
        let accepted = origin.accepts.lock().unwrap().len();
        let charged = policy.charged_connections(crate::origin::key(&uri));
        let mut retained = vec![0; BLOCK as usize];
        assert_eq!(shared.read_passive_span(start, &mut retained), Some(BLOCK as usize));
        assert_eq!(retained, completed);
        assert_eq!(shared.served.load(Ordering::Relaxed), BLOCK);
        assert_eq!(shared.fetched.load(Ordering::Relaxed), BLOCK);
        let scope = shared.scope;
        drop_cache_bounded(cache);
        worker.join().unwrap().unwrap();
        crate::origin::remove_test_policy(scope);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
        assert!(completed_reads, "64 KiB readers refetched a completed body");
        assert_eq!(accepted, 1);
        assert_eq!(charged, 1);
    }

    #[test]
    fn hang_five_far_resume_sequential_passive_reads_use_one_open_stream() {
        let (cache, origin, dir) = hang_regression_cache("sequential-stream", 8_000 * BLOCK);
        let shared = &cache.shared;
        let start = 6_155_452_551;
        let (older, _) = shared.begin_request(start, 1);
        shared.begin_request(start, 1);
        let policy = crate::origin::real_test_policy();
        crate::origin::install_test_policy(shared.parallel_scope, policy.clone());
        let uri: ureq::http::Uri = shared.inner.url.parse().unwrap();
        let reader = shared.clone();
        let (sender, receiver) = std::sync::mpsc::sync_channel(1);
        let worker = std::thread::spawn(move || {
            let mut output = [0; 65536];
            let mut offset = start;
            while offset < start + 5 * BLOCK {
                let want = output.len().min((start + 5 * BLOCK - offset) as usize);
                let amount = reader.read_at(offset, &mut output[..want], older, false, false, None)?;
                anyhow::ensure!(amount > 0, "resume stream ended");
                anyhow::ensure!(output[..amount].iter().enumerate().all(|(index, byte)|
                    *byte == ((offset + index as u64) % 251) as u8), "stream body changed");
                offset += amount as u64;
            }
            let _ = sender.send(offset);
            Ok::<(), anyhow::Error>(())
        });
        let progress = receiver.recv_timeout(std::time::Duration::from_secs(3));
        let accepted = origin.accepts.lock().unwrap().len();
        let charged = policy.charged_connections(crate::origin::key(&uri));
        let fetches = origin.fetches();
        let scope = shared.parallel_scope;
        drop_cache_bounded(cache);
        worker.join().unwrap().unwrap();
        crate::origin::remove_test_policy(scope);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
        assert!(progress.is_ok_and(|offset| offset == start + 5 * BLOCK));
        assert_eq!(accepted, 1);
        assert_eq!(charged, 1);
        assert_eq!(fetches.len(), 1);
        assert_eq!(fetches[0].1, start);
        assert!(fetches[0].2 > 5 * BLOCK);
    }

    #[test]
    fn buffer_helper_limits_include_hover_and_allow_for_transient_allocations() {
        let budget = HotBudget { ceiling: 512 * BLOCK, helper: true };
        assert_eq!(budget.blocks(9_000_000, u64::MAX, 0), 12);
        assert_eq!(budget.blocks(9_000_001, u64::MAX, 0), 44);
        assert_eq!(budget.blocks(0, u64::MAX, 0), 44);
        assert_eq!(budget.blocks(8_000_000, u64::MAX, 3 * BLOCK + 1), 8);
        assert_eq!(budget.blocks(85_000_000, 36 * BLOCK, 2 * BLOCK), 22);
        assert_eq!(budget.blocks(85_000_000, u64::MAX, u64::MAX), 8);
        let smaller = HotBudget { ceiling: 24 * BLOCK, helper: true };
        assert_eq!(smaller.blocks(85_000_000, u64::MAX, 0), 12);
        let standalone = HotBudget { ceiling: u64::MAX, helper: false };
        assert!(standalone.blocks(85_000_000, u64::MAX, 0) * BLOCK + 12 * BLOCK <= 250_000_000);
    }

    #[test]
    fn buffer_recycles_only_owned_blocks_and_overwrites_the_previous_payload() {
        let mut assembler = BlockAssembler::new(0, 16);
        let mut held = None;
        let mut allocations = Vec::new();
        let bytes: Vec<u8> = (0..97).collect();
        for part in bytes.chunks(7) {
            assembler.push_recycling(part, |b, data| {
                let i = (b * 16) as usize;
                assert_eq!(&data[..], &bytes[i..i + 16]);
                allocations.push(data.as_ptr());
                let data = Arc::new(data);
                if b == 2 { held = Some(data.clone()); }
                Arc::try_unwrap(data).ok()
            });
        }
        assert_eq!(allocations.len(), 6);
        assert_eq!(allocations[0], allocations[2]);
        assert_ne!(allocations[2], allocations[3]);
        assert_eq!(allocations[3], allocations[5]);
        assert_eq!(&held.unwrap()[..], &bytes[32..48]);
        assembler.finish(97, |b, tail| {
            assert_eq!(b, 6);
            assert_eq!(tail, vec![96]);
        });
        assert!(assembler.buf.is_empty());
    }

    #[test]
    fn buffer_split_reads_retain_only_one_block_of_capacity() {
        for packet in [1, 3, 7, 15, 16, 17, 31, 47] {
            let mut assembler = BlockAssembler::new(5, 16);
            assert_eq!(assembler.buf.capacity(), 0);
            let bytes: Vec<u8> = (5..80).collect();
            let mut blocks = Vec::new();
            for piece in bytes.chunks(packet) {
                assembler.push(piece, |b, data| blocks.push((b, data)));
            }
            assert_eq!(blocks.len(), 4);
            for (i, (b, data)) in blocks.iter().enumerate() {
                assert_eq!(*b, (i + 1) as u64);
                assert_eq!(data.capacity(), 16);
                assert_eq!(&data[..], &bytes[11 + i * 16..11 + (i + 1) * 16]);
            }
            assert_eq!(assembler.buf.capacity(), 0);
        }
    }

    #[test]
    fn buffer_bounded_capture_reuses_assembled_blocks_across_unaligned_retries() {
        let mut assembler = BlockAssembler::new(0, BLOCK);
        // The first response stopped 19 bytes into a block. Those old
        // bytes belong to the assembled block, never to the retry span.
        assembler.push(&[1; 19], |_, _| panic!("unexpected complete block"));
        let mut data = vec![2; 2 * BLOCK as usize];
        data[BLOCK as usize - 19..].fill(3);
        data[2 * BLOCK as usize - 19..].fill(4);
        let mut capture = ResponseCapture::new(19, data.len() as u64);
        let mut blocks = Vec::new();
        for packet in data.chunks(65_531) {
            capture.prefix(packet);
            assembler.push(packet, |block, bytes| {
                let bytes = Arc::new(bytes);
                capture.block(block, &bytes);
                blocks.push(bytes);
            });
        }
        let span = capture.finish(&assembler.buf).unwrap();
        assert_eq!(span.chunks.len(), 3);
        assert!(Arc::ptr_eq(&span.chunks[1], &blocks[1]));
        assert_eq!(&blocks[0][..19], &[1; 19]);
        assert_eq!(span.chunks[0].len(), BLOCK as usize - 19);
        assert_eq!(span.chunks[2].len(), 19);
        let mut result = vec![0; data.len()];
        assert_eq!(span.read(0, &mut result), result.len());
        assert_eq!(result, data);
        assert!(ResponseCapture::new(0, BLOCK).finish(&[0; 32]).is_none());
        let mut short = ResponseCapture::new(19, 12);
        short.prefix(&[7; 12]);
        assert_eq!(short.finish(&assembler.buf).unwrap().len(), 12);
    }

    #[test]
    fn buffer_warm_headers_share_exact_blocks_but_preserve_different_bytes() {
        let hot = Mutex::new(Hot::new(8));
        let first = Arc::new(vec![7; BLOCK as usize]);
        let second = Arc::new(vec![9; BLOCK as usize]);
        hot.lock().unwrap().insert(0, first.clone(), 0, 8);
        hot.lock().unwrap().insert(1, second.clone(), 0, 8);
        let header = [first.as_slice(), second.as_slice()].concat();
        let shared = ResidentSpan::metadata(&hot, 0, header.clone());
        assert_eq!(shared.len(), header.len());
        assert!(Arc::ptr_eq(&shared.chunks[0], &first));
        assert!(Arc::ptr_eq(&shared.chunks[1], &second));
        let mut different = header.clone();
        different[0] = 1;
        let exact = ResidentSpan::metadata(&hot, 0, different);
        assert_eq!(exact.chunks.len(), 1);
        assert_eq!(exact.chunks[0][0], 1);
        let unaligned = ResidentSpan::metadata(&hot, 17, header);
        assert_eq!(unaligned.chunks.len(), 1);
        *hot.lock().unwrap() = Hot::new(8);
        let mut crossing = [0; 4];
        assert_eq!(shared.read(BLOCK as usize - 2, &mut crossing), 4);
        assert_eq!(crossing, [7, 7, 9, 9]);
    }

    #[test]
    fn buffer_diskless_low_rate_lead_survives_beyond_the_thirty_second_hot_window() {
        let (cache, origin, dir) = hang_regression_cache("diskless-lead", 128 * BLOCK);
        let s = &cache.shared;
        let cursor = 40 * BLOCK;
        s.cursor.store(cursor, Ordering::Relaxed);
        s.seed.store(1_000_000, Ordering::Relaxed);
        s.cold.spent.store(true, Ordering::Relaxed);
        assert_eq!(s.cold.writable_bytes(), 0);
        assert_eq!(s.ahead_storage(), 7 * BLOCK);
        assert!(s.window_bounds(0.0, 30.0).1 < cursor + 4 * BLOCK);
        let data = Arc::new(vec![5; BLOCK as usize]);
        *s.hot.lock().unwrap() = Hot::new(8);
        for block in 32..47 {
            let _ = s.hot_insert(block, data.clone());
        }
        let hot = s.hot.lock().unwrap();
        assert_eq!(hot.len(), 8);
        assert!((40..47).all(|block| hot.get(block).is_some()));
        drop(hot);
        assert!(origin.fetches().is_empty());
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn buffer_passive_spans_share_whole_blocks_and_survive_hot_eviction() {
        let (cache, origin, dir) = hang_regression_cache("shared-passive", 128 * BLOCK);
        let s = &cache.shared;
        let off = 40 * BLOCK + 19;
        let mut input = vec![7; (2 * BLOCK) as usize];
        input[BLOCK as usize - 19..].fill(8);
        input[2 * BLOCK as usize - 19..].fill(9);
        let before = s.resident_hot_bytes();
        s.cache_passive_blocks(off, &input);
        let middle = s.passive_spans.lock().unwrap().back().unwrap().1.chunks[1].clone();
        assert!(Arc::ptr_eq(&middle, &s.hot.lock().unwrap().get(41).unwrap()));
        assert_eq!(s.resident_hot_bytes(), before + 2 * BLOCK);
        assert!(s.hot.lock().unwrap().get(40).is_none());
        assert!(s.hot.lock().unwrap().get(42).is_none());
        *s.hot.lock().unwrap() = Hot::new(8);
        assert_eq!(s.resident_hot_bytes(), 2 * BLOCK);
        let mut out = vec![0; input.len() + 1];
        assert_eq!(s.read_passive_span(off, &mut out), Some(input.len()));
        assert_eq!(&out[..input.len()], &input[..]);
        assert_eq!(s.read_passive_span(off + 2 * BLOCK, &mut out), None);
        assert!(origin.fetches().is_empty());
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn completed_spans_survive_other_probes_until_the_bounded_cache_evicts_them() {
        let (cache, origin, dir) = hang_regression_cache("span-eviction", 512 * BLOCK);
        let shared = &cache.shared;
        let start = 40 * BLOCK + 135;
        shared.cache_passive_blocks(start, &vec![7; BLOCK as usize]);
        shared.cache_passive_blocks(96 * BLOCK + 19, &[9; 64]);
        let mut output = [0; 65536];
        assert_eq!(shared.read_passive_span(start + 65536, &mut output), Some(output.len()));
        assert_eq!(output, [7; 65536]);
        for index in 0..20 {
            shared.cache_passive_blocks((128 + index) * BLOCK + 1, &vec![3; BLOCK as usize]);
        }
        let held = shared.passive_spans.lock().unwrap().iter()
            .map(|(_, bytes)| bytes.len()).sum::<usize>();
        assert!(held <= PASSIVE_CHUNK as usize);
        assert_eq!(shared.read_passive_span(start, &mut output), None);
        assert!(origin.fetches().is_empty());
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn hang_five_placeholder_size_is_terminal_and_reported_to_app() {
        let hinted = 111_183_494_433;
        let real = 4_889_028;
        assert!(placeholder_size(real, hinted));
        assert!(!placeholder_size(64 * BLOCK, hinted));
        assert!(!placeholder_size(BLOCK, 100 * BLOCK));
        assert!(!placeholder_size(24 * BLOCK, 64 * BLOCK));
        assert!(!placeholder_size(0, hinted));
        let (cache, origin, dir) = hang_regression_cache("placeholder", hinted);
        let shared = &cache.shared;
        let region = shared.register_stream(40 * BLOCK, hinted, false, false).unwrap();
        let (sender, receiver) = std::sync::mpsc::sync_channel(2);
        cache.subscribe_link("placeholder-test".to_string(), sender);
        shared.learn_total(real);
        assert!(matches!(receiver.recv_timeout(std::time::Duration::from_secs(1)),
            Ok(crate::daemon::Message::OriginDown(_, PLACEHOLDER_SOURCE))));
        assert!(shared.inner.stop.load(Ordering::Acquire));
        assert!(region.cancel.cancelled());
        assert_eq!(*shared.fatal_reason.lock().unwrap(), Some(PLACEHOLDER_SOURCE));
        assert_eq!(shared.read_live(0, &mut [0; 1], false, false, 0, None)
            .unwrap_err().to_string(), PLACEHOLDER_SOURCE);
        cache.swap_url(cache.origin_url());
        shared.heal_origin();
        assert_eq!(*shared.origin_reason.lock().unwrap(), Some(PLACEHOLDER_SOURCE));
        assert!(origin.fetches().is_empty());
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn cached_measured_placeholder_is_rejected_without_origin_traffic() {
        let dir = std::env::temp_dir().join(format!("nvp-placeholder-metadata-{}",
            std::process::id())).to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let identity = "placeholder-metadata";
        let info = Origin { len: 4_889_028, ctype: "video/mp4".to_string(),
            unstable: false, measured: true, negative: Some(NegativeMeasurement::new(head_cache_key("http://127.0.0.1:1/media", "input"))) };
        head_cache_save(&dir, identity, "metadata-v2", &serde_json::to_vec(&info).unwrap());
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let result = Cache::start_key("http://127.0.0.1:1/media", cfg, Some(10140.0),
            Some(111_183_494_433), identity);
        let error = match result {
            Ok(cache) => { drop_cache_bounded(cache); panic!("placeholder cache accepted"); }
            Err(error) => error,
        };
        assert_eq!(error.to_string(), PLACEHOLDER_SOURCE);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn cancelled_preparation_stops_detached_pump_before_cache_delivery() {
        let (cache, origin, dir) = hang_regression_cache("prepare-stop", 256 * BLOCK);
        let shared = cache.shared.clone();
        shared.begin_request(40 * BLOCK, 1);
        let region = shared.register_stream(40 * BLOCK, 256 * BLOCK, false, false).unwrap();
        shared.demand_stream(&region, region.start, 65536);
        shared.streams.regions.lock().unwrap().clear();
        let cancel = Arc::new(crate::transport::Cancellation::default());
        let detached = region.clone();
        shared.watch_preparation(cancel.clone());
        let pump = shared.clone();
        let worker = std::thread::spawn(move || pump.receive_stream(detached,
            std::time::Instant::now(), 0));
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while region.position.load(Ordering::Acquire) == region.start {
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        cancel.cancel();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(1);
        while !worker.is_finished() {
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        worker.join().unwrap();
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn parallel_open_near_demand_wakes_parked_pump_without_another_get() {
        let (cache, origin, dir) = hang_regression_cache("near-demand", 256 * BLOCK);
        let shared = &cache.shared;
        let request = shared.request_gate.lock().unwrap();
        shared.streams.cancel(true);
        let start = 40 * BLOCK;
        let (generation, _) = shared.begin_request(start, 1);
        shared.startup.frame();
        *shared.media_position.lock().unwrap() = Some((40.0, start));
        let region = shared.start_stream(start, shared.inner.total, false, false,
            std::time::Instant::now(), generation).unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while region.position.load(Ordering::Acquire) < start + BLOCK {
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        std::thread::sleep(std::time::Duration::from_millis(150));
        let fetched = region.position.load(Ordering::Acquire);
        let epoch = shared.epoch.load(Ordering::Relaxed);
        let (parallel, action) = shared.begin_request(start + 4 * BLOCK, 2);
        assert_eq!((parallel, action), (PARALLEL_GEN, SeekAction::Near));
        assert_eq!(shared.epoch.load(Ordering::Relaxed), epoch);
        drop(request);
        let mut output = [0u8; 65536];
        let amount = shared.read_live(fetched + BLOCK, &mut output, false, false,
            parallel, None).unwrap();
        assert!(amount > 0);
        assert!(output[..amount].iter().enumerate().all(|(index, byte)|
            *byte == ((fetched + BLOCK + index as u64) % 251) as u8));
        assert_eq!(origin.fetches().iter().filter(|(_, off, _)| *off == start).count(), 1);
        assert_eq!(shared.streams.regions.lock().unwrap().iter()
            .filter(|region| !region.metadata && !region.cancel.cancelled()).count(), 1);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn near_before_seek_replaces_once_then_shares_open_ended_stream() {
        let (cache, origin, dir) = hang_regression_cache("near-before", 256 * BLOCK);
        let shared = &cache.shared;
        let request = shared.request_gate.lock().unwrap();
        shared.streams.cancel(true);
        let start = 80 * BLOCK;
        let (generation, _) = shared.begin_request(start, 1);
        let original = shared.register_stream(start, shared.inner.total, false, false).unwrap();
        let near = start - 1_525_241;
        let (parallel, action) = shared.begin_request(near, 2);
        assert_eq!((parallel, action), (PARALLEL_GEN, SeekAction::Near));
        drop(request);
        let replacement = shared.stream_at(near, false, parallel).unwrap();
        assert!(original.cancel.cancelled());
        assert_eq!(replacement.start, near);
        assert_eq!(replacement.limit.load(Ordering::Acquire), shared.inner.total);
        let following = shared.stream_at(start, false, generation).unwrap();
        assert!(Arc::ptr_eq(&replacement, &following));
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn superseded_stalled_stream_releases_connection_within_one_second() {
        let (cache, origin, dir) = hang_regression_cache("superseded", 512 * BLOCK);
        let shared = &cache.shared;
        let request = shared.request_gate.lock().unwrap();
        shared.streams.cancel(true);
        let start = 40 * BLOCK;
        let policy = crate::origin::real_test_policy();
        let scope = shared.scope;
        crate::origin::install_test_policy(scope, policy.clone());
        let (generation, _) = shared.begin_request(start, 1);
        shared.startup.frame();
        *shared.media_position.lock().unwrap() = Some((40.0, start));
        let region = shared.start_stream(start, shared.inner.total, false, false,
            std::time::Instant::now(), generation).unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while region.position.load(Ordering::Acquire) < start + BLOCK {
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        let began = std::time::Instant::now();
        assert_eq!(policy.held_connections(), 1);
        let (_, action) = shared.begin_request(200 * BLOCK, 1);
        assert_eq!(action, SeekAction::Seek);
        assert!(region.cancel.cancelled());
        assert!(!shared.streams.regions.lock().unwrap().iter()
            .any(|candidate| Arc::ptr_eq(candidate, &region)));
        while shared.stream_threads.lock().unwrap().iter().any(|thread| !thread.is_finished()) {
            assert!(began.elapsed() < std::time::Duration::from_secs(1));
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        assert_eq!(policy.held_connections(), 0);
        drop(request);
        drop_cache_bounded(cache);
        crate::origin::remove_test_policy(scope);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn unaligned_tail_metadata_is_cached_across_sessions_without_a_get() {
        let total = 256 * BLOCK + 123;
        let (cache, origin, dir) = hang_regression_cache("tail-retry", total);
        let shared = &cache.shared;
        let start = total - 163;
        let region = shared.register_stream(start, total, true, false).unwrap();
        shared.receive_stream(region, std::time::Instant::now(), 0);
        let mut output = [0u8; 163];
        assert_eq!(shared.read_metadata_span(start, &mut output), Some(163));
        let fetched = origin.fetches().len();
        let url = shared.inner.url.clone();
        drop_cache_bounded(cache);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let retry = Cache::start_key(&url, cfg, Some(total as f64 / 1_000_000.0),
            Some(total), &url).unwrap();
        let region = retry.shared.register_stream(start, total, true, false).unwrap();
        retry.shared.receive_stream(region, std::time::Instant::now(), 0);
        assert_eq!(retry.shared.read_live(start, &mut output, true, false,
            PARALLEL_GEN, None).unwrap(), 163);
        assert!(output.iter().enumerate().all(|(index, byte)|
            *byte == ((start + index as u64) % 251) as u8));
        assert_eq!(origin.fetches().len(), fetched);
        drop_cache_bounded(retry);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn dropping_previous_session_cancels_registered_and_detached_pumps() {
        let (cache, origin, dir) = hang_regression_cache("session-drop", 512 * BLOCK);
        let shared = cache.shared.clone();
        let request = shared.request_gate.lock().unwrap();
        shared.streams.cancel(true);
        let (generation, _) = shared.begin_request(40 * BLOCK, 1);
        let region = shared.start_stream(40 * BLOCK, shared.inner.total, false, false,
            std::time::Instant::now(), generation).unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while region.position.load(Ordering::Acquire) == region.start {
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        shared.streams.regions.lock().unwrap().clear();
        drop(request);
        let (sender, receiver) = std::sync::mpsc::sync_channel(1);
        let dropping = std::thread::spawn(move || { drop(cache); sender.send(()).unwrap(); });
        receiver.recv_timeout(std::time::Duration::from_secs(1)).unwrap();
        dropping.join().unwrap();
        assert!(shared.inner.stop.load(Ordering::Acquire));
        assert!(shared.stop_cancel.cancelled());
        assert!(shared.stream_threads.lock().unwrap().is_empty());
        drop(shared);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn seek_epoch_cancels_a_passive_origin_wait_within_one_second() {
        let (cache, origin, dir) = hang_regression_cache("passive-epoch", 512 * BLOCK);
        let shared = &cache.shared;
        let child = Arc::new(crate::transport::Cancellation::default());
        let epoch = shared.epoch.load(Ordering::Acquire);
        let bridge = CancelBridge::spawn_epoch(Arc::downgrade(shared), epoch, child.clone());
        shared.epoch.fetch_add(1, Ordering::Release);
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(1);
        while !child.cancelled() {
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        drop(bridge);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn metadata_and_passive_probes_share_one_pooled_connection() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            stream.set_read_timeout(Some(std::time::Duration::from_secs(2))).unwrap();
            let mut reader = BufReader::new(stream);
            for _ in 0..3 {
                let mut start = 0u64;
                let mut end = 0u64;
                loop {
                    let mut line = String::new();
                    assert!(reader.read_line(&mut line).unwrap() > 0);
                    if line == "\r\n" { break; }
                    if let Some(range) = line.strip_prefix("Range: bytes=")
                        .or_else(|| line.strip_prefix("range: bytes=")) {
                        let (first, last) = range.trim().split_once('-').unwrap();
                        start = first.parse().unwrap();
                        end = last.parse().unwrap();
                    }
                }
                let length = end - start + 1;
                write!(reader.get_mut(), "HTTP/1.1 206 Partial Content\r\nContent-Length: {length}\r\nContent-Range: bytes {start}-{end}/4096\r\n\r\n").unwrap();
                reader.get_mut().write_all(&vec![7; length as usize]).unwrap();
                reader.get_mut().flush().unwrap();
            }
        });
        let agent = build_agent_with_pool(None, true);
        let scope = address.port() as u64 + 3_000_000;
        let policy = crate::origin::real_test_policy();
        crate::origin::install_test_policy(scope, policy.clone());
        let url = format!("http://{address}/media");
        let uri: ureq::http::Uri = url.parse().unwrap();
        crate::transport::scoped_scope(scope, || {
            let (_, mut response, _) = origin_open_with_agent(&agent, &url, 48).unwrap();
            let mut bytes = Vec::new();
            response.reader().read_to_end(&mut bytes).unwrap();
            assert_eq!(bytes, vec![7; 48]);
            for offset in [4032, 48] {
                let mut output = [0u8; 64];
                assert!(matches!(origin_range_into_with_agent(&agent, &url, offset,
                    &mut output, || false, |_| Ok(()), Arc::new(crate::transport::Cancellation::default()),
                    None, None).unwrap(), RangePiece::Served(64)));
                assert_eq!(output, [7; 64]);
            }
        });
        assert_eq!(policy.charged_connections(crate::origin::key(&uri)), 1);
        drop(agent);
        server.join().unwrap();
        crate::origin::remove_test_policy(scope);
    }

    #[test]
    fn seek_slices_require_far_user_intent_after_startup_and_not_long_closed_ranges() {
        assert!(!seek_slice_for_request(SeekAction::Seek, true, true, 128 * BLOCK, 25_425_109));
        assert!(seek_slice_for_request(SeekAction::Seek, true, true, 128 * BLOCK, 8_000_000));
        assert!(seek_slice_for_request(SeekAction::Seek, true, false, SEEK_BODY, 8_000_000));
        assert!(!seek_slice_for_request(SeekAction::Seek, true, false, SEEK_BODY + 1, 8_000_000));
        assert!(!seek_slice_for_request(SeekAction::Seek, false, true, 128 * BLOCK, 8_000_000));
        assert!(!seek_slice_for_request(SeekAction::Near, true, true, 128 * BLOCK, 8_000_000));
        assert!(!seek_slice_for_request(SeekAction::Tail, true, false, BLOCK, 8_000_000));
    }

    #[test]
    fn seek_slice_is_two_mib_and_continuation_preserves_foreground_headroom() {
        assert_eq!(seek_slice_end(40 * BLOCK, 128 * BLOCK), 42 * BLOCK);
        assert_eq!(seek_slice_end(127 * BLOCK, 128 * BLOCK), 128 * BLOCK);
        assert_eq!(seek_slice_end(u64::MAX - BLOCK, u64::MAX), u64::MAX);
        assert_eq!(stream_request_priority(false, true, true, 2), 2);
        assert_eq!(stream_request_priority(false, true, false, 2), 0);
        assert_eq!(stream_request_priority(false, true, true, 0), 0);
        assert_eq!(stream_request_priority(false, false, false, 0), 0);
        assert_eq!(stream_request_priority(true, false, false, 0), 2);
        assert_eq!(stream_request_priority(false, false, false, 2), 2);
        let region = crate::streaming::Region::new(40 * BLOCK, 128 * BLOCK, false);
        region.publish(region.start, &[0; 65536]);
        region.read_ahead_waiting.store(true, Ordering::Release);
        assert!(!stream_can_advance(&region, region.position.load(Ordering::Acquire), 16 * BLOCK));
    }

    #[test]
    fn predicted_slices_are_serial_and_spaced() {
        let mut prediction = Prediction::default();
        assert!(prediction.claim(1000, 40 * BLOCK, true, false));
        assert!(!prediction.claim(11_000, 80 * BLOCK, true, false), "one request in flight");
        prediction.finish(12_000);
        assert!(!prediction.claim(21_999, 80 * BLOCK, true, false));
        assert!(prediction.claim(22_000, 80 * BLOCK, true, false));
        prediction.finish(23_000);
        assert!(!prediction.claim(33_000, 40 * BLOCK, true, false), "no speculative retries");
        prediction.failed = true;
        assert!(!prediction.claim(33_000, 120 * BLOCK, true, false), "failure stops prediction");
    }

    #[test]
    fn prediction_requires_first_frame_and_no_settle_or_throttle() {
        assert!(prediction_permitted(true, true, false, false, false));
        for gates in [(false, true, false, false, false),
            (true, false, false, false, false), (true, true, true, false, false),
            (true, true, false, true, false), (true, true, false, false, true)] {
            let ready = prediction_permitted(gates.0, gates.1, gates.2, gates.3, gates.4);
            let mut prediction = Prediction::default();
            assert!(!prediction.claim(1000, 40 * BLOCK, ready, false));
            assert!(!prediction.in_flight);
            assert!(prediction.attempted.is_empty());
        }
    }

    #[test]
    fn already_local_prediction_is_not_queued() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-prediction-local-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let _request = shared.request_gate.lock().unwrap();
        crate::origin::install_test_policy(shared.scope, crate::origin::real_test_policy());
        shared.streams.cancel(true);
        let cursor = 40 * BLOCK;
        let target = 16 * BLOCK;
        shared.cursor.store(cursor, Ordering::Relaxed);
        shared.resume_byte.store(target, Ordering::Relaxed);
        shared.window_full.store(true, Ordering::Relaxed);
        shared.last_activity.store(now_secs(), Ordering::Relaxed);
        *shared.media_position.lock().unwrap() = Some((40.0, cursor));
        let pump = shared.register_stream(cursor, total, false, false).unwrap();
        pump.publish(cursor, &[1]);
        assert!(!shared.prediction_ready(), "no prediction before the first frame");
        shared.startup.frame();
        shared.settle_until.store(crate::origin::now_ms() + SEEK_SETTLE_MS, Ordering::Relaxed);
        assert!(!shared.prediction_ready(), "seek settle blocks prediction");
        shared.settle_until.store(0, Ordering::Relaxed);
        shared.throttle_until.store(now_secs() + 30, Ordering::Relaxed);
        assert!(!shared.prediction_ready(), "host throttle blocks prediction");
        shared.throttle_until.store(0, Ordering::Relaxed);
        *shared.hot.lock().unwrap() = Hot::new(16);
        let bytes = Arc::new(vec![7; BLOCK as usize]);
        for block in target / BLOCK..target / BLOCK + 2 {
            shared.hot.lock().unwrap().insert(block, bytes.clone(), 0, 128);
        }
        for block in cursor / BLOCK..cursor / BLOCK + 8 {
            shared.hot.lock().unwrap().insert(block, bytes.clone(), 0, 128);
        }
        assert!(shared.prediction_ready(), "full={} buffered={} hold={} reason={:?}",
            shared.window_full.load(Ordering::Relaxed), shared.buffered_ahead_secs(),
            shared.ahead_hold.load(Ordering::Relaxed), shared.origin_reason.lock().unwrap());
        assert!(shared.blocks_local(target, SEEK_BODY as usize));
        let requests = origin.requests.lock().unwrap().len();
        shared.request_prediction();
        assert!(shared.prefetch.lock().unwrap().is_none());
        assert!(shared.prediction.lock().unwrap().attempted.is_empty());
        assert!(shared.prefetch_stamps.lock().unwrap().is_empty());
        assert_eq!(origin.requests.lock().unwrap().len(), requests);
        crate::origin::remove_test_policy(shared.scope);
        drop(_request);
        drop(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn predicted_slice_is_bounded_and_background_admitted() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-prediction-budget-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let _request = shared.request_gate.lock().unwrap();
        shared.streams.cancel(true);
        shared.cursor.store(40 * BLOCK, Ordering::Relaxed);
        shared.startup.frame();
        shared.window_full.store(true, Ordering::Relaxed);
        shared.last_activity.store(now_secs(), Ordering::Relaxed);
        *shared.media_position.lock().unwrap() = Some((40.0, 40 * BLOCK));
        let pump = shared.register_stream(40 * BLOCK, total, false, false).unwrap();
        pump.publish(40 * BLOCK, &[1]);
        let policy = crate::origin::real_test_policy();
        crate::origin::install_test_policy(shared.scope, policy.clone());
        let job = PrefetchJob { generation: 1, offset: 16 * BLOCK,
            length: SEEK_BODY, predicted: true };
        shared.prefetch_gen.store(job.generation, Ordering::Relaxed);
        let ready = shared.prediction_ready();
        assert!(shared.prediction.lock().unwrap().claim(crate::origin::now_ms(),
            job.offset, ready, false));
        let (region, created) = shared.register_stream_created(job.offset,
            job.offset + job.length, true, true, false).unwrap();
        assert!(created);
        shared.receive_prediction(job, region);
        assert!(!shared.prediction.lock().unwrap().failed);
        shared.prediction.lock().unwrap().finish(crate::origin::now_ms());
        assert!(!shared.prediction.lock().unwrap().claim(crate::origin::now_ms(),
            80 * BLOCK, true, false));
        let fetches = origin.fetches.lock().unwrap();
        let predicted: Vec<_> = fetches.iter().filter(|(_, start, _)| *start == job.offset).collect();
        assert_eq!(predicted.len(), 1);
        assert_eq!(predicted[0].2, job.length);
        assert_eq!(shared.spec_hover.load(Ordering::Relaxed), job.length);
        assert_eq!(policy.test_priorities(), vec![0]);
        assert_eq!(policy.charged_connections(crate::origin::key(
            &url.parse::<ureq::http::Uri>().unwrap())), 1);
        drop(fetches);
        crate::origin::remove_test_policy(shared.scope);
        drop(_request);
        drop(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn non_aligned_eof_blocks_are_complete_in_hot_and_cold() {
        for remainder in [1, 716522, BLOCK - 1] {
            let total = 3 * BLOCK + remainder;
            let mut assembler = BlockAssembler::new(3 * BLOCK, BLOCK);
            let mut hot = Hot::new(4);
            let dir = std::env::temp_dir()
                .join(format!("nvp-eof-{}-{remainder}", std::process::id()))
                .to_string_lossy().into_owned();
            let cold = Cold::open(&dir, 8 * BLOCK);
            let data = vec![93u8; remainder as usize];
            for chunk in data.chunks(65536) {
                assembler.push(chunk, |_, _| panic!("EOF fragment is not a full block"));
            }
            let mut emitted = 0;
            assembler.finish(total, |block, bytes| {
                emitted += 1;
                assert_eq!(block, 3);
                assert!(complete_block(block, bytes.len(), total));
                assert!(cold.put(block, &bytes));
                hot.insert(block, Arc::new(bytes), 0, 4);
            });
            assert_eq!(emitted, 1);
            let cached = hot.get(3).unwrap();
            assert_eq!(cached.len(), remainder as usize);
            assert_eq!(*cached.last().unwrap(), 93);
            assert_eq!(cold.get(3, remainder).unwrap(), data);
            assert!(cold.get(3, BLOCK).is_none());
            assert!(!complete_block(3, remainder.saturating_sub(1) as usize, total));
            assert_eq!(parse_range(&format!("bytes={}-", total - 1), total), Some((total - 1, total - 1)));
            assert!(parse_range(&format!("bytes={total}-"), total).is_none());
            drop(cold);
            let _ = std::fs::remove_dir_all(dir);
        }
    }

    #[test]
    fn unaligned_skip_spanning_reads_never_publishes_a_partial_tail() {
        let mut assembler = BlockAssembler::new(1, 8);
        let mut blocks = Vec::new();
        for bytes in [[0u8; 3]; 5] { assembler.push(&bytes, |block, data| blocks.push((block, data))); }
        assembler.finish(16, |block, data| blocks.push((block, data)));
        assert_eq!(blocks.len(), 1);
        assert_eq!(blocks[0], (1, vec![0; 8]));
        let mut assembler = BlockAssembler::new(9, 8);
        assembler.push(&[0; 3], |_, _| panic!("incomplete"));
        assembler.finish(12, |_, _| panic!("unaligned EOF cannot be cached"));
    }

    #[test]
    fn assembler_keeps_every_byte_after_the_first_read() {
        let mut asm = BlockAssembler::new(0, 4);
        let mut got = Vec::new();
        for chunk in [[1u8, 2], [3, 4], [5, 6], [7, 8]] {
            asm.push(&chunk, |b, d| got.push((b, d)));
        }
        assert_eq!(got.iter().map(|(b, _)| *b).collect::<Vec<_>>(), vec![0, 1]);
        assert_eq!(got[0].1, vec![1, 2, 3, 4]);
        assert_eq!(got[1].1, vec![5, 6, 7, 8]);
    }

    #[test]
    fn assembler_skips_only_the_unaligned_head() {
        let mut asm = BlockAssembler::new(2, 4);
        let mut got = Vec::new();
        asm.push(&[0xaa, 0xbb, 1, 2, 3, 4], |b, d| got.push((b, d)));
        assert_eq!(got, vec![(1, vec![1, 2, 3, 4])]);
    }


    #[test]
    fn hot_evicts_the_oldest_block_behind_the_playhead() {
        let mut h = Hot::new(32);
        for b in 0..32 {
            assert!(h.insert(b, Arc::new(vec![0u8; 4]), 16, 16).is_none());
        }
        let (victim, _, _) = h.insert(32, Arc::new(vec![0u8; 4]), 16, 16).expect("evicted");
        assert_eq!(victim, 0, "oldest block before cursor-8 leaves first");
        assert!(h.get(32).is_some());
    }

    #[test]
    fn rewind_window_evicts_far_ahead_before_the_last_seven_minutes() {
        let mut h = Hot::new(8);
        for b in 300..307 {
            assert!(h.insert(b, Arc::new(vec![0u8; 4]), 500, 4).is_none());
        }
        assert!(h.insert(600, Arc::new(vec![0u8; 4]), 500, 4).is_none());
        let (victim, _, _) = h.insert(307, Arc::new(vec![0u8; 4]), 500, 4).expect("evicted");
        assert_eq!(victim, 600, "far read-ahead goes before a recent rewind block");
        assert!(h.get(300).is_some());
    }

    #[test]
    fn grid_uses_absolute_block_boundaries_and_retains_exact_edges() {
        let total = 3 * BLOCK + 113;
        // A non-power-of-two pattern exposes a one-byte shift as well as a
        // whole block copied from the wrong location.
        let data: Vec<_> = (0..total).map(|p| ((p * 19 + p / 251) % 253) as u8).collect();
        for start in [0, 1, 17, BLOCK - 1, 3 * BLOCK, total - 17] {
            for end in [total - 7, total] {
                let input = &data[start as usize..end as usize];
                let span = assemble_grid(start, total, input).unwrap();
                let mut at = start;
                let mut hot = Hot::new(8);
                for piece in &span.chunks {
                    let next = at + piece.len() as u64;
                    assert_eq!(next, end.min((at / BLOCK + 1) * BLOCK));
                    assert_eq!(piece.as_slice(), &data[at as usize..next as usize]);
                    if at.is_multiple_of(BLOCK) && complete_block(at / BLOCK, piece.len(), total) {
                        hot.insert(at / BLOCK, piece.clone(), 0, 8);
                    }
                    at = next;
                }
                assert_eq!(at, end);
                for block in 0..total.div_ceil(BLOCK) {
                    let base = block * BLOCK;
                    let stop = (base + BLOCK).min(total);
                    let expected = (base >= start && stop <= end)
                        .then(|| &data[base as usize..stop as usize]);
                    assert_eq!(hot.get(block).as_deref().map(Vec::as_slice), expected);
                }
                let mut output = vec![0; input.len() + 1];
                assert_eq!(span.read(0, &mut output), input.len());
                assert_eq!(&output[..input.len()], input);
                assert_eq!(span.read(input.len(), &mut output), 0);
                assert_eq!(span.end_from(start, end - 1), Some(end));
                assert_eq!(span.end_from(start, end), None);
            }
        }
        assert!(assemble_grid(total, total, &[0]).is_none());
        assert!(assemble_grid(u64::MAX, u64::MAX, &[0]).is_none());
        assert!(assemble_grid(17, total, &[]).is_none());
    }

    #[test]
    fn grid_clips_to_the_remaining_budget_and_corrected_eof() {
        let total = 1000 * BLOCK + 17;
        let budget = total / 33;
        assert_eq!(grid_length(17, total, 4 * BLOCK, budget - 1), 1);
        assert_eq!(grid_length(total - 17, total, 4 * BLOCK, 0), 17);
        assert_eq!(grid_length(total, total, 4 * BLOCK, 0), 0);
        assert_eq!(grid_length(1, total, BLOCK, budget), 0);
        assert_eq!(grid_length(1, total / 2, BLOCK, budget - 1), 0);
    }

    #[test]
    fn grid_stays_within_three_percent_and_span_covers_a_keyframe() {
        assert_eq!(grid_step(1u64 << 30), 120.0);
        assert_eq!(grid_step(100u64 << 30), 60.0);
        assert_eq!(grid_span(16_000_000), 4 * BLOCK, "span capped at 4 MiB");
        assert!(grid_span(1) >= BLOCK);
        let total = 1u64 << 30;
        let n = (total as f64 * 8.0 / 16e6 / grid_step(total)).ceil();
        assert!(
            (n as u64) * grid_span(16_000_000) < total / 33,
            "grid fits 3%"
        );
    }

    #[test]
    fn head_cache_round_trips_and_rejects_truncated_files() {
        let dir = std::env::temp_dir().join(format!("nvp-head-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let dir_s = dir.to_string_lossy().to_string();
        let url = "https://cdn.example/x.mkv?sig=1";
        assert!(head_cache_load(&dir_s, url, "head", 100, 50).is_none());
        head_cache_save(&dir_s, url, "head", &vec![7u8; 50]);
        assert_eq!(
            head_cache_load(&dir_s, url, "head", 100, 50),
            Some(vec![7u8; 50])
        );
        head_cache_save(&dir_s, url, "head", &vec![7u8; 20]);
        assert!(
            head_cache_load(&dir_s, url, "head", 100, 50).is_none(),
            "short file is a miss"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn small_matroska_footer_shares_cues_request_without_widening_the_parser_input() {
        let off = 94_468_987_951u64;
        let len = 560_284;
        let end = off + len;
        assert_eq!(cues_request_end(off, len, end + 5_127), Some(end + 5_127));
        assert_eq!(cues_request_end(off, len, end + 65_537), Some(end));
        assert_eq!(cues_request_end(0, 32 * BLOCK, 32 * BLOCK + 1), Some(32 * BLOCK));
        assert_eq!(cues_request_end(off, len, end - 1), None);
        assert_eq!(cues_request_end(u64::MAX, 2, u64::MAX), None);
    }

    #[test]
    fn player_can_read_trailing_tags_without_a_second_origin_request() {
        let total = 96 * BLOCK;
        let cues_len = 560_284;
        let footer = 5_127;
        let offset = total - cues_len - footer;
        let (cache, origin, dir) = hang_regression_cache("cues-and-footer", total);
        let bytes = opening_span(&cache.shared, offset, cues_len, None).unwrap();
        assert_eq!(bytes.len() as u64, cues_len, "only Cues reach the index parser");
        assert_eq!(bytes[0], (offset % 251) as u8);
        assert_eq!(read_fast(cache.port(), offset + cues_len, footer as usize), footer as usize);
        let tail_requests: Vec<_> = origin.fetches().into_iter()
            .filter(|(_, start, _)| *start >= offset).map(|(_, start, length)| (start, length)).collect();
        assert_eq!(tail_requests, vec![(offset, cues_len + footer)]);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn cues_cache_rejects_a_blob_that_does_not_fit_its_span() {
        let dir = std::env::temp_dir().join(format!("nvp-cues-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let dir_s = dir.to_string_lossy().to_string();
        let url = "https://cdn.example/x.mkv?cues=1";
        let part = "cues-0-2097152";
        let path = head_cache_dir(&dir_s).join(head_cache_key(url, part));
        head_cache_save(&dir_s, url, part, &vec![3u8; 3 << 20]);
        assert!(path.exists());
        assert!(head_cache_load_cues(&dir_s, url, part, 0, 2 << 20, 4 << 20).is_none());
        assert!(!path.exists(), "a blob outside its span is deleted");
        head_cache_save(&dir_s, url, part, &vec![4u8; 2 << 20]);
        assert_eq!(
            head_cache_load_cues(&dir_s, url, part, 0, 2 << 20, 4 << 20),
            Some(vec![4u8; 2 << 20])
        );
        assert!(
            head_cache_load_cues(&dir_s, url, part, u64::MAX - 1, 2, u64::MAX).is_none(),
            "an overflowing span is a miss"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn hot_ram_is_three_media_seconds_plus_headroom_with_a_fixed_ceiling() {
        let mib = 1024.0 * 1024.0;
        assert_eq!(hot_ram_target(0.0), 24 * BLOCK);
        assert_eq!(hot_ram_target(1_000_000.0), 24 * BLOCK);
        assert_eq!(hot_ram_target(10e6), (10e6 * 3.0 + 16.0 * mib) as u64);
        assert_eq!(hot_ram_target(200e6), 56 * BLOCK);
    }

    #[test]
    fn packet_coverage_requires_a_complete_contiguous_local_copy() {
        let dir = std::env::temp_dir().join(format!("nvp-reserve-{}", std::process::id()));
        let cold = Cold::open(dir.to_str().unwrap(), 12 * BLOCK);
        let mut hot = Hot::new(8);
        let bytes = Arc::new(vec![7; BLOCK as usize]);
        let cursor = BLOCK + 1024;
        let total = 4 * BLOCK + 20;
        assert!(cold.put(0, &bytes[..2048]));
        assert!(cold.put(1, &bytes[..2048]));
        assert!(cold.put(3, &bytes));
        assert!(cold.put(4, &bytes[..20]));
        assert_eq!(hot.packet_coverage(&cold, 0, cursor, 8, total), (cursor, false));
        hot.insert(1, bytes.clone(), 1, 8);
        assert_eq!(hot.packet_coverage(&cold, 0, cursor, 8, total), (2 * BLOCK, false));
        hot.insert(2, bytes.clone(), 1, 8);
        assert_eq!(hot.packet_coverage(&cold, 0, cursor, 8, total), (total, false));
        assert_eq!(hot.packet_coverage(&cold, BLOCK, 4 * BLOCK, 8, total), (total, false));
        assert_eq!(hot.packet_coverage(&cold, 3 * BLOCK, 4 * BLOCK, 8, total), (total, true));
        assert_eq!(hot.packet_coverage(&cold, 0, cursor, 1, total), (2 * BLOCK, false));
        let locked = cold.index.lock().unwrap();
        assert_eq!(hot.packet_coverage(&cold, 0, cursor, 8, total), (cursor, false));
        drop(locked);
        drop(cold);
        std::fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn pressure_only_releases_complete_mirrors_outside_the_active_window() {
        let dir = std::env::temp_dir().join(format!("nvp-mirrors-{}", std::process::id()));
        let cold = Cold::open(dir.to_str().unwrap(), 64 * BLOCK);
        let mut hot = Hot::new(40);
        for b in 0..32 {
            let bytes = Arc::new(vec![b as u8; 8192]);
            if b == 0 {
                assert!(cold.put_span(0, &bytes[..64]));
            } else if b == 1 {
                assert!(cold.put_span(BLOCK + 4, &bytes[4..]));
            } else if b != 2 {
                assert!(cold.put(b, &bytes));
            }
            assert!(hot.insert(b, bytes, 12, 31).is_none());
        }
        hot.release_mirrors(&cold, 12 * BLOCK, 16 * BLOCK);
        let kept: Vec<_> = (0..3).chain(8..16).collect();
        assert_eq!(hot.map.keys().copied().collect::<Vec<_>>(), kept);
        assert_eq!(hot.order.iter().copied().collect::<Vec<_>>(), kept);
        assert_eq!(cold.get(28, 8192).unwrap(), vec![28; 8192]);
        assert_eq!(hot.cap, 40);
        drop(cold);
        std::fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn cold_serves_a_one_mib_block_from_disk_under_five_ms() {
        let dir = std::env::temp_dir().join(format!("nvp-cold-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let dir_s = dir.to_string_lossy().to_string();
        let c = Cold::open(&dir_s, 64 * BLOCK);
        let data = vec![9u8; BLOCK as usize];
        for b in 0..32 {
            assert!(c.put(b, &data));
        }
        assert!(c.has(0), "cold index holds block 0");
        assert_eq!(c.resident.load(Ordering::Relaxed), 32 * BLOCK);
        assert!(c.put(0, &data));
        assert_eq!(c.resident.load(Ordering::Relaxed), 32 * BLOCK);
        let mut times: Vec<f64> = (0..32)
            .map(|b| {
                let t = std::time::Instant::now();
                let got = c.get(b, BLOCK).expect("cold block");
                assert_eq!(got.len(), BLOCK as usize);
                t.elapsed().as_secs_f64() * 1000.0
            })
            .collect();
        times.sort_by(|a, b| a.partial_cmp(b).unwrap());
        let p95 = times[(times.len() as f64 * 0.95) as usize];
        let median = times[times.len() / 2];
        eprintln!("cold 1 MiB p95 {p95:.2} ms (median {median:.2})");
        // The gate is p95 <= 5 ms on an idle disk (measured 0.37 ms). This
        // test also runs on loaded CI boxes, so it asserts the median hard and
        // lets a single noisy pread through.
        assert!(median <= 5.0, "cold 1 MiB median {median:.2} ms");
        assert!(p95 <= 15.0, "cold 1 MiB p95 {p95:.2} ms");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn whole_needs_room_and_a_small_file() {
        let gib = 1024u64 * 1024 * 1024;
        assert!(whole_allowed(gib, 20 * 1024));
        assert!(!whole_allowed(gib, 1024), "1 GiB is not 5% of 1 GiB free");
        assert!(!whole_allowed(3 * gib, 100 * 1024), "over the 2 GiB limit");
        assert!(!whole_allowed(gib, 0));
    }

    #[test]
    fn seek_decision_near_and_far() {
        let head = 100u64 << 20;
        assert_eq!(seek_decision(0, 0, false, true), SeekAction::Near);
        assert_eq!(
            seek_decision(head + SEEK_WINDOW, head, false, true),
            SeekAction::Near,
            "exactly 8 MiB is still the same position"
        );
        assert_eq!(
            seek_decision(head + SEEK_WINDOW + 1, head, false, true),
            SeekAction::Seek,
            "more than 8 MiB is a seek"
        );
        assert_eq!(
            seek_decision(head.saturating_sub(SEEK_WINDOW + 1), head, false, true),
            SeekAction::Seek,
            "a backwards jump is a seek too"
        );
    }

    #[test]
    fn seek_decision_tail_probe_is_exempt() {
        let total = 4u64 << 30;
        let tail_start = total - (1 << 20);
        // Inside the last 32 MiB: no cancel and no playhead move, whether this
        // request is the newest one or not.
        assert_eq!(seek_decision(tail_start, 0, true, true), SeekAction::Tail);
        assert_eq!(seek_decision(tail_start, 0, true, false), SeekAction::Tail);
        // A range outside the tail follows the normal playhead rules.
        assert_eq!(seek_decision(0, total / 2, false, true), SeekAction::Seek);
    }

    #[test]
    fn seek_decision_parallel_request_is_served_but_does_not_move_playhead() {
        let head = 100u64 << 20;
        assert_eq!(
            seek_decision(head, 0, false, false),
            SeekAction::Near,
            "an older parallel range is served, not closed"
        );
        assert_eq!(
            seek_decision(head + (20 << 20), 0, false, false),
            SeekAction::Near,
            "even far away, a parallel range does not own the playhead"
        );
    }

    #[test]
    fn body_timeout_is_length_aware() {
        use std::time::Duration;
        // Floor applies to small bodies.
        assert_eq!(body_timeout(0), Duration::from_secs(20));
        assert_eq!(body_timeout(1 << 20), Duration::from_secs(20));
        // 4 MiB at 100 KiB/s ~= 41 s.
        assert_eq!(body_timeout(4 << 20), Duration::from_secs(41));
        // The old fixed 20 s would have killed a 16 MiB chunk below ~0.8 MB/s.
        assert_eq!(body_timeout(16 << 20), Duration::from_secs(164));
        assert!(body_timeout(16 << 20) > Duration::from_secs(20) * 8);
    }

    #[test]
    fn assembler_emits_aligned_blocks() {
        let mut got = Vec::new();
        let mut a = BlockAssembler::new(0, 4);
        a.push(&[0, 1, 2, 3, 4, 5, 6, 7], |b, d| got.push((b, d)));
        a.finish(8, |b, d| got.push((b, d)));
        assert_eq!(got, vec![(0, vec![0, 1, 2, 3]), (1, vec![4, 5, 6, 7])]);
    }

    #[test]
    fn assembler_skips_unaligned_head_and_finishes_eof() {
        let mut got = Vec::new();
        let mut a = BlockAssembler::new(2, 4);
        a.push(&[1, 2, 3, 4, 5, 6, 7, 8, 9], |b, d| got.push((b, d)));
        // The partial tail is discarded unless the stream reached EOF.
        a.finish(100, |b, d| got.push((b, d)));
        assert_eq!(got, vec![(1, vec![3, 4, 5, 6])]);

        let mut got = Vec::new();
        let mut a = BlockAssembler::new(2, 4);
        a.push(&[1, 2, 3, 4, 5, 6, 7, 8, 9], |b, d| got.push((b, d)));
        a.finish(11, |b, d| got.push((b, d)));
        assert_eq!(
            got,
            vec![(1, vec![3, 4, 5, 6]), (2, vec![7, 8, 9])]
        );
    }




    #[test]
    fn forward_window_seek_keeps_the_open_region_alive() {
        let cache_region = crate::streaming::Region::new(0, 10_000_000_000, false);
        cache_region.publish(0, &vec![1u8; 65536]);
        let ahead = reuse_gap_bytes(40_000_000);
        assert!(cache_region.pending_window(ahead / 2, ahead));
        assert!(!cache_region.pending_window(ahead * 2, ahead));
        cache_region.cancel.cancel();
        assert!(!cache_region.pending_window(ahead / 2, ahead));
    }

    #[test]
    fn passive_wait_requires_a_live_region_within_reuse_ahead() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-passive-wait-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        shared.streams.cancel(true);
        let start = 40 * BLOCK;
        assert!(!shared.delivery_pending(start));
        let region = shared.register_stream(start, total, false, false).unwrap();
        region.publish(start, &vec![7; 65536]);
        let position = region.position.load(Ordering::Acquire);
        let ahead = shared.reuse_ahead();
        assert!(!shared.delivery_pending(position - 1));
        assert!(shared.delivery_pending(position));
        assert!(shared.delivery_pending(position + ahead));
        assert!(!shared.delivery_pending(position + ahead + 1));
        assert!(!shared.delivery_pending(start - 1));
        region.limit.store(position + BLOCK, Ordering::Release);
        assert!(!shared.delivery_pending(position + BLOCK));
        region.limit.store(position, Ordering::Release);
        assert!(shared.covered_now(position - 1));
        assert!(!shared.delivery_pending(position - 1));
        assert!(!shared.delivery_pending(position));
        region.limit.store(total, Ordering::Release);
        region.fail("test stream failed");
        assert!(shared.covered_now(position - 1));
        assert!(!shared.delivery_pending(position - 1));
        assert!(!shared.delivery_pending(position));
        region.cancel.cancel();
        assert!(!shared.delivery_pending(position));
        shared.streams.cancel(true);
        let metadata = shared.register_stream(start, total, true, false).unwrap();
        assert!(!shared.delivery_pending(start));
        metadata.cancel.cancel();
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn playback_miss_extends_a_live_short_region_and_waits_without_redial() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-short-region-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        shared.streams.cancel(true);
        let start = 40 * BLOCK;
        let region = shared.register_stream(start, start + BLOCK, false, false).unwrap();
        region.publish(start, &vec![7; 65536]);
        let position = region.position.load(Ordering::Acquire);
        let ahead = shared.reuse_ahead();
        let target = position + ahead;
        assert!(!region.pending_window(target, ahead));
        let parallel = shared.stream_at(target, false, PARALLEL_GEN).unwrap();
        assert!(Arc::ptr_eq(&region, &parallel));
        assert!(region.limit.load(Ordering::Acquire) > target);
        assert!(!region.cancel.cancelled());
        region.limit.store(start + BLOCK, Ordering::Release);
        let reused = shared.stream_at(target, false, shared.req_gen.load(Ordering::Relaxed))
            .unwrap();
        assert!(Arc::ptr_eq(&region, &reused));
        assert_eq!(region.limit.load(Ordering::Acquire), total);
        assert!(region.pending_window(target, ahead));
        assert!(!region.cancel.cancelled());
        assert_eq!(shared.streams.regions.lock().unwrap().len(), 1);
        let requests = origin.fetches().len();
        let (sender, receiver) = std::sync::mpsc::channel();
        let reader_shared = shared.clone();
        let generation = shared.req_gen.load(Ordering::Relaxed);
        let reader = std::thread::spawn(move || {
            let mut output = [0; 32];
            let result = reader_shared.read_live(target, &mut output, false, false, generation, None);
            sender.send((result, output)).unwrap();
        });
        assert!(matches!(receiver.recv_timeout(std::time::Duration::from_millis(50)),
            Err(std::sync::mpsc::RecvTimeoutError::Timeout)));
        region.publish(target, &[9; 32]);
        shared.signal();
        let (result, output) = receiver.recv_timeout(std::time::Duration::from_secs(1)).unwrap();
        assert_eq!(result.unwrap(), output.len());
        assert_eq!(output, [9; 32]);
        reader.join().unwrap();
        assert!(!region.cancel.cancelled());
        assert_eq!(origin.fetches().len(), requests);
        let far = region.position.load(Ordering::Acquire) + ahead + 1;
        let (replacement, created) = shared.register_stream_created(far, total, false, false, false)
            .unwrap();
        assert!(created);
        assert!(!Arc::ptr_eq(&region, &replacement));
        assert!(region.cancel.cancelled());
        replacement.limit.store(far, Ordering::Release);
        let (after_finished, created) = shared.register_stream_created(far + 1, total,
            false, false, false).unwrap();
        assert!(created);
        assert!(!Arc::ptr_eq(&replacement, &after_finished));
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn forward_reuse_gap_is_one_and_a_half_seconds_floored_at_sixteen_mib() {
        assert_eq!(reuse_gap_bytes(0), 16 << 20);
        assert_eq!(reuse_gap_bytes(8_000_000), 16 << 20);
        assert_eq!(reuse_gap_bytes(40_000_000), 60_000_000);
    }

    #[test]
    fn cancel_bridge_propagates_a_seek_to_a_waiting_request() {
        let parent = Arc::new(crate::transport::Cancellation::default());
        let child = Arc::new(crate::transport::Cancellation::default());
        let bridge = CancelBridge::spawn(parent.clone(), child.clone());
        assert!(!child.cancelled());
        parent.cancel();
        let deadline = std::time::Instant::now() + std::time::Duration::from_millis(250);
        while !child.cancelled() && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        assert!(child.cancelled());
        drop(bridge);
    }

    #[test]
    fn a_seek_joins_a_pending_stream_only_within_the_join_window() {
        // A seek that opens a stream must keep it when mpv's index read lands
        // a few MiB further on; a target far ahead is still a real seek.
        let ahead = seek_join_ahead(16 << 20);
        assert_eq!(ahead, 32 << 20, "the join window is at least 32 MiB");
        assert!(seek_joins_stream(false, false, 0, 0, 8 << 20, ahead));
        assert!(seek_joins_stream(false, false, 0, 100 << 20, 120 << 20, ahead));
        assert!(!seek_joins_stream(false, false, 0, 0, 40 << 20, ahead));
        assert!(!seek_joins_stream(false, false, 100 << 20, 100 << 20, 50 << 20, ahead));
        assert!(!seek_joins_stream(true, false, 0, 0, 1, ahead));
        assert!(!seek_joins_stream(false, true, 0, 0, 1, ahead));
        // A second seek under a second later in the same window is one gesture.
        assert!(seek_coalesces(400, 8 << 20, 12 << 20, ahead));
        assert!(!seek_coalesces(1_200, 8 << 20, 12 << 20, ahead));
        assert!(!seek_coalesces(400, 8 << 20, 80 << 20, ahead));
    }

    #[test]
    fn the_stream_park_target_is_capped_at_the_120_s_window() {
        // A fast link used to pull ~480 s (980 MB of a 16 Mbps file) before the
        // first frame. The cap is 120 s ahead of the cursor, with a 4 MiB floor.
        assert_eq!(park_target(500 << 20, 120 << 20, 8 << 20), 120 << 20);
        assert_eq!(park_target(500 << 20, 8 << 20, 8 << 20), 12 << 20);
        assert_eq!(park_target(100 << 20, 120 << 20, 8 << 20), 100 << 20);
    }

    #[test]
    fn read_ahead_helper_stops_at_the_window_and_disk_budget() {
        assert_eq!(assist_fill_end(200, 100, 180, 1_000), Some(180));
        assert_eq!(assist_fill_end(200, 100, 1_000, 150), Some(150));
        assert_eq!(assist_fill_end(200, 100, 80, 1_000), None);
        assert_eq!(assist_fill_end(90, 100, 1_000, 1_000), None);
    }

    #[test]
    fn decoder_trickle_resumes_the_same_response_without_gaps_or_duplicate_ranges() {
        trickle_reopens("trickle", None);
    }

    /// The live freeze of 24 December: the lane under the playhead was one half
    /// of a split file, and only an open-ended stream could be replaced.
    #[test]
    fn a_crawling_lane_of_a_split_file_is_replaced_too() {
        trickle_reopens("trickle-lane", Some(46 * BLOCK));
    }

    fn trickle_reopens(name: &str, lane_end: Option<u64>) {
        use std::time::{Duration, Instant};
        let total = 512 * BLOCK;
        let rate = BLOCK;
        let origin = VirtualOrigin::start(total, Duration::from_millis(5), rate);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-{name}-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 16, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(58.7), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let scope = shared.scope;
        crate::origin::install_test_policy(scope, crate::origin::real_test_policy());
        let start = 40 * BLOCK + 127;
        let (generation, _) = shared.begin_request(start, 1);
        shared.settle_until.store(0, Ordering::Release);
        cache.first_frame();
        cache.observe_media(4.6);
        cache.player_reserve(None, false, false, false, false);
        if let Some(end) = lane_end {
            let lane = Arc::new(crate::streaming::Region::supply_partition(start, end));
            shared.streams.regions.lock().unwrap().push(lane.clone());
            shared.spawn_worker(move |s| crate::transport::scoped_priority(1,
                || s.receive_stream(lane, Instant::now(), generation)));
        }
        let reader = shared.clone();
        let (send, recv) = std::sync::mpsc::sync_channel(1);
        let worker = std::thread::spawn(move || {
            let mut offset = start;
            let mut output = [0; 65536];
            while offset < start + 5 * BLOCK {
                let n = reader.read_at(offset, &mut output, generation, false, false, None)?;
                anyhow::ensure!(n > 0, "ended mid-read");
                anyhow::ensure!(output[..n].iter().enumerate().all(|(i, &b)|
                    b == ((offset + i as u64) % 251) as u8), "byte mismatch at {offset}");
                offset += n as u64;
            }
            let _ = send.send(());
            Ok::<_, anyhow::Error>(())
        });
        let began = Instant::now();
        let mut finished = false;
        while began.elapsed() < Duration::from_secs(10) {
            cache.decoder_wait(true);
            match recv.recv_timeout(Duration::from_millis(500)) {
                Ok(()) => { finished = true; break; }
                Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
                Err(_) => {}
            }
        }
        let starts: Vec<_> = origin.fetches().into_iter().filter_map(|(_, offset, _)|
            (offset >= start && offset < start + 6 * BLOCK).then_some(offset)).collect();
        drop_cache_bounded(cache);
        worker.join().unwrap().unwrap();
        crate::origin::remove_test_policy(scope);
        drop(origin);
        let _ = std::fs::remove_dir_all(&dir);
        assert!(finished);
        assert_eq!(starts.len(), 2, "expected exactly one reconnect, got {starts:?}");
        assert_eq!(starts[0], start);
        assert!(starts[1] > start && starts[1] < start + 5 * BLOCK);
    }

    fn with_assist_stream(name: &str,
        check: impl FnOnce(&Shared, &Arc<crate::streaming::Region>, u64)) {
        let total = 512 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-{name}-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 128, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(128.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let request = shared.request_gate.lock().unwrap();
        crate::origin::install_test_policy(shared.scope, crate::origin::real_test_policy());
        let cursor = 40 * BLOCK;
        let (_, action) = shared.begin_request(cursor, 1);
        assert_eq!(action, SeekAction::Seek);
        shared.streams.cancel(true);
        let region = shared.register_stream(cursor, total, false, false).unwrap();
        *shared.media_position.lock().unwrap() = Some((10.0, cursor));
        shared.settle_until.store(3_000, Ordering::Relaxed);
        shared.seed.store(32 * BLOCK, Ordering::Relaxed);
        shared.bitrate.store(32 * BLOCK, Ordering::Relaxed);
        shared.fetch_rate.store(BLOCK / 2, Ordering::Relaxed);
        // This fixture advances a synthetic, already-admitted body by
        // hand. In production the pump supplies this proof after its 206.
        shared.learn_total(total);
        shared.inner.routes.state.lock().unwrap().direct = true;
        shared.start_measuring(&region, AssistFile {
            identity: assist_identity(&url, false), total, etag: None,
        });
        let epoch = shared.epoch.load(Ordering::Relaxed);
        let scope = shared.scope;
        check(shared, &region, epoch);
        shared.streams.cancel(true);
        drop(request);
        drop_cache_bounded(cache);
        crate::origin::remove_test_policy(scope);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn playback_disk_ceiling_precedes_bitrate_and_reserves_device_space() {
        let huge = 250_u64 << 30;
        assert_eq!(disk_write_limit(huge, None), 0);
        assert_eq!(disk_write_limit(huge, Some(500)), 0);
        assert_eq!(disk_write_limit(huge, Some(MIN_FREE_MB)), 0);
        assert_eq!(disk_write_limit(huge, Some(MIN_FREE_MB + 128)), 64 * BLOCK);
        assert_eq!(disk_write_limit(huge, Some(20 * 1024)), 1024 * BLOCK);
        assert_eq!(disk_write_limit(huge, Some(u64::MAX)), 4_u64 << 30);
        assert_eq!(disk_write_limit(7168, Some(100_000)), 7168);
        assert_eq!(free_mb("nvp\0invalid"), None);
        assert!(free_mb(".").is_some());
    }

    #[test]
    #[cfg(target_os = "macos")]
    fn steady_playback_uses_only_current_reader_and_forgets_lead_on_interruptions() {
        let total = 16_384 * BLOCK;
        let source = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", source.port);
        let dir = std::env::temp_dir().join(format!("lead-{}-{}", std::process::id(), source.port));
        let key = "local-steady-reader";
        let cfg = Config { hot_mb: 64, dir: dir.to_string_lossy().into_owned(), ahead_mb: 384, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(2048.0), Some(total), key).unwrap();
        let s = &cache.shared;
        let request = s.request_gate.lock().unwrap();
        let cursor = 48 * BLOCK;
        s.begin_request(cursor, 1);
        s.streams.cancel(true);
        let region = s.register_stream(cursor, total, false, false).unwrap();
        let epoch = s.epoch.load(Ordering::Acquire);
        region.position.store(cursor + 8 * BLOCK, Ordering::Release);
        s.settle_until.store(0, Ordering::Relaxed);
        s.ahead_blocks.store(384, Ordering::Relaxed);
        *s.watch_progress.lock().unwrap() = WatchProgress { last: Some((9_000, 6.0)), clean_ms: 6_000 };
        let normal = PlayerReserve { epoch, observed_ms: 9_000, ahead: Some(4.0), paused: false, seeking: false };
        let check = |report: PlayerReserve| {
            *s.player_reserve.lock().unwrap() = Some(report);
            s.update_playback_cap(&mut buffer::FillRate::default(), 9_000, cursor, 1.0, Some(240));
            s.pump_target(cursor, Some(240)) - cursor
        };
        // There is no observed playhead before the first picture. The
        // existing four-block startup guard must still be effective.
        assert_eq!(check(normal), 4 * BLOCK, "no early start");
        assert_eq!(s.steady_lead.load(Ordering::Relaxed), 0);
        cache.first_frame();
        *s.media_position.lock().unwrap() = Some((6.0, cursor));
        assert_eq!(check(normal), 8 * BLOCK, "no acceleration without a positive device signal");
        cache.player_reserve(Some(4.0), false, false, false, true);
        assert_eq!(check(normal), 96 * BLOCK);
        cache.player_reserve(Some(4.0), false, false, false, false);
        assert_eq!(s.steady_lead.load(Ordering::Relaxed), 0, "heat cancels optional work");
        assert_eq!(check(normal), 8 * BLOCK);
        cache.player_reserve(Some(4.0), false, false, false, true);
        assert_eq!(check(normal), 96 * BLOCK);
        assert_eq!(s.demand_ahead(64 * BLOCK), 8 * BLOCK, "seek allowance unchanged");
        assert_eq!(s.pump_target(cursor, Some(32)), cursor + 32 * BLOCK);
        for report in [PlayerReserve { paused: true, ..normal }, PlayerReserve { seeking: true, ..normal },
            PlayerReserve { ahead: Some(0.5), ..normal }, PlayerReserve { observed_ms: 1, ..normal },
            PlayerReserve { epoch: epoch.wrapping_add(1), ..normal }] {
            assert_eq!(check(report), 8 * BLOCK);
        }
        assert_eq!(check(normal), 96 * BLOCK);
        region.cancel.cancel();
        assert_eq!(check(normal), 8 * BLOCK);
        assert_eq!(s.supply_assists.load(Ordering::Relaxed), 0);
        s.seek_cancel(120 * BLOCK, 2, None);
        assert_eq!(s.steady_lead.load(Ordering::Relaxed), 0);
        drop(request);
        drop_cache_bounded(cache);
        drop(source);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn packet_length_requires_origin_evidence_and_a_stable_file() {
        let total = 128 * BLOCK;
        for hint in [Some(total), None] {
            let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 64 * BLOCK);
            let url = format!("http://127.0.0.1:{}/media", origin.port);
            let dir = std::env::temp_dir().join(format!("nvp-packet-size-{}-{}", std::process::id(), origin.port));
            let cfg = Config { hot_mb: 8, dir: dir.to_string_lossy().into_owned(), ahead_mb: 8, chunk_mb: 2 };
            let cache = Cache::start_key(&url, cfg, Some(32.0), hint, &url).unwrap();
            assert!(!cache.ram_only_ahead());
            cache.shared.cold.set_budget(BLOCK - 1);
            assert!(cache.ram_only_ahead());
            cache.shared.set_duration(1.0);
            assert_eq!(cache.shared.cold.budget.load(Ordering::Relaxed), BLOCK - 1,
                "late duration must not lift the write limit");
            if hint.is_none() {
                assert_eq!(cache.measured_packet_length(), Some(total));
            } else {
                assert_eq!(cache.measured_packet_length(), None);
            }
            cache.shared.learn_total(total - BLOCK);
            assert_eq!(cache.measured_packet_length(), None);
            assert_eq!(cache.packet_reserve(), (0.0, false));
            drop_cache_bounded(cache);
            drop(origin);
            let _ = std::fs::remove_dir_all(dir);
        }
    }

    #[test]
    fn a_slow_open_reader_skips_a_cold_gap_after_a_real_seek_only() {
        with_assist_stream("open-seek-reach", |s, region, _| {
            let from = region.start;
            let target = from + 11 * BLOCK;
            assert_eq!(s.open_seek_reach(target, from), None, "startup");
            s.startup.frame();
            assert_eq!(s.open_seek_reach(from, target), None, "rewind");
            s.fetch_rate.store(0, Ordering::Relaxed);
            assert_eq!(s.open_seek_reach(target, from), None, "unmeasured");
            s.fetch_rate.store(12 * BLOCK, Ordering::Relaxed);
            assert_eq!(s.open_seek_reach(target, from), None, "fast pipe");
            s.fetch_rate.store(BLOCK / 2, Ordering::Relaxed);
            assert_eq!(s.open_seek_reach(target, from), Some(SEEK_BODY.max(BLOCK)));
            *s.last_seek.lock().unwrap() = None;
            assert_eq!(s.begin_request(target, 1).1, SeekAction::Seek);
            assert!(region.cancel.cancelled());
            assert_eq!(s.cursor.load(Ordering::Relaxed), target);
        });
    }

    #[test]
    fn slow_reader_distinguishes_two_quick_seeks_from_a_single_snapped_seek() {
        with_assist_stream("rapid-open-seeks", |s, region, _| {
            s.startup.frame();
            let from = region.start;
            let target = from + 12 * BLOCK;
            *s.last_seek.lock().unwrap() = Some(SeekGet {
                start: from, at_ms: crate::origin::now_ms(), awaiting_commit: None,
            });
            assert_eq!(s.begin_request(target, 2), (PARALLEL_GEN, SeekAction::Near),
                "the first reply has no body yet");
            assert!(!region.cancel.cancelled());
            let progress = from + BLOCK / 2;
            s.read_pos.store(progress, Ordering::Relaxed);
            s.cursor.store(progress, Ordering::Relaxed);
            region.position.store(progress, Ordering::Release);
            assert_eq!(s.begin_request(from + BLOCK, 2), (PARALLEL_GEN, SeekAction::Near));
            assert!(!region.cancel.cancelled());
            let (generation, action) = s.begin_request(target, 2);
            assert_ne!(generation, PARALLEL_GEN);
            assert_eq!(action, SeekAction::Seek, "a new gesture must not wait out an 11 MiB gap");
            assert!(region.cancel.cancelled());
            assert_eq!(s.cursor.load(Ordering::Relaxed), target);
        });
    }

    #[test]
    fn a_fast_reader_can_still_join_the_second_open_seek() {
        with_assist_stream("rapid-fast-seeks", |s, region, _| {
            s.startup.frame();
            let from = region.start;
            let progress = from + BLOCK / 2;
            s.read_pos.store(progress, Ordering::Relaxed);
            s.cursor.store(progress, Ordering::Relaxed);
            region.position.store(progress, Ordering::Release);
            s.fetch_rate.store(12 * BLOCK, Ordering::Relaxed);
            *s.last_seek.lock().unwrap() = Some(SeekGet {
                start: from, at_ms: crate::origin::now_ms(), awaiting_commit: None,
            });
            assert_eq!(s.begin_request(from + 12 * BLOCK, 2), (PARALLEL_GEN, SeekAction::Near));
            assert!(!region.cancel.cancelled());
        });
    }

    #[test]
    fn buffer_pump_obeys_storage_and_explicit_demand_without_changing_seek_or_prediction() {
        with_assist_stream("buffer-pump", |s, primary, epoch| {
            s.startup.frame();
            let cursor = primary.start;
            let mut sample = buffer::FillRate::default();
            s.ahead_blocks.store(128, Ordering::Relaxed);
            *s.watch_progress.lock().unwrap() = WatchProgress {
                last: Some((50_000, 120.0)), clean_ms: 120_000,
            };
            let healthy = PlayerReserve {
                epoch, observed_ms: 50_000, ahead: Some(10.0), paused: false, seeking: false,
            };
            *s.player_reserve.lock().unwrap() = Some(healthy);
            let watch = s.watch_ahead_blocks();
            assert_eq!(watch, Some(128));
            primary.position.store(cursor + 20 * BLOCK, Ordering::Release);
            s.update_playback_cap(&mut sample, 50_000, cursor, 5.0, watch);
            assert_eq!(s.pump_target(cursor, watch), cursor + 128 * BLOCK);
            primary.position.store(cursor + 36 * BLOCK, Ordering::Release);
            s.update_playback_cap(&mut sample, 52_000, cursor, 9.0, watch);
            let target = s.pump_target(cursor, watch);
            assert_eq!(target, cursor + 64 * BLOCK);
            assert_eq!(s.media_seconds_between(cursor, target), 16.0);
            assert_eq!(s.demand_ahead(32 * BLOCK), 240 * BLOCK, "seek reuse stays independent");
            assert!(!s.window_full.load(Ordering::Relaxed));
            assert_eq!(s.supply_assists.load(Ordering::Relaxed), 0);
            *s.player_reserve.lock().unwrap() = Some(PlayerReserve { paused: true, ..healthy });
            s.update_playback_cap(&mut sample, 52_500, cursor, 9.0, watch);
            assert_eq!(s.pump_target(cursor, watch), target, "pause cannot start a larger fill");
            *s.player_reserve.lock().unwrap() = Some(PlayerReserve { ahead: Some(1.5), ..healthy });
            s.update_playback_cap(&mut sample, 53_000, cursor, 9.0, watch);
            assert_eq!(s.pump_target(cursor, watch), cursor + 128 * BLOCK);
            s.cold.spent.store(true, Ordering::Relaxed);
            assert_eq!(s.pump_target(cursor, watch), cursor + 7 * BLOCK);
            s.demand_end.store(cursor + 12 * BLOCK, Ordering::Release);
            assert_eq!(s.pump_target(cursor, watch), cursor + 12 * BLOCK);
            s.playback_cap.store(3 * BLOCK, Ordering::Relaxed);
            s.seek_cancel(cursor + 200 * BLOCK, 8, None);
            assert_eq!(s.playback_cap.load(Ordering::Relaxed), u64::MAX);
        });
    }

    #[test]
    fn no_assist_immediately_after_seek_with_stale_low_fetch_rate() {
        with_assist_stream("assist-seek", |shared, region, epoch| {
            region.position.store(region.start + 4 * BLOCK, Ordering::Release);
            for now in [0, 999, 1_000, 2_999, 3_000, 4_999, 5_000] {
                shared.assist_fill_at(now);
                assert_ne!(shared.assist_epoch.load(Ordering::Relaxed), epoch);
                assert_eq!(region.limit.load(Ordering::Acquire), shared.inner.total);
            }
            region.position.store(region.start + 8 * BLOCK, Ordering::Release);
            shared.assist_fill_at(5_000);
            assert_eq!(shared.assist_epoch.load(Ordering::Relaxed), epoch);
        });
    }

    #[test]
    fn background_assist_samples_during_settle_but_waits_for_the_settle_deadline() {
        with_assist_stream("assist-short", |shared, region, epoch| {
            shared.fetch_rate.store(100 * BLOCK, Ordering::Relaxed);
            region.position.store(region.start + BLOCK, Ordering::Release);
            shared.assist_fill_at(1_000);
            region.position.store(region.start + 5 * BLOCK, Ordering::Release);
            shared.assist_fill_at(2_999);
            assert_ne!(shared.assist_epoch.load(Ordering::Relaxed), epoch);
            shared.assist_fill_at(3_000);
            assert_eq!(shared.assist_epoch.load(Ordering::Relaxed), epoch);
            let split = region.limit.load(Ordering::Acquire);
            assert!(split < shared.inner.total);
            let helper = shared.streams.regions.lock().unwrap().iter()
                .find(|other| !other.metadata && !Arc::ptr_eq(other, region)).cloned().unwrap();
            helper.cancel.cancel();
            region.limit.store(shared.inner.total, Ordering::Release);
            shared.assist_fill_at(7_000);
            assert_eq!(region.limit.load(Ordering::Acquire), shared.inner.total);
        });
    }

    #[test]
    fn no_assist_while_the_pump_is_parked_at_its_window() {
        with_assist_stream("assist-parked", |shared, region, epoch| {
            // ahead_blocks 4 parks the pump at cursor + 4 blocks: no progress
            // there is backpressure, not a slow origin.
            // Same delivery as the background rate test above
            // (4 blocks in 2 s), so only the parked guard prevents the helper.
            shared.ahead_blocks.store(4, Ordering::Relaxed);
            shared.fetch_rate.store(100 * BLOCK, Ordering::Relaxed);
            shared.assist_fill_at(3_000);
            region.position.store(region.start + 4 * BLOCK, Ordering::Release);
            shared.assist_fill_at(5_000);
            shared.assist_fill_at(9_000);
            assert_ne!(shared.assist_epoch.load(Ordering::Relaxed), epoch);
            assert_eq!(region.limit.load(Ordering::Acquire), shared.inner.total);
        });
    }

    #[test]
    fn no_assist_when_current_stream_rate_is_sufficient() {
        with_assist_stream("assist-fast", |shared, region, epoch| {
            shared.assist_fill_at(3_000);
            region.position.store(region.start + 16 * BLOCK, Ordering::Release);
            shared.assist_fill_at(5_000);
            assert_ne!(shared.assist_epoch.load(Ordering::Relaxed), epoch);
            assert_eq!(region.limit.load(Ordering::Acquire), shared.inner.total);
        });
    }

    #[test]
    fn no_assist_for_a_sustainable_stream_below_the_old_margin() {
        with_assist_stream("assist-sustainable", |shared, region, epoch| {
            shared.assist_fill_at(3_000);
            region.position.store(region.start + 9 * BLOCK, Ordering::Release);
            shared.assist_fill_at(5_000);
            assert_ne!(shared.assist_epoch.load(Ordering::Relaxed), epoch);
            assert_eq!(region.limit.load(Ordering::Acquire), shared.inner.total);
        });
    }

    #[test]
    fn no_assist_with_buffered_playback_or_unavailable_origin_budget() {
        with_assist_stream("assist-reserve", |shared, region, epoch| {
            let bytes = Arc::new(vec![7; BLOCK as usize]);
            for block in 40..56 {
                shared.hot.lock().unwrap().insert(block, bytes.clone(), 40, 128);
                assert!(shared.cold.put(block, &bytes));
            }
            assert!(shared.buffered_ahead_secs() >= 2.0);
            shared.assist_fill_at(3_000);
            region.position.store(region.start + 4 * BLOCK, Ordering::Release);
            shared.assist_fill_at(5_000);
            assert_ne!(shared.assist_epoch.load(Ordering::Relaxed), epoch);
            assert_eq!(region.limit.load(Ordering::Acquire), shared.inner.total);
            shared.cursor.store(56 * BLOCK, Ordering::Relaxed);
            shared.read_pos.store(56 * BLOCK, Ordering::Relaxed);
            let policy = crate::origin::policy_for(shared.scope);
            let url = shared.inner.url_now();
            let host = crate::origin::key(&url.parse::<ureq::http::Uri>().unwrap());
            policy.block(host, "connection refused");
            policy.block(host, "connection refused");
            assert!(policy.status(host).0.is_some());
            region.position.store(56 * BLOCK, Ordering::Release);
            shared.assist_fill_at(7_000);
            region.position.store(60 * BLOCK, Ordering::Release);
            shared.assist_fill_at(9_000);
            assert_ne!(shared.assist_epoch.load(Ordering::Relaxed), epoch);
            assert_eq!(region.limit.load(Ordering::Acquire), shared.inner.total);
        });
    }

    #[test]
    fn no_assist_when_parked_at_the_smaller_demand_ceiling() {
        with_assist_stream("assist-demand-park", |shared, region, epoch| {
            shared.startup.frame();
            let cursor = shared.cursor.load(Ordering::Relaxed);
            let target = cursor + shared.demand_ahead(shared.seed.load(Ordering::Relaxed));
            shared.assist_fill_at(3_000);
            region.position.store(target, Ordering::Release);
            shared.assist_fill_at(5_000);
            shared.assist_fill_at(9_000);
            assert_ne!(shared.assist_epoch.load(Ordering::Relaxed), epoch);
            assert_eq!(region.limit.load(Ordering::Acquire), shared.inner.total);
        });
    }

    #[test]
    fn admitted_helper_uses_background_priority_without_double_charging() {
        with_assist_stream("assist-background", |shared, region, epoch| {
            shared.assist_fill_at(3_000);
            region.position.store(region.start + 4 * BLOCK, Ordering::Release);
            shared.assist_fill_at(5_000);
            assert_eq!(shared.assist_epoch.load(Ordering::Relaxed), epoch);
            let helper = shared.streams.regions.lock().unwrap().iter()
                .find(|other| !other.metadata && !Arc::ptr_eq(other, region)).cloned().unwrap();
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
            while helper.position.load(Ordering::Acquire) == helper.start
                && std::time::Instant::now() < deadline {
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            assert!(helper.position.load(Ordering::Acquire) > helper.start);
            let policy = crate::origin::policy_for(shared.scope);
            assert_eq!(policy.test_priorities(), vec![0]);
            let host = crate::origin::key(&shared.inner.url_now().parse::<ureq::http::Uri>().unwrap());
            assert_eq!(policy.charged_connections(host), 1);
        });
    }

    #[test]
    fn decoder_assist_requires_fresh_playback_with_low_reserve_and_room() {
        let report = PlayerReserve { epoch: 1, observed_ms: 1_000, ahead: Some(2.0), paused: false, seeking: false };
        let eligible = |r: PlayerReserve| r.can_assist(2_000, 1, 1_900, true, false, false);
        assert!(eligible(report));
        for bad in [PlayerReserve { epoch: 0, ..report }, PlayerReserve { paused: true, ..report },
            PlayerReserve { seeking: true, ..report }, PlayerReserve { ahead: None, ..report },
            PlayerReserve { ahead: Some(3.01), ..report }, PlayerReserve { ahead: Some(-1.0), ..report }] {
            assert!(!eligible(bad));
        }
        assert!(!report.can_assist(6_001, 1, 0, true, false, false));
        assert!(!report.can_assist(2_000, 1, 2_010, true, false, false));
        assert!(!report.can_assist(2_000, 1, 0, false, false, false));
        assert!(!report.can_assist(2_000, 1, 0, true, true, false));
        assert!(!report.can_assist(2_000, 1, 0, true, false, true));
    }

    fn waiting_player(epoch: u64, now: u64) -> PlayerReserve {
        PlayerReserve { epoch, observed_ms: now, ahead: None, paused: false, seeking: false }
    }

    fn supply_lane(shared: &Shared) -> Option<Arc<crate::streaming::Region>> {
        shared.streams.regions.lock().unwrap().iter().find(|region| region.supply_assist).cloned()
    }

    /// Feed two demand reports four seconds apart while the only socket
    /// delivers a quarter of the movie's rate.
    fn slow_supply(shared: &Shared, region: &Arc<crate::streaming::Region>, epoch: u64, waiting: bool) {
        shared.assist_loopback.store(true, Ordering::Relaxed);
        for (now, blocks) in [(3_000, 1), (8_000, 5)] {
            region.position.store(region.start + blocks * BLOCK, Ordering::Release);
            shared.cursor.store(region.start + (blocks - 1) * BLOCK, Ordering::Release);
            *shared.decoder_need.lock().unwrap() = waiting.then_some((epoch, now));
            shared.assist_player_demand(waiting_player(epoch, now), now, epoch, 3_000);
        }
    }

    #[test]
    fn flat_low_reserve_without_a_starvation_report_still_needs_a_sustained_stall() {
        with_assist_stream("stalled-playing-lane", |shared, region, epoch| {
            shared.startup.frame();
            shared.assist_loopback.store(true, Ordering::Relaxed);
            region.position.store(region.start + BLOCK, Ordering::Release);
            shared.cursor.store(region.start, Ordering::Release);
            for (now, ahead) in [(3_000, 2.0), (5_999, 2.0), (6_000, 9.0),
                (12_000, 2.0), (14_999, 2.0), (15_000, 2.0)] {
                let report = PlayerReserve { ahead: Some(ahead), ..waiting_player(epoch, now) };
                shared.assist_player_demand(report, now, epoch, 3_000);
                assert_eq!(supply_lane(shared).is_some(), now == 15_000, "at {now} ms");
            }
        });
    }

    #[test]
    fn an_underrun_opens_the_second_lane_and_keeps_it_until_pause_or_seek() {
        with_assist_stream("starved-lane", |shared, region, epoch| {
            shared.startup.frame();
            slow_supply(shared, region, epoch, true);
            let lane = supply_lane(shared).expect("a buffering player must get a second lane");
            assert_eq!(lane.start, region.limit.load(Ordering::Acquire));
            // Still buffering two seconds later: the lane must not be cancelled.
            *shared.decoder_need.lock().unwrap() = Some((epoch, 10_000));
            shared.assist_player_demand(waiting_player(epoch, 10_000), 10_000, epoch, 3_000);
            assert!(!lane.cancel.cancelled(), "buffering cancelled the lane that would have ended it");
            assert_eq!(shared.supply_assists.load(Ordering::Relaxed), 1);
            let paused = PlayerReserve { paused: true, ..waiting_player(epoch, 12_000) };
            shared.assist_player_demand(paused, 12_000, epoch, 3_000);
            assert!(lane.cancel.cancelled());
        });
    }

    #[test]
    fn a_finished_second_lane_only_splits_a_crawling_remainder_with_a_resident_bridge() {
        let run = |cover: bool, blocks_left: u64, waiting: bool| {
            let mut found = None;
            with_assist_stream(&format!("steal-{cover}-{blocks_left}-{waiting}"), |shared, region, epoch| {
                shared.startup.frame();
                shared.assist_loopback.store(true, Ordering::Relaxed);
                let position = region.start + BLOCK;
                let limit = position + blocks_left * BLOCK;
                region.position.store(position, Ordering::Release);
                region.partition_end.store(limit, Ordering::Release);
                region.limit.store(limit, Ordering::Release);
                shared.cursor.store(position, Ordering::Release);
                if cover {
                    assert!(shared.cold.put_span(limit, &vec![1; BLOCK as usize]));
                    assert!(shared.is_covered(limit / BLOCK));
                }
                *shared.last_supply_assist.lock().unwrap() = Some((epoch, 9_000));
                *shared.decoder_need.lock().unwrap() = waiting.then_some((epoch, 10_000));
                shared.assist_player_demand(waiting_player(epoch, 10_000), 10_000, epoch, 3_000);
                found = supply_lane(shared).map(|lane| {
                    assert_eq!(region.limit.load(Ordering::Acquire), lane.start);
                    assert_eq!(region.partition_end.load(Ordering::Acquire), lane.start);
                    ((lane.start - position) / BLOCK, (lane.limit.load(Ordering::Acquire) - position) / BLOCK)
                });
            });
            found
        };
        assert_eq!(run(true, 9, true), Some((3, 9)));
        assert_eq!(run(true, 3, true), None, "too little left to share");
        assert_eq!(run(true, 9, false), None, "nobody is waiting");
        assert_eq!(run(false, 9, true).unwrap().0, 9, "missing bytes after it still come first");
    }

    #[test]
    fn a_connection_that_outruns_the_movie_is_never_split() {
        // 4 MiB/s movie. The socket delivers the given blocks in its last second.
        let run = |name: &str, blocks: Option<u64>| {
            let mut opened = false;
            with_assist_stream(name, |shared, region, epoch| {
                shared.startup.frame();
                shared.assist_loopback.store(true, Ordering::Relaxed);
                let began = crate::origin::now_ms();
                region.publish(region.start, &[1; 1024]);
                let mut now = began;
                if let Some(blocks) = blocks {
                    for block in 0..blocks {
                        region.publish(region.start + 1024 + block * BLOCK, &vec![1; BLOCK as usize]);
                    }
                    now = began + 1_100;
                }
                shared.cursor.store(region.start, Ordering::Release);
                shared.settle_until.store(0, Ordering::Release);
                *shared.last_supply_assist.lock().unwrap() = Some((epoch, now));
                *shared.decoder_need.lock().unwrap() = Some((epoch, now));
                shared.assist_player_demand(waiting_player(epoch, now), now, epoch, 0);
                opened = supply_lane(shared).is_some();
            });
            opened
        };
        assert!(!run("fast-lane", Some(9)), "a fast connection was cut");
        assert!(!run("new-lane", None), "a brand new connection was cut");
        assert!(run("slow-lane", Some(1)), "a slow one still gets help at once");
    }

    #[test]
    fn a_seek_or_silent_player_still_releases_the_second_lane() {
        for (name, report, now) in [
            ("starved-seek", PlayerReserve { seeking: true, ..waiting_player(0, 9_000) }, 9_000),
            ("starved-stale", waiting_player(0, 8_000), 13_500),
        ] {
            with_assist_stream(name, |shared, region, epoch| {
                shared.startup.frame();
                slow_supply(shared, region, epoch, true);
                let lane = supply_lane(shared).expect("lane");
                shared.assist_player_demand(PlayerReserve { epoch, ..report }, now, epoch, 3_000);
                assert!(lane.cancel.cancelled(), "{name}");
            });
        }
    }

    #[test]
    fn a_resume_may_use_the_second_lane_before_its_first_picture() {
        with_assist_stream("starved-resume", |shared, region, epoch| {
            shared.resume_byte.store(region.start, Ordering::Relaxed);
            slow_supply(shared, region, epoch, true);
            let lane = supply_lane(shared).expect("lane");
            // mpv reports `seeking` until that first picture.
            *shared.decoder_need.lock().unwrap() = Some((epoch, 10_000));
            let resuming = PlayerReserve { seeking: true, ..waiting_player(epoch, 10_000) };
            shared.assist_player_demand(resuming, 10_000, epoch, 3_000);
            assert!(!lane.cancel.cancelled(), "mpv's own start cancelled the lane helping it");
        });
        with_assist_stream("unconfirmed-after-seek", |shared, region, epoch| {
            // This fixture already sought to 40 MiB. A zero resume hint
            // alone cannot convert a post-seek body into the opening GET.
            assert_ne!(epoch, 0);
            shared.resume_byte.store(0, Ordering::Relaxed);
            slow_supply(shared, region, epoch, true);
            assert!(supply_lane(shared).is_none());
        });
    }

    #[test]
    fn a_starved_player_does_not_wait_for_four_mebibytes() {
        let region = Arc::new(crate::streaming::Region::new(0, 64 * BLOCK, false));
        region.position.store(BLOCK, Ordering::Release);
        let sampled = |starved: bool, bytes: u64, elapsed: u64| {
            let mut sample = AssistSample::default();
            region.position.store(BLOCK, Ordering::Release);
            let demand = if starved { AssistDemand::Starved } else { AssistDemand::Background };
            assert!(sample.shortage(1, 1_000, 0, &region, 9e6, demand).is_none());
            region.position.store(BLOCK + bytes, Ordering::Release);
            let found = sample.shortage(1, 1_000 + elapsed, 0, &region, 9e6, demand).is_some();
            found
        };
        assert!(!sampled(true, 600_000, 999), "do not split on less than one second");
        assert!(sampled(true, 600_000, 1_000), "a full starved interval is enough");
        assert!(!sampled(false, 1_800_000, 3_000));
        assert!(sampled(true, 1_800_000, 2_000));
        assert!(!sampled(true, 40_000_000, 3_000), "a fast socket needs no help");
    }

    #[test]
    fn no_second_lane_without_a_wait_a_shortage_or_a_healthy_host() {
        with_assist_stream("starved-unknown", |shared, region, epoch| {
            shared.startup.frame();
            slow_supply(shared, region, epoch, false);
            assert!(supply_lane(shared).is_none(), "an unknown reserve alone is not demand");
        });
        with_assist_stream("starved-throttled", |shared, region, epoch| {
            shared.startup.frame();
            shared.throttle_until.store(u64::MAX, Ordering::Relaxed);
            slow_supply(shared, region, epoch, true);
            assert!(supply_lane(shared).is_none(), "Retry-After outranks an underrun");
        });
        with_assist_stream("starved-fast", |shared, region, epoch| {
            shared.startup.frame();
            shared.bitrate.store(BLOCK, Ordering::Relaxed);
            slow_supply(shared, region, epoch, true);
            assert!(supply_lane(shared).is_none(), "one socket already outruns the movie");
        });
    }

    #[test]
    fn recent_supply_expires_and_lane_rates_need_two_close_samples() {
        let mut supply = RecentSupply::default();
        assert_eq!(supply.current(0), None);
        supply.note(1_000, 20_500_000);
        assert_eq!(supply.current(601_000), Some(20_500_000));
        assert_eq!(supply.current(601_001), None);
        // One stall: the burst that ends it, or a dead second, keeps it slow.
        let mut stall = RecentSupply::default();
        for (at, bps) in [(0, 40), (2_000, 15), (4_000, 93)] { stall.note(at, bps); }
        assert_eq!(stall.current(4_000), Some(15));
        stall.note(60_000, 80);
        assert_eq!(stall.current(60_000), Some(80), "a later stall is measured afresh");
        stall.note(62_000, 0);
        assert_eq!(stall.current(62_000), Some(1), "dead is slow, not unknown");
        let lane = crate::streaming::Region::new(0, 64 * BLOCK, false);
        assert_eq!(lane.sample_rate(1_000, 0), None);
        assert_eq!(lane.sample_rate(1_200, 64 << 10), None, "a few chunks are not a rate");
        assert_eq!(lane.sample_rate(3_000, 2 * BLOCK), Some(BLOCK));
        assert_eq!(lane.sample_rate(9_000, 4 * BLOCK), None, "a long gap is not one stall");
    }

    #[test]
    fn a_corrected_listing_size_keeps_the_saved_index() {
        let real = 128 * BLOCK;
        let origin = VirtualOrigin::start(real, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-index-keep-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let (off, end) = (100 * BLOCK + 17, 101 * BLOCK);
        let open = |hint| Cache::start_key(&url,
            Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 }, Some(120.0), Some(hint), &url).unwrap();
        let read = |cache: &Cache| {
            let s = &cache.shared;
            s.start_stream(off, end, true, true, std::time::Instant::now(), 0).unwrap();
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(4);
            loop {
                if let Some(bytes) = s.read_cached_span(off, end - off) { return bytes; }
                assert!(std::time::Instant::now() < deadline, "index span never arrived");
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
        };
        let tail_reads = || origin.fetches().iter().filter(|(_, at, _)| *at == off).count();
        // The listing claims a few MiB that the origin does not have.
        let first = open(real + 4 * BLOCK);
        let bytes = read(&first);
        assert_eq!(first.shared.real_end(), real);
        assert!(first.shared.metadata_valid.load(Ordering::Acquire));
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        let saved = head_cache_dir(&dir).join(head_cache_key(&url, &metadata_span_part(off, end)));
        while !saved.exists() && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        drop_cache_bounded(first);
        assert_eq!(tail_reads(), 1);
        let second = open(real + 4 * BLOCK);
        assert_eq!(second.shared.inner.total, real);
        assert_eq!(read(&second), bytes);
        drop_cache_bounded(second);
        assert_eq!(tail_reads(), 1, "the second open fetched the index again");
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn an_index_read_to_an_overstated_end_is_saved_under_the_real_one() {
        let real = 128 * BLOCK;
        let origin = VirtualOrigin::start(real, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-index-eof-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let off = 126 * BLOCK + 17;
        let hint = real + 4 * BLOCK;
        let cache = Cache::start_key(&url,
            Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 }, Some(120.0), Some(hint), &url).unwrap();
        cache.shared.start_stream(off, hint, true, true, std::time::Instant::now(), 0).unwrap();
        let saved = head_cache_dir(&dir).join(head_cache_key(&url, &metadata_span_part(off, real)));
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(4);
        while !saved.exists() {
            assert!(std::time::Instant::now() < deadline, "the tail was thrown away");
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        // Reading on past the real end answers at once, not after 20 s.
        let asked = std::time::Instant::now();
        let live = crate::streaming::Region::new(off, hint, true);
        assert!(opening_read(&cache.shared, Some(&live), real, &mut [0; 16]).is_none());
        assert!(opening_span(&cache.shared, off, hint - off, None).is_none());
        assert!(asked.elapsed() < std::time::Duration::from_secs(1));
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn the_index_is_planned_with_the_origins_own_length() {
        fn element(id: u32, body: &[u8]) -> Vec<u8> {
            let mut out: Vec<u8> = id.to_be_bytes().into_iter().skip_while(|byte| *byte == 0).collect();
            out.push(0x10 | (body.len() >> 24) as u8);
            out.extend(&(body.len() as u32).to_be_bytes()[1..]);
            out.extend(body);
            out
        }
        fn number(id: u32, value: u64) -> Vec<u8> { element(id, &value.to_be_bytes()) }
        with_assist_stream("index-length", |shared, _, _| {
            let real = shared.inner.total - 4 * BLOCK;
            let points: Vec<u8> = (0..12u64).flat_map(|point| element(0xBB, &[number(0xB3, point * 1_000),
                element(0xB7, &[number(0xF7, 1), number(0xF1, 1_000 + point * BLOCK)].concat())].concat())).collect();
            let cues = element(0x1C53_BB6B, &points);
            let off = real - cues.len() as u64;
            let head = |segment: u64| element(0x1853_8067, &element(0x114D_9B74, &element(0x4DBB,
                &[element(0x53AB, &0x1C53_BB6Bu32.to_be_bytes()), number(0x53AC, off - segment)].concat())));
            let head = head(8);
            assert!(matches!(index::parse_head(&head, real), HeadPlan::NeedCues { off: at, .. } if at == off));
            shared.learn_total(real);
            shared.retain_metadata_span(0, head.clone());
            shared.retain_metadata_span(off, cues);
            *shared.index.lock().unwrap() = None;
            let shared = shared.self_weak.get().unwrap().upgrade().unwrap();
            load_index(&shared, None, head.len() as u64);
            assert!(shared.index.lock().unwrap().as_ref().is_some_and(|index| index.len() == 12),
                "an overstated listing lost the index");
        });
    }

    #[test]
    fn only_a_second_length_means_the_file_changed() {
        with_assist_stream("index-changed", |shared, _, _| {
            shared.retain_metadata_span(10, vec![1; 64]);
            assert!(shared.metadata_valid.load(Ordering::Acquire));
            // Listing hint only: the span inside the real length survives.
            shared.learn_total(shared.inner.total - BLOCK);
            assert_eq!(shared.metadata_spans.lock().unwrap().len(), 1);
            shared.learn_total(shared.inner.total - 2 * BLOCK);
            assert!(shared.metadata_spans.lock().unwrap().is_empty(), "the origin contradicted its own length");
            assert!(!shared.metadata_valid.load(Ordering::Acquire));
        });
    }

    #[test]
    fn a_warm_waits_for_the_index_instead_of_guessing() {
        let (cache, origin, dir) = hang_regression_cache("warm-waits", 512 * BLOCK);
        let shared = &cache.shared;
        let wait = |what: &str, check: &dyn Fn() -> bool| {
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(4);
            while !check() {
                assert!(std::time::Instant::now() < deadline, "{what}");
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
        };
        wait("fixture header", &|| shared.startup.index_done());
        shared.startup.forget_index();
        // A tail read that completes early must not release the warm.
        shared.startup.mark(1);
        cache.warm(60.0);
        std::thread::sleep(std::time::Duration::from_millis(250));
        assert!(origin.fetches().is_empty(), "the warm fetched a guessed offset");
        let cluster = 300 * BLOCK + 5;
        *shared.index.lock().unwrap() = Some(Arc::new(SeekIndex {
            times: vec![0., 60.], bytes: vec![0, cluster], total: shared.inner.total, duration_s: Some(120.),
        }));
        shared.startup.finish_index();
        wait("warm stream", &|| shared.streams.regions.lock().unwrap().iter()
            .any(|region| !region.metadata && region.start == cluster));
        assert_eq!(shared.resume_byte.load(Ordering::Relaxed), cluster);
        // "Play from the beginning" after that warm starts at the beginning.
        cache.prime_resume(0.0);
        assert_eq!(shared.resume_byte.load(Ordering::Relaxed), 0);
        assert_eq!(shared.cursor.load(Ordering::Relaxed), 0);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_pending_warm_never_moves_a_newer_start() {
        let (cache, origin, dir) = hang_regression_cache("warm-stale", 512 * BLOCK);
        let shared = &cache.shared;
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(4);
        while !shared.startup.index_done() {
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        shared.startup.forget_index();
        cache.warm(60.0);
        cache.prime_resume(0.0);
        *shared.index.lock().unwrap() = Some(Arc::new(SeekIndex {
            times: vec![0., 60.], bytes: vec![0, 300 * BLOCK + 5], total: shared.inner.total, duration_s: Some(120.),
        }));
        shared.startup.finish_index();
        std::thread::sleep(std::time::Duration::from_millis(250));
        assert_eq!(shared.resume_byte.load(Ordering::Relaxed), 0, "an old warm moved the click");
        assert!(origin.fetches().iter().all(|(_, at, _)| *at < 300 * BLOCK));
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn truncation_needs_the_files_own_header_and_a_confirmed_length() {
        with_assist_stream("truncated", |shared, _, _| {
            // The opening header read stores its own declared length when it ends.
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(4);
            while !shared.startup.index_done() {
                assert!(std::time::Instant::now() < deadline);
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
            let total = shared.inner.total;
            shared.declared_end.store(total, Ordering::Relaxed);
            shared.size_confirmed.store(false, Ordering::Relaxed);
            assert_eq!(shared.truncated_bytes(), 0);
            assert!(shared.stats_json().get("source_truncated_bytes").is_none());
            shared.learn_total(total);
            assert_eq!(shared.truncated_bytes(), 0);
            shared.learn_total(total - 3 * BLOCK);
            assert_eq!(shared.truncated_bytes(), 3 * BLOCK);
            assert_eq!(shared.stats_json()["source_truncated_bytes"], serde_json::json!(3 * BLOCK));
            // Neither is a header that is a few bytes off.
            shared.declared_end.store(total - 3 * BLOCK + 900, Ordering::Relaxed);
            assert_eq!(shared.truncated_bytes(), 0);
            // An oversized listing for a complete file is not truncation.
            shared.declared_end.store(total - 3 * BLOCK, Ordering::Relaxed);
            assert_eq!(shared.truncated_bytes(), 0);
            shared.declared_end.store(0, Ordering::Relaxed);
            assert_eq!(shared.truncated_bytes(), 0);
        });
    }

    #[test]
    fn fixed_supply_ownership_survives_nearby_reads_and_ahead_failure_is_local() {
        with_assist_stream("supply-ownership", |shared, primary, _| {
            let split = primary.start + 4 * BLOCK;
            let end = split + 6 * BLOCK;
            primary.partition_end.store(split, Ordering::Release);
            primary.limit.store(split, Ordering::Release);
            let lane = Arc::new(crate::streaming::Region::supply_partition(split, end));
            shared.streams.regions.lock().unwrap().push(lane.clone());
            assert!(!shared.stream_survives_seek(primary, split));
            assert!(!stream_can_advance(primary, split, 16 * BLOCK));
            let (claimed, created) = shared.register_stream_created(primary.start + BLOCK, shared.inner.total, false, false, false).unwrap();
            assert!(!created && Arc::ptr_eq(&claimed, primary));
            assert_eq!(primary.limit.load(Ordering::Acquire), split);
            assert_eq!(lane.limit.load(Ordering::Acquire), end);
            shared.stream_failure(&lane, "origin transport failed");
            assert!(lane.cancel.cancelled());
            assert!(shared.origin_reason.lock().unwrap().is_none());
        });
    }

    #[test]
    fn assist_measurement_restarts_for_each_epoch_and_stream() {
        let mut sample = AssistSample::default();
        let region = Arc::new(crate::streaming::Region::new(0, 128 * BLOCK, false));
        let bytes_per_sec = 4.0 * BLOCK as f64;
        assert!(sample.short_rate(1, 3_000, 3_000, &region, bytes_per_sec).is_none());
        region.position.store(4 * BLOCK, Ordering::Release);
        assert!(sample.short_rate(1, 5_000, 3_000, &region, bytes_per_sec).is_some());
        assert!(sample.short_rate(2, 8_000, 8_000, &region, bytes_per_sec).is_none());
        assert!(sample.short_rate(2, 10_000, 8_000, &region, bytes_per_sec).is_none());
        region.position.store(8 * BLOCK, Ordering::Release);
        assert!(sample.short_rate(2, 10_000, 8_000, &region, bytes_per_sec).is_some());
        let replacement = Arc::new(crate::streaming::Region::new(0, 128 * BLOCK, false));
        replacement.position.store(8 * BLOCK, Ordering::Release);
        assert!(sample.short_rate(2, 10_000, 8_000, &replacement, bytes_per_sec).is_none());
        replacement.position.store(12 * BLOCK, Ordering::Release);
        assert!(sample.short_rate(2, 12_000, 8_000, &replacement, bytes_per_sec).is_some());
    }

    #[test]
    fn assist_sample_ignores_the_wait_before_the_first_byte() {
        let mut sample = AssistSample::default();
        let region = Arc::new(crate::streaming::Region::new(40 * BLOCK, 512 * BLOCK, false));
        let bytes_per_sec = 4.0 * BLOCK as f64;
        // Queued for a budget slot from 3 s to 11 s: no bytes, no sample.
        for now in [3_000, 5_000, 8_000, 11_000] {
            assert!(sample.short_rate(1, now, 3_000, &region, bytes_per_sec).is_none());
        }
        // Then 20 blocks in 2 s, well above 1.3 x bitrate: no helper.
        region.position.store(60 * BLOCK, Ordering::Release);
        assert!(sample.short_rate(1, 13_000, 3_000, &region, bytes_per_sec).is_none());
    }


    #[test]
    fn reroute_counter_parks_after_two_without_progress() {
        let mut reroutes = Reroutes::default();
        assert!(!reroutes.miss());
        assert!(!reroutes.miss());
        assert!(reroutes.miss());
        assert!(!reroutes.miss());
    }

    #[test]
    fn cancelled_region_reroutes_instead_of_erroring_the_reader() {
        assert_eq!(empty_read(false, true, false), EmptyRead::Reroute);
        assert_eq!(empty_read(false, false, false), EmptyRead::Reroute);
        assert_eq!(empty_read(false, false, true), EmptyRead::Wait);
        assert_eq!(empty_read(true, false, true), EmptyRead::Stop);
    }

    #[test]
    fn overtaken_reader_serves_cached_blocks_before_a_new_stream() {
        let dir = std::env::temp_dir()
            .join(format!("nvp-overtaken-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let cold = Cold::open(&dir, 8 * BLOCK);
        let mut hot = Hot::new(4);
        let _ = hot.insert(0, Arc::new(vec![7u8; BLOCK as usize]), 0, 4);
        let hot = Mutex::new(hot);
        let mut output = [0u8; 32];
        assert_eq!(read_cached_block(&hot, &cold, 123, &mut output), Some(32));
        assert!(output.iter().all(|byte| *byte == 7));
        assert!(cold.put_span(BLOCK, &vec![9u8; 4096]));
        let mut output = [0u8; 16];
        assert_eq!(read_cached_block(&hot, &cold, BLOCK + 8, &mut output), Some(16));
        assert!(output.iter().all(|byte| *byte == 9));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn superseded_bounded_range_serves_all_64k_while_newer_owns_playhead() {
        let newer_gen = 2u64;
        let older_gen = 1u64;
        assert!(newer_gen > older_gen);
        assert_eq!(superseded_action(false, 65536, 2 * BLOCK), SupersededAction::Passive);
        let dir = std::env::temp_dir()
            .join(format!("nvp-superseded-{}-{}", std::process::id(), older_gen))
            .to_string_lossy().into_owned();
        let cold = Cold::open(&dir, 8 * BLOCK);
        assert!(cold.put_span(0, &vec![5u8; 65536]));
        let hot = Mutex::new(Hot::new(4));
        let mut output = vec![0u8; 65536];
        let mut off = 0usize;
        while off < output.len() {
            let n = read_cached_block(&hot, &cold, off as u64, &mut output[off..])
                .expect("superseded bounded range must stay readable");
            assert!(n > 0);
            off += n;
        }
        assert_eq!(off, 65536);
        assert!(output.iter().all(|byte| *byte == 5));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn control_cleanup_only_unlinks_its_own_inode() {
        let dir = std::env::temp_dir().join(format!("nvp-control-clean-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("control.sock");
        let first = std::os::unix::net::UnixListener::bind(&path).unwrap();
        let id = crate::control::SocketId::of(&path).unwrap();
        std::fs::remove_file(&path).unwrap();
        let second = std::os::unix::net::UnixListener::bind(&path).unwrap();
        release_control(Some((path.to_string_lossy().into_owned(), Some(id))));
        assert!(path.exists(), "the replacement process still owns the path");
        let _ = std::os::unix::net::UnixStream::connect(&path).unwrap();
        let _ = second.accept().unwrap();
        drop(first);
        drop(second);
        release_control(Some((path.to_string_lossy().into_owned(), crate::control::SocketId::of(&path))));
        assert!(!path.exists());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn superseded_open_ended_stops_even_after_bytes() {
        assert_eq!(superseded_action(true, 0, 0), SupersededAction::Stop);
        assert_eq!(superseded_action(true, 65536, 0), SupersededAction::Stop);
        // A bounded response without a delivered byte is not worth a fetch.
        assert_eq!(superseded_action(false, 0, 0), SupersededAction::Stop);
        // Only a small tail continues passively; a longer remainder ends and
        // lets mpv re-request from the new position.
        assert_eq!(superseded_action(false, 65536, 2 * BLOCK), SupersededAction::Passive);
        assert_eq!(superseded_action(false, 65536, 2 * BLOCK + 1), SupersededAction::Stop);
    }

    fn cdn_origin(total: u64, body: Vec<u8>, requests: usize)
        -> (String, std::thread::JoinHandle<()>) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server = std::thread::spawn(move || {
            for _ in 0..requests {
                let (mut stream, _) = listener.accept().unwrap();
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut head = String::new();
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).unwrap() == 0 || line == "\r\n" { break; }
                    head.push_str(&line);
                }
                let range = head.lines().find_map(|line| {
                    let (name, value) = line.split_once(':')?;
                    name.eq_ignore_ascii_case("range").then(|| value.trim().to_string())
                }).expect("range request");
                let (a, b) = range.strip_prefix("bytes=").unwrap().split_once('-').unwrap();
                let (a, b) = (a.parse::<u64>().unwrap(), b.parse::<u64>().unwrap());
                write!(stream, "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes {a}-{b}/{total}\r\nConnection: close\r\n\r\n",
                    b - a + 1).unwrap();
                stream.write_all(&body[a as usize..=b as usize]).unwrap();
            }
        });
        (format!("http://{address}/media"), server)
    }

    fn origin_ignoring_range(body: Vec<u8>) -> (String, std::thread::JoinHandle<()>) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            loop {
                let mut line = String::new();
                if reader.read_line(&mut line).unwrap() == 0 || line == "\r\n" { break; }
            }
            write!(stream, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()).unwrap();
            let _ = stream.write_all(&body);
        });
        (format!("http://{address}/whole"), server)
    }

    fn origin_lying_about_range(body: Vec<u8>) -> (String, std::thread::JoinHandle<()>) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let total = body.len() as u64;
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut head = String::new();
            loop {
                let mut line = String::new();
                if reader.read_line(&mut line).unwrap() == 0 || line == "\r\n" { break; }
                head.push_str(&line);
            }
            let range = head.lines().find_map(|line| {
                let (name, value) = line.split_once(':')?;
                name.eq_ignore_ascii_case("range").then(|| value.trim().to_string())
            }).expect("range request");
            let (a, b) = range.strip_prefix("bytes=").unwrap().split_once('-').unwrap();
            let (a, b) = (a.parse::<u64>().unwrap(), b.parse::<u64>().unwrap());
            write!(stream, "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes {}-{b}/{total}\r\nConnection: close\r\n\r\n",
                b - a + 1, a + 1).unwrap();
            stream.write_all(&body[a as usize..=b as usize]).unwrap();
        });
        (format!("http://{address}/lying"), server)
    }

    #[test]
    fn content_range_start_needs_the_bytes_unit_and_a_start() {
        assert_eq!(content_range_start("bytes 0-9/10"), Some(0));
        assert_eq!(content_range_start("BYTES 128-255/1024"), Some(128));
        assert_eq!(content_range_start("items 0-9/10"), None);
        assert_eq!(content_range_start("bytes */10"), None);
    }

    #[test]
    fn a_range_fetch_never_reads_past_the_requested_length() {
        let body: Vec<u8> = vec![7u8; 256 << 10];
        let (url, server) = origin_ignoring_range(body);
        let bytes = fetch_range(&url, 0, 1024).unwrap();
        assert_eq!(bytes.len(), 1024, "a 200 must not be drained as the whole file");
        server.join().unwrap();
    }

    #[test]
    fn a_whole_file_answer_cannot_fill_a_nonzero_offset() {
        let body: Vec<u8> = vec![9u8; 64 << 10];
        let (url, server) = origin_ignoring_range(body);
        let error = fetch_range(&url, 128, 1024).unwrap_err();
        let mismatch = error.downcast_ref::<RangeMismatch>().expect("typed range mismatch");
        assert_eq!((mismatch.requested, mismatch.status, mismatch.start), (128, 200, None));
        server.join().unwrap();
    }

    #[test]
    fn a_partial_answer_for_another_offset_is_rejected() {
        let body: Vec<u8> = (0..64 * 1024).map(|i| (i % 251) as u8).collect();
        let (url, server) = origin_lying_about_range(body);
        let error = fetch_range(&url, 128, 1024).unwrap_err();
        let mismatch = error.downcast_ref::<RangeMismatch>().expect("typed range mismatch");
        assert_eq!((mismatch.requested, mismatch.status), (128, 206));
        assert_eq!(mismatch.start, Some(129));
        server.join().unwrap();
    }

    #[test]
    fn superseded_bounded_4mib_passive_reads_two_origin_pieces() {
        let total = 4 * BLOCK;
        let body: Vec<u8> = (0..total).map(|i| (i % 251) as u8).collect();
        let (url, server) = cdn_origin(total, body.clone(), 2);
        let dir = std::env::temp_dir()
            .join(format!("nvp-superseded-cache-{}", std::process::id()))
            .to_string_lossy().into_owned();
        head_cache_save(&dir, &url, "head", &vec![0u8; 2 << 20]);
        let cfg = Config {
            hot_mb: 2,
            dir: dir.clone(),
            ahead_mb: 2,
            chunk_mb: 1,
        };
        let cache = Cache::start_key(&url, cfg, Some(60.0), Some(total), &url).unwrap();
        std::thread::sleep(std::time::Duration::from_millis(100));
        cache.shared.cold.clear();
        cache.shared.drop_hot();
        // One newer generation owns the playhead; this older bounded request
        // must still drain all 4 MiB through the passive path.
        cache.shared.req_gen.store(2, Ordering::SeqCst);
        let mut got = Vec::with_capacity(total as usize);
        let mut off = 0u64;
        while off < total {
            let mut piece = vec![0u8; (total - off).min(2 * BLOCK) as usize];
            let n = cache.shared.read_passive(off, &mut piece, None, 2).unwrap();
            assert!(n > 0);
            got.extend_from_slice(&piece[..n]);
            off += n as u64;
        }
        assert_eq!(cache.shared.served.load(Ordering::Relaxed), total);
        server.join().unwrap();
        assert_eq!(got, body);
        drop(cache);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_minute_of_scrub_back_uses_at_most_four_origin_connections() {
        // 60 s at 8 Mbps is 60 MB; four 16 MiB passive pieces cover it without
        // exhausting the six-connections-per-minute host budget.
        let total = 60 * BLOCK;
        assert!(total <= 4 * PASSIVE_CHUNK);
        let body: Vec<u8> = (0..total).map(|i| (i % 251) as u8).collect();
        let (url, server) = cdn_origin(total, body.clone(), 4);
        let dir = std::env::temp_dir()
            .join(format!("nvp-scrub-passive-cache-{}", std::process::id()))
            .to_string_lossy().into_owned();
        head_cache_save(&dir, &url, "head", &vec![0u8; 2 << 20]);
        let cfg = Config {
            hot_mb: 2,
            dir: dir.clone(),
            ahead_mb: 2,
            chunk_mb: 1,
        };
        let cache = Cache::start_key(&url, cfg, Some(60.0), Some(total), &url).unwrap();
        std::thread::sleep(std::time::Duration::from_millis(100));
        cache.shared.cold.clear();
        cache.shared.drop_hot();
        cache.shared.req_gen.store(2, Ordering::SeqCst);
        let mut off = 0u64;
        while off < total {
            let mut piece = vec![0u8; passive_request_len(total - off)];
            let n = cache.shared.read_passive(off, &mut piece, None, 2).unwrap();
            assert!(n > 0);
            assert_eq!(&piece[..n], &body[off as usize..off as usize + n]);
            off += n as u64;
        }
        assert_eq!(off, total);
        server.join().unwrap();
        drop(cache);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn only_429_and_503_with_retry_after_are_host_throttles() {
        assert!(throttle_status(429, false));
        assert!(throttle_status(429, true));
        assert!(throttle_status(503, true));
        assert!(!throttle_status(503, false));
        for status in [200, 206, 403, 404, 500] {
            assert!(!throttle_status(status, true));
        }
    }

    #[test]
    fn idle_timeout_needs_an_outstanding_read_and_backoff_caps() {
        assert!(!idle_expired(false, 20_000, 0, 8_000));
        assert!(!idle_expired(true, 7_999, 0, 8_000));
        assert!(idle_expired(true, 8_000, 0, 8_000));
        assert_eq!(idle_backoff_ms(1), 1_000);
        assert_eq!(idle_backoff_ms(2), 2_000);
        assert_eq!(idle_backoff_ms(3), 4_000);
        assert_eq!(idle_backoff_ms(4), 8_000);
        assert_eq!(idle_backoff_ms(20), 8_000);
    }

    fn pending_open_get(name: &str, want: usize) -> (OpeningServer, std::net::TcpStream, Config) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let server = OpeningServer::start(listener).unwrap();
        let hard = std::time::Duration::from_secs(10);
        let addr: std::net::SocketAddr = ([127, 0, 0, 1], server.port).into();
        let mut client = std::net::TcpStream::connect_timeout(&addr, hard).unwrap();
        client.set_read_timeout(Some(hard)).unwrap();
        client.set_write_timeout(Some(hard)).unwrap();
        write!(client, "GET /media HTTP/1.1\r\nHost: local\r\nRange: bytes=0-{}\r\nConnection: close\r\n\r\n",
            want - 1).unwrap();
        let deadline = std::time::Instant::now() + hard;
        while server.state.clients.lock().expect("proxy clients").is_empty() {
            assert!(std::time::Instant::now() < deadline, "GET was not accepted before open");
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        let dir = std::env::temp_dir().join(format!("nvp-{name}-{}-{}", std::process::id(), server.port))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let cfg = Config { hot_mb: 16, dir, ahead_mb: 8, chunk_mb: 2 };
        (server, client, cfg)
    }

    #[test]
    fn opening_accept_waits_for_connection_or_stop_without_poll_sleep() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let address = listener.local_addr().unwrap();
        let (stop, stopped) = std::os::unix::net::UnixStream::pair().unwrap();
        let (sender, receiver) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || {
            let first = opening_accept(&listener, &stopped).unwrap();
            sender.send(first.is_some()).unwrap();
            let second = opening_accept(&listener, &stopped).unwrap();
            sender.send(second.is_none()).unwrap();
        });
        let hard = std::time::Duration::from_secs(10);
        let client = std::net::TcpStream::connect_timeout(&address, hard).unwrap();
        assert!(receiver.recv_timeout(hard).expect("connection never woke accept"));
        stop.shutdown(std::net::Shutdown::Both).unwrap();
        assert!(receiver.recv_timeout(hard).expect("stop never woke accept"));
        worker.join().unwrap();
        drop(client);
    }

    fn opening_reply(client: std::net::TcpStream) -> (String, Vec<u8>) {
        let mut reply = BufReader::new(client);
        let mut headers = String::new();
        loop {
            let mut line = String::new();
            assert!(reply.read_line(&mut line).unwrap() > 0, "open closed without an HTTP response");
            let end = line == "\r\n";
            headers.push_str(&line);
            if end { break; }
        }
        let mut body = Vec::new();
        reply.read_to_end(&mut body).unwrap();
        (headers, body)
    }

    #[test]
    fn get_before_open_finishes_is_served_after_it() {
        let total = BLOCK + 123;
        let origin = VirtualOrigin::start(total, std::time::Duration::from_millis(250), 50_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let want = 64 * 1024;
        let (server, client, cfg) = pending_open_get("early-open-get", want);
        client.set_read_timeout(Some(std::time::Duration::from_millis(30))).unwrap();
        let mut byte = [0u8; 1];
        let error = client.peek(&mut byte).unwrap_err();
        assert!(matches!(error.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut));
        let dir = cfg.dir.clone();
        let opening = std::thread::spawn(move || Cache::start_opening(&url, cfg, None, None, &url, server, Default::default()));
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while origin.fetches().is_empty() {
            assert!(std::time::Instant::now() < deadline, "origin open never started");
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        let error = client.peek(&mut byte).unwrap_err();
        assert!(matches!(error.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut));
        client.set_read_timeout(Some(std::time::Duration::from_secs(10))).unwrap();
        let (headers, body) = opening_reply(client);
        let cache = opening.join().unwrap().unwrap();
        assert!(headers.starts_with("HTTP/1.1 206"));
        assert!(headers.contains(&format!("Content-Range: bytes 0-{}/{total}\r\n", want - 1)));
        assert!(headers.contains(&format!("Content-Length: {want}\r\n")));
        assert_eq!(body, (0..want).map(|offset| (offset % 251) as u8).collect::<Vec<_>>());
        drop(cache);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn open_body_reuse_makes_no_second_origin_request_at_zero() {
        let total = BLOCK + 123;
        let origin = VirtualOrigin::start(total, std::time::Duration::from_millis(50), BLOCK);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let want = 64 * 1024;
        let (server, client, cfg) = pending_open_get("open-body-reuse", want);
        let dir = cfg.dir.clone();
        let opening = std::thread::spawn(move || Cache::start_opening(&url, cfg, None, None, &url, server, Default::default()));
        let (headers, body) = opening_reply(client);
        let cache = opening.join().unwrap().unwrap();
        assert!(headers.starts_with("HTTP/1.1 206"));
        assert_eq!(body, (0..want).map(|offset| (offset % 251) as u8).collect::<Vec<_>>());
        assert!(cache.shared.read_started.load(Ordering::Relaxed));
        assert!(cache.shared.read_cached_span(0, total).is_none(), "test must exercise body cut-through");
        drop(cache);
        let fetches = origin.fetches();
        assert_eq!(fetches.iter().filter(|(_, offset, _)| *offset == 0).count(), 1);
        assert_eq!(fetches.len(), 1, "open body must not spend another origin request");
        assert_eq!(origin.peak(), 1, "the open response must remain one connection");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn failed_open_returns_clean_error_to_pending_get() {
        let origin = VirtualOrigin::start(BLOCK, std::time::Duration::ZERO, 50_000_000);
        origin.refusals.store(1, Ordering::SeqCst);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let (server, client, cfg) = pending_open_get("failed-open-get", 64 * 1024);
        let state = server.state.clone();
        let dir = cfg.dir.clone();
        let opening = std::thread::spawn(move || Cache::start_opening(&url, cfg, None, None, &url, server, Default::default()));
        let (headers, body) = opening_reply(client);
        assert!(opening.join().unwrap().is_err());
        assert_eq!(headers, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        assert!(body.is_empty());
        assert!(state.clients.lock().expect("proxy clients").is_empty());
        assert_eq!(origin.requests_in_a_minute(), 1);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// A loopback origin for the whole-session test. Its file is virtual (no
    /// 91 GB allocation), it pays a fixed TTFB per request, and it paces the
    /// body at the session's link rate so the client cannot drag the whole
    /// file through at loopback speed. It counts what the cache actually
    /// does: accepted sockets, concurrent sockets and GETs per minute.
    struct VirtualOrigin {
        port: u16,
        stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
        live: std::sync::Arc<std::sync::atomic::AtomicUsize>,
        peak: std::sync::Arc<std::sync::atomic::AtomicUsize>,
        accepts: std::sync::Arc<std::sync::Mutex<Vec<std::time::Instant>>>,
        requests: std::sync::Arc<std::sync::Mutex<Vec<std::time::Instant>>>,
        fetches: std::sync::Arc<std::sync::Mutex<Vec<(std::time::Instant, u64, u64)>>>,
        /// How many of the next GETs answer 403 (an expired CDN token).
        refusals: std::sync::Arc<std::sync::atomic::AtomicUsize>,
        thread: Option<std::thread::JoinHandle<()>>,
    }

    impl VirtualOrigin {
        fn start(total: u64, ttfb: std::time::Duration, rate: u64) -> VirtualOrigin {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            listener.set_nonblocking(true).unwrap();
            let port = listener.local_addr().unwrap().port();
            let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
            let live = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let peak = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let accepts = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
            let requests = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
            let fetches = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
            let refusals = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let state = (stop.clone(), live.clone(), peak.clone(), accepts.clone(),
                requests.clone(), fetches.clone(), refusals.clone());
            let thread = std::thread::spawn(move || {
                let (stop, live, peak, accepts, requests, fetches, refusals) = state;
                while !stop.load(Ordering::Acquire) {
                    match listener.accept() {
                        Ok((stream, _)) => {
                            // macOS hands the listener's non-blocking mode to
                            // the accepted socket: a read before the request
                            // lands returned WouldBlock and the test server hung up.
                            let _ = stream.set_nonblocking(false);
                            accepts.lock().expect("accepts").push(std::time::Instant::now());
                            let now = live.fetch_add(1, Ordering::SeqCst) + 1;
                            peak.fetch_max(now, Ordering::SeqCst);
                            let live = live.clone();
                            let requests = requests.clone();
                            let fetches = fetches.clone();
                            let refusals = refusals.clone();
                            std::thread::spawn(move || {
                                let _ = serve_virtual(stream, total, ttfb, rate, &requests,
                                    &fetches, &refusals);
                                live.fetch_sub(1, Ordering::SeqCst);
                            });
                        }
                        Err(ref error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                            std::thread::sleep(std::time::Duration::from_millis(2));
                        }
                        Err(_) => std::thread::sleep(std::time::Duration::from_millis(2)),
                    }
                }
            });
            VirtualOrigin { port, stop, live, peak, accepts, requests, fetches, refusals,
                thread: Some(thread) }
        }
        /// The next GET on this origin answers 403, as an expired CDN token does.
        fn refuse_next(&self) {
            self.refusals.fetch_add(1, Ordering::SeqCst);
        }
        fn live(&self) -> usize { self.live.load(Ordering::SeqCst) }
        fn peak(&self) -> usize { self.peak.load(Ordering::SeqCst) }
        fn accepts_in_a_minute(&self) -> usize {
            let accepts = self.accepts.lock().expect("accepts");
            max_in_a_minute(&accepts)
        }
        fn requests_in_a_minute(&self) -> usize {
            let requests = self.requests.lock().expect("requests");
            max_in_a_minute(&requests)
        }
        fn fetches(&self) -> Vec<(std::time::Instant, u64, u64)> {
            self.fetches.lock().expect("fetches").clone()
        }
    }

    impl Drop for VirtualOrigin {
        fn drop(&mut self) {
            self.stop.store(true, Ordering::Release);
            if let Some(thread) = self.thread.take() { let _ = thread.join(); }
        }
    }

    /// An addon that answers every GET with a 302 to a fake CDN, counting the
    /// connections it served. The proxy should walk it once per file.
    struct RedirectOrigin {
        port: u16,
        connections: std::sync::Arc<std::sync::atomic::AtomicUsize>,
        stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
        thread: Option<std::thread::JoinHandle<()>>,
    }

    impl RedirectOrigin {
        fn start(cdn_port: u16) -> RedirectOrigin {
            Self::start_delayed(cdn_port, std::time::Duration::ZERO)
        }
        fn start_delayed(cdn_port: u16, headers_delay: std::time::Duration) -> RedirectOrigin {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            listener.set_nonblocking(true).unwrap();
            let port = listener.local_addr().unwrap().port();
            let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
            let connections = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let state = (stop.clone(), connections.clone());
            let thread = std::thread::spawn(move || {
                let (stop, connections) = state;
                while !stop.load(Ordering::Acquire) {
                    match listener.accept() {
                        Ok((mut stream, _)) => {
                            let _ = stream.set_nonblocking(false);
                            connections.fetch_add(1, Ordering::SeqCst);
                            let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(2)));
                            let mut rd = BufReader::new(stream.try_clone().unwrap());
                            let mut line = String::new();
                            let _ = rd.read_line(&mut line);
                            if !line.starts_with("GET ") { continue; }
                            loop {
                                let mut header = String::new();
                                match rd.read_line(&mut header) { Ok(0) | Err(_) => break, Ok(_) => {} }
                                if header.trim_end().is_empty() { break; }
                            }
                            std::thread::sleep(headers_delay);
                            let _ = write!(stream, "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{cdn_port}/media\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                        }
                        Err(ref error) if error.kind() == std::io::ErrorKind::WouldBlock =>
                            std::thread::sleep(std::time::Duration::from_millis(2)),
                        Err(_) => std::thread::sleep(std::time::Duration::from_millis(2)),
                    }
                }
            });
            RedirectOrigin { port, connections, stop, thread: Some(thread) }
        }
        fn connections(&self) -> usize { self.connections.load(Ordering::SeqCst) }
    }

    impl Drop for RedirectOrigin {
        fn drop(&mut self) {
            self.stop.store(true, Ordering::Release);
            if let Some(thread) = self.thread.take() { let _ = thread.join(); }
        }
    }

    fn max_in_a_minute(times: &[std::time::Instant]) -> usize {
        let minute = std::time::Duration::from_secs(60);
        let mut most = 0;
        for (index, start) in times.iter().enumerate() {
            let count = times[index..].iter()
                .take_while(|later| later.duration_since(*start) < minute).count();
            most = most.max(count);
        }
        most
    }

    fn serve_virtual(mut stream: std::net::TcpStream, total: u64,
        ttfb: std::time::Duration, rate: u64,
        requests: &std::sync::Mutex<Vec<std::time::Instant>>,
        fetches: &std::sync::Mutex<Vec<(std::time::Instant, u64, u64)>>,
        refusals: &std::sync::atomic::AtomicUsize) -> std::io::Result<()> {
        stream.set_nodelay(true).ok();
        stream.set_read_timeout(Some(std::time::Duration::from_secs(10))).ok();
        let mut rd = BufReader::new(stream.try_clone()?);
        let mut line = String::new();
        if rd.read_line(&mut line)? == 0 || !line.starts_with("GET ") { return Ok(()); }
        let mut start = 0u64;
        let mut end = total.saturating_sub(1);
        loop {
            let mut header = String::new();
            if rd.read_line(&mut header)? == 0 { return Ok(()); }
            if header.trim_end().is_empty() { break; }
            let lower = header.to_ascii_lowercase();
            if let Some(value) = lower.strip_prefix("range:") {
                let spec = value.trim().strip_prefix("bytes=").unwrap_or("");
                let (a, b) = spec.split_once('-').unwrap_or(("0", ""));
                start = a.parse::<u64>().unwrap_or(0);
                if !b.is_empty() { end = b.parse::<u64>().unwrap_or(end).min(end); }
            }
        }
        if start >= total {
            write!(stream, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{total}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")?;
            return Ok(());
        }
        if refusals.load(Ordering::SeqCst) > 0 && refusals.fetch_sub(1, Ordering::SeqCst) > 0 {
            requests.lock().expect("requests").push(std::time::Instant::now());
            write!(stream, "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")?;
            return Ok(());
        }
        let end = end.min(total - 1).max(start);
        let len = end - start + 1;
        let arrived = std::time::Instant::now();
        requests.lock().expect("requests").push(arrived);
        fetches.lock().expect("fetches").push((arrived, start, len));
        std::thread::sleep(ttfb);
        write!(stream, "HTTP/1.1 206 Partial Content\r\nContent-Length: {len}\r\nContent-Range: bytes {start}-{end}/{total}\r\nConnection: close\r\n\r\n")?;
        stream.flush()?;
        let mut written = 0u64;
        let mut buf = vec![0u8; 256 * 1024];
        let began = std::time::Instant::now();
        while written < len {
            let amount = ((len - written) as usize).min(buf.len());
            for (index, byte) in buf[..amount].iter_mut().enumerate() {
                *byte = ((start + written + index as u64) % 251) as u8;
            }
            stream.write_all(&buf[..amount])?;
            written += amount as u64;
            let due = std::time::Duration::from_secs_f64(written as f64 / rate as f64);
            let spent = began.elapsed();
            if due > spent { std::thread::sleep(due - spent); }
        }
        Ok(())
    }

    fn read_bounded(port: u16, start: u64, want: usize,
        ttfb: std::time::Duration) -> (Vec<u8>, std::time::Duration) {
        use std::io::Read;
        // A hung proxy must fail this test in 10 s, not hold the suite for
        // the rest of the session.
        let hard = std::time::Duration::from_secs(10);
        let addr: std::net::SocketAddr = ([127, 0, 0, 1], port).into();
        let mut stream = std::net::TcpStream::connect_timeout(&addr, hard).unwrap();
        stream.set_read_timeout(Some(hard)).unwrap();
        stream.set_write_timeout(Some(hard)).unwrap();
        stream.set_nodelay(true).unwrap();
        let mut rd = BufReader::new(stream.try_clone().unwrap());
        let began = std::time::Instant::now();
        write!(stream, "GET /media HTTP/1.1\r\nHost: origin\r\nRange: bytes={start}-{}\r\nConnection: close\r\n\r\n",
            start + want as u64 - 1).unwrap();
        let mut line = String::new();
        rd.read_line(&mut line).unwrap();
        assert!(line.starts_with("HTTP/1.1 206"), "proxy answered {line:?}");
        loop {
            let mut header = String::new();
            rd.read_line(&mut header).unwrap();
            if header.trim_end().is_empty() { break; }
        }
        let mut got = Vec::with_capacity(want);
        let mut buf = vec![0u8; 256 * 1024];
        let mut first = None;
        while got.len() < want {
            let amount = (want - got.len()).min(buf.len());
            let n = rd.read(&mut buf[..amount]).unwrap();
            assert!(n > 0, "proxy closed after {} of {want} bytes at {start}", got.len());
            if first.is_none() { first = Some(began.elapsed()); }
            for (index, byte) in buf[..n].iter().enumerate() {
                let at = start + got.len() as u64 + index as u64;
                assert_eq!(*byte, (at % 251) as u8, "byte {at}");
            }
            got.extend_from_slice(&buf[..n]);
        }
        let latency = first.unwrap();
        assert!(latency <= ttfb + std::time::Duration::from_secs(1),
            "first byte at {start} took {latency:?}");
        (got, latency)
    }

    /// Request a segment the way mpv does: bounded pieces, each a separate
    /// proxy connection. Served bytes advance the playhead within each piece.
    fn read_range(port: u16, start: u64, want: usize, piece: usize,
        ttfb: std::time::Duration) -> (Vec<u8>, std::time::Duration) {
        let mut got = Vec::with_capacity(want);
        let mut first = None;
        while got.len() < want {
            let amount = (want - got.len()).min(piece);
            let at = start + got.len() as u64;
            let (bytes, latency) = read_bounded(port, at, amount, ttfb);
            if first.is_none() { first = Some(latency); }
            got.extend_from_slice(&bytes);
        }
        (got, first.unwrap())
    }


    /// A reader that keeps a bounded response open without requiring the full
    /// body: mpv abandons old ranges after a seek, so the proxy may end one
    /// early. Returns how many bytes arrived before EOF or the timeout.
    fn drain_bounded(port: u16, start: u64, want: usize) -> usize {
        use std::io::Read;
        let hard = std::time::Duration::from_secs(10);
        let addr: std::net::SocketAddr = ([127, 0, 0, 1], port).into();
        let mut stream = match std::net::TcpStream::connect_timeout(&addr, hard) {
            Ok(stream) => stream,
            Err(_) => return 0,
        };
        let _ = stream.set_read_timeout(Some(hard));
        if write!(stream, "GET /media HTTP/1.1\r\nHost: origin\r\nRange: bytes={start}-{}\r\nConnection: close\r\n\r\n",
            start + want as u64 - 1).is_err() { return 0; }
        let mut rd = BufReader::new(stream);
        let mut line = String::new();
        if rd.read_line(&mut line).is_err() || !line.starts_with("HTTP/1.1 2") { return 0; }
        loop {
            let mut header = String::new();
            match rd.read_line(&mut header) { Ok(0) | Err(_) => return 0, Ok(_) => {} }
            if header.trim_end().is_empty() { break; }
        }
        let mut got = 0usize;
        let mut buf = vec![0u8; 64 * 1024];
        while got < want {
            let amount = (want - got).min(buf.len());
            match rd.read(&mut buf[..amount]) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    got += n;
                    std::thread::sleep(std::time::Duration::from_millis(20));
                }
            }
        }
        got
    }

    fn active_streams(cache: &Cache) -> usize {
        let total = cache.shared.inner.total;
        let regions = cache.shared.streams.regions.lock().expect("origin streams");
        regions.iter().filter(|region| {
            !region.cancel.cancelled() && region.error().is_none()
                && region.position.load(Ordering::Acquire)
                    < region.limit.load(Ordering::Acquire).min(total)
        }).count()
    }

    fn wait_settled(cache: &Cache, origin: &VirtualOrigin) -> usize {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        loop {
            let active = active_streams(cache);
            let live = origin.live();
            if active == 1 && live == active { return live; }
            assert!(std::time::Instant::now() < deadline,
                "streams never settled: origin live={live} active={active}");
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
    }

    #[test]
    fn cold_route_leader_failure_cancel_and_remint_release_only_their_own_waiters() {
        let routes = Arc::new(OriginRoutes::new("https://resolver.invalid/id", None, false));
        let mut leader = routes.acquire(|| false).unwrap();
        let wait = |routes: Arc<OriginRoutes>| {
            let (entered, ready) = std::sync::mpsc::sync_channel(1);
            let thread = std::thread::spawn(move || {
                let lease = routes.acquire(|| { let _ = entered.try_send(()); false })?;
                Ok::<bool, &'static str>(lease.ticket.is_some())
            });
            ready.recv_timeout(std::time::Duration::from_secs(1)).unwrap();
            thread
        };
        let waiting = wait(routes.clone());
        leader.failed("origin returned wrong byte range");
        assert_eq!(waiting.join().unwrap(), Err("origin returned wrong byte range"));
        assert!(routes.state.lock().unwrap().pinned.is_none());

        let abandoned = routes.acquire(|| false).unwrap();
        let waiting = wait(routes.clone());
        drop(abandoned);
        assert_eq!(waiting.join().unwrap(), Ok(true), "a cancelled leader stranded the playhead");
        let stale = routes.acquire(|| false).unwrap();
        let waiting = wait(routes.clone());
        assert!(routes.replace("https://resolver.invalid/reminted"));
        assert_eq!(waiting.join().unwrap(), Err("origin route superseded"));
        let fresh = routes.acquire(|| false).unwrap();
        drop(stale);
        assert_eq!(routes.state.lock().unwrap().leader, fresh.ticket);
        assert_eq!(fresh.url, "https://resolver.invalid/reminted");
        drop(fresh);

        let direct = OriginRoutes::new("https://node.tb-cdn.pw/media", None, false);
        let a = direct.acquire(|| false).unwrap();
        let b = direct.acquire(|| false).unwrap();
        assert!(a.ticket.is_none() && b.ticket.is_none(), "known direct media must not wait on discovery");
    }

    #[test]
    fn overlapping_placeholder_ranges_share_the_rejection_without_serving_slate_bytes() {
        let hint = 22_300_000_000;
        let cdn = VirtualOrigin::start(4_500_000, std::time::Duration::from_millis(3), 100_000_000);
        let resolver = RedirectOrigin::start_delayed(cdn.port, std::time::Duration::from_millis(100));
        let url = format!("http://127.0.0.1:{}/media", resolver.port);
        let dir = std::env::temp_dir().join(format!("nvp-overlap-slate-{}", std::process::id())).to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(3600.0), Some(hint), &url).unwrap();
        let port = cache.port();
        let barrier = Arc::new(std::sync::Barrier::new(2));
        let workers: Vec<_> = [3 * BLOCK, hint - 65536].into_iter().map(|start| {
            let barrier = barrier.clone();
            std::thread::spawn(move || { barrier.wait(); drain_bounded(port, start, 65536) })
        }).collect();
        for worker in workers { assert_eq!(worker.join().unwrap(), 0); }
        assert_eq!(*cache.shared.fatal_reason.lock().unwrap(), Some(PLACEHOLDER_SOURCE));
        assert_eq!(resolver.connections(), 1);
        drop_cache_bounded(cache);
        drop(resolver);
        drop(cdn);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn simultaneous_media_and_footer_walk_delayed_resolver_once() {
        let total = 256 * BLOCK;
        let cdn = VirtualOrigin::start(total, std::time::Duration::from_millis(5), 100_000_000);
        let resolver = RedirectOrigin::start_delayed(cdn.port, std::time::Duration::from_millis(60));
        let addon = RedirectOrigin::start_delayed(resolver.port, std::time::Duration::from_millis(120));
        let url = format!("http://127.0.0.1:{}/media", addon.port);
        let dir = std::env::temp_dir().join(format!("nvp-overlap-redirect-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let port = cache.port();
        let media = 12 * BLOCK + 37;
        let footer = total - 1043;
        let barrier = Arc::new(std::sync::Barrier::new(2));
        let reads: Vec<_> = [(media, 65536), (footer, 1043)].into_iter().map(|(offset, count)| {
            let barrier = barrier.clone();
            std::thread::spawn(move || {
                barrier.wait();
                let (bytes, _) = read_bounded(port, offset, count, std::time::Duration::from_millis(200));
                assert_eq!(bytes.len(), count);
                assert!(bytes.iter().enumerate().all(|(index, b)| *b == ((offset + index as u64) % 251) as u8));
            })
        }).collect();
        for read in reads { read.join().unwrap(); }
        let walks = (addon.connections(), resolver.connections());
        let fetches = cdn.fetches();
        assert!(fetches.iter().any(|(_, start, len)| *start <= media && media + 65536 <= start + len));
        assert!(fetches.iter().any(|(_, start, _)| *start == footer));
        drop_cache_bounded(cache);
        drop(addon);
        drop(resolver);
        drop(cdn);
        let _ = std::fs::remove_dir_all(dir);
        assert_eq!(walks, (1, 1), "overlapping playback and footer duplicated gateway discovery");
    }

    #[test]
    fn cancelled_route_owner_leaves_its_redirect_for_the_next_seek() {
        let source = "https://resolver.example/media/resolve";
        let routes = OriginRoutes::new(source, None, false);
        let mut first = routes.acquire(|| false).unwrap();
        let target = resolve_redirect_location(&first.url, "../cdn/video?ticket=fixture").unwrap();
        assert_eq!(target, "https://resolver.example/cdn/video?ticket=fixture");
        assert!(first.remember_redirect(target.clone()));
        drop(first);

        let next = routes.acquire(|| false).unwrap();
        assert_eq!(next.url, target, "the next seek must start at the known hop");
        assert_eq!(next.hops, 1);
        assert!(routes.unpin(&target), "an expired saved hop must allow a fresh walk");
        assert!(!next.current());
        assert_eq!(routes.acquire(|| false).unwrap().url, source);
    }

    #[test]
    fn a_redirect_is_walked_once_for_every_later_range() {
        // The addon 302s to a fake CDN. The first range walks it and pins the
        // CDN URL; every later range must go straight there, so N ranges cost
        // the addon exactly one connection (the 60 s budget is six).
        let total = 64 << 20;
        let ttfb = std::time::Duration::from_millis(20);
        let cdn = VirtualOrigin::start(total, ttfb, 200_000_000);
        let addon = RedirectOrigin::start(cdn.port);
        let url = format!("http://127.0.0.1:{}/media", addon.port);
        let dir = std::env::temp_dir()
            .join(format!("nvp-redirect-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let head: Vec<u8> = (0..(2u64 << 20)).map(|at| (at % 251) as u8).collect();
        head_cache_save(&dir, &url, "head", &head);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(600.0), Some(total), &url).unwrap();
        let port = cache.shared.listener_port.load(Ordering::Relaxed);
        let want = 2 * BLOCK as usize;
        for start in [0u64, 16 * BLOCK, 32 * BLOCK] {
            let (bytes, _) = read_bounded(port, start, want, ttfb);
            assert_eq!(bytes.len(), want);
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        assert_eq!(addon.connections(), 1,
            "the addon was re-walked {} times", addon.connections());
        drop(cache);
        drop(addon);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn startup_footer_completes_while_slow_opening_head_is_in_flight() {
        let total = 26_331_567_845;
        let footer_size = 163_643;
        let ttfb = std::time::Duration::from_millis(10);
        let cdn = VirtualOrigin::start(total, ttfb, 512 * 1024);
        let resolver = RedirectOrigin::start(cdn.port);
        let url = format!("http://127.0.0.1:{}/media", resolver.port);
        let dir = std::env::temp_dir().join(format!("nvp-slow-head-footer-{}", cdn.port));
        let cfg = Config { hot_mb: 8, dir: dir.to_string_lossy().into_owned(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, None, Some(total), &url).unwrap();
        // mpv has enough of the header to discover the footer. The origin is
        // still sending the rest of the opening 2 MiB at 512 KiB/s.
        let (prefix, _) = read_bounded(cache.port(), 0, 32 * 1024, ttfb);
        assert_eq!(prefix.len(), 32 * 1024);
        let footer = total - footer_size as u64;
        let (bytes, latency) = read_bounded(cache.port(), footer, footer_size, ttfb);
        assert_eq!(bytes.len(), footer_size);
        assert!(cache.shared.read_cached_span(0, 2 * BLOCK).is_none());
        assert_eq!(resolver.connections(), 1);
        assert_eq!(cdn.fetches().iter().filter(|(_, start, _)| *start == footer).count(), 1);
        eprintln!("same-source footer first byte {latency:?}");
        drop_cache_bounded(cache);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_resume_seek_does_not_delay_the_tail_probe() {
        // A resume seeks within a second of the open. The head probe is
        // background metadata work and used to sleep out the 30 s seek pause
        // while holding the metadata gate; the Cues/tail probe then waited
        // behind it and TTFF grew by the whole pause. This runs on a real,
        // non-permissive Policy bound to this cache's scope, so the seek pause
        // and the budget are live: with the old order (take the gate, then
        // wait for a unit) the tail below never starts and the 10 s deadline
        // trips.
        let total = 64 << 20;
        let ttfb = std::time::Duration::from_millis(20);
        let origin = VirtualOrigin::start(total, ttfb, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir()
            .join(format!("nvp-resume-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = cache.shared.clone();
        let policy = crate::origin::real_test_policy();
        crate::origin::install_test_policy(shared.scope, policy.clone());
        // Retire the opening head probe: this test owns both metadata bodies,
        // so which one takes the gate first is deterministic.
        shared.streams.cancel(true);
        // The resume seek. This is the same call the request path makes when a
        // client GET jumps the playhead (see begin_request).
        policy.note_seek();
        let head = shared.register_stream(0, 4 << 20, true, true).unwrap();
        let head_pump = { let s = shared.clone(); let r = head.clone();
            std::thread::spawn(move || s.receive_stream(r, std::time::Instant::now(), 0)) };
        std::thread::sleep(std::time::Duration::from_millis(20));
        let tail_start = total - (1 << 20);
        let tail = shared.register_stream(tail_start, total, true, true).unwrap();
        let started = std::time::Instant::now();
        let tail_pump = { let s = shared.clone(); let r = tail.clone();
            std::thread::spawn(move || s.receive_stream(r, std::time::Instant::now(), 0)) };
        let deadline = started + std::time::Duration::from_secs(10);
        while tail.position.load(Ordering::Relaxed) <= tail_start {
            assert!(std::time::Instant::now() < deadline,
                "the tail probe never started within 10 s of the resume seek");
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        let latency = started.elapsed();
        assert!(latency <= ttfb + std::time::Duration::from_secs(1),
            "the tail probe took {latency:?} after a resume seek");
        // Checked after the pump ends: budget waits now poll every 100 ms, so
        // the head may still be waiting for its unit when the tail starts.
        let _ = head_pump.join();
        let _ = tail_pump.join();
        assert!(head.position.load(Ordering::Relaxed) > 0,
            "the head probe was served from cache without touching the origin");
        crate::origin::remove_test_policy(shared.scope);
        drop(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// Read a range through the proxy as fast as the socket allows.
    fn read_fast(port: u16, start: u64, want: usize) -> usize {
        use std::io::Read;
        let hard = std::time::Duration::from_secs(10);
        let deadline = std::time::Instant::now() + hard;
        let address: std::net::SocketAddr = ([127, 0, 0, 1], port).into();
        let Ok(mut stream) = std::net::TcpStream::connect_timeout(&address, hard) else { return 0 };
        let _ = stream.set_read_timeout(Some(hard));
        let _ = stream.set_write_timeout(Some(hard));
        if write!(stream, "GET /media HTTP/1.1\r\nHost: origin\r\nRange: bytes={start}-{}\r\nConnection: close\r\n\r\n",
            start + want as u64 - 1).is_err() { return 0; }
        let mut rd = BufReader::new(stream);
        let mut line = String::new();
        match rd.read_line(&mut line) {
            Ok(amount) if amount > 0 && line.starts_with("HTTP/1.1 206 ") => {}
            _ => return 0,
        }
        loop {
            line.clear();
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            if left.is_zero() { return 0; }
            let _ = rd.get_ref().set_read_timeout(Some(left));
            match rd.read_line(&mut line) { Ok(0) | Err(_) => return 0, Ok(_) => {} }
            if line.trim_end().is_empty() { break; }
        }
        let mut body = vec![0u8; 256 * 1024];
        let mut got = 0usize;
        while got < want {
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            if left.is_zero() { break; }
            let _ = rd.get_ref().set_read_timeout(Some(left));
            let amount = (want - got).min(body.len());
            match rd.read(&mut body[..amount]) {
                Ok(0) | Err(_) => break,
                Ok(amount) => {
                    for (index, byte) in body[..amount].iter().enumerate() {
                        assert_eq!(*byte, ((start + got as u64 + index as u64) % 251) as u8);
                    }
                    got += amount;
                }
            }
        }
        got
    }

    fn drop_cache_bounded(cache: Cache) {
        let (sender, receiver) = std::sync::mpsc::sync_channel(1);
        let thread = std::thread::spawn(move || { drop(cache); let _ = sender.send(()); });
        receiver.recv_timeout(std::time::Duration::from_secs(3)).expect("cache teardown stalled");
        thread.join().unwrap();
    }

    #[test]
    fn a_resumed_open_serves_a_long_header_before_the_first_frame() {
        // Seen on a 28 GB remux resumed 224 MB in: mpv's opening read from
        // byte 0 stopped after ~4.4 MB. The header read counted as metadata
        // and every fetch went to the resume byte, so mpv waited on an empty
        // socket and playback hung. Runs on a real policy through a redirect.
        let total: u64 = 256 << 20;
        let cdn = VirtualOrigin::start(total, std::time::Duration::from_millis(20), 100_000_000);
        let addon = RedirectOrigin::start(cdn.port);
        let url = format!("http://127.0.0.1:{}/media", addon.port);
        let dir = std::env::temp_dir()
            .join(format!("nvp-resume-head-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = cache.shared.clone();
        let policy = crate::origin::real_test_policy();
        crate::origin::install_test_policy(shared.scope, policy.clone());
        cache.prime_resume(100.0);
        policy.note_seek();
        let want = 10usize << 20;
        let started = std::time::Instant::now();
        let got = read_fast(cache.port(), 0, want);
        let took = started.elapsed();
        let cursor = shared.cursor.load(Ordering::Relaxed);
        let resume = shared.resume_byte.load(Ordering::Relaxed);
        let guessed_fetch = cdn.fetches.lock().expect("fetches")
            .iter().any(|(_, start, _)| *start == resume);
        let reason = *shared.origin_reason.lock().expect("origin reason");
        drop_cache_bounded(cache);
        crate::origin::remove_test_policy(shared.scope);
        drop(addon);
        drop(cdn);
        let _ = std::fs::remove_dir_all(dir);
        assert_eq!(got, want, "the header read stalled after {got} bytes ({took:?})");
        assert!(!guessed_fetch, "cold resume fetched an unindexed bitrate estimate");
        assert_eq!(cursor, resume, "metadata moved the resume cursor");
        assert_eq!(reason, None, "a cancelled metadata fetch marked the origin down");
        assert!(took < std::time::Duration::from_secs(3), "the header read took {took:?}");
    }

    #[test]
    fn a_mid_file_read_keeps_flowing_without_a_position_report() {
        // Embedded playback: no time-pos and no first frame reach the cache.
        // Read-ahead parked 4 MiB past the request's start and never moved,
        // so mpv got 4 MB, waited out its 60 s timeout, and re-requested.
        let total: u64 = 256 << 20;
        let cdn = VirtualOrigin::start(total, std::time::Duration::from_millis(20), 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", cdn.port);
        let dir = std::env::temp_dir()
            .join(format!("nvp-mid-flow-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let want = 16usize << 20;
        let started = std::time::Instant::now();
        let got = read_fast(cache.port(), 100 << 20, want);
        let took = started.elapsed();
        let cursor = cache.shared.cursor.load(Ordering::Relaxed);
        let read_pos = cache.shared.read_pos.load(Ordering::Relaxed);
        drop_cache_bounded(cache);
        drop(cdn);
        let _ = std::fs::remove_dir_all(dir);
        assert_eq!(got, want, "the read stalled after {got} bytes ({took:?})");
        assert_eq!(cursor, (100 << 20) + want as u64);
        assert_eq!(read_pos, cursor);
        assert!(took < std::time::Duration::from_secs(5), "the read took {took:?}");
    }

    #[test]
    fn a_link_that_changed_files_is_probed_on_the_next_open() {
        // Seen live: one title's addon link served 16.96 GB, then 17.59 GB.
        // The saved head of the first file was served for the second and mpv
        // "could not decode this stream".
        let (saved, real): (u64, u64) = (48 << 20, 32 << 20);
        let cdn = VirtualOrigin::start(real, std::time::Duration::from_millis(20), 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", cdn.port);
        let dir = std::env::temp_dir()
            .join(format!("nvp-changed-file-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let info = Origin { len: saved, ctype: "video/x-matroska".into(), unstable: false, measured: true, negative: None };
        head_cache_save(&dir, &url, "metadata-v2", &serde_json::to_vec(&info).unwrap());
        let cfg = || Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let first = Cache::start_key(&url, cfg(), Some(120.0), None, &url).unwrap();
        let got = read_fast(first.port(), 4 << 20, 1 << 20);
        let learned = first.shared.real_end();
        drop_cache_bounded(first);
        let second = Cache::start_key(&url, cfg(), Some(120.0), None, &url).unwrap();
        let reopened = second.shared.inner.total;
        drop_cache_bounded(second);
        drop(cdn);
        let _ = std::fs::remove_dir_all(dir);
        assert_eq!(got, 1 << 20);
        assert_eq!(learned, real);
        assert_eq!(reopened, real, "the next open trusted the old file's size");
    }

    #[test]
    fn a_file_shorter_than_its_size_hint_ends_instead_of_hanging() {
        // Seen live: a 16.96 GB file hinted as 91.8 GB (videoSize of another
        // file in the pack). The stream ran into a 416 past the real end,
        // origin_down fired, and mpv's read hung.
        let real: u64 = 24 << 20;
        let hint: u64 = 64 << 20;
        let cdn = VirtualOrigin::start(real, std::time::Duration::from_millis(20), 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", cdn.port);
        let dir = std::env::temp_dir()
            .join(format!("nvp-short-file-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(hint), &url).unwrap();
        let started = std::time::Instant::now();
        let got = read_fast(cache.port(), 16 << 20, 32 << 20);
        let took = started.elapsed();
        let learned = cache.shared.real_end();
        let seed = cache.shared.seed.load(Ordering::Relaxed);
        let reason = *cache.shared.origin_reason.lock().expect("origin reason");
        drop_cache_bounded(cache);
        drop(cdn);
        let _ = std::fs::remove_dir_all(dir);
        assert_eq!(got, 8 << 20, "served {got} bytes ({took:?})");
        assert_eq!(learned, real);
        assert_eq!(Some(seed), media_bitrate(real, 120.0), "bitrate still sized from the hint");
        assert_eq!(reason, None, "the real end marked the origin down");
        assert!(took < std::time::Duration::from_secs(5), "the read took {took:?}");
    }

    #[test]
    fn adjacent_warm_reuses_the_header_boundary_for_an_earlier_keyframe() {
        // A small unindexed movie. The estimated resume and the actual
        // keyframe are both in the first block after the opening header.
        let total = 22 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-adjacent-warm-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let cfg = Config { hot_mb: 12, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(130.0), None, &url).unwrap();
        let shared = cache.shared.clone();
        let policy = crate::origin::real_test_policy();
        crate::origin::install_test_policy(shared.scope, policy.clone());
        let estimate = shared.byte_for_time(17.0);
        let keyframe = shared.byte_for_time(16.0);
        assert!(2 * BLOCK < keyframe && keyframe < estimate && estimate < 3 * BLOCK);
        cache.warm(17.0);
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        let parked = loop {
            let found = shared.streams.regions.lock().unwrap().iter().find(|region|
                !region.metadata && !region.cancel.cancelled()
                    && region.position.load(Ordering::Acquire) >= region.start + 4 * BLOCK).cloned();
            if let Some(region) = found { break region; }
            assert!(std::time::Instant::now() < deadline, "warm response did not reach the startup window");
            std::thread::sleep(std::time::Duration::from_millis(5));
        };
        assert_eq!(parked.start, 2 * BLOCK);
        assert!(parked.position.load(Ordering::Acquire) <= parked.start + 4 * BLOCK + 65536);
        assert_eq!(shared.resume_byte.load(Ordering::Relaxed), estimate);
        assert_eq!(shared.cursor.load(Ordering::Relaxed), estimate);
        cache.prime_resume(17.0);
        let header = 2 * BLOCK as usize + 65536;
        assert_eq!(read_fast(cache.port(), 0, header), header);
        assert_eq!(read_fast(cache.port(), keyframe, BLOCK as usize), BLOCK as usize);
        assert!(!parked.cancel.cancelled(), "opening the movie replaced its parked response");
        drop_cache_bounded(cache);
        assert!(parked.cancel.cancelled());
        assert!(shared.stop_cancel.cancelled());
        assert!(shared.streams.regions.lock().unwrap().is_empty());
        assert_eq!(policy.held_connections(), 0);
        crate::origin::remove_test_policy(shared.scope);
        assert_eq!(origin.fetches().iter().map(|(_, off, _)| *off).collect::<Vec<_>>(),
            [0, 2 * BLOCK], "header, resume and earlier keyframe must share two responses");
        assert_eq!(origin.accepts_in_a_minute(), 2);
        drop(shared);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn adjacent_warm_preserves_indexed_and_nonadjacent_offsets() {
        let total = 256 * BLOCK;
        let (cache, origin, dir) = hang_regression_cache("adjacent-warm-bounds", total);
        let shared = &cache.shared;
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
        while !shared.startup.index_done() {
            assert!(std::time::Instant::now() < deadline, "fixture header did not finish");
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        let estimate = 3 * BLOCK - 1;
        assert_eq!(shared.adjacent_warm_start(estimate), 2 * BLOCK);
        for offset in [0, 1, BLOCK + 1, 2 * BLOCK, 3 * BLOCK + 1, 212 * BLOCK + 19] {
            assert_eq!(shared.adjacent_warm_start(offset), offset);
        }
        *shared.index.lock().unwrap() = Some(Arc::new(SeekIndex {
            times: vec![0., 17.], bytes: vec![0, estimate], total, duration_s: Some(130.),
        }));
        assert_eq!(shared.adjacent_warm_start(estimate), estimate);
        assert!(origin.fetches().is_empty());
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_warmed_title_plays_its_resume_point_without_a_new_walk() {
        // The details page warms a title: one redirect walk, the head, and a
        // parked stream at the resume byte. The click must reuse all three:
        // no second walk, no new CDN socket, and the first bytes at once.
        let total: u64 = 256 << 20;
        let cdn = VirtualOrigin::start(total, std::time::Duration::from_millis(20), 100_000_000);
        let addon = RedirectOrigin::start(cdn.port);
        let url = format!("http://127.0.0.1:{}/media", addon.port);
        let dir = std::env::temp_dir()
            .join(format!("nvp-warm-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = cache.shared.clone();
        let policy = crate::origin::real_test_policy();
        crate::origin::install_test_policy(shared.scope, policy.clone());
        cache.warm(100.0);
        let resume = shared.byte_for_time(100.0);
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(8);
        let mut warmed = false;
        while std::time::Instant::now() < deadline {
            warmed = shared.resume_byte.load(Ordering::Relaxed) == resume
                && shared.cold.has_byte(resume) && shared.cold.has_byte(resume + 2 * BLOCK - 1)
                && shared.streams.regions.lock().expect("origin streams").iter().any(|region| {
                    !region.metadata && !region.cancel.cancelled() && region.error().is_none()
                        && region.start == resume
                        && region.position.load(Ordering::Acquire) >= resume + 4 * BLOCK
                });
            if warmed { break; }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        let (walks, sockets) = (addon.connections(), cdn.accepts.lock().expect("accepts").len());
        cache.prime_resume(100.0);
        policy.note_seek();
        let want = 2usize << 20;
        let started = std::time::Instant::now();
        let got = read_fast(cache.port(), resume, want);
        let took = started.elapsed();
        let (walks_after, sockets_after) = (addon.connections(), cdn.accepts.lock().expect("accepts").len());
        drop_cache_bounded(cache);
        crate::origin::remove_test_policy(shared.scope);
        drop(addon);
        drop(cdn);
        let _ = std::fs::remove_dir_all(dir);
        assert!(warmed, "the warm never reached the resume byte");
        assert_eq!(walks, 1, "the warm walked the redirect {walks} times");
        assert_eq!(walks_after, walks, "the click walked the redirect again");
        assert_eq!(sockets_after, sockets, "the click opened a new CDN socket");
        assert_eq!(got, want, "the resume read stalled after {got} bytes ({took:?})");
        assert!(took < std::time::Duration::from_secs(2), "the resume read took {took:?}");
    }

    #[test]
    fn cache_drop_wakes_origin_down_reads_and_rejects_new_streams() {
        let total = 128 << 20;
        let origin = VirtualOrigin::start(total, std::time::Duration::from_millis(10), 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-drop-down-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = cache.shared.clone();
        *shared.origin_reason.lock().expect("origin reason") = Some("test origin down");
        let (sender, receiver) = std::sync::mpsc::sync_channel(2);
        let live = shared.clone();
        let live_sender = sender.clone();
        let live_reader = std::thread::spawn(move || {
            let result = live.read_live(64 * BLOCK, &mut [0; 1], false, false, 0, None);
            let _ = live_sender.send(result.is_err());
        });
        let passive = shared.clone();
        let passive_reader = std::thread::spawn(move || {
            let result = passive.read_passive(96 * BLOCK, &mut [0; 1], None, 0);
            let _ = sender.send(result.is_err());
        });
        cache.prime_resume(60.0);
        cache.warm(90.0);
        drop_cache_bounded(cache);
        for _ in 0..2 {
            assert!(receiver.recv_timeout(std::time::Duration::from_secs(2)).unwrap());
        }
        live_reader.join().unwrap();
        passive_reader.join().unwrap();
        assert!(shared.start_stream(64 * BLOCK, total, false, false,
            std::time::Instant::now(), 0).is_err());
        assert!(shared.worker_threads.lock().unwrap().is_empty());
        assert!(shared.stream_threads.lock().unwrap().is_empty());
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn cache_drop_wakes_parked_pumps_and_gate_waiters() {
        let total = 128 << 20;
        let origin = VirtualOrigin::start(total, std::time::Duration::from_millis(10), 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-drop-gates-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = cache.shared.clone();
        shared.cursor.store(48 * BLOCK, Ordering::Relaxed);
        let parked = shared.start_stream(48 * BLOCK, total, false, false,
            std::time::Instant::now(), 0).unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
        while parked.position.load(Ordering::Acquire) < 52 * BLOCK
            && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        let reached_park = parked.position.load(Ordering::Acquire) >= 52 * BLOCK;
        let metadata_gate = shared.metadata_gate.lock().unwrap();
        let passive_gate = shared.passive_gate.lock().unwrap();
        let metadata = shared.start_stream(96 * BLOCK, 97 * BLOCK, true, false,
            std::time::Instant::now(), 0).unwrap();
        let (sender, receiver) = std::sync::mpsc::sync_channel(1);
        shared.spawn_worker(move |shared| {
            let result = shared.read_bounded_origin(80 * BLOCK, &mut [0; 1], None, 0);
            let _ = sender.send(result.is_err());
        });
        drop_cache_bounded(cache);
        assert!(receiver.recv_timeout(std::time::Duration::from_secs(1)).unwrap());
        assert!(reached_park, "the playback pump never reached its startup ceiling");
        assert!(parked.cancel.cancelled());
        assert!(metadata.cancel.cancelled());
        shared.stream_failure(&metadata, "cancelled metadata is not a failure");
        assert!(shared.origin_reason.lock().unwrap().is_none());
        drop(passive_gate);
        drop(metadata_gate);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn playback_progress_resets_on_back_seek_and_ignores_metadata_and_stale_reads() {
        let total = 128 << 20;
        let origin = VirtualOrigin::start(total, std::time::Duration::from_millis(10), 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-progress-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        shared.insert_block(20, Arc::new(vec![7; BLOCK as usize]));
        shared.cursor.store(60 * BLOCK, Ordering::Relaxed);
        shared.read_pos.store(60 * BLOCK, Ordering::Relaxed);
        shared.req_gen.store(1, Ordering::Relaxed);
        let (gen, action) = shared.begin_request(20 * BLOCK, 9);
        assert_eq!(action, SeekAction::Seek);
        assert_eq!(shared.read_pos.load(Ordering::Relaxed), 20 * BLOCK);
        let mut output = [0; 64];
        assert_eq!(shared.read_at(20 * BLOCK, &mut output, gen, false, false, None).unwrap(), 64);
        let progress = 20 * BLOCK + 64;
        assert_eq!(shared.cursor.load(Ordering::Relaxed), progress);
        assert_eq!(shared.read_pos.load(Ordering::Relaxed), progress);
        shared.read_at(20 * BLOCK + 64, &mut output, gen, true, false, None).unwrap();
        shared.req_gen.store(gen + 1, Ordering::Relaxed);
        shared.read_at(20 * BLOCK + 128, &mut output, gen, false, false, None).unwrap();
        assert!(shared.read_at(20 * BLOCK + 128, &mut output, gen, true, true, None).is_err());
        assert_eq!(shared.cursor.load(Ordering::Relaxed), progress);
        assert_eq!(shared.read_pos.load(Ordering::Relaxed), progress);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn two_concurrent_gets_at_different_offsets_never_read_passive() {
        let total = 128 * BLOCK;
        let ttfb = std::time::Duration::from_millis(20);
        let origin = VirtualOrigin::start(total, ttfb, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-parallel-gets-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let first = 40 * BLOCK;
        let second = first - BLOCK;
        let playhead = shared.register_stream(first, total, false, false).unwrap();
        let passive = shared.passive_gate.lock().unwrap();
        let want = 64 * 1024;
        let (sender, receiver) = std::sync::mpsc::channel();
        let port = cache.port();
        let first_sender = sender.clone();
        let first_reader = std::thread::spawn(move || {
            first_sender.send((first, read_bounded(port, first, want, ttfb).0)).unwrap();
        });
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while shared.owner_conn.load(Ordering::Relaxed) == 0
            || shared.cursor.load(Ordering::Relaxed) != first {
            assert!(std::time::Instant::now() < deadline, "first GET never registered its stream");
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
        let first_generation = shared.req_gen.load(Ordering::Relaxed);
        let second_reader = std::thread::spawn(move || {
            sender.send((second, read_bounded(port, second, want, ttfb).0)).unwrap();
        });
        // The lower-gap stream replaces the waiting higher region and must
        // serve BOTH readers without a passive fetch or synthetic publication.
        let results = [receiver.recv_timeout(std::time::Duration::from_secs(2)),
            receiver.recv_timeout(std::time::Duration::from_secs(2))];
        drop(passive);
        let mut offsets = Vec::new();
        for result in results {
            let (offset, body) = result.unwrap();
            assert_eq!(body.len(), want);
            assert!(body.iter().enumerate().all(|(index, byte)|
                *byte == ((offset + index as u64) % 251) as u8));
            offsets.push(offset);
        }
        offsets.sort_unstable();
        assert_eq!(offsets, vec![second, first]);
        first_reader.join().unwrap();
        second_reader.join().unwrap();
        assert_eq!(shared.req_gen.load(Ordering::Relaxed), first_generation);
        assert!(!shared.superseded(first_generation));
        assert!(playhead.cancel.cancelled(), "the higher region must yield to the shared lower gap");
        let regions = shared.streams.regions.lock().unwrap();
        let live: Vec<_> = regions.iter().filter(|r| !r.metadata && !r.cancel.cancelled()).collect();
        assert_eq!(live.len(), 1, "both readers must share one playback region");
        assert_eq!(live[0].start, second);
        assert!(live[0].position.load(Ordering::Acquire) >= first + want as u64);
        drop(regions);
        let fetches = origin.fetches();
        assert_eq!(fetches.len(), 1, "replacement must issue only one origin request");
        assert_eq!(fetches[0].1, second);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn an_unread_stream_behind_the_playhead_is_stale_and_far_blocks_skip_disk() {
        let total = 1024 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-stale-behind-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let reach = shared.reuse_ahead();
        // Resume: header stream at the file start, playhead far into the file.
        let region = crate::streaming::Region::new(2 * BLOCK, total, false);
        let used = region.last_use.load(Ordering::Relaxed);
        shared.cursor.store(2 * BLOCK + reach + 8 * BLOCK, Ordering::Relaxed);
        // Still being read (mpv between header reads): kept.
        assert!(!shared.stream_is_stale_at(&region, 2 * BLOCK, used + STALE_STREAM_MS - 1));
        // Unread for the whole window: closed, freeing the slot (6 GB run-off).
        assert!(shared.stream_is_stale_at(&region, 2 * BLOCK, used + STALE_STREAM_MS));
        // Within reach of the playhead it is never stale, however idle.
        let near = shared.cursor.load(Ordering::Relaxed) - reach;
        assert!(!shared.stream_is_stale_at(&region, near, used + 60_000));
        // Disk: the head and anything within the budget of the playhead.
        shared.cold.budget.store(64 * BLOCK, Ordering::Relaxed);
        shared.cursor.store(600 * BLOCK, Ordering::Relaxed);
        assert!(shared.earns_disk(0) && shared.earns_disk(DISK_HEAD_BYTES / BLOCK - 1));
        assert!(shared.earns_disk(536) && shared.earns_disk(599) && shared.earns_disk(900));
        assert!(!shared.earns_disk(100) && !shared.earns_disk(535));
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn lowest_gap_never_starts_beyond_the_read_loops_reach() {
        let total = 1024 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-gap-reach-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        shared.demand_start.store(0, Ordering::Release);
        shared.cursor.store(0, Ordering::Relaxed);
        let reach = shared.reuse_ahead();
        // A close miss shares one stream from the lowest gap...
        assert!(shared.lowest_stream_gap(9 * BLOCK) <= 2 * BLOCK);
        // ...but a miss the read loop would not wait for opens at itself
        // (batch -11: "no origin stream can serve", short seed body).
        let far = reach + 8 * BLOCK;
        assert!(far < total / 2);
        assert_eq!(shared.lowest_stream_gap(far), far);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn closed_ranges_ahead_from_parallel_workers_do_not_take_the_playhead() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::from_millis(10), 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-parallel-ranges-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        // Four 3 MiB workers open together: the fourth lands 9 MiB ahead,
        // past SEEK_WINDOW, yet it is read-ahead and must not retire the owner.
        let (owner, _) = shared.begin_ranged(0, 1, Some(3 * BLOCK));
        assert!(9 * BLOCK > SEEK_WINDOW);
        let (generation, action) = shared.begin_ranged(9 * BLOCK, 4, Some(3 * BLOCK));
        assert_eq!((generation, action), (PARALLEL_GEN, SeekAction::Near));
        assert!(!shared.superseded(owner));
        assert_eq!(shared.owner_conn.load(Ordering::Relaxed), 1);
        let request = shared.request_gate.lock().unwrap();
        shared.streams.cancel(true);
        let pump = shared.register_stream(0, total, false, false).unwrap();
        let epoch = shared.epoch.load(Ordering::Relaxed);
        let progress = shared.watch_progress.lock().unwrap().clean_ms(0);
        *shared.owner_activity.lock().unwrap() = Some(std::time::Instant::now()
            - std::time::Duration::from_millis(1_001));
        let (generation, action) = shared.begin_ranged(9 * BLOCK, 4, Some(3 * BLOCK));
        assert_eq!((generation, action), (PARALLEL_GEN, SeekAction::Near));
        assert_eq!(shared.owner_conn.load(Ordering::Relaxed), 1);
        let (next, action) = shared.begin_ranged(9 * BLOCK, 1, Some(3 * BLOCK));
        assert_eq!(action, SeekAction::Near);
        assert!(next > owner);
        assert_eq!(shared.epoch.load(Ordering::Relaxed), epoch);
        assert_eq!(shared.watch_progress.lock().unwrap().clean_ms(0), progress);
        assert!(!pump.cancel.cancelled());
        shared.cursor.store(0, Ordering::Relaxed);
        shared.read_pos.store(0, Ordering::Relaxed);
        drop(request);
        // An open-ended read at the same offset is a real seek.
        let (seek, action) = shared.begin_ranged(9 * BLOCK, 5, None);
        assert_eq!(action, SeekAction::Seek);
        assert!(seek > owner && shared.superseded(owner));
        let epoch = shared.epoch.load(Ordering::Relaxed);
        let (far, action) = shared.begin_ranged(64 * BLOCK, 6, Some(3 * BLOCK));
        assert_eq!(action, SeekAction::Seek);
        assert!(far > seek);
        assert!(shared.epoch.load(Ordering::Relaxed) > epoch);
        let _ = shared.begin_ranged(64 * BLOCK, 6, Some(48 * BLOCK));
        assert!(shared.demand_end.load(Ordering::Acquire) <= 80 * BLOCK);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn parallel_foreground_generation_is_not_background_or_origin_newest() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::from_millis(10), 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-parallel-priority-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let (owner_generation, _) = shared.begin_request(40 * BLOCK, 1);
        let (generation, action) = shared.begin_request(39 * BLOCK, 2);
        assert_eq!((generation, action), (PARALLEL_GEN, SeekAction::Near));
        assert_ne!(generation, 0);
        let (scope, admitted_generation) = shared.origin_admission(generation);
        assert_ne!(scope, shared.scope);
        assert_ne!(admitted_generation, 0);
        let policy = crate::origin::real_test_policy();
        crate::origin::install_test_policy(scope, policy.clone());
        crate::origin::install_test_policy(shared.scope, policy.clone());
        let region = shared.register_stream_created(39 * BLOCK, 40 * BLOCK, false, false, true)
            .unwrap().0;
        shared.receive_stream(region.clone(), std::time::Instant::now(), generation);
        assert_eq!(region.position.load(Ordering::Relaxed), 40 * BLOCK);
        assert_eq!(policy.test_priorities(), vec![2]);
        assert!(!policy.is_superseded(shared.scope, owner_generation));
        let permit = policy.acquire_connection(shared.scope, 9, 2, owner_generation, || false).unwrap();
        drop(permit);
        let (next_generation, _) = shared.begin_request(41 * BLOCK, 1);
        assert!(shared.superseded(owner_generation));
        assert!(!shared.superseded(generation));
        assert!(!shared.superseded(0));
        assert!(!shared.owns_playhead(generation));
        assert!(!policy.is_superseded(shared.scope, next_generation));
        let permit = policy.acquire_connection(shared.scope, 9, 2, next_generation, || false).unwrap();
        drop(permit);
        assert_eq!(policy.test_priorities(), vec![2, 2, 2]);
        crate::origin::remove_test_policy(scope);
        crate::origin::remove_test_policy(shared.scope);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn forward_short_seek_inside_cache_keeps_the_pump() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-cached-forward-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let request = shared.request_gate.lock().unwrap();
        shared.streams.cancel(true);
        let cursor = 40 * BLOCK;
        let target = 56 * BLOCK;
        assert!(target.abs_diff(cursor) > SEEK_WINDOW);
        shared.cursor.store(cursor, Ordering::Relaxed);
        shared.read_pos.store(cursor, Ordering::Relaxed);
        shared.req_gen.store(7, Ordering::Relaxed);
        shared.owner_conn.store(1, Ordering::Relaxed);
        *shared.owner_activity.lock().unwrap() = Some(std::time::Instant::now());
        shared.fill_stage.store(2, Ordering::Relaxed);
        shared.ahead_blocks.store(24, Ordering::Relaxed);
        shared.want_conns.store(2, Ordering::Relaxed);
        shared.ramp_from.store(77, Ordering::Relaxed);
        shared.whole.store(true, Ordering::Relaxed);
        shared.window_full.store(true, Ordering::Relaxed);
        let region = shared.register_stream(cursor, total, false, false).unwrap();
        let bytes = Arc::new(vec![7; BLOCK as usize]);
        for block in target / BLOCK..target / BLOCK + 2 {
            shared.hot.lock().unwrap().insert(block, bytes.clone(), cursor / BLOCK, 24);
        }
        let epoch = shared.epoch.load(Ordering::Relaxed);
        let settle = shared.settle_until.load(Ordering::Relaxed);
        let (generation, action) = shared.begin_request(target, 2);
        assert_eq!((generation, action), (8, SeekAction::Seek));
        assert_eq!(shared.owner_conn.load(Ordering::Relaxed), 2);
        assert!(shared.superseded(7));
        assert_eq!(shared.cursor.load(Ordering::Relaxed), target);
        assert_eq!(shared.read_pos.load(Ordering::Relaxed), target);
        assert_eq!(shared.epoch.load(Ordering::Relaxed), epoch);
        assert_eq!(shared.settle_until.load(Ordering::Relaxed), settle);
        assert_eq!(shared.fill_stage.load(Ordering::Relaxed), 2);
        assert_eq!(shared.ahead_blocks.load(Ordering::Relaxed), 24);
        assert_eq!(shared.want_conns.load(Ordering::Relaxed), 2);
        assert_eq!(shared.ramp_from.load(Ordering::Relaxed), 77);
        assert!(shared.whole.load(Ordering::Relaxed));
        assert!(shared.window_full.load(Ordering::Relaxed));
        assert_eq!(shared.urgent.lock().unwrap().off, NO_URGENT);
        assert!(!region.cancel.cancelled());
        drop(request);
        let mut output = [0; 32];
        assert_eq!(shared.read_at(target, &mut output, generation, false, false, None).unwrap(), 32);
        assert_eq!(output, [7; 32]);
        assert_eq!(shared.cursor.load(Ordering::Relaxed), target + 32);
        assert_eq!(shared.read_pos.load(Ordering::Relaxed), target + 32);
        assert!(!region.cancel.cancelled());
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn backward_short_seek_inside_cache_is_served_locally() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-cached-backward-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let request = shared.request_gate.lock().unwrap();
        shared.streams.cancel(true);
        let cursor = 72 * BLOCK;
        let target = 56 * BLOCK;
        assert!(target.abs_diff(cursor) > SEEK_WINDOW);
        shared.cursor.store(cursor, Ordering::Relaxed);
        shared.read_pos.store(cursor, Ordering::Relaxed);
        shared.fill_stage.store(2, Ordering::Relaxed);
        shared.ahead_blocks.store(24, Ordering::Relaxed);
        let region = shared.register_stream(cursor, total, false, false).unwrap();
        region.publish(96 * BLOCK, &[9; 32]);
        assert!(region.position.load(Ordering::Relaxed) - target > shared.reuse_ahead());
        assert!(!shared.stream_survives_seek(&region, target));
        let bytes = vec![11; BLOCK as usize];
        for block in target / BLOCK..target / BLOCK + 2 {
            assert!(shared.cold.put(block, &bytes));
            assert!(!shared.hot.lock().unwrap().map.contains_key(&block));
        }
        let epoch = shared.epoch.load(Ordering::Relaxed);
        let settle = shared.settle_until.load(Ordering::Relaxed);
        let (generation, action) = shared.begin_request(target, 1);
        assert_eq!(action, SeekAction::Seek);
        assert_eq!(shared.cursor.load(Ordering::Relaxed), target);
        assert_eq!(shared.read_pos.load(Ordering::Relaxed), target);
        assert_eq!(shared.epoch.load(Ordering::Relaxed), epoch);
        assert_eq!(shared.settle_until.load(Ordering::Relaxed), settle);
        assert_eq!(shared.fill_stage.load(Ordering::Relaxed), 2);
        assert_eq!(shared.ahead_blocks.load(Ordering::Relaxed), 24);
        assert_eq!(shared.urgent.lock().unwrap().off, NO_URGENT);
        assert!(!region.cancel.cancelled());
        drop(request);
        let mut output = [0; 32];
        assert_eq!(shared.read_at(target, &mut output, generation, false, false, None).unwrap(), 32);
        assert_eq!(output, [11; 32]);
        assert_eq!(shared.cursor.load(Ordering::Relaxed), target + 32);
        assert_eq!(shared.read_pos.load(Ordering::Relaxed), target + 32);
        assert!(!region.cancel.cancelled());
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn seek_outside_cache_still_cancels_the_pump() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-uncached-seek-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let request = shared.request_gate.lock().unwrap();
        shared.streams.cancel(true);
        let cursor = 72 * BLOCK;
        let target = 56 * BLOCK;
        shared.cursor.store(cursor, Ordering::Relaxed);
        shared.read_pos.store(cursor, Ordering::Relaxed);
        shared.fill_stage.store(2, Ordering::Relaxed);
        shared.ahead_blocks.store(99, Ordering::Relaxed);
        *shared.watch_progress.lock().unwrap() = WatchProgress {
            last: Some((crate::origin::now_ms(), 300.0)), clean_ms: 120_000,
        };
        shared.want_conns.store(2, Ordering::Relaxed);
        shared.whole.store(true, Ordering::Relaxed);
        shared.window_full.store(true, Ordering::Relaxed);
        let region = shared.register_stream(cursor, total, false, false).unwrap();
        shared.hot.lock().unwrap().insert(target / BLOCK, Arc::new(vec![7; BLOCK as usize]),
            cursor / BLOCK, 99);
        assert!(!shared.blocks_local(target, SEEK_BODY as usize));
        let epoch = shared.epoch.load(Ordering::Relaxed);
        let before = crate::origin::now_ms();
        let (generation, action) = shared.begin_request(target, 1);
        assert_eq!(action, SeekAction::Seek);
        assert!(region.cancel.cancelled());
        assert_eq!(shared.epoch.load(Ordering::Relaxed), epoch + 1);
        assert_eq!(shared.cursor.load(Ordering::Relaxed), target);
        assert_eq!(shared.read_pos.load(Ordering::Relaxed), target);
        assert_eq!(shared.fill_stage.load(Ordering::Relaxed), 0);
        assert_eq!(shared.ahead_blocks.load(Ordering::Relaxed),
            shared.watch_ahead_blocks().unwrap());
        assert_eq!(shared.watch_progress.lock().unwrap().clean_ms, 0);
        assert!(shared.settle_until.load(Ordering::Relaxed) >= before + SEEK_SETTLE_MS);
        assert_eq!(shared.want_conns.load(Ordering::Relaxed), 1);
        assert!(!shared.whole.load(Ordering::Relaxed));
        assert!(!shared.window_full.load(Ordering::Relaxed));
        assert_eq!(shared.urgent.lock().unwrap().off, target);
        assert_eq!(shared.urgent.lock().unwrap().gen, generation);
        drop(request);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn explicit_placeholder_recheck_requires_fresh_measured_size_and_discards_old_head() {
        let hint = 22_300_000_000;
        for (name, real, stored_tag, current_tag, force, ttl) in [
            ("manual-bad", 4_500_000, "same", "same", true, 300),
            ("manual-fixed", hint, "same", "same", true, 300),
            ("renewed", hint, "old", "new", false, 300),
            ("expired", hint, "same", "same", false, 0),
        ] {
            let origin = VirtualOrigin::start(real, std::time::Duration::from_millis(3), 100_000_000);
            let url = format!("http://127.0.0.1:{}/media", origin.port);
            let dir = std::env::temp_dir().join(format!("nvp-reprobe-{}-{name}", std::process::id())).to_string_lossy().into_owned();
            let _ = std::fs::remove_dir_all(&dir);
            let key = "same-logical-release";
            let info = Origin { len: 4_500_000, ctype: "video/mp4".into(), unstable: false, measured: true, negative: Some(NegativeMeasurement { tag: stored_tag.into(), expires: now_secs() + ttl }) };
            head_cache_save(&dir, key, "metadata-v2", &serde_json::to_vec(&info).unwrap());
            head_cache_save(&dir, key, "head", &vec![233; (2 * BLOCK) as usize]);
            let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
            let reopened = Cache::start_key_cancellable(&url, cfg, Some(7000.0), Some(hint), key,
                Arc::new(crate::transport::Cancellation::default()), PlaceholderCheck { force, tag: Some(current_tag.into()) });
            if real != hint {
                assert_eq!(reopened.err().expect("fresh slate still fails").to_string(), PLACEHOLDER_SOURCE);
            } else {
                let cache = reopened.unwrap();
                let (bytes, _) = read_bounded(cache.port(), 0, 65536, std::time::Duration::from_millis(5));
                assert!(bytes.iter().enumerate().all(|(i, byte)| *byte == (i % 251) as u8),
                    "stale rejected head was replayed");
                assert_eq!(cache.shared.real_end(), hint);
                drop_cache_bounded(cache);
            }
            assert!(!origin.fetches().is_empty(), "explicit retry trusted an old negative measurement");
            drop(origin);
            let _ = std::fs::remove_dir_all(dir);
        }
    }

    #[test]
    fn cache_stats_separate_queued_budget_from_provider_cooldown_and_other_caches() {
        let (cache, origin, dir) = hang_regression_cache("active-wait-countdown", 512 * BLOCK);
        let shared = &cache.shared;
        let policy = crate::origin::real_test_policy();
        let normal = shared.scope;
        let parallel = shared.parallel_scope;
        crate::origin::install_test_policy(normal, policy.clone());
        crate::origin::install_test_policy(parallel, policy.clone());
        let uri = shared.inner.url.parse().unwrap();
        let host = crate::origin::key(&uri);
        let file = crate::origin::file_identity(&shared.inner.url);
        let budget = "origin_budget_wait_remaining_s";
        let throttle = "origin_throttle_remaining_s";
        for _ in 0..4 {
            policy.acquire(parallel, host, file, false, false, true, 1, || false).unwrap();
        }
        let idle = cache.stats_json();
        assert_eq!(idle["origin_waits_observed"], true);
        assert!(idle.get(budget).is_none(), "exhausted headroom alone is not an active wait");
        assert!(idle.get(throttle).is_none());

        let cancelled = Arc::new(AtomicBool::new(false));
        let stop = cancelled.clone();
        let queued = policy.clone();
        let worker = std::thread::spawn(move || queued.acquire(parallel, host, file,
            false, false, true, 1, || stop.load(Ordering::Acquire)));
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while cache.stats_json().get(budget).is_none() && std::time::Instant::now() < deadline {
            std::thread::yield_now();
        }
        let pending = cache.stats_json();
        assert_eq!(pending[budget], 5);
        assert!(pending.get(throttle).is_none());
        assert_eq!(policy.wait_remaining(normal, None), (None, None));
        policy.throttle(host, Some(43));
        let cooling = cache.stats_json();
        assert_eq!(cooling[budget], 5);
        assert_eq!(cooling[throttle], 43);
        cancelled.store(true, Ordering::Release);
        policy.wake();
        assert!(worker.join().unwrap().is_err());
        let stopped = cache.stats_json();
        assert!(stopped.get(budget).is_none(), "cancelled request left a stale deadline");
        assert_eq!(stopped[throttle], 43);
        assert_eq!(policy.wait_remaining(parallel, Some(host.wrapping_add(1))), (None, None));
        crate::origin::remove_test_policy(parallel);
        crate::origin::remove_test_policy(normal);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn live_reader_handoff_after_overlapping_gets_preserves_bounded_workers() {
        use std::io::Read;
        use std::net::{Shutdown, TcpStream};
        fn request(port: u16, range: &str) -> BufReader<TcpStream> {
            let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
            stream.set_read_timeout(Some(std::time::Duration::from_secs(6))).unwrap();
            write!(stream, "GET / HTTP/1.1\r\nHost: localhost\r\nRange: bytes={range}\r\nConnection: keep-alive\r\n\r\n").unwrap();
            let mut reader = BufReader::new(stream);
            let mut line = String::new();
            reader.read_line(&mut line).unwrap();
            assert!(line.starts_with("HTTP/1.1 206"), "{line}");
            loop {
                line.clear();
                reader.read_line(&mut line).unwrap();
                if line == "\r\n" { break; }
            }
            reader
        }

        let total = 8_000 * BLOCK;
        let target = 7_108_183_224; // replacement GET from the 85.25 Mbps trace
        for (name, open) in [("bounded", false), ("playback", true)] {
            let (cache, origin, dir) = hang_regression_cache(&format!("live-handoff-{name}"), total);
            cache.shared.set_duration(total as f64 * 8.0 / 85_250_000.0);
            let start = target - BLOCK / 2;
            let mut owner = request(cache.port(), &format!("{start}-{}", start + 65535));
            let mut scratch = vec![0; 65536];
            owner.read_exact(&mut scratch).unwrap();
            let generation = cache.shared.req_gen.load(Ordering::Acquire);
            let owner_id = cache.shared.owner_conn.load(Ordering::Acquire);
            assert_ne!(owner_id, 0);
            let length = if open { 96 * BLOCK } else { 6 * BLOCK };
            let range = if open { format!("{target}-") } else { format!("{target}-{}", target + length - 1) };
            let mut replacement = request(cache.port(), &range);
            replacement.read_exact(&mut scratch).unwrap();
            assert_eq!(cache.shared.owner_conn.load(Ordering::Acquire), owner_id,
                "an overlapping reader stole a live playback socket");
            assert_eq!(cache.shared.req_gen.load(Ordering::Acquire), generation);
            owner.get_ref().shutdown(Shutdown::Both).unwrap();
            drop(owner);
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
            while cache.shared.owner_conn.load(Ordering::Acquire) == owner_id && std::time::Instant::now() < deadline {
                std::thread::sleep(std::time::Duration::from_millis(2));
            }
            assert_ne!(cache.shared.owner_conn.load(Ordering::Acquire), owner_id);
            let epoch = cache.shared.epoch.load(Ordering::Acquire);
            let mut offset = target + scratch.len() as u64;
            while offset < target + length {
                replacement.read_exact(&mut scratch).unwrap();
                assert!(scratch.iter().enumerate().all(|(i, byte)| *byte == ((offset + i as u64) % 251) as u8));
                offset += scratch.len() as u64;
            }
            assert_eq!(cache.shared.epoch.load(Ordering::Acquire), epoch, "handoff must preserve the warm stream");
            if open {
                assert!(cache.shared.req_gen.load(Ordering::Acquire) > generation);
                assert!(cache.shared.cursor.load(Ordering::Acquire) >= target + length - 65536);
                assert_ne!(cache.shared.owner_conn.load(Ordering::Acquire), 0);
            } else {
                assert_eq!(cache.shared.req_gen.load(Ordering::Acquire), generation);
                assert_eq!(cache.shared.owner_conn.load(Ordering::Acquire), 0);
            }
            let reads = origin.fetches().into_iter().filter(|(_, at, _)| *at >= start).count();
            assert!(reads <= 3, "{reads} origin reads for {} MiB", length / BLOCK);
            replacement.get_ref().shutdown(Shutdown::Both).unwrap();
            drop(replacement);
            drop_cache_bounded(cache);
            drop(origin);
            let _ = std::fs::remove_dir_all(dir);
        }
    }

    #[test]
    fn short_seek_from_new_connection_takes_idle_owner_playhead() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::from_millis(10), 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-idle-owner-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let (previous, _) = shared.begin_request(40 * BLOCK, 1);
        let old_owner = ConnOwner { shared, conn: 1 };
        let target = 39 * BLOCK;
        let region = shared.register_stream(target, total, false, false).unwrap();
        let epoch = shared.epoch.load(Ordering::Relaxed);
        *shared.owner_activity.lock().unwrap() = Some(std::time::Instant::now()
            - std::time::Duration::from_millis(1_001));
        let (generation, action) = shared.begin_request(target, 2);
        assert_eq!(action, SeekAction::Near);
        assert_ne!(generation, PARALLEL_GEN);
        assert!(shared.superseded(previous));
        assert_eq!(shared.owner_conn.load(Ordering::Relaxed), 2);
        assert_eq!(shared.cursor.load(Ordering::Relaxed), target);
        assert_eq!(shared.read_pos.load(Ordering::Relaxed), target);
        assert_eq!(shared.epoch.load(Ordering::Relaxed), epoch);
        assert!(!region.cancel.cancelled());
        drop(old_owner);
        assert_eq!(shared.owner_conn.load(Ordering::Relaxed), 2);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn far_cues_get_on_second_connection_keeps_playhead_owner() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::from_millis(10), 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-parallel-cues-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let playhead = 40 * BLOCK;
        let (generation, _) = shared.begin_request(playhead, 1);
        let region = shared.register_stream(playhead, total, false, false).unwrap();
        let epoch = shared.epoch.load(Ordering::Relaxed);
        let tail = total - TAIL_PROBE;
        assert!(tail.abs_diff(playhead) > SEEK_WINDOW);
        *shared.owner_activity.lock().unwrap() = Some(std::time::Instant::now()
            - std::time::Duration::from_secs(2));
        let (tail_generation, action) = shared.begin_request(tail, 2);
        assert_eq!((tail_generation, action), (PARALLEL_GEN, SeekAction::Tail));
        assert_eq!(shared.owner_conn.load(Ordering::Relaxed), 1);
        assert_eq!(shared.req_gen.load(Ordering::Relaxed), generation);
        assert_eq!(shared.cursor.load(Ordering::Relaxed), playhead);
        assert_eq!(shared.read_pos.load(Ordering::Relaxed), playhead);
        assert_eq!(shared.epoch.load(Ordering::Relaxed), epoch);
        assert!(!shared.superseded(generation));
        let metadata = shared.register_stream(tail, tail + BLOCK, true, false).unwrap();
        metadata.publish(tail, &[7; 64]);
        let mut output = [0; 64];
        assert_eq!(shared.read_at(tail, &mut output, tail_generation, true, true, None).unwrap(), 64);
        assert_eq!(output, [7; 64]);
        assert!(!region.cancel.cancelled());
        assert_eq!(shared.cursor.load(Ordering::Relaxed), playhead);
        assert_eq!(shared.begin_request(total - BLOCK, 2), (PARALLEL_GEN, SeekAction::Tail));
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn last_scene_cluster_claims_playback_but_footer_and_suffix_reads_leave_it_running() {
        let total = 600_018_584;
        let cluster = 572_510_747;
        let cues = 600_013_607;
        let (cache, origin, dir) = hang_regression_cache("last-scene", total);
        let shared = &cache.shared;
        *shared.index.lock().unwrap() = Some(Arc::new(SeekIndex {
            times: vec![31., 229.], bytes: vec![77_459_302, cluster], total,
            duration_s: Some(240.),
        }));
        let (previous, _) = shared.begin_request(77_459_302, 1);
        // Before the first app heartbeat, mpv can already request a late cluster.
        let (late, action) = shared.begin_request(cluster, 2);
        assert_eq!(action, SeekAction::Seek);
        assert!(shared.superseded(previous));
        assert_eq!(shared.cursor.load(Ordering::Acquire), cluster);
        // Real EOF footer, unindexed ambiguous offset, and explicit closed/suffix reads.
        for (start, bounded) in [(cues, None), (cluster + 1, None),
            (cluster, Some(total - cluster)), (cluster, Some(65536))] {
            assert_eq!(shared.begin_ranged(start, 3, bounded), (PARALLEL_GEN, SeekAction::Tail));
            assert_eq!(shared.req_gen.load(Ordering::Acquire), late);
            assert_eq!(shared.owner_conn.load(Ordering::Acquire), 2);
            assert_eq!(shared.cursor.load(Ordering::Acquire), cluster);
        }
        assert!(tail_metadata(cluster, total, None, false, None));
        assert!(!tail_metadata(cluster, total, None, true, None));
        assert!(tail_metadata(cues, total, None, true, None));
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn playback_read_into_tail_keeps_its_request_cursor() {
        let total = 128 << 20;
        let origin = VirtualOrigin::start(total, std::time::Duration::from_millis(10), 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-tail-cursor-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        shared.req_gen.store(1, Ordering::Relaxed);
        let (generation, action) = shared.begin_request(total - TAIL_PROBE - BLOCK, 1);
        assert_eq!(action, SeekAction::Seek);
        shared.insert_block(96, Arc::new(vec![7; BLOCK as usize]));
        shared.read_at(96 * BLOCK, &mut [0; 64], generation, false, false, None).unwrap();
        assert_eq!(shared.cursor.load(Ordering::Relaxed), 96 * BLOCK + 64);
        let (tail_generation, action) = shared.begin_request(96 * BLOCK, 2);
        assert_eq!(action, SeekAction::Tail);
        assert_eq!(shared.req_gen.load(Ordering::Relaxed), generation);
        shared.read_at(96 * BLOCK + 64, &mut [0; 64], tail_generation, true, false, None).unwrap();
        assert_eq!(shared.cursor.load(Ordering::Relaxed), 96 * BLOCK + 64);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_refused_pin_re_walk_runs_at_foreground_priority() {
        // A 403 on the pinned CDN URL unpins and re-walks the redirector once.
        // This bounded scrub-back read is demanded by a client: both the
        // initial attempt and every re-walk hop must use foreground priority.
        // "Passive" describes playhead ownership, not speculative work.
        let total = 64 << 20;
        let ttfb = std::time::Duration::from_millis(10);
        let cdn = VirtualOrigin::start(total, ttfb, 200_000_000);
        let addon = RedirectOrigin::start(cdn.port);
        let url = format!("http://127.0.0.1:{}/media", addon.port);
        let dir = std::env::temp_dir()
            .join(format!("nvp-rewalk-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let head: Vec<u8> = (0..(2u64 << 20)).map(|at| (at % 251) as u8).collect();
        head_cache_save(&dir, &url, "head", &head);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(600.0), Some(total), &url).unwrap();
        let shared = cache.shared.clone();
        let policy = crate::origin::real_test_policy();
        crate::origin::install_test_policy(shared.scope, policy.clone());
        // Pin the soon-to-expire CDN URL: the passive fetch starts there, gets
        // the 403, and has to walk the addon again.
        let pinned = format!("http://127.0.0.1:{}/media", cdn.port);
        shared.inner.routes.state.lock().unwrap().pinned = Some(pinned);
        cdn.refuse_next();
        let mut output = vec![0u8; 64 * 1024];
        let generation = shared.req_gen.load(Ordering::Relaxed);
        let got = shared.read_bounded_origin(20 << 20, &mut output, None, generation).unwrap();
        assert_eq!(got, output.len());
        assert_eq!(addon.connections(), 1,
            "the unpin was re-walked {} times", addon.connections());
        assert_eq!(cdn.requests_in_a_minute(), 2,
            "expected one refused attempt and one re-walked hop");
        let priorities = policy.test_priorities();
        assert_eq!(priorities, vec![2, 2, 2],
            "expected foreground admission for refused CDN, redirector, and fresh CDN");
        assert!(output.iter().enumerate().all(|(index, byte)|
            *byte == (((20u64 << 20) + index as u64) % 251) as u8));
        crate::origin::remove_test_policy(shared.scope);
        drop(cache);
        drop(addon);
        drop(cdn);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_cached_island_is_continued_before_the_client_reaches_its_end() {
        // 40 MB is less than the 120 s window at this bitrate. The client is
        // served from cache, but the origin GET for the island's end must be in
        // flight now: waiting until the island is drained adds a full TTFB to
        // a stall the client cannot cover.
        let total = 80 << 20;
        let duration = 200.0;
        let bitrate = media_bitrate(total, duration).unwrap();
        assert!(bytes_for_seconds(bitrate, 120) > 40 << 20);
        let ttfb = std::time::Duration::from_millis(50);
        let origin = VirtualOrigin::start(total, ttfb, 50_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir()
            .join(format!("nvp-continue-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let head: Vec<u8> = (0..(2u64 << 20)).map(|at| (at % 251) as u8).collect();
        head_cache_save(&dir, &url, "head", &head);
        let cfg = Config { hot_mb: 16, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(duration), Some(total), &url).unwrap();
        for block in 0..40u64 {
            let data: Vec<u8> = (0..BLOCK).map(|at| ((block * BLOCK + at) % 251) as u8).collect();
            assert!(cache.shared.cold.put(block, &data), "island block {block} not cached");
        }
        let port = cache.shared.listener_port.load(Ordering::Relaxed);
        let before = std::time::Instant::now();
        let reader = std::thread::spawn(move || read_bounded(port, 0, BLOCK as usize, ttfb));
        let deadline = before + std::time::Duration::from_millis(100);
        loop {
            if origin.fetches().iter().any(|(at, off, _)| *at >= before && *off >= 40 << 20) { break; }
            assert!(std::time::Instant::now() < deadline,
                "the continuation GET did not start within 100 ms");
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        let (bytes, _) = reader.join().unwrap();
        assert_eq!(bytes.len(), BLOCK as usize);
        drop(cache);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    #[ignore = "headless mpv fixture; invoke tests/seek_decode.py"]
    fn decoded_seek_latency_fixture() {
        let url = std::env::var("NVP_SEEK_FIXTURE_URL").unwrap();
        assert!(url.starts_with("http://127.0.0.1:"));
        let total = std::env::var("NVP_SEEK_FIXTURE_SIZE").unwrap().parse().unwrap();
        let dir = std::env::temp_dir().join(format!("nvp-decode-seek-{}", std::process::id()));
        let cfg = Config { hot_mb: 8, dir: dir.to_string_lossy().into_owned(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(360.0), Some(total), &url).unwrap();
        let policy = crate::origin::realtime_test_policy();
        crate::origin::install_test_policy(cache.shared.scope, policy.clone());
        crate::origin::install_test_policy(cache.shared.parallel_scope, policy);
        let mut decoder = Command::new("python3")
            .arg(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/seek_decode.py"))
            .arg("--decode").arg(cache.url()).stdout(std::process::Stdio::piped()).spawn().unwrap();
        for line in BufReader::new(decoder.stdout.take().unwrap()).lines() {
            let line = line.unwrap();
            eprintln!("{line}");
            if serde_json::from_str::<serde_json::Value>(&line).ok()
                .is_some_and(|value| value["target_s"] == 0) { cache.first_frame(); }
        }
        let status = decoder.wait().unwrap();
        let scope = cache.shared.scope;
        let parallel_scope = cache.shared.parallel_scope;
        drop(cache);
        crate::origin::remove_test_policy(parallel_scope);
        crate::origin::remove_test_policy(scope);
        let _ = std::fs::remove_dir_all(dir);
        assert!(status.success());
    }

    /// Manual latency fixture: fresh cache per trial, deterministic bytes, no provider.
    #[test]
    #[ignore = "loopback latency measurement; run serially with --nocapture"]
    fn cold_random_seek_latency_fixture() {
        for trial in 0..3 {
            let total = 1024 * BLOCK;
            let ttfb = std::time::Duration::from_millis(150);
            let origin = VirtualOrigin::start(total, ttfb, 4 * BLOCK);
            let url = format!("http://127.0.0.1:{}/media", origin.port);
            let dir = std::env::temp_dir().join(format!("nvp-cold-seek-{}-{trial}", std::process::id()));
            let cfg = Config { hot_mb: 8, dir: dir.to_string_lossy().into_owned(), ahead_mb: 8, chunk_mb: 2 };
            let began = std::time::Instant::now();
            let cache = Cache::start_key(&url, cfg, Some(1024.0), Some(total), &url).unwrap();
            let (_, first) = read_bounded(cache.port(), 0, 65536, std::time::Duration::from_secs(8));
            eprintln!("LATENCY trial={trial} startup_ms={} get_ms={}", began.elapsed().as_millis(), first.as_millis());
            cache.first_frame(); // exercise post-frame scheduling; fixture bytes are not video
            let policy = crate::origin::realtime_test_policy();
            crate::origin::install_test_policy(cache.shared.scope, policy.clone());
            for target in [512, 128, 140] {
                let before = origin.fetches().len();
                let (_, latency) = read_bounded(cache.port(), target * BLOCK, 65536, std::time::Duration::from_secs(8));
                assert!(latency < std::time::Duration::from_secs(1), "cold seek waited for an undemanded gap: {latency:?}");
                assert_eq!(origin.fetches()[before..].iter().map(|(_, at, _)| *at).collect::<Vec<_>>(),
                    vec![target * BLOCK], "one request at the target, without old-offset continuation");
                eprintln!("LATENCY trial={trial} target_mib={target} first_data_ms={} requests={:?}",
                    latency.as_millis(), origin.fetches()[before..].iter().map(|(_, at, len)| (*at, *len)).collect::<Vec<_>>());
            }
            let scope = cache.shared.scope;
            drop(cache);
            assert_eq!(policy.held_connections(), 0);
            crate::origin::remove_test_policy(scope);
            let _ = std::fs::remove_dir_all(dir);
        }
    }

    #[test]
    fn a_three_seek_session_replays_without_overfetching() {
        // The user's 91.7 GB / 84 Mbps session with a ~3 s TTFB on a 160 Mbps
        // link, compressed 80x in file size and bitrate. The 120 s ahead
        // window then keeps the same share of the file, and the link stays
        // fast so the client drains the proxy at origin speed.
        const SCALE: u64 = 80;
        const REAL_TOTAL: u64 = 91_700_000_000;
        const REAL_BITRATE: u64 = 84_000_000;
        let total = REAL_TOTAL / SCALE;
        let duration = REAL_TOTAL as f64 * 8.0 / REAL_BITRATE as f64;
        let bitrate = media_bitrate(total, duration).unwrap();
        let first_len = bytes_for_seconds(bitrate, 150) as usize;
        let later_len = bytes_for_seconds(bitrate, 20) as usize;
        let at_1 = first_len as u64 + 1_400_000_000 / SCALE;
        let at_2 = at_1 + later_len as u64 + 32_000_000_000 / SCALE;
        assert!(at_2 + later_len as u64 + TAIL_PROBE < total);
        let ttfb = std::time::Duration::from_millis(300);
        let origin = VirtualOrigin::start(total, ttfb, 20_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir()
            .join(format!("nvp-session-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let head: Vec<u8> = (0..(2u64 << 20)).map(|at| (at % 251) as u8).collect();
        head_cache_save(&dir, &url, "head", &head);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(duration), Some(total), &url).unwrap();
        let port = cache.shared.listener_port.load(Ordering::Relaxed);
        std::thread::sleep(std::time::Duration::from_millis(50));
        let piece = 8 * BLOCK as usize;

        // Read 150 s at 0, seek +1.4 GB, read 20 s, seek +32 GB, read 20 s.
        let first = read_range(port, 0, first_len, piece, ttfb);
        assert_eq!(first.0.len(), first_len);
        assert_eq!(wait_settled(&cache, &origin), 1);
        let second = read_range(port, at_1, later_len, piece, ttfb);
        assert_eq!(second.0.len(), later_len);
        assert_eq!(wait_settled(&cache, &origin), 1);
        let third = read_range(port, at_2, later_len, piece, ttfb);
        assert_eq!(third.0.len(), later_len);
        assert_eq!(wait_settled(&cache, &origin), 1);

        let served = cache.shared.served.load(Ordering::Relaxed);
        let fetched = cache.shared.fetched.load(Ordering::Relaxed);
        // One read-ahead window plus the fixed head and the 2 MiB stream ring
        // is what may be in flight when the player stops asking for bytes.
        let window = cache.shared.ahead_blocks.load(Ordering::Relaxed).max(1) * BLOCK
            + 4 * BLOCK;
        assert!(fetched <= served + window + (served + window) / 10,
            "origin fetched {fetched} bytes for {served} served (window {window})");
        assert!(origin.peak() <= CONN_CAP,
            "origin saw {} concurrent sockets", origin.peak());
        assert!(origin.accepts_in_a_minute() <= 6,
            "origin accepted {} sockets in a minute", origin.accepts_in_a_minute());
        assert!(origin.requests_in_a_minute() <= 12,
            "origin served {} GETs in a minute", origin.requests_in_a_minute());

        let budget = cache.shared.socket_budget.clone();
        let node = crate::origin::key(&url.parse().unwrap());
        drop(cache);
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
        while origin.live() > 0 && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        assert_eq!(origin.live(), 0, "origin sockets outlived the cache");
        let policy = crate::origin::policy();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while (policy.held_connections_for(node) > 0 || budget.live() > 0)
            && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        assert_eq!(policy.held_connections_for(node), 0, "held permits");
        assert_eq!(budget.live(), 0, "live sockets");
        let _ = std::fs::remove_dir_all(dir);
    }

    /// mpv keeps several bounded ranges in flight. After a seek those old
    /// ranges must not race the new playhead for origin bytes: each may finish
    /// only from cache or a tail of at most 2 MiB.
    #[test]
    fn a_seek_supersedes_three_old_ranges_without_extra_origin_bytes() {
        const SCALE: u64 = 80;
        const REAL_TOTAL: u64 = 91_700_000_000;
        const REAL_BITRATE: u64 = 84_000_000;
        let total = REAL_TOTAL / SCALE;
        let duration = REAL_TOTAL as f64 * 8.0 / REAL_BITRATE as f64;
        let bitrate = media_bitrate(total, duration).unwrap();
        let at_1 = bytes_for_seconds(bitrate, 300);
        let ttfb = std::time::Duration::from_millis(300);
        let origin = VirtualOrigin::start(total, ttfb, 20_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir()
            .join(format!("nvp-mpv-seek-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let head: Vec<u8> = (0..(2u64 << 20)).map(|at| (at % 251) as u8).collect();
        head_cache_save(&dir, &url, "head", &head);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(duration), Some(total), &url).unwrap();
        let port = cache.shared.listener_port.load(Ordering::Relaxed);
        std::thread::sleep(std::time::Duration::from_millis(50));

        let warm = read_range(port, 0, 2 * BLOCK as usize, 8 * BLOCK as usize, ttfb);
        assert_eq!(warm.0.len(), 2 * BLOCK as usize);

        // Two ranges far longer than the 2 MiB tail rule and one short tail,
        // all behind the seek target. The readers stay mid-body through the
        // seek instead of finishing first.
        let starts = [4 * BLOCK, 6 * BLOCK, 8 * BLOCK];
        let wants = [8 * BLOCK as usize, 8 * BLOCK as usize, 2 * BLOCK as usize];
        assert!(at_1 > starts[2] + wants[1] as u64);
        let mut readers = Vec::new();
        for (start, want) in starts.iter().copied().zip(wants.iter().copied()) {
            readers.push(std::thread::spawn(move || drain_bounded(port, start, want)));
            let pause = if want == 2 * BLOCK as usize { 400 } else { 100 };
            std::thread::sleep(std::time::Duration::from_millis(pause));
        }
        assert_eq!(readers.len(), 3);

        let bumped = std::time::Instant::now();
        let seek = read_bounded(port, at_1, 8 * BLOCK as usize, ttfb);
        assert_eq!(seek.0.len(), 8 * BLOCK as usize);
        assert!(seek.1 <= ttfb + std::time::Duration::from_secs(1),
            "seek first byte took {:?}", seek.1);
        for reader in readers.drain(..) { let _ = reader.join(); }

        let log = origin.fetches();
        for &(arrived, start, len) in &log {
            if arrived >= bumped && start < at_1 {
                assert!(len <= 2 * BLOCK,
                    "old range at {start} asked for {len} bytes after the seek");
            }
        }
        for (start, want) in starts.iter().copied().zip(wants.iter().copied()) {
            let pulled: u64 = log.iter()
                .filter(|(arrived, at, len)| *arrived >= bumped && *at < start + want as u64
                    && *at + *len > start)
                .map(|(_, _, len)| *len).sum();
            assert!(pulled <= 2 * BLOCK,
                "old range {start} pulled {pulled} bytes after the seek");
        }
        assert!(origin.peak() <= CONN_CAP,
            "origin saw {} concurrent sockets", origin.peak());
        assert!(origin.accepts_in_a_minute() <= 6,
            "origin accepted {} sockets in a minute", origin.accepts_in_a_minute());
        assert!(origin.requests_in_a_minute() <= 12,
            "origin served {} GETs in a minute", origin.requests_in_a_minute());

        drop(cache);
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
        while origin.live() > 0 && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        assert_eq!(origin.live(), 0, "origin sockets outlived the cache");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn seek_targets_at_least_two_minutes_immediately() {
        assert_eq!(ahead_target_seconds(0, 0.0, 0, 600.0), 120.0);
        assert_eq!(ahead_target_seconds(0, 59.0, 10, 600.0), 120.0);
        assert_eq!(ahead_target_seconds(1, 61.0, 10, 600.0), 120.0);
        assert_eq!(ahead_target_seconds(1, 30.0, 10, 600.0), 120.0);
        assert_eq!(ahead_target_seconds(1, 120.0, 600, 600.0), 600.0);
    }

    #[test]
    fn watch_window_follows_bitrate_and_bounds() {
        let ceiling = 384 << 20;
        let duration_us = 3_600_000_000;
        assert_eq!(watch_window_bytes(8_000_000, duration_us, 60_000, ceiling), Some(90_000_000));
        assert_eq!(watch_window_bytes(16_000_000, duration_us, 60_000, ceiling), Some(180_000_000));
        assert_eq!(watch_window_bytes(8_000_000, duration_us, 120_000, ceiling), Some(180_000_000));
        assert_eq!(watch_window_bytes(1, duration_us, 120_000, ceiling), Some(32 << 20));
        assert_eq!(watch_window_bytes(u64::MAX, duration_us, u64::MAX, ceiling), Some(ceiling));
        assert_eq!(watch_window_bytes(1, duration_us, 0, 8 << 20), Some(8 << 20));
    }

    #[test]
    fn speculative_lead_is_small_after_seeks_and_bounded_after_clean_playback() {
        assert_eq!(demand_ahead_bytes(8_000_000, 0), BLOCK);
        assert_eq!(demand_ahead_bytes(60_000_000, 0), 7_500_000);
        assert_eq!(demand_ahead_bytes(8_000_000, 10_000), 2_000_000);
        assert_eq!(demand_ahead_bytes(8_000_000, 50_000), 32_000_000);
        assert_eq!(demand_ahead_bytes(8_000_000, 120_000), 60_000_000);
        // Seconds, not a flat 32 MiB: a 27 Mbps remux keeps ~60 s too.
        assert_eq!(demand_ahead_bytes(27_000_000, 120_000), 202_500_000);
        assert_eq!(demand_ahead_bytes(60_000_000, 120_000), DEMAND_AHEAD_MAX);
        assert_eq!(demand_ahead_bytes(u64::MAX, u64::MAX), DEMAND_AHEAD_MAX);
    }

    #[test]
    fn open_playback_pump_parks_at_demand_lead_and_resumes_without_redial() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-demand-pump-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(total as f64 / 1_000_000.0),
            Some(total), &url).unwrap();
        let shared = &cache.shared;
        let request = shared.request_gate.lock().unwrap();
        shared.streams.cancel(true);
        let cursor = 40 * BLOCK;
        let (generation, _) = shared.begin_request(cursor, 1);
        shared.startup.frame();
        *shared.media_position.lock().unwrap() = Some((40.0, cursor));
        let region = shared.start_stream(cursor, total, false, false,
            std::time::Instant::now(), generation).unwrap();
        for step in 0..2 {
            let target = cursor + (step + 1) * BLOCK;
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
            while region.position.load(Ordering::Acquire) < target
                && std::time::Instant::now() < deadline {
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            std::thread::sleep(std::time::Duration::from_millis(120));
            let position = region.position.load(Ordering::Acquire);
            assert!(position >= target && position <= target + 65536,
                "pump fetched to {position}, demand ceiling {target}");
            assert_eq!(region.limit.load(Ordering::Acquire), total);
            assert!(!region.cancel.cancelled());
            shared.cursor.store(target, Ordering::Relaxed);
            shared.signal();
        }
        let before = shared.epoch.load(Ordering::Relaxed);
        let (parallel, action) = shared.begin_ranged(cursor + 9 * BLOCK, 2, Some(3 * BLOCK));
        assert_eq!((parallel, action), (PARALLEL_GEN, SeekAction::Near));
        assert_eq!(shared.epoch.load(Ordering::Relaxed), before);
        let demanded = cursor + 12 * BLOCK;
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while region.position.load(Ordering::Acquire) < demanded
            && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        let position = region.position.load(Ordering::Acquire);
        assert!(position >= demanded && position <= demanded + 65536);
        assert_eq!(origin.fetches().iter().filter(|(_, offset, _)| *offset == cursor).count(), 1);
        drop(request);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn an_open_resume_header_does_not_prefetch_the_unused_body() {
        let total = 256 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::from_millis(30), 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-initial-resume-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        cache.prime_resume(60.0);
        let s = &cache.shared;
        let target = s.resume_byte.load(Ordering::Relaxed);
        assert!(target > 2 * BLOCK);
        let (head, action) = s.begin_request(0, 1);
        assert_eq!(action, SeekAction::Tail);
        assert!(s.owns_playhead(head));
        assert_eq!(s.cached_run_end(0), Some(2 * BLOCK));
        s.continue_from_cache(0, total, head);
        assert!(!s.streams.regions.lock().unwrap().iter().any(|r| r.start == 2 * BLOCK && !r.metadata));
        assert_eq!(s.cursor.load(Ordering::Relaxed), target);
        assert!(!s.resume_head(target, head));
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn cached_tiny_header_and_exhausted_range_do_not_open_continuations() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-header-demand-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let (generation, _) = shared.begin_request(0, 1);
        shared.streams.cancel(true);
        shared.continue_from_cache(0, 65536, generation);
        shared.continue_from_cache(BLOCK, 0, generation);
        assert!(shared.streams.regions.lock().unwrap().is_empty());
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    fn check_four_startup_ranges(first: u64) {
        let total = 10 * 1024 * BLOCK;
        let ttfb = std::time::Duration::from_millis(30);
        let origin = VirtualOrigin::start(total, ttfb, 12_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-startup-gaps-{}-{first}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        let cfg = Config { hot_mb: 32, dir: dir.clone(), ahead_mb: 32, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(total as f64 / 3_125_000.0),
            Some(total), &url).unwrap();
        let port = cache.port();
        let mut readers = vec![std::thread::spawn(move ||
            read_bounded(port, first, (3 * BLOCK) as usize, ttfb))];
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while cache.shared.owner_conn.load(Ordering::Acquire) == 0 {
            assert!(std::time::Instant::now() < deadline, "first range did not take ownership");
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
        for start in [0, 3 * BLOCK, 6 * BLOCK, 9 * BLOCK] {
            if start != first {
                readers.push(std::thread::spawn(move ||
                    read_bounded(port, start, (3 * BLOCK) as usize, ttfb)));
            }
        }
        for reader in readers {
            assert_eq!(reader.join().unwrap().0.len(), (3 * BLOCK) as usize);
        }
        let fetches = origin.fetches();
        assert!(fetches.iter().any(|(_, start, length)| *start == 0 && *length == 2 * BLOCK),
            "missing bounded startup head: {fetches:?}");
        let main = fetches.iter().find(|(_, _, length)| *length > 3 * BLOCK)
            .expect("startup did not open a shared main stream");
        assert_eq!(main.1, 2 * BLOCK, "main stream skipped the lowest startup gap");
        assert!(origin.accepts_in_a_minute() <= 3, "startup spent too many connections: {fetches:?}");
        assert_eq!(fetches.iter().filter(|(_, _, length)| *length > 3 * BLOCK).count(), 1);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn four_three_mib_startup_ranges_share_the_lowest_gap_with_three_connections() {
        check_four_startup_ranges(0);
    }

    #[test]
    fn six_mib_worker_arriving_first_does_not_strand_lower_startup_ranges() {
        check_four_startup_ranges(6 * BLOCK);
        check_four_startup_ranges(9 * BLOCK);
    }

    #[test]
    fn unaligned_demand_keeps_its_live_stream_after_the_ring_rolls() {
        let total = 128 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-unaligned-demand-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let request = shared.request_gate.lock().unwrap();
        let start = 40 * BLOCK + 12345;
        let (owner, _) = shared.begin_ranged(start, 1, Some(8 * BLOCK));
        let region = shared.register_stream(start, total, false, false).unwrap();
        let bytes = vec![7; 65536];
        for chunk in 0..40 {
            region.publish(start + chunk * bytes.len() as u64, &bytes);
        }
        assert!(!region.pending(start));
        assert_eq!(shared.lowest_stream_gap(start + 3 * BLOCK), start);
        let requests = origin.fetches().len();
        drop(request);
        for generation in [owner, PARALLEL_GEN] {
            for chunk in 33..40 {
                let offset = start + chunk * bytes.len() as u64;
                let reused = shared.stream_at(offset, false, generation).unwrap();
                assert!(Arc::ptr_eq(&region, &reused));
            }
        }
        assert!(!region.cancel.cancelled());
        assert_eq!(origin.fetches().len(), requests);
        let prefix = vec![0; (BLOCK - start % BLOCK) as usize];
        assert!(shared.cold.put_span(start, &prefix));
        assert_eq!(shared.lowest_stream_gap(start + BLOCK), 41 * BLOCK);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn bounded_seek_skips_undemanded_gap_but_open_ended_seek_keeps_reuse() {
        let total = 1024 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::ZERO, 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-bounded-gap-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 8, dir: dir.clone(), ahead_mb: 8, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(8000.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let request = shared.request_gate.lock().unwrap();
        shared.begin_ranged(0, 1, Some(2 * BLOCK));
        let region = shared.register_stream(16 * BLOCK, total, false, false).unwrap();
        assert!(shared.stream_survives_seek(&region, 40 * BLOCK));
        assert!(24 * BLOCK > shared.demand_ahead(shared.seed.load(Ordering::Relaxed)));
        assert_eq!(shared.begin_ranged(40 * BLOCK, 2, Some(2 * BLOCK)).1, SeekAction::Seek);
        assert!(region.cancel.cancelled());
        let region = shared.register_stream(40 * BLOCK, total, false, false).unwrap();
        // A second bounded seek inside the one-second coalescing window must
        // not bypass the gap limit when the player reconnects.
        shared.owner_conn.store(0, Ordering::Relaxed);
        assert_eq!(shared.begin_ranged(52 * BLOCK, 3, Some(65536)).1, SeekAction::Seek);
        assert!(region.cancel.cancelled());
        let region = shared.register_stream(52 * BLOCK, total, false, false).unwrap();
        shared.owner_conn.store(0, Ordering::Relaxed); // previous HTTP client closed
        assert_eq!(shared.begin_ranged(40 * BLOCK, 4, Some(65536)).1, SeekAction::Seek);
        assert!(region.cancel.cancelled());
        let region = shared.register_stream(40 * BLOCK, total, false, false).unwrap();
        *shared.last_seek.lock().unwrap() = None;
        assert_eq!(shared.begin_ranged(64 * BLOCK, 3, None).1, SeekAction::Seek);
        assert!(!region.cancel.cancelled());
        // mpv closes its previous HTTP owner on an actual seek. Once frames
        // have started, this replacement must skip the gap even if open-ended.
        let region = shared.register_stream(64 * BLOCK, total, false, false).unwrap();
        cache.first_frame();
        shared.owner_conn.store(0, Ordering::Relaxed);
        assert_eq!(shared.begin_ranged(76 * BLOCK, 5, None).1, SeekAction::Seek);
        assert!(region.cancel.cancelled());
        drop(request);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn post_seek_parallel_miss_reuses_one_stream_from_the_lowest_gap() {
        let total = 256 * BLOCK;
        let origin = VirtualOrigin::start(total, std::time::Duration::from_millis(10), 100_000_000);
        let url = format!("http://127.0.0.1:{}/media", origin.port);
        let dir = std::env::temp_dir().join(format!("nvp-seek-gaps-{}", std::process::id()))
            .to_string_lossy().into_owned();
        let _ = std::fs::remove_dir_all(&dir);
        head_cache_save(&dir, &url, "head", &vec![0; 2 * BLOCK as usize]);
        let cfg = Config { hot_mb: 32, dir: dir.clone(), ahead_mb: 16, chunk_mb: 2 };
        let cache = Cache::start_key(&url, cfg, Some(120.0), Some(total), &url).unwrap();
        let shared = &cache.shared;
        let request = shared.request_gate.lock().unwrap();
        let (owner, action) = shared.begin_ranged(64 * BLOCK, 1, Some(3 * BLOCK));
        assert_eq!(action, SeekAction::Seek);
        assert_eq!(shared.demand_start.load(Ordering::Acquire), 64 * BLOCK);
        let (parallel, action) = shared.begin_ranged(73 * BLOCK, 4, Some(3 * BLOCK));
        assert_eq!((parallel, action), (PARALLEL_GEN, SeekAction::Near));
        drop(request);
        let stream = shared.stream_at(73 * BLOCK, false, parallel).unwrap();
        assert_eq!(stream.start, 64 * BLOCK);
        assert_eq!(stream.limit.load(Ordering::Acquire), total);
        assert!(Arc::ptr_eq(&stream, &shared.stream_at(64 * BLOCK, false, owner).unwrap()));
        let mut output = [0; 65536];
        assert!(shared.read_live(73 * BLOCK, &mut output, false, false, parallel, None).unwrap() > 0);
        assert_eq!(origin.fetches().iter().filter(|(_, start, _)| *start == 64 * BLOCK).count(), 1);
        assert!(origin.accepts_in_a_minute() <= 1);
        drop_cache_bounded(cache);
        drop(origin);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn unknown_bitrate_keeps_the_legacy_target() {
        for (bitrate, duration_us) in [(26_000_000, 0), (0, 3_600_000_000)] {
            let legacy = 240 << 20;
            assert_eq!(watch_window_bytes(bitrate, duration_us, 120_000, 384 << 20)
                .unwrap_or(legacy), legacy);
        }
        assert_eq!(ahead_target_seconds(0, 0.0, 0, 600.0), 120.0);
        assert_eq!(ahead_target_seconds(1, 120.0, 600, 600.0), 600.0);
    }

    #[test]
    fn far_seek_window_ramps_only_with_clean_playback() {
        let bitrate = 40_000_000;
        let duration_us = 3_600_000_000;
        let ceiling = 384 << 20;
        let mut progress = WatchProgress::default();
        progress.observe(1000, 300.0);
        let initial = watch_window_bytes(bitrate, duration_us, progress.clean_ms(1000), ceiling).unwrap();
        assert_eq!(initial, 150_000_000);
        for second in 1..=10 {
            progress.observe(1000 + second * 1000, 300.0 + second as f64);
        }
        let ramped = watch_window_bytes(bitrate, duration_us, progress.clean_ms(11_000), ceiling).unwrap();
        assert_eq!(ramped, 300_000_000);
        assert!(ramped < ceiling);
        progress.observe(12_000, 310.0);
        assert_eq!(progress.clean_ms(12_000), 10_000, "a stall holds the ramp, never shrinks it");
        progress.observe(13_000, 900.0);
        assert_eq!(progress.clean_ms(13_000), 0, "a far media-clock jump is a seek: ramp restarts");
        assert_eq!(watch_window_bytes(bitrate, duration_us, progress.clean_ms(13_000), ceiling), Some(initial));
        progress.observe(14_000, 901.0);
        assert_eq!(progress.clean_ms(30_000), 1000, "silence holds what was earned, adds nothing");
        let mut proven = WatchProgress::default();
        proven.observe(1000, 0.0);
        for second in 1..=120 {
            proven.observe(1000 + second * 1000, second as f64);
        }
        assert_eq!(proven.clean_ms(121_000), 120_000);
        assert_eq!(watch_window_bytes(8_000_000, duration_us, proven.clean_ms(121_000), ceiling),
            Some(180_000_000));
    }

    #[test]
    fn bitrate_and_two_minute_disk_floor_follow_full_duration() {
        let rate = media_bitrate(102_682_361_361, 10144.221).unwrap();
        assert_eq!(rate, 80_978_016);
        assert!(bytes_for_seconds(rate, 120) > 1_200_000_000);
        assert!(hot_ram_target(rate as f64 / 8.0) <= 56 * BLOCK);
        for invalid in [0.0, -1.0, f64::INFINITY, f64::NAN] {
            assert!(media_bitrate(100, invalid).is_none());
        }
        assert!(media_bitrate(0, 1.0).is_none());
        assert_eq!(bytes_for_seconds(u64::MAX, u64::MAX), u64::MAX);
    }
}
