//! One indexed Matroska keyframe, sampled independently of the playhead.
use super::*;
use std::time::{Duration, Instant};
use std::sync::OnceLock;

// Finish only an already requested, bounded response. Foreground playback
// and cancellation retain their existing socket and admission priority.
const REUSE_TAIL: usize = 512 * 1024;
const REUSE_TIME: Duration = Duration::from_millis(180);

pub(super) const HEADER_LIMIT: usize = 192 * 1024;
// A 4K remux often needs more than a megabyte for one HEVC keyframe.
// Read incrementally and stop at the first complete video packet.
const SAMPLE_LIMIT: usize = 6 * 1024 * 1024;
const MIN_RESERVE: f64 = 8.0;
const PAUSE_RESERVE: f64 = 4.0;
const FALLING_RESERVE: f64 = 6.0;
const HOVER_START: f64 = 5.0;
const HOVER_STOP: f64 = 3.5;
const MIN_PLAYER_RESERVE: f64 = 0.75;
// Deadline, not a delay. Return on the first complete packet even when
// the 4K frame needs an extra round trip. Leaving the timeline cancels it.
const DEADLINE: Duration = Duration::from_millis(2800);

// Track the high-water mark over a short rolling window, separately per
// rendition. One unusually large packet ages out after eight more reads.
#[derive(Clone, Default)]
struct FrameSizes {
    recent: [usize; 8],
    next: usize,
}

impl FrameSizes {
    fn first_read(&self, bytes_per_second: u64, limit: usize) -> usize {
        // Avoid letting a single huge packet inflate the following seven requests.
        let mut samples = self.recent;
        samples.sort_unstable();
        let observed = if samples[4] == 0 { samples[7] } else { samples[6] };
        let size = if observed == 0 {
            (bytes_per_second / 10).clamp(128 * 1024, 2 * 1024 * 1024) as usize
        } else {
            (observed + observed / 12).max(32 * 1024)
        };
        size.min(limit)
    }

    fn record(&mut self, length: usize) {
        self.recent[self.next] = length.min(SAMPLE_LIMIT);
        self.next = (self.next + 1) % self.recent.len();
    }
}

// The first complete packet can be delivered before consuming any surplus
// bytes. An early reply allows a bounded drain without blocking the UI.
fn read_frame(response: &mut crate::metrics::Response, header: &index::PreviewHeader,
              cluster: &mut Vec<u8>, end: usize, cancel: &crate::transport::Cancellation,
              deliver: impl FnOnce(&[u8]) -> bool, original: Option<&mut dyn FnMut(usize, &[u8])>)
    -> Option<Vec<u8>> {
    let keep_alive = response.headers().get("connection")
        .and_then(|value| value.to_str().ok())
        .is_none_or(|value| !value.split(',').any(|v| v.trim().eq_ignore_ascii_case("close")));
    let exact_length = response.body().content_length() == Some(end.checked_sub(cluster.len())? as u64);
    read_frame_body(&mut response.reader(), header, cluster, end, cancel, keep_alive,
        exact_length, deliver, original)
}

// Only the checked main-file call site supplies an original-byte sink.
// The sample is synthetic Matroska. It must never enter a playback cache.
fn read_frame_body(body: &mut impl Read, header: &index::PreviewHeader, cluster: &mut Vec<u8>,
    end: usize, cancel: &crate::transport::Cancellation, keep_alive: bool, exact_length: bool,
    deliver: impl FnOnce(&[u8]) -> bool, mut original: Option<&mut dyn FnMut(usize, &[u8])>)
    -> Option<Vec<u8>> {
    let mut scratch = [0; 32 * 1024];
    let mut start = cluster.len();
    while cluster.len() < end && !cancel.cancelled() {
        let want = scratch.len().min(end - cluster.len());
        let n = body.read(&mut scratch[..want]).ok()?;
        if n == 0 { break; }
        cluster.extend_from_slice(&scratch[..n]);
        if let Some(frame) = header.sample(cluster) {
            let sampled = cluster.len();
            let mut remaining = end - sampled;
            // An intentional early reply may race a click. With an exact
            // declared length, publish the verified prefix before replying.
            // A lengthless body needs the actual EOF check below.
            if exact_length && remaining > 0 && !cancel.cancelled() {
                if let Some(save) = &mut original {
                    save(start, &cluster[start..]);
                    start = sampled;
                }
            }
            if keep_alive && remaining <= REUSE_TAIL && !cancel.cancelled()
                && (remaining == 0 || deliver(&frame) || remaining <= 96 * 1024) {
                while remaining > 0 && !cancel.cancelled() {
                    let want = remaining.min(scratch.len());
                    let Ok(n) = body.read(&mut scratch[..want]) else { break; };
                    if n == 0 { break; }
                    if original.is_some() { cluster.extend_from_slice(&scratch[..n]); }
                    remaining -= n;
                }
            }
            if remaining == 0 && !cancel.cancelled() && (keep_alive || original.is_some())
                && matches!(body.read(&mut scratch[..1]), Ok(0)) && !cancel.cancelled() {
                if let Some(save) = &mut original { save(start, &cluster[start..]); }
            }
            // Surplus read for pooling must not inflate the next sample.
            cluster.truncate(sampled);
            return Some(frame);
        }
    }
    if cluster.len() == end && !cancel.cancelled()
        && matches!(body.read(&mut scratch[..1]), Ok(0)) && !cancel.cancelled() {
        if let Some(save) = original { save(start, &cluster[start..]); }
    }
    None
}

#[derive(Default)]
pub(super) struct PreviewState {
    pressure: PreviewPressure,
    sizes: FrameSizes,
    active: Vec<FrameKey>,
    primed: Option<u64>,
    // An alternate signed URL must never tear down the playing stream.
    lite: Option<Lite>,
    renewed: Option<(u64, String)>,
    expired_at: Option<(u64, Instant)>,
}

/// One observation per player heartbeat, independent of how fast the mouse
/// moves. Never add overlapping duration estimates. A full demuxer with an
/// empty helper is healthy, and a byte-capped demuxer can use contiguous lead.
#[derive(Clone, Copy, Default)]
struct PreviewPressure {
    source: (u64, u64),
    sample: Option<(u64, f64, f64)>, // report time, player seconds, contiguous helper seconds
    held: bool,
    hover_ready: bool,
}

impl PreviewPressure {
    fn observe(&mut self, report: PlayerReserve, version: u64, helper: f64) {
        let source = (report.epoch, version);
        if self.source != source { *self = Self { source, ..Self::default() }; }
        if self.sample.is_some_and(|(at, player, _)| at > report.observed_ms
            || (at == report.observed_ms && report.ahead == Some(player)
                && !report.paused && !report.seeking)) { return; }
        if report.paused || report.seeking {
            self.sample = None;
            self.hover_ready = false;
            return;
        }
        let Some(player) = report.ahead.filter(|s| s.is_finite() && *s >= 0.0) else {
            self.sample = None;
            self.held = true;
            self.hover_ready = false;
            return;
        };
        let helper = if helper.is_finite() { helper.max(0.0) } else { 0.0 };
        let reserve = player.max(helper);
        let change = self.sample.and_then(|(at, before, lead)| {
            // Moving already buffered packets from the helper to mpv isn't
            // a loss. Compare the changes, but require one independently
            // sufficient reserve for admission and recovery.
            (1..=5_000).contains(&report.observed_ms.saturating_sub(at))
                .then_some((player - before) + (helper - lead))
        });
        let falling = change.is_some_and(|delta| delta <= -0.25);
        // A pointer-selected frame can recover before speculative work.
        // Only a new heartbeat may demonstrate growth or clear a decline.
        self.hover_ready = player >= MIN_PLAYER_RESERVE && !falling
            && (reserve >= HOVER_START
                || reserve >= PAUSE_RESERVE && change.is_some_and(|delta| delta > 0.0)
                || reserve >= HOVER_STOP && self.hover_ready && change.is_some());
        self.held = if self.held {
            reserve < MIN_RESERVE || player < 1.0
        } else {
            player < MIN_PLAYER_RESERVE || reserve < PAUSE_RESERVE
                || falling && reserve < FALLING_RESERVE
        };
        self.sample = Some((report.observed_ms, player, helper));
    }

    // Keep the 4/6/8 s latch for preparation and priming. Apply the same
    // interactive decision at admission and on every in-flight watchdog poll.
    fn for_remote(mut self, interactive: bool) -> Self {
        if interactive && self.sample.is_some() { self.held = !self.hover_ready; }
        self
    }

    fn permits(self, report: Option<PlayerReserve>, now: u64, epoch: u64, interactive: bool,
               frame_seen: bool, served: u64) -> bool {
        let paused = report.is_some_and(|r| r.paused && r.permits_preview(now, epoch));
        if self.held && !paused { return false; }
        preview_permitted(report, now, epoch, interactive, frame_seen, served)
            || assisted_preview(report, now, epoch, interactive, frame_seen,
                || self.sample.map_or(0.0, |(_, _, helper)| helper))
    }
}

// Only gate state mutation. Never hold this lock while waiting for a host,
// reading an HTTP response, decoding a packet or writing to the client.
const MAX_PREVIEWS: usize = 3;

#[derive(Clone, Copy, PartialEq, Eq)]
struct FrameKey {
    epoch: u64,
    version: u64,
    original: u64,
    alternate: Option<(u64, u64)>,
}

struct Flight<'a> {
    gate: &'a Mutex<PreviewState>,
    key: FrameKey,
}

impl<'a> Flight<'a> {
    fn enter(gate: &'a Mutex<PreviewState>, state: &mut PreviewState, key: FrameKey) -> Option<Self> {
        if state.active.len() >= MAX_PREVIEWS || state.active.iter().any(|other| {
            other.epoch == key.epoch && other.version == key.version &&
                (other.original == key.original ||
                 (key.alternate.is_some() && other.alternate == key.alternate))
        }) { return None; }
        state.active.push(key);
        Some(Self { gate, key })
    }
}

impl Drop for Flight<'_> {
    fn drop(&mut self) {
        if let Ok(mut state) = self.gate.lock() {
            state.active.retain(|other| *other != self.key);
        }
    }
}

impl Cache {
    pub fn update_preview_url(&self, url: String) -> bool {
        let Ok(mut state) = self.shared.scene_preview.try_lock() else { return false };
        let version = self.shared.inner.link.version();
        if !state.expired_at.is_some_and(|(v, _)| v == version) || !url.starts_with("https://") {
            return false;
        }
        state.renewed = Some((version, url));
        state.expired_at = None;
        true
    }
}

// This source has its own index and codec headers. Never combine its packets
// with the playback file or use it for a playhead read.
enum LiteRead<'a> {
    Setup(u64),
    Hover { interactive: bool, busy: &'a mut bool },
}

impl LiteRead<'_> {
    fn defer(&mut self) {
        // A temporary refusal must not discard the user's small rendition
        // or immediately start a larger fallback transfer.
        if let Self::Hover { busy, .. } = self { **busy = true; }
    }
}

#[derive(Clone)]
struct Lite {
    generation: u64,
    token: String,
    version: u64,
    url: String,
    header: Arc<index::PreviewHeader>,
    sizes: FrameSizes,
    index: Arc<SeekIndex>,
}

fn valid_token(token: &str) -> bool {
    token.len() == 36 && token.bytes().enumerate().all(|(i, c)| {
        if matches!(i, 8 | 13 | 18 | 23) { c == b'-' } else { c.is_ascii_hexdigit() }
    })
}

fn hover_interval(times: &[f64], cue: usize, duration: Option<f64>, time: f64) -> Option<(f64, f64)> {
    let from = *times.get(cue)?;
    let to = times.get(cue + 1).copied().or(duration)?;
    (to.is_finite() && (from..to).contains(&time)).then_some((from, to))
}

enum PreviewInput {
    Local(Vec<u8>),
    Missing(Arc<index::PreviewHeader>, Vec<u8>),
}

/// Independent of the flight/pressure lock. Serialize at most a bounded
/// resident header read. A short read or a failed parse is always retryable.
#[derive(Default)]
pub(super) struct HeaderCache(Option<(FileGeneration, Arc<index::PreviewHeader>)>);

impl HeaderCache {
    fn get(&mut self, file: &FileGeneration, parse: impl FnOnce() -> Option<index::PreviewHeader>)
        -> Option<Arc<index::PreviewHeader>> {
        if let Some((source, header)) = &self.0 {
            if source == file { return Some(header.clone()); }
        }
        let header = Arc::new(parse()?);
        self.0 = Some((file.clone(), header.clone()));
        Some(header)
    }
}

fn read_header(mut read: impl FnMut(u64, &mut [u8]) -> Option<usize>) -> Option<index::PreviewHeader> {
    let mut head = Vec::new();
    let mut scratch = [0; 32 * 1024];
    loop {
        let want = scratch.len().min(HEADER_LIMIT - head.len());
        if want == 0 { return None; }
        let count = read(head.len() as u64, &mut scratch[..want]).filter(|&n| n > 0)?;
        head.extend_from_slice(&scratch[..count]);
        if let Some(header) = index::PreviewHeader::parse(&head) { return Some(header); }
    }
}

/// A resident keyframe does not need a flight, a socket, a fresh reserve
/// report, or even an available origin. Preserve an incomplete prefix so a
/// permitted network read starts at the first missing byte.
fn preview_input(offset: u64, limit: usize, mut read: impl FnMut(u64, &mut [u8]) -> Option<usize>,
                 admit_remote: impl FnOnce() -> bool, cached: Option<(&Mutex<HeaderCache>, &FileGeneration)>)
    -> Option<PreviewInput> {
    let header = match cached {
        Some((cache, file)) => cache.lock().ok()?.get(file, || read_header(&mut read))?,
        None => Arc::new(read_header(&mut read)?),
    };
    let mut cluster = Vec::new();
    if let Some(sample) = extend_resident(&header, offset, limit, &mut cluster, read) {
        return Some(PreviewInput::Local(sample));
    }
    (cluster.len() < limit && admit_remote()).then_some(PreviewInput::Missing(header, cluster))
}

fn extend_resident(header: &index::PreviewHeader, offset: u64, limit: usize, cluster: &mut Vec<u8>,
                   mut read: impl FnMut(u64, &mut [u8]) -> Option<usize>) -> Option<Vec<u8>> {
    let mut scratch = [0; 32 * 1024];
    while cluster.len() < limit {
        let want = scratch.len().min(limit - cluster.len());
        let count = read(offset + cluster.len() as u64, &mut scratch[..want]).filter(|&n| n > 0)?;
        cluster.extend_from_slice(&scratch[..count]);
        if let Some(sample) = header.sample(cluster) { return Some(sample); }
    }
    None
}

fn same_runtime(measured: f64, playing: f64) -> bool {
    measured > 1.0 && playing > 1.0 && (measured - playing).abs() <= 1.0
}

impl Cache {
    pub fn prepare_lite(&self, token: String, url: String, total: u64, duration: f64) -> bool {
        let s = &self.shared;
        let epoch = s.epoch.load(Ordering::Acquire);
        let version = s.inner.link.version();
        if !valid_token(&token) || !(1..5_000_000_000).contains(&total)
            || total >= s.real_end() || duration <= 1.0
            || !(url.starts_with("https://") || url.starts_with("http://127.0.0.1:"))
            || !s.preview_origin_ready(epoch, version, false) { return false; }
        let generation = s.lite_generation.fetch_add(1, Ordering::AcqRel) + 1;
        s.spawn_worker(move |s| {
            // A movie open can consume the five-second burst budget. Wait
            // between metadata ranges without holding the hover gate.
            let result = s.preview_transport(epoch, version, false, None, DEADLINE + Duration::from_secs(5), |cancel, _| {
                let mut url = url;
                let mut read = |off: u64, length: u64| {
                    let len = length.min(total.checked_sub(off)?);
                    let mut bytes = vec![0; len as usize];
                    let mut response = s.lite_range(&mut url, total, off, len, cancel, LiteRead::Setup(generation))?;
                    response.reader().read_exact(&mut bytes).ok()?;
                    Some(bytes)
                };
                let head = read(0, HEADER_LIMIT as u64)?;
                let measured = index::parse_head_duration(&head)?;
                if !same_runtime(measured, duration) { return None; }
                let header = index::PreviewHeader::parse(&head)?;
                let mut index = match index::parse_head_for_track(&head, total, Some(header.video)) {
                    HeadPlan::Index(index) => index,
                    HeadPlan::NeedCues { off, len, scale_ns, seg_start } => {
                        let cues = read(off, len.min(512 * 1024))?;
                        index::parse_cues_for_track(&cues, seg_start, scale_ns, total, Some(header.video))
                    }
                    HeadPlan::None => return None,
                };
                if index.is_empty() { return None; }
                index.duration_s = Some(measured);
                Some(Lite { token, version, generation, url, header: Arc::new(header),
                    index: Arc::new(index), sizes: FrameSizes::default() })
            });
            if let Some(lite) = result {
                if let Ok(mut state) = s.scene_preview.lock() {
                    if generation == s.lite_generation.load(Ordering::Acquire) && version == s.inner.link.version() {
                        state.lite = Some(lite);
                    }
                }
            }
        });
        true
    }
}

impl Shared {
    pub(super) fn preview_video_track(&self, head: &[u8]) -> Option<u64> {
        if let Some(file) = self.validated_file() {
            let prefix = &head[..head.len().min(HEADER_LIMIT)];
            if let Some(header) = self.preview_header.lock().ok()?.get(&file,
                || index::PreviewHeader::parse(prefix)) { return Some(header.video); }
            if prefix.len() == head.len() { return None; }
        }
        // A very large Tracks element may still identify the video's Cues.
        // Keep the resident preview header within the normal byte limit.
        index::PreviewHeader::parse(head).map(|h| h.video)
    }

    fn lite_range(&self, url: &mut String, total: u64, start: u64, length: u64,
                  cancel: &crate::transport::Cancellation, mut mode: LiteRead<'_>) -> Option<crate::metrics::Response> {
        let policy = crate::origin::policy_for(self.scope);
        for _ in 0..=5 {
            let uri = url.parse::<ureq::http::Uri>().ok()?;
            let file = crate::origin::file_identity(url);
            loop {
                if length == 0 || cancel.cancelled() { return None; }
                if !policy.provider_ready(crate::origin::key(&uri))
                    || crate::transfer_slots::cooling_down(uri.host().unwrap_or("")) {
                    mode.defer();
                    return None;
                }
                if let LiteRead::Setup(generation) = &mode {
                    if *generation != self.lite_generation.load(Ordering::Acquire) { return None; }
                }
                let generation = self.req_gen.load(Ordering::Acquire);
                if crate::transfer_slots::room_for_assist() && match &mode {
                    LiteRead::Hover { interactive: true, .. } =>
                        policy.admit_frame(self.scope, &uri, file, generation, || cancel.cancelled()),
                    _ => policy.try_scene_preview(self.scope, &uri, file, generation),
                } { break; }
                match &mut mode {
                    LiteRead::Setup(_) => std::thread::sleep(Duration::from_millis(120)),
                    LiteRead::Hover { busy, .. } => { **busy = true; return None; }
                }
            }
            if cancel.cancelled() || !policy.provider_ready(crate::origin::key(&uri)) {
                mode.defer();
                return None;
            }
            let request = ranged_request_with_agent(&self.seek_agent, url, start, length).config().max_redirects(0).build();
            let response = crate::transport::preadmitted(||
                crate::metrics::request(request, start, length)).ok()?;
            let status = response.status().as_u16();
            if throttle_status(status, response.headers().contains_key("retry-after")) {
                note_throttle(url, crate::origin::retry_after(response.headers()));
                mode.defer();
                return None;
            }
            if matches!(status, 301 | 302 | 303 | 307 | 308) {
                let next = resolve_redirect_location(url, response.headers().get("location")?.to_str().ok()?)?;
                if !next.starts_with("https://") { return None; }
                *url = next;
                continue;
            }
            if status != 206 || check_range(&response, start).is_err() || range_total(&response) != Some(total) {
                return None;
            }
            return Some(response);
        }
        None
    }

    fn lite_sample(&self, lite: &mut Lite, time: f64, cancel: &crate::transport::Cancellation,
                   interactive: bool, busy: &mut bool)
        -> Option<(Vec<u8>, &'static str, f64, f64)> {
        let idx = &lite.index;
        let cue = idx.cluster_at(time);
        let (from, to) = hover_interval(&idx.times, cue, idx.duration_s, time)?;
        if to - from > 15.0 { return None; }
        let start = idx.bytes[cue];
        let end = idx.bytes.get(cue + 1).copied().unwrap_or(idx.total);
        let limit = (end - start).min(1024 * 1024) as usize;
        let bps = idx.implied_bps() / 8;
        let first = lite.sizes.first_read(bps, limit);
        let mut bytes = Vec::new();
        for upper in [first, limit] {
            let stop = if !bytes.is_empty() && upper > first {
                lite.header.continuation_end(&bytes, limit).unwrap_or(upper)
            } else { upper };
            let have = bytes.len();
            if stop <= have || cancel.cancelled() { break; }
            let mut response = self.lite_range(&mut lite.url, idx.total, start + have as u64,
                (stop - have) as u64, cancel, LiteRead::Hover { interactive, busy })?;
            if let Some(sample) = read_frame(&mut response, &lite.header, &mut bytes, stop, cancel, |_| false, None) {
                lite.sizes.record(bytes.len());
                return Some((sample, "lite", from, to));
            }
            if bytes.len() != stop { return None; }
        }
        None
    }
}

#[derive(Clone, Copy)]
enum Miss { Empty, Busy, Expired }
impl Miss {
    fn status(self) -> &'static str {
        match self {
            Miss::Empty => "204 No Content",
            Miss::Busy => "202 Accepted",
            Miss::Expired => "410 Gone",
        }
    }
}

impl PlayerReserve {
    fn permits_preview(self, now: u64, epoch: u64) -> bool {
        // A paused decoder is not spending its reserve. Still require a
        // current, non-buffering, post-frame report from the active player.
        self.epoch == epoch && now.saturating_sub(self.observed_ms) <= 5_000
            && !self.seeking && self.ahead.is_some_and(|s| self.paused || s >= MIN_RESERVE)
    }
}

// Interactive requests have already passed the embedded player's admission
// checks. A fresh, contradictory report still wins. Do not make a stale
// startup report a permanent veto when the control connection was lost.
fn preview_permitted(report: Option<PlayerReserve>, now: u64, epoch: u64, interactive: bool,
                     frame_seen: bool, served: u64) -> bool {
    match report {
        Some(r) if r.epoch == epoch && now.saturating_sub(r.observed_ms) <= 5_000 =>
            frame_seen && (r.permits_preview(now, epoch)
                || (interactive && !r.seeking && r.ahead.is_some_and(|s| s >= HOVER_STOP))),
        _ => interactive && served > 0,
    }
}

// A high-bitrate remux can fill mpv's byte cap before its seconds
// threshold. Check contiguous bytes beyond the decoder separately. Never
// add possibly overlapping time estimates or count an isolated disk range.
fn assisted_preview(report: Option<PlayerReserve>, now: u64, epoch: u64, interactive: bool,
                    frame_seen: bool, contiguous: impl FnOnce() -> f64) -> bool {
    interactive && frame_seen && report.is_some_and(|r| {
        r.epoch == epoch && now.saturating_sub(r.observed_ms) <= 3_000
            && !r.seeking && !r.paused && r.ahead.is_some_and(|s| s >= MIN_PLAYER_RESERVE)
    }) && contiguous() >= PAUSE_RESERVE
}

impl Shared {
    // Establish one reusable media connection while playback is healthy.
    // Only the already resolved media host may receive this probe. Do not
    // hit addon endpoints, follow redirects or weaken foreground admission.
    fn prime_preview(&self, client: &std::net::TcpStream) -> Option<()> {
        let epoch = self.epoch.load(Ordering::Acquire);
        let version = self.inner.link.version();
        if self.real_end() < 4096 || self.index.lock().ok()?.is_none()
            || !self.preview_origin_ready(epoch, version, false) { return None; }
        let url = self.inner.url_now();
        let uri = url.parse::<ureq::http::Uri>().ok()?;
        let host = uri.host()?;
        if !(crate::origin::is_torbox_media_host(host)
            || host.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback())) { return None; }
        {
            let mut state = self.scene_preview.lock().ok()?;
            if state.primed == Some(version) || !state.active.is_empty()
                || state.lite.is_some() || state.expired_at.is_some() { return None; }
            state.primed = Some(version);
        }
        self.preview_transport(epoch, version, false, Some(client), Duration::from_millis(1800), |cancel, _| {
            let policy = crate::origin::policy_for(self.scope);
            if cancel.cancelled() || !crate::transfer_slots::room_for_assist()
                || !policy.try_prime_preview(self.scope, &uri, crate::origin::file_identity(&url),
                                             self.req_gen.load(Ordering::Acquire)) { return None; }
            if cancel.cancelled() || !policy.provider_ready(crate::origin::key(&uri))
                || !self.preview_origin_ready(epoch, version, false) { return None; }
            let request = ranged_request_with_agent(&self.seek_agent, &url, 0, 4096)
                .config().max_redirects(0).build();
            let mut response = crate::transport::preadmitted(|| crate::metrics::request(request, 0, 4096)).ok()?;
            let status = response.status().as_u16();
            if throttle_status(status, response.headers().contains_key("retry-after")) {
                note_throttle(&url, crate::origin::retry_after(response.headers()));
                return None;
            }
            if status != 206 || check_range(&response, 0).is_err()
                || range_total(&response) != Some(self.real_end()) { return None; }
            let mut bytes = [0; 4096];
            let mut body = response.reader();
            body.read_exact(&mut bytes).ok()?;
            (body.read(&mut bytes[..1]).ok()? == 0).then_some(())
        })
    }

    // An index is small enough to plan work without reading the video.
    // Only expose cue times. No provider URL, token or file path is returned.
    fn timeline_plan(&self, request: &str) -> Option<Vec<u8>> {
        let playback = self.index.lock().ok()?.clone()?;
        let alternate = if request == "main" {
            None
        } else {
            if !valid_token(request) { return None; }
            let state = self.scene_preview.lock().ok()?;
            let lite = state.lite.as_ref()?;
            if lite.version != self.inner.link.version() || lite.token != request { return None; }
            Some(lite.index.clone())
        };
        let index = alternate.as_deref().unwrap_or_else(|| self.preview_index.get().unwrap_or(&playback));
        let duration = index.duration_s.or(playback.duration_s)?;
        if !duration.is_finite() || index.is_empty() || index.len() > 65536 { return None; }
        serde_json::to_vec(&serde_json::json!({
            "times": &index.times, "duration": duration, "small": alternate.is_some(),
        })).ok()
    }

    pub(super) fn serve_scene_preview(&self, path: &str, client: &std::net::TcpStream,
        writer: &mut impl Write) -> Result<()> {
        if let Some(request) = path.strip_prefix("/scene-preview/plan/") {
            if let Some(data) = self.timeline_plan(request) {
                write!(writer, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", data.len())?;
                writer.write_all(&data)?;
            } else {
                write!(writer, "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")?;
            }
            return Ok(());
        }
        if path == "/scene-preview/prime" {
            let status = if self.prime_preview(client).is_some() { "200 OK" } else { "204 No Content" };
            write!(writer, "HTTP/1.1 {status}\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n")?;
            return Ok(());
        }
        let request = path.strip_prefix("/scene-preview/").and_then(|path| path.split_once('/'))
            .and_then(|(network, time)| {
                let time = time.parse::<f64>().ok()?;
                ((0.0..=604800.0).contains(&time) && (matches!(network, "cache" | "available" | "interactive")
                    || network.strip_prefix("lite-").is_some_and(valid_token)
                    || network.strip_prefix("prepare-").is_some_and(valid_token)))
                    .then_some((network, time))
            });
        let mut miss = Miss::Empty;
        if let Some((network, time)) = request {
            let mut sent = None;
            let mut send = |bytes: &[u8], source: &str, from: f64, to: f64| -> Result<()> {
                write!(writer, "HTTP/1.1 200 OK\r\nContent-Type: video/x-matroska\r\nX-Fastio-Preview: {source}\r\nX-Fastio-Cue-Start: {from}\r\nX-Fastio-Cue-End: {to}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", bytes.len())?;
                writer.write_all(bytes)?;
                writer.flush()?;
                Ok(())
            };
            let result = self.scene_sample(time, network, client, &mut miss, |frame, from, to| {
                sent = Some(send(frame, "network", from, to));
                sent.as_ref().is_some_and(Result::is_ok)
            });
            // A drained response can be cancelled after delivery. Never
            // append a second response or turn a delivered frame into a miss.
            if let Some(reply) = sent { return reply; }
            if let Some((bytes, source, from, to)) = result {
                return send(&bytes, source, from, to);
            }
        }
        write!(writer, "HTTP/1.1 {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", miss.status())?;
        Ok(())
    }

    fn scene_sample(&self, time: f64, network: &str, client: &std::net::TcpStream,
                    miss: &mut Miss, deliver: impl FnOnce(&[u8], f64, f64) -> bool)
        -> Option<(Vec<u8>, &'static str, f64, f64)> {
        let preparation = network.strip_prefix("prepare-");
        let token = network.strip_prefix("lite-").or(preparation);
        let interactive = network == "interactive" || (token.is_some() && preparation.is_none());
        if interactive { *miss = Miss::Busy; }
        let playback = self.index.lock().ok()?.clone()?;
        let index = self.preview_index.get().unwrap_or(&playback);
        *miss = Miss::Empty;
        let cue = index.cluster_at(time);
        let offset = *index.bytes.get(cue)?;
        let (from, to) = hover_interval(&index.times, cue, index.duration_s.or(playback.duration_s), time)?;
        let end = index.bytes.get(cue + 1).copied().unwrap_or_else(|| self.real_end());
        let limit = end.min(self.real_end()).saturating_sub(offset).min(SAMPLE_LIMIT as u64) as usize;
        let epoch = self.epoch.load(Ordering::Acquire);
        let version = self.inner.link.version();
        let generation = self.req_gen.load(Ordering::Acquire);
        let original = self.validated_file().filter(|file|
            file.version == version && file.file.total == index.total);
        let (header, mut cluster) = match preview_input(offset, limit,
            |off, out| self.preview_read_resident(off, out), || {
                if network == "cache" { return false; }
                if interactive { *miss = Miss::Busy; }
                self.preview_origin_ready(epoch, version, interactive) && !client_gone(client)
            }, original.as_ref().map(|file| (&self.preview_header, file)))? {
            PreviewInput::Local(bytes) => return Some((bytes, "cache", from, to)),
            PreviewInput::Missing(header, cluster) => (header, cluster),
        };
        let (_flight, mut alternate, sizes) = {
            let mut state = self.scene_preview.lock().ok()?;
            let lite = state.lite.as_ref().filter(|l|
                Some(l.token.as_str()) == token && l.version == version).cloned();
            if preparation.is_some() && (lite.is_none() || !state.active.is_empty()) { return None; }
            let key = FrameKey {
                epoch, version, original: offset,
                alternate: lite.as_ref().map(|l| (l.generation, l.index.byte_at(time))),
            };
            let flight = Flight::enter(&self.scene_preview, &mut state, key)?;
            (flight, lite, state.sizes.clone())
        };
        if let Some(lite) = alternate.as_mut() {
            let budget = if interactive { Duration::from_millis(550) } else { DEADLINE };
            let mut busy = false;
            let result = self.preview_transport(epoch, version, interactive, Some(client), budget,
                |cancel, _| self.lite_sample(lite, time, cancel, interactive, &mut busy));
            if busy || client_gone(client) || !self.preview_origin_ready(epoch, version, interactive) { return None; }
            let mut state = self.scene_preview.lock().ok()?;
            if let Some(current) = state.lite.as_mut().filter(|c| c.generation == lite.generation) {
                if let Some((ref bytes, ..)) = result {
                    current.url.clone_from(&lite.url);
                    current.sizes.record(bytes.len());
                    return result;
                }
                if interactive { state.lite = None; }
            }
            // Never escalate a small-file background request to the main source.
            if preparation.is_some() { return None; }
        }
        let playback = self.inner.url_now();
        let previous = {
            let state = self.scene_preview.lock().ok()?;
            if state.expired_at.is_some_and(|(v, at)| v == version && at.elapsed() < Duration::from_secs(45)) {
                *miss = Miss::Expired;
                return None;
            }
            state.renewed.clone()
        };
        let url = previous.as_ref().filter(|(v,_)| *v == version)
            .map(|(_,u)| u.clone()).unwrap_or_else(|| playback.clone());
        let policy = crate::origin::policy_for(self.scope);
        // Keep resident bytes and fetch only the missing continuation, with
        // the same token bucket, leases and preemption as playback.
        let first = sizes.first_read(self.bitrate.load(Ordering::Relaxed) / 8, limit);
        let first = if first <= cluster.len() { limit } else { first };
        let mut deliver = Some(deliver);
        let result = self.preview_transport(epoch, version, interactive, Some(client), DEADLINE, |cancel, draining| {
            let mut target = url;
            let mut replayed = false;
            let mut hops = 0;
            let mut source = "cache";
            // Only compare ranges within this file. The lite rendition has
            // its own index and cannot be compared by playback byte offset.
            let filling = |have: usize, stop: usize| self.streams.regions.lock()
                .map_or(true, |lanes| lanes.iter().any(|lane|
                    lane.filling(offset + have as u64, offset + stop as u64)));
            'ranges: for upper in [first, limit] {
                let stop = if upper > first || !cluster.is_empty() {
                    header.continuation_end(&cluster, limit).unwrap_or(upper)
                } else { upper };
                if stop <= cluster.len() || cancel.cancelled() { break; }
                let mut response = loop {
                    if interactive { *miss = Miss::Busy; }
                    if cancel.cancelled() || !self.preview_origin_ready(epoch, version, interactive)
                        || filling(cluster.len(), stop) { return None; }
                    let uri = target.parse::<ureq::http::Uri>().ok()?;
                    if !crate::transfer_slots::room_for_assist() { return None; }
                    let file = crate::origin::file_identity(&target);
                    let admitted = if interactive && !replayed && hops == 0 {
                        policy.admit_frame(self.scope, &uri, file, generation, || cancel.cancelled())
                    } else {
                        policy.try_scene_preview(self.scope, &uri, file, generation)
                    };
                    if !admitted || cancel.cancelled() || !policy.provider_ready(crate::origin::key(&uri))
                        || !self.preview_origin_ready(epoch, version, interactive) { return None; }
                    // Frame pacing can take 250 ms. Playback may have filled
                    // a prefix (or the entire keyframe) while we waited.
                    if let Some(frame) = extend_resident(&header, offset, stop, &mut cluster,
                        |off, out| self.preview_read_resident(off, out)) {
                        return Some((frame, source, from, to));
                    }
                    if cluster.len() == stop { continue 'ranges; }
                    if cancel.cancelled() || filling(cluster.len(), stop) { return None; }
                    let start = offset + cluster.len() as u64;
                    let length = (stop - cluster.len()) as u64;
                    *miss = Miss::Empty;
                    let request = ranged_request_with_agent(&self.seek_agent, &target, start, length).config().max_redirects(0).build();
                    let response = crate::transport::preadmitted(||
                        crate::metrics::request(request, start, length)).ok()?;
                    let status = response.status().as_u16();
                    if throttle_status(status, response.headers().contains_key("retry-after")) {
                        note_throttle(&target, crate::origin::retry_after(response.headers()));
                        if interactive { *miss = Miss::Busy; }
                        return None;
                    }
                    if crate::link::expired_status(status) {
                        // Re-resolve an expired pin once via its original provider.
                        // Never send this failure to the playing connection's
                        // host blocklist or invalidate its in-flight ranges.
                        let route = self.inner.routes.state.lock().ok()?;
                        if !replayed && target == playback && route.pinned.as_ref() == Some(&target) && route.source != target {
                            replayed = true;
                            target = route.source.clone();
                            continue;
                        }
                        drop(route);
                        let mut state = self.scene_preview.lock().ok()?;
                        if state.renewed != previous || version != self.inner.link.version() {
                            *miss = Miss::Busy;
                            return None;
                        }
                        state.expired_at = Some((version, Instant::now()));
                        *miss = Miss::Expired;
                        return None;
                    }
                    if matches!(status, 301 | 302 | 303 | 307 | 308) && hops < 5 {
                        let location = response.headers().get("location")?.to_str().ok()?;
                        let next = resolve_redirect_location(&target, location)?;
                        if target.starts_with("https://") && !next.starts_with("https://") { return None; }
                        target = next;
                        hops += 1;
                        continue;
                    }
                    if status != 206 || check_range(&response, start).is_err() { return None; }
                    if target != playback {
                        if range_total(&response) != Some(self.real_end()) { return None; }
                        let mut state = self.scene_preview.lock().ok()?;
                        if state.renewed == previous && version == self.inner.link.version() {
                            state.renewed = Some((version, target.clone()));
                            state.expired_at = None;
                        }
                    }
                    break response;
                };
                let start = offset.checked_add(cluster.len() as u64)?;
                let end = offset.checked_add(stop as u64)?;
                let verified = original.as_ref().filter(|file| {
                    !replayed && hops == 0 && target == playback && target == file.url.as_ref()
                        && file.accepts(&response, start, end)
                });
                let mut publish = |relative: usize, bytes: &[u8]| {
                    let Some(file) = verified else { return; };
                    let Some(at) = offset.checked_add(relative as u64) else { return; };
                    if at < start || at.checked_add(bytes.len() as u64).is_none_or(|stop| stop > end)
                        || bytes.len() > SAMPLE_LIMIT { return; }
                    self.retain_original(file, epoch, generation, cancel, at, bytes);
                };
                let raw: Option<&mut dyn FnMut(usize, &[u8])> =
                    if verified.is_some() { Some(&mut publish) } else { None };
                if let Some(sample) = read_frame(&mut response, &header, &mut cluster, stop, cancel, |frame| {
                    if !interactive || cancel.cancelled() { return false; }
                    // The local HTTP client can close immediately on reading
                    // Content-Length. Keep only this origin read alive briefly.
                    let _ = draining.set(Instant::now());
                    deliver.take().is_some_and(|reply| reply(frame, from, to))
                }, raw) {
                    self.scene_preview.lock().ok()?.sizes.record(cluster.len());
                    return Some((sample, "network", from, to));
                }
                if cluster.len() != stop { return None; }
                source = "network";
            }
            None
        });
        if result.is_none() && interactive && matches!(*miss, Miss::Empty)
            && !self.preview_origin_ready(epoch, version, interactive) {
            // The watchdog cancelled an in-flight read for playback. It is
            // still an exact-scene candidate when the reserve recovers.
            *miss = Miss::Busy;
        }
        result
    }

    fn preview_transport<T>(&self, epoch: u64, version: u64, interactive: bool, client: Option<&std::net::TcpStream>,
                            budget: Duration, work: impl FnOnce(&crate::transport::Cancellation, &OnceLock<Instant>) -> Option<T>) -> Option<T> {
        if !self.preview_origin_ready(epoch, version, interactive) { return None; }
        let cancel = Arc::new(crate::transport::Cancellation::default());
        let shared = self.self_weak.get()?.clone();
        let peer = client.map(std::net::TcpStream::try_clone).transpose().ok()?;
        let draining = Arc::new(OnceLock::<Instant>::new());
        let watch = ClientWatch {
            cancel: cancel.clone(),
            handle: Some(std::thread::spawn({
                let cancel = cancel.clone();
                let draining = draining.clone();
                move || {
                    let deadline = Instant::now() + budget;
                    while !cancel.cancelled() {
                        let expired = match draining.get() {
                            Some(start) => start.elapsed() >= REUSE_TIME,
                            None => peer.as_ref().is_some_and(client_gone),
                        };
                        if Instant::now() >= deadline || expired
                            || shared.upgrade().is_none_or(|s| !s.preview_origin_ready(epoch, version, interactive)) {
                            cancel.cancel();
                            return;
                        }
                        std::thread::park_timeout(Duration::from_millis(15));
                    }
                }
            })),
        };
        let result = crate::transport::scoped_scope(self.scope, || crate::transport::background(||
            crate::transport::preview(client.is_some() && interactive, ||
                crate::transport::owned(cancel.clone(), || work(&cancel, &draining)))));
        let completed = !cancel.cancelled();
        drop(watch);
        result.filter(|_| completed)
    }

    fn preview_read_resident(&self, offset: u64, output: &mut [u8]) -> Option<usize> {
        self.read_metadata_span(offset, output)
            .or_else(|| self.read_passive_span(offset, output))
            .or_else(|| read_cached_block(&self.hot, &self.cold, offset, output))
            .or_else(|| {
                self.streams.regions.lock().ok()?.iter()
                    .map(|region| region.read(offset, output)).find(|count| *count > 0)
            }).filter(|count| *count > 0)
    }

    /// Also called by the existing decoder heartbeat while hover is idle,
    /// so the first hover during a decline sees the same policy as a sweep.
    pub(super) fn note_preview_reserve(&self, report: PlayerReserve, version: u64, helper: f64) {
        let mut state = self.scene_preview.lock().expect("preview state");
        if self.epoch.load(Ordering::Acquire) == report.epoch && self.inner.link.version() == version {
            state.pressure.observe(report, version, helper);
            let held = state.pressure.for_remote(true).held && !report.paused && !report.seeking;
            drop(state);
            crate::origin::policy_for(self.scope).note_playback_pressure(held);
        }
    }

    fn preview_origin_ready(&self, epoch: u64, version: u64, interactive: bool) -> bool {
        let now = crate::origin::now_ms();
        let policy = crate::origin::policy_for(self.scope);
        let report = *self.player_reserve.lock().expect("player reserve");
        let frame_seen = self.startup.frame_seen();
        let mut pressure = self.scene_preview.lock().expect("preview state").pressure;
        if pressure.source != (epoch, version) { pressure = PreviewPressure::default(); }
        // The watchdog polls every 15 ms. Only scan cache coverage when a
        // new player reading raced ahead of decoder_wait, never per poll.
        if let Some(r) = report.filter(|r| frame_seen && r.epoch == epoch
            && now.saturating_sub(r.observed_ms) <= 5_000 && !r.paused && !r.seeking) {
            if r.ahead.is_none() { return false; }
            if pressure.sample.is_none_or(|(at, player, _)| at != r.observed_ms || Some(player) != r.ahead) {
                self.note_preview_reserve(r, version, self.buffered_ahead_secs());
                pressure = self.scene_preview.lock().expect("preview state").pressure;
            }
        }
        // A brief preview_progress hint must never override a falling reserve.
        let sufficient = pressure.for_remote(interactive).permits(report, now, epoch, interactive, frame_seen,
            self.served.load(Ordering::Relaxed));
        let urgent = self.urgent.lock().expect("urgent").off;
        sufficient && !self.inner.stop.load(Ordering::Acquire)
            && self.epoch.load(Ordering::Acquire) == epoch && self.inner.link.version() == version
            && !self.inner.routes.discovering() && !self.throttled()
            && !self.ahead_hold.load(Ordering::Acquire) && now >= self.settle_until.load(Ordering::Relaxed)
            && !policy.foreground_waiting(self.scope, 0)
            && self.origin_reason.lock().expect("origin reason").is_none()
            // The urgent marker can outlive the seek for the entire open GET.
            // Require actual progress on that GET, not its eventual closure.
            && (urgent == NO_URGENT || self.cursor.load(Ordering::Acquire) > urgent)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const MKV_HEAD: &[u8] = &[0x1a, 0x45, 0xdf, 0xa3, 0x80, 0x18, 0x53, 0x80, 0x67, 0xff,
        0x15, 0x49, 0xa9, 0x66, 0x80, 0x16, 0x54, 0xae, 0x6b, 0x88,
        0xae, 0x86, 0xd7, 0x81, 1, 0x83, 0x81, 1];
    const ORIGINAL: &[u8] = &[0x1f, 0x43, 0xb6, 0x75, 0x87, 0xa3, 0x85, 0x81, 0x12, 0x34, 0x80, 0x42];

    fn main_file() -> FileGeneration {
        let url = "https://media.example/movie.mkv?revision=1";
        FileGeneration { version: 3, revision: 7, url: Arc::from(url), file: AssistFile {
            identity: assist_identity(url, true), total: 4096,
            etag: Some(ureq::http::HeaderValue::from_static("\"original\"")),
        }}
    }

    #[test]
    fn only_a_successful_header_parse_is_reused_and_only_for_its_file_generation() {
        let mut file = main_file();
        let mut cache = HeaderCache::default();
        assert!(cache.get(&file, || index::PreviewHeader::parse(&MKV_HEAD[..10])).is_none());
        let first = cache.get(&file, || index::PreviewHeader::parse(MKV_HEAD)).unwrap();
        let second = cache.get(&file, || panic!("parsed the same header twice")).unwrap();
        assert!(Arc::ptr_eq(&first, &second));
        file.revision += 1;
        assert!(cache.get(&file, || None).is_none());
        let renewed = cache.get(&file, || index::PreviewHeader::parse(MKV_HEAD)).unwrap();
        assert!(!Arc::ptr_eq(&renewed, &first));
        file.version += 1;
        assert!(cache.get(&file, || None).is_none());
        let latest = cache.get(&file, || index::PreviewHeader::parse(MKV_HEAD)).unwrap();
        assert_eq!(latest.video, 1);
        file.file.total += 1;
        assert!(cache.get(&file, || None).is_none());
    }

    #[test]
    fn a_cached_header_needs_no_more_head_reads_or_remote_admission() {
        let file = main_file();
        let cache = Mutex::new(HeaderCache::default());
        let mut heads = 0;
        for _ in 0..3 {
            let result = preview_input(100, ORIGINAL.len(), |at, out| {
                let source = if at == 0 { heads += 1; MKV_HEAD } else {
                    assert_eq!(at, 100);
                    ORIGINAL
                };
                out[..source.len()].copy_from_slice(source);
                Some(source.len())
            }, || panic!("local sample charged remote admission"), Some((&cache, &file)));
            assert!(matches!(result, Some(PreviewInput::Local(_))));
        }
        assert_eq!(heads, 1);
    }

    #[test]
    fn only_an_exact_untransformed_response_from_the_playback_file_is_reusable() {
        use ureq::http::{HeaderMap, HeaderValue};
        let file = main_file();
        let mut valid = HeaderMap::new();
        valid.insert("content-range", HeaderValue::from_static("bytes 17-28/4096"));
        valid.insert("content-length", HeaderValue::from_static("12"));
        valid.insert("etag", HeaderValue::from_static("\"original\""));
        let accepts = |headers: &HeaderMap| file.accepts_range(206, &file.url, headers, Some(12), 17, 29);
        assert!(accepts(&valid));
        valid.insert("content-encoding", HeaderValue::from_static("identity"));
        assert!(accepts(&valid));
        assert!(!file.accepts_range(200, &file.url, &valid, Some(12), 17, 29));
        assert!(!file.accepts_range(206, "https://media.example/lite.mkv", &valid, Some(12), 17, 29));
        assert!(!file.accepts_range(206, "https://media.example/movie.mkv?revision=2",
            &valid, Some(12), 17, 29));
        assert!(!file.accepts_range(206, &file.url, &valid, Some(11), 17, 29));
        for (name, value) in [
            ("content-range", "bytes 18-28/4096"), ("content-range", "bytes 17-29/4096"),
            ("content-range", "bytes 17-28/4095"), ("content-range", "bytes 17-28/*"),
            ("content-length", "13"), ("content-encoding", "gzip"), ("content-encoding", "br"),
            ("transfer-encoding", "gzip"), ("transfer-encoding", "chunked"),
            ("content-type", "multipart/byteranges"), ("etag", "\"alternate\""), ("etag", "W/\"original\""),
        ] {
            let mut headers = valid.clone();
            headers.insert(name, HeaderValue::from_static(value));
            assert!(!accepts(&headers), "{name} {value}");
        }
        for name in ["content-range", "etag"] {
            let mut headers = valid.clone();
            headers.remove(name);
            assert!(!accepts(&headers));
        }
        valid.append("content-range", HeaderValue::from_static("bytes 0-11/4096"));
        assert!(!accepts(&valid));
    }

    #[test]
    fn a_range_without_a_validator_needs_an_unchanged_url_and_no_weak_or_malformed_tag() {
        use ureq::http::{HeaderMap, HeaderValue};
        let mut file = main_file();
        file.file.etag = None;
        file.file.identity = assist_identity(&file.url, false);
        let mut headers = HeaderMap::new();
        headers.insert("content-range", HeaderValue::from_static("bytes 17-28/4096"));
        headers.insert("transfer-encoding", HeaderValue::from_static("chunked"));
        assert!(file.accepts_range(206, &file.url, &headers, None, 17, 29));
        assert!(!file.accepts_range(206, "https://media.example/movie.mkv?revision=2",
            &headers, None, 17, 29));
        for value in ["W/\"weak\"", "\"first\", \"second\"", "invalid"] {
            headers.insert("etag", HeaderValue::from_static(value));
            assert!(!file.accepts_range(206, &file.url, &headers, None, 17, 29));
            assert!(AssistFile::strong_tag(&headers).is_none());
        }
        assert!(valid_original_range("bytes 17-28/4096", 4096, Some(12)));
        assert!(!valid_original_range("bytes 17-28/4096", 4096, Some(13)));
        assert!(!valid_original_range("bytes 17-4096/4096", 4096, None));
        assert!(!valid_original_range("bytes 17-18446744073709551615/4096", 4096, None));
    }

    #[test]
    fn only_new_wire_bytes_are_shared_even_when_the_sample_rewrites_timestamps() {
        let header = index::PreviewHeader::parse(MKV_HEAD).unwrap();
        let cancel = crate::transport::Cancellation::default();
        let mut prefix = ORIGINAL[..7].to_vec();
        let mut body = &ORIGINAL[7..];
        let mut ranges = Vec::new();
        let frame = read_frame_body(&mut body, &header, &mut prefix, ORIGINAL.len(), &cancel,
            true, true, |_| false, Some(&mut |offset, bytes| ranges.push((offset, bytes.to_vec())))).unwrap();
        assert_eq!(ranges, vec![(7, ORIGINAL[7..].to_vec())]);
        assert_eq!(prefix, ORIGINAL);
        assert!(frame.ends_with(&[0x81, 0, 0, 0x80, 0x42]));
        assert_ne!(frame, ORIGINAL);
        // Lite has no original-file sink, even if its packet happens to
        // look exactly like the main rendition.
        let mut lite = ORIGINAL;
        assert!(read_frame_body(&mut lite, &header, &mut Vec::new(), ORIGINAL.len(), &cancel,
            true, true, |_| false, None).is_some());
        assert_eq!(ranges.len(), 1);
    }

    #[test]
    fn verified_prefix_precedes_the_reply_and_a_reuse_drain_publishes_only_its_suffix() {
        let header = index::PreviewHeader::parse(MKV_HEAD).unwrap();
        let mut raw = ORIGINAL.to_vec();
        raw.resize(32 * 1024 + 73, 0xa7);
        let mut body = raw.as_slice();
        let mut cluster = Vec::new();
        let received = std::cell::RefCell::new(Vec::new());
        let cancel = crate::transport::Cancellation::default();
        let mut save = |start, bytes: &[u8]| {
            let mut held = received.borrow_mut();
            assert_eq!(start, held.len());
            held.extend_from_slice(bytes);
        };
        let frame = read_frame_body(&mut body, &header, &mut cluster, raw.len(), &cancel,
            true, true, |_| {
                assert_eq!(received.borrow().as_slice(), &raw[..32 * 1024]);
                true
            }, Some(&mut save));
        assert!(frame.is_some());
        assert_eq!(received.into_inner(), raw);
        assert_eq!(cluster.len(), 32 * 1024, "pool drain inflated the sample size");
    }

    #[test]
    fn incomplete_overlong_or_cancelled_bodies_never_publish_an_unverified_range() {
        let header = index::PreviewHeader::parse(MKV_HEAD).unwrap();
        for (length, cancelled) in [(7, false), (13, false), (12, true)] {
            let cancel = crate::transport::Cancellation::default();
            if cancelled { cancel.cancel(); }
            let mut bytes = ORIGINAL.to_vec();
            bytes.resize(length, 0);
            let mut body = bytes.as_slice();
            let _ = read_frame_body(&mut body, &header, &mut Vec::new(), ORIGINAL.len(), &cancel,
                true, false, |_| false, Some(&mut |_, _| panic!("unverified bytes")));
        }
    }

    fn playing(at: u64, ahead: f64) -> PlayerReserve {
        PlayerReserve { epoch: 1, observed_ms: at, ahead: Some(ahead), paused: false, seeking: false }
    }

    #[test]
    fn playing_hover_recovers_at_five_seconds_or_four_when_growing_without_priming() {
        for (before, after, ready) in [(2.0, 5.209, true), (5.0, 5.0, true), (4.99, 4.99, false),
                                      (3.4, 4.0, true), (3.4, 3.999, false)] {
            let mut pressure = PreviewPressure::default();
            pressure.observe(playing(0, before), 1, 0.0);
            let report = playing(1000, after);
            pressure.observe(report, 1, 0.0);
            for poll in [1000, 1015, 1200] {
                assert_eq!(pressure.for_remote(true).permits(Some(report), poll, 1, true, true, 1),
                    ready, "{before} -> {after}");
                assert!(!pressure.for_remote(false).permits(Some(report), poll, 1, false, true, 1));
            }
        }
    }

    #[test]
    fn remote_hover_stops_on_a_decline_or_below_three_and_a_half_seconds() {
        let mut pressure = PreviewPressure::default();
        for (i, (ahead, ready)) in [(9.458, true), (8.9, false), (5.209, false), (5.209, true),
            (3.7, false), (4.0, true), (3.8, true), (3.6, true), (3.5, true), (3.499, false)]
            .into_iter().enumerate() {
            let report = playing(i as u64 * 500, ahead);
            pressure.observe(report, 1, 0.0);
            assert_eq!(pressure.for_remote(true).permits(Some(report), report.observed_ms,
                1, true, true, 1), ready, "heartbeat {i}");
        }
    }

    #[test]
    fn interactive_recovery_requires_current_independent_headroom() {
        let mut pressure = PreviewPressure::default();
        let report = playing(100, 1.0);
        pressure.observe(report, 1, 5.209);
        let hover = pressure.for_remote(true);
        assert!(hover.permits(Some(report), 100, 1, true, true, 1));
        assert!(!hover.permits(Some(report), 3101, 1, true, true, 1));
        assert!(!hover.permits(Some(report), 100, 1, true, false, 1));
        let lower = playing(1100, 1.0);
        pressure.observe(lower, 1, 4.8);
        pressure.observe(lower, 1, 12.0);
        assert!(!pressure.for_remote(true).permits(Some(lower), 1100, 1, true, true, 1));
    }

    #[test]
    fn eleven_second_dip_has_one_pause_and_one_recovery_with_or_without_mouse_motion() {
        let run = |polls: usize| {
            let mut pressure = PreviewPressure::default();
            let mut ahead: f64 = 10.0;
            let mut transitions = Vec::new();
            let mut was_ready = true;
            for second in 0..=26 {
                let delivered = match second { 0..=2 => 80.0, 3..=13 => 46.0, _ => 100.0 };
                ahead = (ahead + delivered / 80.0 - 1.0).min(10.0);
                let report = playing(second * 1000, ahead);
                pressure.observe(report, 1, 0.0);
                let ready = pressure.permits(Some(report), report.observed_ms, 1, true, true, 1);
                for poll in 0..polls {
                    assert_eq!(pressure.permits(Some(report), report.observed_ms + poll as u64 * 15,
                        1, true, true, 1), ready);
                }
                if was_ready != ready { transitions.push((second, ready)); }
                was_ready = ready;
            }
            transitions
        };
        assert_eq!(run(0), [(12, false), (24, true)]);
        assert_eq!(run(60), run(0));
    }

    #[test]
    fn a_falling_reserve_holds_hover_until_recovery_even_across_repeated_polls() {
        let mut pressure = PreviewPressure::default();
        for (at, ahead, ready) in [(0, 10.0, true), (2000, 7.0, true), (4000, 5.9, false),
                                   (6000, 6.1, false), (8000, 7.999, false), (10000, 8.0, true),
                                   (12000, 7.95, true), (14000, 3.9, false)] {
            let report = playing(at, ahead);
            pressure.observe(report, 1, 0.0);
            for poll in [0, 15, 30, 200] {
                assert_eq!(pressure.permits(Some(report), at + poll, 1, true, true, 1), ready, "{at}");
            }
        }
        assert!(!pressure.permits(Some(playing(14000, 3.9)), 21000, 1, true, true, 1),
            "a stale low reading is not recovery");
        let new_source = playing(22000, 5.0);
        pressure.observe(new_source, 2, 0.0);
        assert!(pressure.permits(Some(new_source), 22000, 1, true, true, 1));
        assert!(!pressure.permits(Some(new_source), 22000, 1, false, true, 1));
    }

    #[test]
    fn pressure_counts_contiguous_helper_lead_and_distinguishes_pause_from_seek() {
        let mut pressure = PreviewPressure::default();
        let low = playing(0, 1.0);
        pressure.observe(low, 1, 8.5);
        assert!(pressure.permits(Some(low), 0, 1, true, true, 1));
        let falling = playing(2000, 1.0);
        pressure.observe(falling, 1, 5.5);
        assert!(!pressure.permits(Some(falling), 2000, 1, true, true, 1));
        pressure.observe(falling, 1, 12.0);
        assert!(!pressure.permits(Some(falling), 2020, 1, true, true, 1), "same heartbeat");
        let paused = PlayerReserve { paused: true, ..playing(4000, 0.0) };
        pressure.observe(paused, 1, 0.0);
        assert!(pressure.permits(Some(paused), 4000, 1, true, true, 1));
        assert!(!pressure.permits(Some(PlayerReserve { seeking: true, ..paused }), 4000, 1, true, true, 1));
        let active = playing(6000, 5.0);
        pressure.observe(active, 1, 0.0);
        assert!(!pressure.permits(Some(active), 6000, 1, true, true, 1));
        let sought = PlayerReserve { epoch: 2, ..playing(8000, 5.0) };
        pressure.observe(sought, 1, 0.0);
        assert!(pressure.permits(Some(sought), 8000, 2, true, true, 1));
        for invalid in [None, Some(0.0), Some(f64::NAN), Some(0.74)] {
            let report = PlayerReserve { ahead: invalid, ..sought };
            pressure.observe(report, 1, 15.0);
            assert!(!pressure.permits(Some(report), 8000, 2, true, true, 1));
        }
    }

    #[test]
    fn moving_packets_between_reserves_is_not_a_decline() {
        let mut pressure = PreviewPressure::default();
        pressure.observe(playing(0, 1.0), 1, 9.0);
        let report = playing(2000, 5.0);
        pressure.observe(report, 1, 5.0);
        assert!(pressure.permits(Some(report), 2000, 1, true, true, 1));
    }

    #[test]
    fn exact_resident_keyframe_bypasses_pressure_and_partial_frame_waits_for_recovery() {
        // A minimal Matroska header, one video track and a single keyframe.
        let head = [0x1a, 0x45, 0xdf, 0xa3, 0x80, 0x18, 0x53, 0x80, 0x67, 0xff,
                    0x15, 0x49, 0xa9, 0x66, 0x80, 0x16, 0x54, 0xae, 0x6b, 0x88,
                    0xae, 0x86, 0xd7, 0x81, 1, 0x83, 0x81, 1];
        let cluster = [0x1f, 0x43, 0xb6, 0x75, 0x87, 0xa3, 0x85, 0x81, 0, 0, 0x80, 0x42];
        let run = |have: usize, admit: &mut dyn FnMut() -> bool| {
            preview_input(100, cluster.len(), |off, out| {
                let bytes = if off < 100 { head.get(off as usize..)? }
                    else { cluster[..have].get((off - 100) as usize..)? };
                let n = bytes.len().min(out.len()).min(7);
                out[..n].copy_from_slice(&bytes[..n]);
                (n > 0).then_some(n)
            }, admit, None)
        };
        let mut pressure = PreviewPressure::default();
        let low = playing(10, 0.2);
        pressure.observe(low, 1, 0.0);
        assert!(!pressure.permits(Some(low), 10, 1, true, true, 1));
        let Some(PreviewInput::Local(sample)) = run(cluster.len(), &mut || panic!("local consulted origin"))
            else { panic!("missing local frame") };
        assert!(sample.ends_with(&[0x81, 0, 0, 0x80, 0x42]));
        assert!(run(9, &mut || pressure.permits(Some(low), 10, 1, true, true, 1)).is_none());
        let full = playing(2010, 10.0);
        pressure.observe(full, 1, 0.0);
        let Some(PreviewInput::Missing(header, mut prefix)) =
            run(9, &mut || pressure.permits(Some(full), 2010, 1, true, true, 1))
            else { panic!("recovered hover was not admitted") };
        assert_eq!(prefix, cluster[..9]);
        let completed = extend_resident(&header, 100, cluster.len(), &mut prefix, |off, out| {
            assert_eq!(off, 109, "the resident prefix must never be fetched twice");
            out.copy_from_slice(&cluster[9..]);
            Some(out.len())
        });
        assert_eq!(completed, Some(sample));
    }

    #[test]
    fn throttled_lite_hover_defers_instead_of_falling_back() {
        let mut busy = false;
        LiteRead::Hover { interactive: true, busy: &mut busy }.defer();
        assert!(busy);
    }

    #[test]
    fn exact_hover_rejects_clamped_cues_outside_their_interval() {
        let times = [2.0, 5.0];
        let interval = |cue, time| hover_interval(&times, cue, Some(8.0), time);
        assert_eq!(interval(0, 1.9), None);
        assert_eq!(interval(0, 2.0), Some((2.0, 5.0)));
        assert_eq!(interval(0, 5.0), None);
        assert_eq!(interval(1, 5.0), Some((5.0, 8.0)));
        assert_eq!(interval(1, 8.0), None);
        assert_eq!(interval(1, 9.0), None);
        assert_eq!(hover_interval(&times, 1, None, 6.0), None);
    }

    #[test]
    fn independent_frames_overlap_duplicates_coalesce_and_slots_return() {
        let gate = Mutex::new(PreviewState::default());
        let start = |original, alt| {
            let mut state = gate.lock().unwrap();
            Flight::enter(&gate, &mut state, FrameKey {
                epoch: 5, version: 7, original, alternate: alt,
            })
        };
        let first = start(100, Some((3, 1))).unwrap();
        assert!(start(100, None).is_none());
        assert!(start(150, Some((3, 1))).is_none());
        let second = start(200, None).unwrap();
        let third = start(300, None).unwrap();
        assert!(start(400, None).is_none());
        drop(second);
        let fourth = start(400, None).unwrap();
        drop((first, third, fourth));
        assert!(gate.lock().unwrap().active.is_empty());
    }

    #[test]
    fn sample_reads_are_bounded_and_large_observations_expire() {
        let mut sizes = FrameSizes::default();
        assert_eq!(sizes.first_read(10_000_000, SAMPLE_LIMIT), 1_000_000);
        assert_eq!(sizes.first_read(u64::MAX, 8192), 8192);
        sizes.record(2_000_000);
        assert!(sizes.first_read(1, SAMPLE_LIMIT) > 2_000_000);
        for _ in 0..8 { sizes.record(100_000); }
        assert!((100_000..120_000).contains(&sizes.first_read(1, SAMPLE_LIMIT)));
        assert_eq!(sizes.first_read(1, 99), 99);
    }

    #[test]
    fn packet_outlier_does_not_force_multi_megabyte_overreads() {
        let mut sizes = FrameSizes::default();
        for size in [900_000, 980_000, 955_000, 4_000_000] { sizes.record(size); }
        assert!((980_000..1_100_000).contains(&sizes.first_read(10_000_000, SAMPLE_LIMIT)));
    }

    #[test]
    fn assisted_hover_requires_an_independent_contiguous_reserve() {
        let r = PlayerReserve { epoch: 1, observed_ms: 100, ahead: Some(0.960), paused: false, seeking: false };
        let allowed = |report, seconds| assisted_preview(Some(report), 150, 1, true, true, || seconds);
        assert!(allowed(r, 4.2995));
        assert!(!allowed(r, 3.99));
        assert!(!allowed(PlayerReserve { ahead: Some(0.2), ..r }, 15.0));
        assert!(!allowed(PlayerReserve { ahead: None, ..r }, 15.0));
        assert!(!allowed(PlayerReserve { seeking: true, ..r }, 15.0));
        assert!(!allowed(PlayerReserve { epoch: 2, ..r }, 15.0));
        assert!(!assisted_preview(Some(r), 3101, 1, true, true, || 15.0));
        assert!(!assisted_preview(Some(r), 150, 1, false, true, || panic!("background lookup")));
        assert!(!assisted_preview(Some(r), 150, 1, true, false, || panic!("startup lookup")));
    }

    #[test]
    fn lite_preview_scope_and_runtime() {
        assert!(valid_token("B8194311-7870-454D-B91C-D00F48DC54F1"));
        assert!(!valid_token("1234"));
        assert!(!valid_token("B8194311-7870-454D-B91C-D00F48DC54F/"));
        assert!(same_runtime(9392.001, 9392.3));
        assert!(!same_runtime(9390.0, 9392.3));
        assert!(!same_runtime(0.0, 0.0));
        assert!(!same_runtime(f64::NAN, 120.0));
    }

    #[test]
    fn stale_startup_report_does_not_block_a_live_player_hover() {
        let startup = PlayerReserve { epoch: 2, observed_ms: 100, ahead: None, paused: false, seeking: true };
        assert!(!preview_permitted(Some(startup), 150, 2, true, false, 1024));
        assert!(preview_permitted(Some(startup), 6100, 2, true, false, 1024));
        assert!(!preview_permitted(Some(startup), 6100, 2, false, true, 1024));
        assert!(!preview_permitted(None, 6100, 2, true, false, 0));
        let low = PlayerReserve { ahead: Some(1.0), seeking: false, ..startup };
        assert!(!preview_permitted(Some(low), 110, 2, true, true, 1024));
        let growing = PlayerReserve { ahead: Some(5.0), ..low };
        assert!(preview_permitted(Some(growing), 110, 2, true, true, 1024));
        assert!(!preview_permitted(Some(growing), 110, 2, false, true, 1024));
    }

    #[test]
    fn paused_preview_does_not_require_playback_headroom() {
        let p = PlayerReserve { epoch: 3, observed_ms: 100, ahead: Some(0.0), paused: true, seeking: false };
        assert!(p.permits_preview(200, 3));
        assert!(!p.playing(200, 3));
        assert!(!p.permits_preview(200, 4));
        assert!(!p.permits_preview(5101, 3));
        assert!(!PlayerReserve { seeking: true, ..p }.permits_preview(200, 3));
        assert!(!PlayerReserve { ahead: None, ..p }.permits_preview(200, 3));
        let active = PlayerReserve { paused: false, ..p };
        assert!(!active.permits_preview(200, 3));
        assert!(PlayerReserve { ahead: Some(MIN_RESERVE), ..active }.permits_preview(200, 3));
    }
}
