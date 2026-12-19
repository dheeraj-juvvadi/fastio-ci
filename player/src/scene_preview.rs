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
              deliver: impl FnOnce(&[u8]) -> bool)
    -> Option<Vec<u8>> {
    let mut scratch = [0; 32 * 1024];
    let keep_alive = response.headers().get("connection")
        .and_then(|value| value.to_str().ok())
        .is_none_or(|value| !value.split(',').any(|v| v.trim().eq_ignore_ascii_case("close")));
    let mut body = response.reader();
    while cluster.len() < end && !cancel.cancelled() {
        let want = scratch.len().min(end - cluster.len());
        let n = body.read(&mut scratch[..want]).ok()?;
        if n == 0 { break; }
        cluster.extend_from_slice(&scratch[..n]);
        if let Some(frame) = header.sample(cluster) {
            let mut remaining = end - cluster.len();
            if keep_alive && remaining <= REUSE_TAIL && !cancel.cancelled()
                && (remaining == 0 || deliver(&frame) || remaining <= 96 * 1024) {
                while remaining > 0 && !cancel.cancelled() {
                    let want = remaining.min(scratch.len());
                    let Ok(n) = body.read(&mut scratch[..want]) else { break; };
                    if n == 0 { break; }
                    remaining -= n;
                }
                if remaining == 0 && !cancel.cancelled() { let _ = body.read(&mut scratch[..1]); }
            }
            return Some(frame);
        }
    }
    if cluster.len() == end && !cancel.cancelled() { let _ = body.read(&mut scratch[..1]); }
    None
}

#[derive(Default)]
pub(super) struct PreviewState {
    sizes: FrameSizes,
    active: Vec<FrameKey>,
    primed: Option<u64>,
    // An alternate signed URL must never tear down the playing stream.
    lite: Option<Lite>,
    renewed: Option<(u64, String)>,
    expired_at: Option<(u64, Instant)>,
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
    Hover(&'a mut bool),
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
            || !s.preview_origin_ready(epoch, version, true) { return false; }
        let generation = s.lite_generation.fetch_add(1, Ordering::AcqRel) + 1;
        s.spawn_worker(move |s| {
            // A movie open can consume the five-second burst budget. Wait
            // between metadata ranges without holding the hover gate.
            let result = s.preview_transport(epoch, version, true, None, DEADLINE + Duration::from_secs(5), |cancel, _| {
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
    fn lite_range(&self, url: &mut String, total: u64, start: u64, length: u64,
                  cancel: &crate::transport::Cancellation, mut mode: LiteRead<'_>) -> Option<crate::metrics::Response> {
        let policy = crate::origin::policy_for(self.scope);
        for _ in 0..=5 {
            let uri = url.parse::<ureq::http::Uri>().ok()?;
            let file = crate::origin::file_identity(url);
            loop {
                if length == 0 || cancel.cancelled() { return None; }
                if let LiteRead::Setup(generation) = &mode {
                    if *generation != self.lite_generation.load(Ordering::Acquire) { return None; }
                }
                let generation = self.req_gen.load(Ordering::Acquire);
                if crate::transfer_slots::room_for_assist() && match &mode {
                    LiteRead::Hover(_) => policy.admit_frame(self.scope, &uri, file, generation, || cancel.cancelled()),
                    LiteRead::Setup(_) => policy.try_scene_preview(self.scope, &uri, file, generation),
                } { break; }
                match &mut mode {
                    LiteRead::Setup(_) => std::thread::sleep(Duration::from_millis(120)),
                    LiteRead::Hover(busy) => { **busy = true; return None; }
                }
            }
            let request = ranged_request_with_agent(&self.seek_agent, url, start, length).config().max_redirects(0).build();
            let response = crate::transport::preadmitted(||
                crate::metrics::request(request, start, length)).ok()?;
            let status = response.status().as_u16();
            if throttle_status(status, response.headers().contains_key("retry-after")) {
                note_throttle(url, crate::origin::retry_after(response.headers()));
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

    fn lite_sample(&self, lite: &mut Lite, time: f64, cancel: &crate::transport::Cancellation, busy: &mut bool)
        -> Option<(Vec<u8>, &'static str, f64, f64)> {
        let idx = &lite.index;
        let cue = idx.cluster_at(time);
        let from = idx.times[cue];
        let to = idx.times.get(cue + 1).copied().or(idx.duration_s)?;
        if !(from..to).contains(&time) || to - from > 15.0 { return None; }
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
                (stop - have) as u64, cancel, LiteRead::Hover(busy))?;
            if let Some(sample) = read_frame(&mut response, &lite.header, &mut bytes, stop, cancel, |_| false) {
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
                || (interactive && !r.seeking && r.ahead.is_some_and(|s| s >= 4.0))),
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
            && !r.seeking && !r.paused && r.ahead.is_some_and(|s| s >= 0.75)
    }) && contiguous() >= 4.0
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
                || !policy.try_scene_preview(self.scope, &uri, crate::origin::file_identity(&url),
                                             self.req_gen.load(Ordering::Acquire)) { return None; }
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
        let from = index.times[cue];
        let to = index.times.get(cue + 1).copied().or(playback.duration_s).unwrap_or(from);
        let end = index.bytes.get(cue + 1).copied().unwrap_or_else(|| self.real_end());
        let limit = end.min(self.real_end()).saturating_sub(offset).min(SAMPLE_LIMIT as u64) as usize;
        let mut head = Vec::new();
        let mut scratch = [0; 32 * 1024];
        let header = loop {
            let want = scratch.len().min(HEADER_LIMIT - head.len());
            if want == 0 { return None; }
            let count = self.preview_read_resident(head.len() as u64, &mut scratch[..want])?;
            head.extend_from_slice(&scratch[..count]);
            if let Some(header) = index::PreviewHeader::parse(&head) { break header; }
        };
        drop(head);
        let mut cluster = Vec::new();
        while cluster.len() < limit {
            let want = scratch.len().min(limit - cluster.len());
            let Some(count) = self.preview_read_resident(offset + cluster.len() as u64,
                &mut scratch[..want]) else { break };
            cluster.extend_from_slice(&scratch[..count]);
            if let Some(sample) = header.sample(&cluster) { return Some((sample, "cache", from, to)); }
        }
        if network == "cache" || cluster.len() == limit { return None; }
        let epoch = self.epoch.load(Ordering::Acquire);
        let version = self.inner.link.version();
        if interactive { *miss = Miss::Busy; }
        if !self.preview_origin_ready(epoch, version, interactive) || client_gone(client) { return None; }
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
                |cancel, _| self.lite_sample(lite, time, cancel, &mut busy));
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
        let generation = self.req_gen.load(Ordering::Acquire);
        // Keep resident bytes and fetch only the missing continuation, with
        // the same token bucket, leases and preemption as playback.
        let first = sizes.first_read(self.bitrate.load(Ordering::Relaxed) / 8, limit);
        let first = if first <= cluster.len() { limit } else { first };
        let mut deliver = Some(deliver);
        self.preview_transport(epoch, version, interactive, Some(client), DEADLINE, |cancel, draining| {
            let mut target = url;
            let mut replayed = false;
            let mut hops = 0;
            for upper in [first, limit] {
                let stop = if upper > first || !cluster.is_empty() {
                    header.continuation_end(&cluster, limit).unwrap_or(upper)
                } else { upper };
                if stop <= cluster.len() || cancel.cancelled() { break; }
                let start = offset + cluster.len() as u64;
                let length = (stop - cluster.len()) as u64;
                let mut response = loop {
                    if cancel.cancelled() || !self.preview_origin_ready(epoch, version, interactive) { return None; }
                    let uri = target.parse::<ureq::http::Uri>().ok()?;
                    if !crate::transfer_slots::room_for_assist() { return None; }
                    let file = crate::origin::file_identity(&target);
                    let admitted = if interactive && !replayed && hops == 0 {
                        policy.admit_frame(self.scope, &uri, file, generation, || cancel.cancelled())
                    } else {
                        policy.try_scene_preview(self.scope, &uri, file, generation)
                    };
                    if !admitted { return None; }
                    *miss = Miss::Empty;
                    let request = ranged_request_with_agent(&self.seek_agent, &target, start, length).config().max_redirects(0).build();
                    let response = crate::transport::preadmitted(||
                        crate::metrics::request(request, start, length)).ok()?;
                    let status = response.status().as_u16();
                    if throttle_status(status, response.headers().contains_key("retry-after")) {
                        note_throttle(&target, crate::origin::retry_after(response.headers()));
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
                if let Some(sample) = read_frame(&mut response, &header, &mut cluster, stop, cancel, |frame| {
                    if !interactive || cancel.cancelled() { return false; }
                    // The local HTTP client can close immediately on reading
                    // Content-Length. Keep only this origin read alive briefly.
                    let _ = draining.set(Instant::now());
                    deliver.take().is_some_and(|reply| reply(frame, from, to))
                }) {
                    self.scene_preview.lock().ok()?.sizes.record(cluster.len());
                    return Some((sample, "network", from, to));
                }
                if cluster.len() != stop { return None; }
            }
            None
        })
    }

    fn preview_transport<T>(&self, epoch: u64, version: u64, interactive: bool, client: Option<&std::net::TcpStream>,
                            budget: Duration, work: impl FnOnce(&crate::transport::Cancellation, &OnceLock<Instant>) -> Option<T>) -> Option<T> {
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

    fn preview_origin_ready(&self, epoch: u64, version: u64, interactive: bool) -> bool {
        let now = crate::origin::now_ms();
        let policy = crate::origin::policy_for(self.scope);
        let (report, progressing) = {
            let report = self.player_reserve.lock().expect("player reserve");
            (*report, self.preview_progress.load(Ordering::Relaxed))
        };
        let frame_seen = self.startup.frame_seen();
        let sufficient = preview_permitted(report, now, epoch, interactive,
            frame_seen, self.served.load(Ordering::Relaxed))
            || (interactive && frame_seen && progressing && report.is_some_and(|r|
                !r.seeking && !r.paused && r.epoch == epoch && now.saturating_sub(r.observed_ms) <= 3000))
            || assisted_preview(report, now, epoch, interactive, frame_seen, || self.buffered_ahead_secs());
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
