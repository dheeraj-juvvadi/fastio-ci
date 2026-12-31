//! One indexed Matroska or ISO BMFF keyframe, independent of the playhead.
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

// A deliberate dwell is likely to become a click. Let the one GET that the
// thumbnail needs anyway run on over the next seconds of media. The limit
// covers the whole range, including the keyframe itself.
const WARM_SECONDS: f64 = 2.0;
const WARM_LIMIT: u64 = 4 * BLOCK;
const WARM_REMUX_BPS: u64 = 50_000_000;
const WARM_REMUX_START: f64 = 10.0;
const WARM_START: f64 = 8.0;
const WARM_STOP: f64 = 5.0;
// Counted from the reply. The thumbnail never waits for any of it.
const WARM_TIME: Duration = Duration::from_millis(2500);
// A click keeps all but the last unfinished step of a trailing read.
const WARM_STEP: u64 = BLOCK / 4;

// At 80 Mbps the decoder can read about 5 MB before restarting. Keep
// the keyframe and that lead in one range, within the chapter allowance.
fn warm_limit(bps: u64, reserve_s: f64) -> u64 {
    if bps >= WARM_REMUX_BPS && reserve_s >= WARM_REMUX_START { PREHEAT_BYTES } else { WARM_LIMIT }
}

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

// MP4 media remains in its original allocation. A fragment may have a
// prefix before the video sample, which is never sent to the decoder.
struct Frame {
    data: Vec<u8>,
    media: std::ops::Range<usize>,
}

impl Frame {
    fn whole(data: Vec<u8>) -> Self { Self { media: 0..data.len(), data } }
    fn bytes(&self) -> &[u8] { &self.data[self.media.clone()] }
}

struct SamplePlan {
    header: Arc<index::PreviewHeader>,
    // True until we know the exact sample address in a sidx segment.
    fragment: bool,
    offset: u64,
    limit: usize,
    from: f64,
    to: f64,
}

impl SamplePlan {
    fn new(index: &SeekIndex, duration: Option<f64>, time: f64, end: u64, cap: usize,
           header: Arc<index::PreviewHeader>, read: impl FnMut(u64, &mut [u8]) -> Option<usize>) -> Option<Self> {
        let cue = index.cluster_at(time);
        let (from, to) = hover_interval(&index.times, cue, index.duration_s.or(duration), time)?;
        let offset = *index.bytes.get(cue)?;
        let next = index.bytes.get(cue + 1).copied().unwrap_or(index.total);
        let available = next.min(index.total).min(end).checked_sub(offset)?;
        let mut limit = available.min(cap.min(SAMPLE_LIMIT) as u64) as usize;
        if header.is_mp4() && !header.fragmented() {
            let size = header.sync_size(cue, index.len(), read)?;
            // A truncated sync packet cannot be repaired with the next cue.
            if size > limit { return None; }
            limit = size;
        }
        (limit > 0).then_some(Self { fragment: header.fragmented(), header, offset, limit, from, to })
    }

    // A playback grid may retain a different cluster at the same timestamp
    // (e.g. multiple CueTrackPositions). Never substitute an adjacent scene,
    // widen a video's coverage, or consult a different rendition's bytes.
    fn neighbour(&self, playback: &SeekIndex, time: f64, end: u64) -> Option<Self> {
        if self.header.is_mp4() { return None; }
        let other = Self::new(playback, None, time, end, SAMPLE_LIMIT, self.header.clone(), |_, _| None)?;
        (other.offset != self.offset && (other.from, other.to) == (self.from, self.to)).then_some(other)
    }

    // Once moof and the mdat header are present, switch to the exact video
    // range. Do not fetch an intervening audio run or require it in cache.
    // The entire probe is bounded, and only its video suffix can move.
    fn resolve_fragment(&mut self, prefix: &mut Vec<u8>) {
        if !self.fragment { return; }
        let Some(range) = self.header.fragment_sample(prefix, self.offset, self.limit) else { return };
        self.offset += range.start as u64;
        self.limit = range.len();
        self.fragment = false;
        let skip = range.start.min(prefix.len());
        prefix.drain(..skip);
        prefix.truncate(self.limit);
    }

    fn next_end(&self, prefix: &[u8], first: usize) -> Option<usize> {
        if self.fragment {
            if let Some(range) = self.header.fragment_sample(prefix, self.offset, self.limit) {
                return Some(range.end);
            }
            // A sidx entry is only a segment address. Bound the moof probe
            // before requesting the exact first packet from mdat.
            let probe = if prefix.len() < 16 * 1024 { 16 * 1024 } else { HEADER_LIMIT };
            return (prefix.len() < probe).then_some(probe.min(self.limit));
        }
        if self.header.is_mp4() { return Some(self.limit); }
        let upper = if first <= prefix.len() { self.limit } else { first };
        Some(self.header.continuation_end(prefix, self.limit).unwrap_or(upper))
    }

    fn sample(&self, bytes: &mut Vec<u8>) -> Option<Frame> {
        if !self.header.is_mp4() { return self.header.sample(bytes).map(Frame::whole); }
        let media = if self.fragment {
            self.header.fragment_sample(bytes, self.offset, self.limit)?
        } else { 0..self.limit };
        if bytes.len() < media.end { return None; }
        Some(Frame { media, data: std::mem::take(bytes) })
    }
}

// The first complete packet can be delivered before consuming any surplus
// bytes. An early reply allows a bounded drain without blocking the UI.
fn read_frame(response: &mut crate::metrics::Response, plan: &SamplePlan,
              cluster: &mut Vec<u8>, end: usize, cancel: &crate::transport::Cancellation,
              deliver: impl FnOnce(&[u8]) -> bool, original: Option<&mut dyn FnMut(usize, &[u8])>)
    -> Option<Frame> {
    if plan.header.is_mp4() {
        let start = plan.offset.checked_add(cluster.len() as u64)?;
        let stop = plan.offset.checked_add(end as u64)?;
        let range = response.headers().get("content-range")?.to_str().ok()?;
        if !original_representation(response.headers())
            || !exact_assist_range(range, start, stop, range_total(response)?, response.body().content_length()) {
            return None;
        }
        return read_mp4_body(&mut response.reader(), plan, cluster, end, cancel, original);
    }
    let keep_alive = response.headers().get("connection")
        .and_then(|value| value.to_str().ok())
        .is_none_or(|value| !value.split(',').any(|v| v.trim().eq_ignore_ascii_case("close")));
    let exact_length = response.body().content_length() == Some(end.checked_sub(cluster.len())? as u64);
    read_frame_body(&mut response.reader(), &plan.header, cluster, end, cancel, keep_alive,
        exact_length, deliver, original).map(Frame::whole)
}

fn read_mp4_body(body: &mut impl Read, plan: &SamplePlan, cluster: &mut Vec<u8>, end: usize,
    cancel: &crate::transport::Cancellation, original: Option<&mut dyn FnMut(usize, &[u8])>)
    -> Option<Frame> {
    let start = cluster.len();
    if end <= start || end > plan.limit || cancel.cancelled() { return None; }
    cluster.try_reserve_exact(end - start).ok()?;
    cluster.resize(end, 0);
    if body.read_exact(&mut cluster[start..]).is_err() || cancel.cancelled()
        || !matches!(body.read(&mut [0]), Ok(0)) || cancel.cancelled() {
        cluster.truncate(start);
        return None;
    }
    if let Some(save) = original { save(start, &cluster[start..]); }
    plan.sample(cluster)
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
    // The trailing read of one dwelled cue: the cue's offset and its owner.
    warming: Option<(u64, Arc<crate::transport::Cancellation>)>,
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

    /// The two estimates can overlap, so never add them.
    fn reserve(self) -> Option<f64> {
        self.sample.map(|(_, player, helper)| player.max(helper))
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

/// Only an exact `warm=1` is understood. A path with any other query keeps
/// its existing meaning, which is a time that does not parse.
fn split_warm(path: &str) -> (&str, bool) {
    match path.split_once('?') {
        Some((path, query)) if query.split('&').any(|pair| pair == "warm=1") => (path, true),
        _ => (path, false),
    }
}

/// One bounded range of the playing file, from the dwelled keyframe on. It
/// belongs to the source, epoch and playhead generation that asked for it.
struct Warm {
    start: u64,
    end: u64,
    file: FileGeneration,
    uri: ureq::http::Uri,
    epoch: u64,
    generation: u64,
}

/// What may still run on a preview connection once its reply has been sent.
enum Drain {
    Reuse(Instant),
    Warm(Instant, Arc<Warm>),
}

/// Bytes of a warm range as they arrive. Pieces end on the file's block
/// boundaries, so the disk tier receives whole pages, and an interrupted
/// read leaves every finished step behind it playable.
struct WarmRun<'a> {
    shared: &'a Shared,
    warm: Arc<Warm>,
    cancel: Arc<crate::transport::Cancellation>,
    start: u64,
    // Bytes added to the request that the thumbnail needed anyway.
    added: u64,
    span: ResidentSpan,
    pending: Vec<u8>,
    // Finished pieces already offered to the disk tier, and the next offset.
    stored: usize,
    disk_at: u64,
}

impl<'a> WarmRun<'a> {
    /// At most one per cache. reclaim_warm ends it when the pointer moves on.
    fn begin(shared: &'a Shared, warm: Arc<Warm>, cancel: &Arc<crate::transport::Cancellation>,
             start: u64, added: u64) -> Option<Self> {
        let mut state = shared.scene_preview.lock().ok()?;
        if state.warming.is_some() { return None; }
        state.warming = Some((warm.start, cancel.clone()));
        drop(state);
        let span = ResidentSpan { speculative: Some(warm.file.clone()), ..Default::default() };
        Some(Self { shared, warm, cancel: cancel.clone(), start, added, span,
            pending: Vec::new(), stored: 0, disk_at: start })
    }

    fn end(&self) -> u64 { self.start + (self.span.len() + self.pending.len()) as u64 }

    /// Bytes left before the next multiple of `step` or the end of the range.
    fn room(&self, step: u64) -> usize {
        let at = self.end();
        (step - at % step).min(self.warm.end.saturating_sub(at)) as usize
    }

    fn current(&self) -> bool {
        self.shared.speculative_current(&self.warm.file, self.warm.epoch, self.warm.generation, &self.cancel)
    }

    /// Accept at most `room(WARM_STEP)` bytes. False once the range no longer
    /// belongs to this source or playhead.
    fn push(&mut self, bytes: &[u8]) -> bool {
        if self.pending.is_empty() {
            let room = self.room(BLOCK);
            self.pending.reserve_exact(room);
        }
        self.pending.extend_from_slice(bytes);
        let end = self.end();
        if end >= self.warm.end || end.is_multiple_of(BLOCK) {
            self.span.push(Arc::new(std::mem::take(&mut self.pending)));
        } else if !end.is_multiple_of(WARM_STEP) {
            return true;
        }
        self.publish()
    }

    /// Replace the span published so far with a longer one. An unfinished
    /// piece is copied, outside the gate that orders this with a new seek.
    fn publish(&self) -> bool {
        let mut span = self.span.clone();
        if !self.pending.is_empty() { span.push(Arc::new(self.pending.clone())); }
        let _gate = self.shared.request_gate.lock().expect("request gate");
        if !self.current() { return false; }
        self.shared.retain_passive_span(self.start, span);
        self.shared.signal();
        true
    }

    /// Hover bytes in RAM only borrow what playback leaves unused, which is
    /// often nothing. Append finished pieces to the disk tier as well, within
    /// the allowance of a chapter preheat. Never called before the reply.
    fn store(&mut self) {
        let s = self.shared;
        while let Some(piece) = self.span.chunks.get(self.stored).cloned() {
            let at = self.disk_at;
            let end = at + piece.len() as u64;
            self.stored += 1;
            self.disk_at = end;
            if !self.current() { return; }
            let disk = {
                let _writer = s.cold.writer.lock().expect("cold writer");
                let limit = s.preheat_limit(at);
                // Do not nest a range inside one that the index already has.
                let held = s.cold.span_end(at).is_some_and(|to| to >= end)
                    || s.cold.index.lock().expect("cold index").preheated_at(at).is_some_and(|(_, to)| to >= end);
                if held || s.cold.writable_until(limit) < piece.len() as u64 { None }
                else { s.cold.append_locked(&piece, limit) }
            };
            let Some(disk) = disk else { continue; };
            let _gate = s.request_gate.lock().expect("request gate");
            if !self.current() { return; }
            s.cold.publish_preheat(at, end, disk);
        }
    }

    /// The reply is complete. Read until the range ends or the watchdog
    /// cancels, which also interrupts a blocked read.
    fn read_tail(&mut self, body: &mut impl Read) {
        self.store();
        let mut scratch = [0; 32 * 1024];
        while self.end() < self.warm.end {
            if self.cancel.cancelled() { return; }
            let want = scratch.len().min(self.room(WARM_STEP));
            let Ok(n) = body.read(&mut scratch[..want]) else { return; };
            if n == 0 || self.cancel.cancelled() { return; }
            self.shared.fetched.fetch_add(n as u64, Ordering::Relaxed);
            self.shared.spec_hover.fetch_add(n as u64, Ordering::Relaxed);
            if !self.push(&scratch[..n]) { return; }
            self.store();
        }
        // Reading the end of the body returns the connection to the pool.
        let _ = body.read(&mut scratch[..1]);
    }
}

impl Drop for WarmRun<'_> {
    fn drop(&mut self) {
        if let Ok(mut state) = self.shared.scene_preview.lock() {
            state.warming.take_if(|(_, cancel)| Arc::ptr_eq(cancel, &self.cancel));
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
    Hover { interactive: bool, busy: &'a mut Option<Miss> },
}

impl LiteRead<'_> {
    fn defer(&mut self, reason: Miss) {
        // A temporary refusal must not discard the user's small rendition
        // or immediately start a larger fallback transfer.
        if let Self::Hover { busy, .. } = self { **busy = Some(reason); }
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
    Local(Frame),
    Missing(Vec<u8>),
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

fn read_header(total: u64, mut read: impl FnMut(u64, &mut [u8]) -> Option<usize>) -> Option<index::PreviewHeader> {
    let mut head = Vec::new();
    let mut scratch = [0; 32 * 1024];
    loop {
        let want = scratch.len().min(HEADER_LIMIT - head.len());
        if want == 0 { return None; }
        let count = read(head.len() as u64, &mut scratch[..want]).filter(|&n| n > 0 && n <= want)?;
        head.extend_from_slice(&scratch[..count]);
        if index::PreviewHeader::is_mp4_head(&head) {
            return index::PreviewHeader::read_mp4(total, |at, out|
                slice_read(&head, at, out).or_else(|| read(at, out)));
        }
        if let Some(header) = index::PreviewHeader::parse(&head) { return Some(header); }
    }
}

fn slice_read(bytes: &[u8], at: u64, out: &mut [u8]) -> Option<usize> {
    let bytes = bytes.get(usize::try_from(at).ok()?..)?;
    let n = bytes.len().min(out.len());
    out[..n].copy_from_slice(&bytes[..n]);
    (n > 0).then_some(n)
}

fn resident_header(total: u64, read: impl FnMut(u64, &mut [u8]) -> Option<usize>,
                   cached: Option<(&Mutex<HeaderCache>, &FileGeneration)>) -> Option<Arc<index::PreviewHeader>> {
    match cached {
        Some((cache, file)) => cache.lock().ok()?.get(file, || read_header(total, read)),
        None => Some(Arc::new(read_header(total, read)?)),
    }
}

/// A resident keyframe does not need a flight, a socket, a fresh reserve
/// report, or even an available origin. Preserve an incomplete prefix so a
/// permitted network read starts at the first missing byte.
fn preview_input(plan: &mut SamplePlan, neighbour: Option<&mut SamplePlan>,
                 mut read: impl FnMut(u64, &mut [u8]) -> Option<usize>, admit_remote: impl FnOnce() -> bool)
    -> Option<PreviewInput> {
    let mut cluster = Vec::new();
    if let Some(sample) = extend_resident(plan, &mut cluster, &mut read) {
        return Some(PreviewInput::Local(sample));
    }
    if let Some(other) = neighbour {
        if let Some(sample) = extend_resident(other, &mut Vec::new(), read) {
            return Some(PreviewInput::Local(sample));
        }
    }
    if plan.fragment && plan.next_end(&cluster, plan.limit).is_none() { return None; }
    (cluster.len() < plan.limit && admit_remote()).then_some(PreviewInput::Missing(cluster))
}

fn extend_resident(plan: &mut SamplePlan, cluster: &mut Vec<u8>,
                   mut read: impl FnMut(u64, &mut [u8]) -> Option<usize>) -> Option<Frame> {
    let mut scratch = [0; 32 * 1024];
    while cluster.len() < plan.limit {
        plan.resolve_fragment(cluster);
        let stop = if plan.fragment { plan.next_end(cluster, plan.limit)? } else { plan.limit };
        let want = scratch.len().min(stop.checked_sub(cluster.len())?);
        if want == 0 { return None; }
        let count = read(plan.offset.checked_add(cluster.len() as u64)?, &mut scratch[..want])
            .filter(|&n| n > 0 && n <= want)?;
        if plan.header.is_mp4() && cluster.capacity() < stop {
            cluster.try_reserve_exact(stop - cluster.len()).ok()?;
        }
        cluster.extend_from_slice(&scratch[..count]);
        if let Some(sample) = plan.sample(cluster) { return Some(sample); }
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
                let mut head = read(0, HEADER_LIMIT as u64)?;
                let mp4 = index::PreviewHeader::is_mp4_head(&head);
                let head_duration = index::parse_head_duration(&head);
                if head_duration.is_some_and(|value| !same_runtime(value, duration))
                    || (!mp4 && head_duration.is_none()) { return None; }
                let mut header = index::PreviewHeader::parse(&head);
                if !mp4 && header.is_none() { return None; }
                let mut track = header.as_ref().map(|h| h.video).filter(|v| *v != 0);
                let mut plan = index::parse_head_for_track(&head, total, track);
                const LITE_METADATA: u64 = 512 * 1024;
                if mp4 && matches!(plan, HeadPlan::None) && (head.len() as u64) < total {
                    let at = head.len() as u64;
                    head.extend(read(at, LITE_METADATA - at)?);
                    header = index::PreviewHeader::parse(&head);
                    track = header.as_ref().map(|h| h.video).filter(|v| *v != 0);
                    plan = index::parse_head_for_track(&head, total, track);
                }
                let mut movie = None;
                let mut index = match plan {
                    HeadPlan::Index(index) => index,
                    HeadPlan::NeedCues { off, len, scale_ns, seg_start } => {
                        if mp4 && len > LITE_METADATA { return None; }
                        let cues = read(off, len.min(LITE_METADATA))?;
                        let index = index::parse_cues_for_track(&cues, seg_start, scale_ns, total, track);
                        if mp4 && header.is_none() {
                            header = index::PreviewHeader::read_mp4(total, |at, out| {
                                at.checked_sub(off).and_then(|pos| slice_read(&cues, pos, out))
                                    .or_else(|| slice_read(&head, at, out))
                            });
                            movie = Some((off, cues));
                        }
                        index
                    }
                    HeadPlan::None => return None,
                };
                let mut header = header?;
                let measured = index.duration_s.or(head_duration)?;
                if index.is_empty() || !same_runtime(measured, duration) { return None; }
                header.retain_sync_sizes(index.len(), |at, out| match &movie {
                    Some((off, bytes)) => slice_read(bytes, at.checked_sub(*off)?, out),
                    None => slice_read(&head, at, out),
                })?;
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
        // A regular MP4's playback index already selects the first video
        // track. Only a separate sidx or a Matroska cue grid needs another
        // track selection pass. Avoid expanding the MP4 tables twice.
        let wanted = |header: &index::PreviewHeader| {
            (header.video != 0 && (!header.is_mp4() || header.fragmented())).then_some(header.video)
        };
        if let Some(file) = self.validated_file() {
            let prefix = if index::PreviewHeader::is_mp4_head(head) { head }
                else { &head[..head.len().min(HEADER_LIMIT)] };
            if let Some(header) = self.preview_header.lock().ok()?.get(&file,
                || index::PreviewHeader::parse(prefix)) { return wanted(&header); }
            if prefix.len() == head.len() { return None; }
        }
        // A very large Tracks element may still identify the video's Cues.
        // Keep the resident preview header within the normal byte limit.
        index::PreviewHeader::parse(head).as_ref().and_then(wanted)
    }

    fn lite_range(&self, url: &mut String, total: u64, start: u64, length: u64,
                  cancel: &crate::transport::Cancellation, mut mode: LiteRead<'_>) -> Option<crate::metrics::Response> {
        let policy = crate::origin::policy_for(self.scope);
        let epoch = self.epoch.load(Ordering::Acquire);
        let version = self.inner.link.version();
        let interactive = matches!(&mode, LiteRead::Hover { interactive: true, .. });
        for _ in 0..=5 {
            let uri = url.parse::<ureq::http::Uri>().ok()?;
            let file = crate::origin::file_identity(url);
            loop {
                if length == 0 || cancel.cancelled() { return None; }
                if !policy.provider_ready(crate::origin::key(&uri))
                    || crate::transfer_slots::cooling_down(uri.host().unwrap_or("")) {
                    mode.defer(self.preview_cooldown(Some(&uri)));
                    return None;
                }
                if let LiteRead::Setup(generation) = &mode {
                    if *generation != self.lite_generation.load(Ordering::Acquire) { return None; }
                }
                let generation = self.req_gen.load(Ordering::Acquire);
                if match &mode {
                    LiteRead::Hover { interactive: true, .. } =>
                        policy.admit_frame(self.scope, &uri, file, generation, || cancel.cancelled()),
                    _ => policy.try_scene_preview(self.scope, &uri, file, generation),
                } { break; }
                match &mut mode {
                    LiteRead::Setup(_) => std::thread::sleep(Duration::from_millis(120)),
                    LiteRead::Hover { busy, .. } => { **busy = Some(self.admission_miss(&uri)); return None; }
                }
            }
            if let Some(reason) = self.preview_blocked(epoch, version, interactive) {
                mode.defer(reason);
                return None;
            }
            if cancel.cancelled() || !policy.provider_ready(crate::origin::key(&uri)) {
                mode.defer(self.admission_miss(&uri));
                return None;
            }
            let request = ranged_request_with_agent(&self.seek_agent, url, start, length).config().max_redirects(0).build();
            let Ok(response) = crate::transport::preadmitted(||
                crate::metrics::request(request, start, length)) else {
                // A concurrent seek may have checked out the pooled socket.
                // Do not discard the lite source and start a larger download.
                mode.defer(self.admission_miss(&uri));
                return None;
            };
            let status = response.status().as_u16();
            if throttle_status(status, response.headers().contains_key("retry-after")) {
                mode.defer(self.preview_cooldown(Some(&uri)));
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
                   interactive: bool, busy: &mut Option<Miss>)
        -> Option<(Frame, &'static str, SamplePlan)> {
        let idx = &lite.index;
        let mut plan = SamplePlan::new(idx, None, time, idx.total, 1024 * 1024, lite.header.clone(), |_, _| None)?;
        if plan.to - plan.from > 15.0 { return None; }
        let bps = idx.implied_bps() / 8;
        let first = lite.sizes.first_read(bps, plan.limit);
        let mut bytes = Vec::new();
        for _ in 0..if plan.fragment { 3 } else { 2 } {
            plan.resolve_fragment(&mut bytes);
            let stop = plan.next_end(&bytes, first)?;
            let have = bytes.len();
            if stop <= have || cancel.cancelled() { break; }
            let mut response = self.lite_range(&mut lite.url, idx.total, plan.offset + have as u64,
                (stop - have) as u64, cancel, LiteRead::Hover { interactive, busy })?;
            if let Some(sample) = read_frame(&mut response, &plan, &mut bytes, stop, cancel, |_| false, None) {
                if !plan.header.is_mp4() { lite.sizes.record(bytes.len()); }
                return Some((sample, "lite", plan));
            }
            if bytes.len() != stop { return None; }
        }
        None
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Miss { Empty, Busy, Expired, IndexPending, ReserveLow, SeekActive, Filling, Cooldown(u64) }

impl Miss {
    fn reply(self, writer: &mut impl Write) -> Result<()> {
        let retry = match self {
            Self::Empty | Self::Expired => None,
            Self::Busy => Some(("slot-busy", 100)),
            Self::Filling => Some(("filling", 80)),
            Self::IndexPending => Some(("index-pending", 350)),
            Self::ReserveLow => Some(("reserve-low", 500)),
            Self::SeekActive => Some(("seek-active", 200)),
            Self::Cooldown(seconds) => Some(("cooldown", seconds.max(1).saturating_mul(1000))),
        };
        if let Some((reason, ms)) = retry {
            write!(writer, "HTTP/1.1 202 Accepted\r\nX-Fastio-Preview-Reason: {reason}\r\n\
                X-Fastio-Retry-Ms: {ms}\r\nRetry-After: {}\r\n", ms.div_ceil(1000))?;
        } else {
            let status = if self == Self::Expired { "410 Gone" } else { "204 No Content" };
            write!(writer, "HTTP/1.1 {status}\r\n")?;
        }
        write!(writer, "Content-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n")?;
        Ok(())
    }
}

fn send_frame(writer: &mut impl Write, bytes: &[u8], source: &str, plan: &SamplePlan) -> Result<()> {
    send_warm_frame(writer, bytes, source, plan, 0)
}

/// `warming` counts the media bytes after the keyframe that are still on
/// their way when this reply leaves. Zero covers every reason not to fetch.
fn send_warm_frame(writer: &mut impl Write, bytes: &[u8], source: &str, plan: &SamplePlan,
                   warming: u64) -> Result<()> {
    let header = &plan.header;
    let (container, content_type, init) = if header.is_mp4() {
        let init = header.mp4_init(bytes.len()).ok_or_else(|| anyhow::anyhow!("invalid MP4 packet"))?;
        ("mp4", "video/mp4", Some(init))
    } else { ("mkv", "video/x-matroska", None) };
    let length = bytes.len() + init.as_ref().map_or(0, |(prefix, tail)| prefix.len() + tail.len());
    if bytes.is_empty() || length > SAMPLE_LIMIT + HEADER_LIMIT + 64 { bail!("invalid preview length"); }
    write!(writer, "HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nX-Fastio-Preview: {source}\r\n\
        X-Fastio-Container: {container}\r\nX-Fastio-Codec: {}\r\nX-Fastio-Cue-Start: {}\r\n\
        X-Fastio-Cue-End: {}\r\nX-Fastio-Warm-Bytes: {warming}\r\nContent-Length: {length}\r\n\
        Cache-Control: no-store\r\nConnection: close\r\n\r\n",
        header.codec, plan.from, plan.to)?;
    if let Some((prefix, tail)) = init {
        writer.write_all(prefix)?;
        writer.write_all(&tail)?;
    }
    writer.write_all(bytes)?;
    writer.flush()?;
    Ok(())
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
    fn preview_cooldown(&self, uri: Option<&ureq::http::Uri>) -> Miss {
        // metrics::request_since already observed the provider response.
        // Reading its deadline must not advance the backoff ladder again.
        let policy = crate::origin::policy_for(self.scope);
        let (_, remaining) = policy.wait_remaining(self.scope, uri.map(crate::origin::key));
        let local = self.throttle_until.load(Ordering::Relaxed).saturating_sub(now_secs());
        Miss::Cooldown(remaining.unwrap_or(1).max(local))
    }

    fn admission_miss(&self, uri: &ureq::http::Uri) -> Miss {
        let policy = crate::origin::policy_for(self.scope);
        if !policy.provider_ready(crate::origin::key(uri))
            || crate::transfer_slots::cooling_down(uri.host().unwrap_or("")) {
            self.preview_cooldown(Some(uri))
        } else if policy.foreground_waiting(self.scope, 0) { Miss::SeekActive }
        else { Miss::Busy }
    }

    // Establish one reusable media connection while playback is healthy.
    // Only the already resolved media host may receive this probe. Do not
    // hit addon endpoints, follow redirects or weaken foreground admission.
    fn prime_preview(&self, client: &std::net::TcpStream) -> Option<()> {
        let epoch = self.epoch.load(Ordering::Acquire);
        let version = self.inner.link.version();
        if self.real_end() < 4096 || (self.preview_index.get().is_none() && self.index.lock().ok()?.is_none())
            || !self.preview_origin_ready(epoch, version, false) { return None; }
        let url = self.inner.url_now();
        let uri = url.parse::<ureq::http::Uri>().ok()?;
        let host = uri.host()?;
        if !(crate::origin::policy_for(self.scope).is_media_host(&uri)
            || host.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback())) { return None; }
        {
            let mut state = self.scene_preview.lock().ok()?;
            if state.primed == Some(version) || !state.active.is_empty()
                || state.lite.is_some() || state.expired_at.is_some() { return None; }
            state.primed = Some(version);
        }
        self.preview_transport(epoch, version, false, Some(client), Duration::from_millis(1800), |cancel, _| {
            let policy = crate::origin::policy_for(self.scope);
            if cancel.cancelled() || !policy.try_prime_preview(self.scope, &uri, crate::origin::file_identity(&url),
                                             self.req_gen.load(Ordering::Acquire)) { return None; }
            if cancel.cancelled() || !policy.provider_ready(crate::origin::key(&uri))
                || !self.preview_origin_ready(epoch, version, false) { return None; }
            let request = ranged_request_with_agent(&self.seek_agent, &url, 0, 4096)
                .config().max_redirects(0).build();
            let mut response = crate::transport::preadmitted(|| crate::metrics::request(request, 0, 4096)).ok()?;
            let status = response.status().as_u16();
            if throttle_status(status, response.headers().contains_key("retry-after")) {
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

    fn preview_duration(&self, playback: Option<&SeekIndex>) -> Option<f64> {
        playback.and_then(|grid| grid.duration_s).or_else(|| {
            let us = self.duration_us.load(Ordering::Acquire);
            (us > 0).then_some(us as f64 / 1e6)
        })
    }

    // An index is small enough to plan work without reading the video.
    // Only expose cue times. No provider URL, token or file path is returned.
    fn timeline_plan(&self, request: &str) -> Option<Vec<u8>> {
        let playback = self.index.lock().ok()?.clone();
        let alternate = if request == "main" {
            None
        } else {
            if !valid_token(request) { return None; }
            let state = self.scene_preview.lock().ok()?;
            let lite = state.lite.as_ref()?;
            if lite.version != self.inner.link.version() || lite.token != request { return None; }
            Some(lite.index.clone())
        };
        let index = alternate.as_deref().or_else(|| self.preview_index.get()).or(playback.as_deref())?;
        let duration = index.duration_s.or_else(|| self.preview_duration(playback.as_deref()))?;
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
        let (path, dwell) = split_warm(path);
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
            let result = self.scene_sample(time, network, dwell, client, &mut miss, |frame, source, plan, warming| {
                let reply = send_warm_frame(writer, frame, source, plan, warming);
                let delivered = reply.is_ok();
                // The origin read outlives this reply. End the response now
                // for a client that reads until the connection closes.
                if warming > 0 && delivered { let _ = client.shutdown(std::net::Shutdown::Write); }
                sent = Some(reply);
                delivered
            });
            // A drained response can be cancelled after delivery. Never
            // append a second response or turn a delivered frame into a miss.
            if let Some(reply) = sent { return reply; }
            if let Some((frame, source, plan)) = result {
                return send_frame(writer, frame.bytes(), source, &plan);
            }
        }
        miss.reply(writer)
    }

    fn scene_sample(&self, time: f64, network: &str, dwell: bool, client: &std::net::TcpStream,
                    miss: &mut Miss, deliver: impl FnOnce(&[u8], &'static str, &SamplePlan, u64) -> bool)
        -> Option<(Frame, &'static str, SamplePlan)> {
        let preparation = network.strip_prefix("prepare-");
        let token = network.strip_prefix("lite-").or(preparation);
        let interactive = network == "interactive" || (token.is_some() && preparation.is_none());
        if interactive { *miss = Miss::IndexPending; }
        // A short movie can have an exact video grid even when there are
        // too few entries to use it for playback bandwidth estimation.
        let playback = self.index.lock().ok()?.clone();
        let index = self.preview_index.get().or(playback.as_deref())?;
        if index.is_empty() { return None; }
        let duration = self.preview_duration(playback.as_deref());
        if index.cluster_at(time) + 1 == index.len() && index.duration_s.or(duration).is_none() {
            return None;
        }
        *miss = Miss::Empty;
        let epoch = self.epoch.load(Ordering::Acquire);
        let version = self.inner.link.version();
        let generation = self.req_gen.load(Ordering::Acquire);
        let original = self.validated_file().filter(|file|
            file.version == version && file.file.total == index.total);
        let mut metadata = |off, out: &mut [u8]| {
            let n = self.preview_read_resident(off, out);
            if n.is_none() && interactive { *miss = Miss::IndexPending; }
            n
        };
        let header = resident_header(index.total, &mut metadata,
            original.as_ref().map(|file| (&self.preview_header, file)))?;
        let mut plan = SamplePlan::new(index, duration, time, self.real_end(), SAMPLE_LIMIT, header, metadata)?;
        let mut neighbour = playback.as_deref().filter(|_| self.preview_index.get().is_some())
            .and_then(|grid| plan.neighbour(grid, time, self.real_end()));
        // Coalesce by the original cue even if a resident moof later
        // narrows the packet to a different absolute offset.
        let cue_offset = plan.offset;
        if interactive { self.reclaim_warm(cue_offset); }
        // Only the playing file can warm its own cache. A small rendition has
        // different bytes, and a background request is not a dwell.
        let mut warm = original.as_ref().filter(|_| dwell && network == "interactive").and_then(|file| {
            let bps = self.bitrate.load(Ordering::Relaxed);
            let player = (*self.player_reserve.lock().ok()?)?.ahead?;
            // The demuxer's byte cap can keep its own reserve below ten
            // seconds. Contiguous cache lead also counts, never their sum.
            let reserve = if bps >= WARM_REMUX_BPS && player < WARM_REMUX_START {
                player.max(self.buffered_ahead_secs())
            } else { player };
            let (start, end) = index.keyframe_span_bytes(plan.from, WARM_SECONDS, warm_limit(bps, reserve))?;
            let uri = file.url.parse().ok()?;
            Some(Arc::new(Warm { start, end, file: file.clone(), uri, epoch, generation }))
        });
        let mut cluster = match preview_input(&mut plan, neighbour.as_mut(),
            |off, out| self.preview_read_resident(off, out), || {
                if network == "cache" { return false; }
                let blocked = self.preview_blocked(epoch, version, interactive);
                if interactive { *miss = blocked.unwrap_or(Miss::Busy); }
                blocked.is_none() && !client_gone(client)
            })? {
            PreviewInput::Local(frame) => {
                if let Some(warm) = warm.take() {
                    self.warm_resident(warm, client, |added| deliver(frame.bytes(), "cache", &plan, added));
                }
                return Some((frame, "cache", plan));
            }
            PreviewInput::Missing(cluster) => cluster,
        };
        let (_flight, mut alternate, sizes) = {
            let mut state = self.scene_preview.lock().ok()?;
            let lite = state.lite.as_ref().filter(|l|
                Some(l.token.as_str()) == token && l.version == version).cloned();
            if preparation.is_some() && (lite.is_none() || !state.active.is_empty()) { return None; }
            let key = FrameKey {
                epoch, version, original: cue_offset,
                alternate: lite.as_ref().map(|l| (l.generation, l.index.byte_at(time))),
            };
            let flight = Flight::enter(&self.scene_preview, &mut state, key)?;
            (flight, lite, state.sizes.clone())
        };
        if let Some(lite) = alternate.as_mut() {
            let budget = if interactive { Duration::from_millis(550) } else { DEADLINE };
            let mut busy = None;
            let result = self.preview_transport(epoch, version, interactive, Some(client), budget,
                |cancel, _| self.lite_sample(lite, time, cancel, interactive, &mut busy));
            if let Some(reason) = busy.or_else(|| self.preview_blocked(epoch, version, interactive)) {
                if interactive { *miss = reason; }
                return None;
            }
            if client_gone(client) { return None; }
            let mut state = self.scene_preview.lock().ok()?;
            if let Some(current) = state.lite.as_mut().filter(|c| c.generation == lite.generation) {
                if let Some((ref frame, ..)) = result {
                    current.url.clone_from(&lite.url);
                    if !lite.header.is_mp4() { current.sizes.record(frame.bytes().len()); }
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
        let first = sizes.first_read(self.bitrate.load(Ordering::Relaxed) / 8, plan.limit);
        let mut deliver = Some(deliver);
        let result = self.preview_transport(epoch, version, interactive, Some(client), DEADLINE, |cancel, draining| {
            let mut target = url;
            let mut replayed = false;
            let mut hops = 0;
            let mut source = "cache";
            // Only compare ranges within this file. The lite rendition has
            // its own index and cannot be compared by playback byte offset.
            let filling = |offset: u64, have: usize, stop: usize| self.streams.regions.lock()
                .map_or(true, |lanes| lanes.iter().any(|lane|
                    lane.filling(offset + have as u64, offset + stop as u64)));
            for _ in 0..if plan.fragment { 3 } else { 2 } {
                if plan.limit <= cluster.len() || cancel.cancelled() { break; }
                let mut stop;
                // Only the first GET of a request can carry the warm range.
                let mut extended;
                let mut response = loop {
                    if interactive { *miss = Miss::Busy; }
                    // A concurrent fill can complete between the initial
                    // resident read and this worker, even with no spare slot.
                    if let Some(frame) = extend_resident(&mut plan, &mut cluster,
                        |off, out| self.preview_read_resident(off, out)) {
                        return Some((frame, source));
                    }
                    let Some(next) = plan.next_end(&cluster, first) else { *miss = Miss::Empty; return None };
                    stop = next;
                    if stop <= cluster.len() { return None; }
                    if cancel.cancelled() || !self.preview_origin_ready(epoch, version, interactive) { return None; }
                    if filling(plan.offset, cluster.len(), stop) {
                        if interactive { *miss = Miss::Filling; }
                        return None;
                    }
                    let uri = target.parse::<ureq::http::Uri>().ok()?;
                    let file = crate::origin::file_identity(&target);
                    // admit_frame checks pooled reuse before spare dial
                    // capacity. A second, unconditional slot check here
                    // would reject a GET on an already leased idle socket.
                    let admitted = if interactive && !replayed && hops == 0 {
                        policy.admit_frame(self.scope, &uri, file, generation, || cancel.cancelled())
                    } else {
                        policy.try_scene_preview(self.scope, &uri, file, generation)
                    };
                    // Frame pacing can take 250 ms. Playback may have filled
                    // a prefix or the entire keyframe even if admission failed.
                    if let Some(frame) = extend_resident(&mut plan, &mut cluster,
                        |off, out| self.preview_read_resident(off, out)) {
                        return Some((frame, source));
                    }
                    if !admitted || cancel.cancelled() || !policy.provider_ready(crate::origin::key(&uri))
                        || !self.preview_origin_ready(epoch, version, interactive) {
                        if interactive { *miss = self.admission_miss(&uri); }
                        return None;
                    }
                    let Some(next) = plan.next_end(&cluster, first) else { *miss = Miss::Empty; return None };
                    stop = next;
                    if stop <= cluster.len() { return None; }
                    if filling(plan.offset, cluster.len(), stop) {
                        if interactive { *miss = Miss::Filling; }
                        return None;
                    }
                    let start = plan.offset + cluster.len() as u64;
                    let mut length = (stop - cluster.len()) as u64;
                    extended = warm.take().filter(|warm| target == warm.file.url.as_ref()
                        && self.warm_extends(warm, start, start + length)).and_then(|warm| {
                            let added = warm.end - (start + length);
                            WarmRun::begin(self, warm, cancel, start, added)
                        });
                    if let Some(run) = &extended { length = run.warm.end - start; }
                    let request = ranged_request_with_agent(&self.seek_agent, &target, start, length).config().max_redirects(0).build();
                    let Ok(response) = crate::transport::preadmitted(||
                        crate::metrics::request(request, start, length)) else {
                        if interactive { *miss = self.admission_miss(&uri); }
                        return None;
                    };
                    *miss = Miss::Empty;
                    let status = response.status().as_u16();
                    if throttle_status(status, response.headers().contains_key("retry-after")) {
                        if interactive { *miss = self.preview_cooldown(Some(&uri)); }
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
                    if plan.header.is_mp4() && range_total(&response) != Some(self.real_end()) { return None; }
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
                if let Some(run) = extended {
                    let warm = run.warm.clone();
                    stop = plan.limit.min((warm.end - plan.offset) as usize);
                    let sample = self.warm_frame(&mut response, &plan, &mut cluster, stop, run, |frame, added| {
                        if cancel.cancelled() { return false; }
                        let now = Instant::now();
                        let _ = draining.set(if added > 0 { Drain::Warm(now, warm) } else { Drain::Reuse(now) });
                        deliver.take().is_some_and(|reply| reply(frame, "network", &plan, added))
                    });
                    if let Some(sample) = sample { return Some((sample, "network")); }
                    if cluster.len() != stop { return None; }
                    source = "network";
                    continue;
                }
                let offset = plan.offset;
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
                if let Some(sample) = read_frame(&mut response, &plan, &mut cluster, stop, cancel, |frame| {
                    if !interactive || cancel.cancelled() { return false; }
                    // The local HTTP client can close immediately on reading
                    // Content-Length. Keep only this origin read alive briefly.
                    let _ = draining.set(Drain::Reuse(Instant::now()));
                    deliver.take().is_some_and(|reply| reply(frame, "network", &plan, 0))
                }, raw) {
                    if !plan.header.is_mp4() { self.scene_preview.lock().ok()?.sizes.record(cluster.len()); }
                    return Some((sample, "network"));
                }
                if cluster.len() != stop { return None; }
                source = "network";
            }
            None
        });
        if result.is_none() && interactive && matches!(*miss, Miss::Empty | Miss::Busy | Miss::Filling) {
            // The watchdog cancelled an in-flight read for playback. It is
            // still an exact-scene candidate when the reserve recovers.
            if let Some(reason) = self.preview_blocked(epoch, version, interactive) { *miss = reason; }
        }
        result.map(|(frame, source)| (frame, source, plan))
    }

    fn preview_transport<T>(&self, epoch: u64, version: u64, interactive: bool, client: Option<&std::net::TcpStream>,
                            budget: Duration, work: impl FnOnce(&Arc<crate::transport::Cancellation>, &OnceLock<Drain>) -> Option<T>) -> Option<T> {
        if !self.preview_origin_ready(epoch, version, interactive) { return None; }
        let cancel = Arc::new(crate::transport::Cancellation::default());
        let shared = self.self_weak.get()?.clone();
        let peer = client.map(std::net::TcpStream::try_clone).transpose().ok()?;
        let draining = Arc::new(OnceLock::<Drain>::new());
        let watch = ClientWatch {
            cancel: cancel.clone(),
            handle: Some(std::thread::spawn({
                let cancel = cancel.clone();
                let draining = draining.clone();
                move || {
                    let deadline = Instant::now() + budget;
                    while !cancel.cancelled() {
                        let expired = match draining.get() {
                            // The reply is complete and no longer at stake.
                            Some(Drain::Warm(start, warm)) => start.elapsed() >= WARM_TIME
                                || shared.upgrade().is_none_or(|s| !s.warm_ready(warm, WARM_STOP)),
                            Some(Drain::Reuse(start)) => Instant::now() >= deadline || start.elapsed() >= REUSE_TIME,
                            None => Instant::now() >= deadline || peer.as_ref().is_some_and(client_gone),
                        };
                        if expired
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

    /// Stricter than an ordinary hover, since nobody has asked for these
    /// bytes yet. Checked before a range is extended, once more at the reply,
    /// and by every watchdog poll until the read ends.
    fn warm_ready(&self, warm: &Warm, minimum: f64) -> bool {
        let source = (warm.epoch, warm.file.version);
        if !self.preview_origin_ready(source.0, source.1, true) { return false; }
        let now = crate::origin::now_ms();
        let committed = self.committed_seek.lock().expect("committed seek").as_ref()
            .is_some_and(|seek| now.saturating_sub(seek.at_ms) < SEEK_SETTLE_MS);
        if committed || now_secs() < self.cool_until.load(Ordering::Acquire)
            || self.fail_run.load(Ordering::Acquire) > 0
            || crate::transfer_slots::cooling_down(warm.uri.host().unwrap_or(""))
            || !crate::origin::policy_for(self.scope).media_lane_ready(self.scope, crate::origin::key(&warm.uri)) {
            return false;
        }
        let report = *self.player_reserve.lock().expect("player reserve");
        let Some(report) = report else { return false; };
        if report.epoch != warm.epoch || report.seeking || report.ahead.is_none()
            || now.saturating_sub(report.observed_ms) > 5_000
            || self.decoder_starved(report, now, warm.epoch) { return false; }
        // A paused player spends nothing. warm_admits measured its reserve.
        if report.paused { return true; }
        let pressure = self.scene_preview.lock().expect("preview state").pressure;
        pressure.source == source && pressure.reserve().is_some_and(|seconds| seconds >= minimum)
    }

    /// Leave one of the three sockets free for the click itself. Recheck
    /// the selected tier after any wait for preview admission.
    fn warm_admits(&self, warm: &Warm) -> bool {
        let minimum = if warm.end - warm.start > WARM_LIMIT { WARM_REMUX_START } else { WARM_START };
        if crate::origin::policy_for(self.scope).busy_connections() + 1 >= crate::transport::SOCKET_CAP
            || !self.warm_ready(warm, minimum) { return false; }
        let report = *self.player_reserve.lock().expect("player reserve");
        report.is_some_and(|report| !report.paused
            || report.ahead.is_some_and(|ahead| ahead.max(self.buffered_ahead_secs()) >= minimum))
    }

    /// The longer range must join what is already local, and must bring in
    /// something that neither the cache nor a playback read has.
    fn warm_extends(&self, warm: &Warm, start: u64, end: u64) -> bool {
        end < warm.end && self.warm_admits(warm)
            && self.resident_end(warm.start, start) >= start
            && self.preheat_missing(end, warm.end).is_ok()
    }

    /// A pointer on another keyframe takes the spare connection back.
    fn reclaim_warm(&self, cue: u64) {
        let Ok(mut state) = self.scene_preview.lock() else { return; };
        let passed = state.warming.take_if(|(at, _)| *at != cue);
        drop(state);
        // Cancellation closes a socket. Never do that while holding the gate.
        if let Some((_, cancel)) = passed { cancel.cancel(); }
    }

    /// The thumbnail's own request, extended over the warm range. Reply on the
    /// first complete packet, as an ordinary read does, and only then read the
    /// rest. A response that cannot be verified still yields its picture, but
    /// adds nothing to the cache.
    fn warm_frame(&self, response: &mut crate::metrics::Response, plan: &SamplePlan, cluster: &mut Vec<u8>,
                  stop: usize, mut run: WarmRun<'_>, reply: impl FnOnce(&[u8], u64) -> bool) -> Option<Frame> {
        if plan.header.is_mp4() && !original_representation(response.headers()) { return None; }
        let mut live = run.warm.file.accepts(response, run.start, run.warm.end)
            && response.body().content_length() == Some(run.warm.end - run.start);
        let mut body = response.reader();
        let mut scratch = [0; 32 * 1024];
        while cluster.len() < stop {
            if run.cancel.cancelled() { return None; }
            let mut want = scratch.len().min(stop - cluster.len());
            if live { want = want.min(run.room(WARM_STEP)); }
            let n = body.read(&mut scratch[..want]).ok()?;
            if n == 0 || run.cancel.cancelled() { return None; }
            cluster.extend_from_slice(&scratch[..n]);
            live = live && run.push(&scratch[..n]);
            let sampled = cluster.len();
            let Some(frame) = plan.sample(cluster) else { continue; };
            // The keyframe is playable before the client hears about it.
            live = live && run.publish() && self.warm_ready(&run.warm, WARM_STOP);
            let delivered = reply(frame.bytes(), if live { run.added } else { 0 });
            if !plan.header.is_mp4() {
                if let Ok(mut state) = self.scene_preview.lock() { state.sizes.record(sampled); }
            }
            if delivered && live { run.read_tail(&mut body); }
            return Some(frame);
        }
        if live {
            run.publish();
            // A keyframe longer than the range continues with another GET.
            // Reading the end of this body lets it use the same connection.
            if run.end() == run.warm.end { let _ = body.read(&mut scratch[..1]); }
        }
        None
    }

    /// The picture is already local. Reply first, then fetch what the cache
    /// lacks with at most one admitted GET. A refusal leaves the reply to the
    /// caller, so the picture never waits for an origin.
    fn warm_resident(&self, warm: Arc<Warm>, client: &std::net::TcpStream, reply: impl FnOnce(u64) -> bool) {
        if !self.warm_admits(&warm) { return; }
        let Ok(start) = self.preheat_missing(warm.start, warm.end) else { return; };
        let length = warm.end - start;
        self.preview_transport(warm.epoch, warm.file.version, true, Some(client), DEADLINE, |cancel, draining| {
            let mut run = WarmRun::begin(self, warm.clone(), cancel, start, length)?;
            let file = crate::origin::file_identity(&warm.file.url);
            if !crate::origin::policy_for(self.scope).try_frame(self.scope, &warm.uri, file, warm.generation) {
                return None;
            }
            let _ = draining.set(Drain::Warm(Instant::now(), warm.clone()));
            if !reply(length) || cancel.cancelled() { return None; }
            let request = ranged_request_with_agent(&self.seek_agent, &warm.file.url, start, length)
                .config().max_redirects(0).build();
            let mut response = crate::transport::preadmitted(||
                crate::metrics::request(request, start, length)).ok()?;
            if self.provider_pressure(&response) || !warm.file.accepts(&response, start, warm.end)
                || response.body().content_length() != Some(length) { return None; }
            run.read_tail(&mut response.reader());
            Some(())
        });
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
        self.preview_blocked(epoch, version, interactive).is_none()
    }

    fn preview_blocked(&self, epoch: u64, version: u64, interactive: bool) -> Option<Miss> {
        let now = crate::origin::now_ms();
        let policy = crate::origin::policy_for(self.scope);
        let report = *self.player_reserve.lock().expect("player reserve");
        let urgent = self.urgent.lock().expect("urgent").off;
        // The urgent marker may outlive a seek for the whole GET. Require
        // progress on that GET, not its eventual closure.
        if self.epoch.load(Ordering::Acquire) != epoch || self.inner.link.version() != version
            || report.is_some_and(|r| r.epoch == epoch && r.seeking && now.saturating_sub(r.observed_ms) <= 5_000)
            || (urgent != NO_URGENT && self.cursor.load(Ordering::Acquire) <= urgent)
            || now < self.settle_until.load(Ordering::Relaxed)
            || policy.foreground_waiting(self.scope, 0) {
            return Some(Miss::SeekActive);
        }
        if self.throttled() { return Some(self.preview_cooldown(None)); }
        if self.inner.stop.load(Ordering::Acquire) || self.inner.routes.discovering()
            || self.origin_reason.lock().expect("origin reason").is_some() {
            return Some(Miss::Busy);
        }
        if self.ahead_hold.load(Ordering::Acquire) { return Some(Miss::ReserveLow); }
        let frame_seen = self.startup.frame_seen();
        let mut pressure = self.scene_preview.lock().expect("preview state").pressure;
        if pressure.source != (epoch, version) { pressure = PreviewPressure::default(); }
        // The watchdog polls every 15 ms. Only scan cache coverage when a
        // new player reading raced ahead of decoder_wait, never per poll.
        if let Some(r) = report.filter(|r| frame_seen && r.epoch == epoch
            && now.saturating_sub(r.observed_ms) <= 5_000 && !r.paused && !r.seeking) {
            if r.ahead.is_none() { return Some(Miss::ReserveLow); }
            if pressure.sample.is_none_or(|(at, player, _)| at != r.observed_ms || Some(player) != r.ahead) {
                self.note_preview_reserve(r, version, self.buffered_ahead_secs());
                pressure = self.scene_preview.lock().expect("preview state").pressure;
            }
        }
        // A brief preview_progress hint must never override a falling reserve.
        let sufficient = pressure.for_remote(interactive).permits(report, now, epoch, interactive, frame_seen,
            self.served.load(Ordering::Relaxed));
        (!sufficient).then_some(Miss::ReserveLow)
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
            let mut read = |at, out: &mut [u8]| {
                let source = if at == 0 { heads += 1; MKV_HEAD } else {
                    assert_eq!(at, 100);
                    ORIGINAL
                };
                out[..source.len()].copy_from_slice(source);
                Some(source.len())
            };
            let header = resident_header(file.file.total, &mut read, Some((&cache, &file))).unwrap();
            let mut plan = SamplePlan { header, fragment: false, offset: 100, limit: ORIGINAL.len(), from: 0., to: 2. };
            let result = preview_input(&mut plan, None, read, || panic!("local sample charged remote admission"));
            assert!(matches!(result, Some(PreviewInput::Local(_))));
        }
        assert_eq!(heads, 1);
    }

    #[test]
    fn deferred_replies_are_private_bounded_and_distinguish_recovery_conditions() {
        for (miss, reason, ms, seconds) in [
            (Miss::Busy, "slot-busy", 100, 1),
            (Miss::IndexPending, "index-pending", 350, 1),
            (Miss::Filling, "filling", 80, 1),
            (Miss::ReserveLow, "reserve-low", 500, 1),
            (Miss::SeekActive, "seek-active", 200, 1),
            (Miss::Cooldown(17), "cooldown", 17000, 17),
            (Miss::Cooldown(0), "cooldown", 1000, 1),
        ] {
            let mut wire = Vec::new();
            miss.reply(&mut wire).unwrap();
            assert_eq!(String::from_utf8(wire).unwrap(), format!("HTTP/1.1 202 Accepted\r\n\
                X-Fastio-Preview-Reason: {reason}\r\nX-Fastio-Retry-Ms: {ms}\r\nRetry-After: {seconds}\r\n\
                Content-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"));
        }
        for (miss, status) in [(Miss::Empty, "204 No Content"), (Miss::Expired, "410 Gone")] {
            let mut wire = Vec::new();
            miss.reply(&mut wire).unwrap();
            let text = String::from_utf8(wire).unwrap();
            assert!(text.starts_with(&format!("HTTP/1.1 {status}\r\n")));
            assert!(!text.contains("Retry") && !text.contains("Preview-Reason"));
        }
    }

    fn split_reply(wire: &[u8]) -> (&str, &[u8]) {
        let body = wire.windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4;
        let headers = std::str::from_utf8(&wire[..body]).unwrap();
        assert!(headers.contains(&format!("Content-Length: {}\r\n", wire.len() - body)));
        (headers, &wire[body..])
    }

    #[test]
    fn interactive_http_reuses_published_bytes_during_seek_and_full_flights() {
        // The socket only supplies the HTTP peer to the handler. All movie
        // bytes are offline and the fixture asserts no origin pump starts.
        use std::net::{Ipv4Addr, TcpListener, TcpStream};
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let _peer = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let (client, _) = listener.accept().unwrap();
        let total = 128 * BLOCK;
        super::super::playback_regressions::offline_sized("offline://media/title.mov", total, 32, |cache| {
            let s = &cache.shared;
            let ask = |path| {
                let mut wire = Vec::new();
                s.serve_scene_preview(path, &client, &mut wire).unwrap();
                wire
            };
            let waiting = ask("/scene-preview/interactive/2");
            let (headers, _) = split_reply(&waiting);
            assert!(headers.starts_with("HTTP/1.1 202 Accepted\r\n"));
            assert!(headers.contains("X-Fastio-Preview-Reason: index-pending\r\n"));
            let movie = index::preview_movie_fixture(0, false);
            let head_len = movie.len() as u64;
            s.duration_us.store(0, Ordering::Release);
            s.retain_metadata_span(0, movie);
            super::super::load_index(s, None, head_len);
            assert!(s.preview_index.get().is_some(), "a five-point index still identifies exact packets");
            assert!(s.index.lock().unwrap().is_none(), "short clip does not need a playback grid");
            let timeline: serde_json::Value = serde_json::from_slice(&s.timeline_plan("main").unwrap()).unwrap();
            assert_eq!(timeline["times"], serde_json::json!([0., 2., 3.5, 4., 5.]));
            assert_eq!(timeline["duration"], 6.0);
            let epoch = s.epoch.load(Ordering::Acquire);
            let generation = s.req_gen.load(Ordering::Acquire);
            let file = s.validated_file().unwrap();
            let cancel = crate::transport::Cancellation::default();
            s.retain_original(&file, epoch, generation, &cancel, 1021, b"keyframe1234");
            let key = FrameKey { epoch, version: file.version, original: 1021, alternate: None };
            s.scene_preview.lock().unwrap().active = vec![key; MAX_PREVIEWS];
            s.ahead_hold.store(true, Ordering::Release);
            let cursor = s.cursor.load(Ordering::Acquire);
            s.urgent.lock().unwrap().off = cursor;
            for path in ["/scene-preview/interactive/2", "/scene-preview/cache/3.499"] {
                let wire = ask(path);
                let (headers, body) = split_reply(&wire);
                assert!(headers.starts_with("HTTP/1.1 200 OK\r\n"));
                assert!(headers.contains("X-Fastio-Preview: cache\r\n"));
                assert!(body.ends_with(b"keyframe1234"));
            }
            let missing = ask("/scene-preview/interactive/3.5");
            assert!(split_reply(&missing).0.contains("X-Fastio-Preview-Reason: seek-active\r\n"));
            s.urgent.lock().unwrap().off = NO_URGENT;
            let low = ask("/scene-preview/interactive/3.5");
            assert!(split_reply(&low).0.contains("X-Fastio-Preview-Reason: reserve-low\r\n"));
            let empty = ask("/scene-preview/cache/3.5");
            assert!(split_reply(&empty).0.starts_with("HTTP/1.1 204 No Content\r\n"));
            assert_eq!(s.req_gen.load(Ordering::Acquire), generation);
            assert_eq!(s.cursor.load(Ordering::Acquire), cursor);
            assert_eq!(s.scene_preview.lock().unwrap().active.len(), MAX_PREVIEWS);
        });
    }

    #[test]
    fn mp4_local_hit_serves_only_the_exact_packet_without_reserve_or_slot_admission() {
        let base = 5u64 << 30;
        let movie = index::preview_movie_fixture(base, false);
        let HeadPlan::Index(index) = index::parse_head(&movie, base + 10_000) else { panic!("no grid") };
        let header = Arc::new(index::PreviewHeader::parse(&movie).unwrap());
        let mut plan = SamplePlan::new(&index, None, 2., index.total, SAMPLE_LIMIT, header,
            |at, out| slice_read(&movie, at, out)).unwrap();
        assert_eq!((plan.offset, plan.limit, plan.from, plan.to), (base + 1021, 12, 2., 3.5));
        let raw = b"keyframe1234FOLLOWING AUDIO";
        let mut read = 0;
        let Some(PreviewInput::Local(frame)) = preview_input(&mut plan, None, |at, out| {
            assert_eq!(at, base + 1021 + read as u64);
            assert!(out.len() <= 12 - read);
            let n = out.len().min(5);
            out[..n].copy_from_slice(&raw[read..read + n]);
            read += n;
            Some(n)
        }, || panic!("a resident MP4 must not consult playback, origin, slots or pacing"))
            else { panic!("missing local MP4") };
        assert_eq!(read, 12);
        let mut wire = Vec::new();
        send_frame(&mut wire, frame.bytes(), "cache", &plan).unwrap();
        let (headers, packet) = split_reply(&wire);
        for field in ["HTTP/1.1 200 OK", "Content-Type: video/mp4", "X-Fastio-Container: mp4",
                      "X-Fastio-Codec: avc1", "X-Fastio-Preview: cache", "X-Fastio-Cue-Start: 2",
                      "X-Fastio-Cue-End: 3.5"] {
            assert!(headers.lines().any(|line| line == field), "{field}");
        }
        let HeadPlan::Index(single) = index::parse_head(packet, packet.len() as u64)
            else { panic!("invalid MP4 response") };
        assert_eq!(&packet[single.bytes[0] as usize..], &raw[..12]);
        assert_eq!(single.len(), 1);
        assert!(!packet.windows(5).any(|s| s == b"AUDIO"));
    }

    #[test]
    fn fragmented_preview_skips_an_uncached_audio_run_and_reads_only_the_video_suffix() {
        let (init, segment, media) = index::fragment_fixture();
        let base = init.len() as u64;
        let total = base + segment.len() as u64;
        let HeadPlan::Index(grid) = index::parse_head(&init, total) else { panic!("no sidx") };
        let header = Arc::new(index::PreviewHeader::parse(&init).unwrap());
        for have in [0, 3, 6] {
            let mut plan = SamplePlan::new(&grid, None, 0., total, SAMPLE_LIMIT,
                header.clone(), |_, _| panic!("fragment has no stsz lookup")).unwrap();
            let input = preview_input(&mut plan, None, |at, out| {
                let off = (at - base) as usize;
                if off == 0 { return slice_read(&segment[..media - 4], 0, out); }
                assert!(off >= media, "requested intervening audio");
                slice_read(&segment[media..media + have], (off - media) as u64, out)
            }, || { assert!(have < 6, "resident video consulted the origin"); true }).unwrap();
            assert_eq!((plan.offset, plan.limit), (base + media as u64, 6));
            let frame = match input {
                PreviewInput::Local(frame) => { assert_eq!(have, 6); frame }
                PreviewInput::Missing(mut prefix) => {
                    assert_eq!(prefix, &segment[media..media + have]);
                    let mut body = &segment[media + have..media + 6];
                    read_mp4_body(&mut body, &plan, &mut prefix, 6, &crate::transport::Cancellation::default(),
                        Some(&mut |offset, bytes| {
                            assert_eq!(offset, have);
                            assert_eq!(bytes, &b"video!"[have..]);
                        })).unwrap()
                }
            };
            assert_eq!(frame.bytes(), b"video!");
        }
    }

    #[test]
    fn mp4_continuation_reuses_the_prefix_publishes_only_source_bytes_and_rejects_bad_eof() {
        let movie = index::preview_movie_fixture(0, false);
        let HeadPlan::Index(index) = index::parse_head(&movie, 10_000) else { panic!("no grid") };
        let header = Arc::new(index::PreviewHeader::parse(&movie).unwrap());
        let make = |cap| SamplePlan::new(&index, None, 3.499, index.total, cap,
            header.clone(), |at, out| slice_read(&movie, at, out));
        assert!(make(11).is_none());
        let mut plan = make(12).unwrap();
        let raw = b"keyframe1234";
        let start = plan.offset;
        let Some(PreviewInput::Missing(mut prefix)) = preview_input(&mut plan, None, |at, out|
            slice_read(&raw[..4], at.checked_sub(start)?, out), || true)
            else { panic!("a prefix alone cannot be decoded") };
        assert_eq!(prefix, b"keyf");
        assert_eq!(plan.next_end(&prefix, 5), Some(12));
        let before = prefix.as_ptr();
        let cancel = crate::transport::Cancellation::default();
        let mut published = Vec::new();
        let frame = read_mp4_body(&mut &raw[4..], &plan, &mut prefix, 12, &cancel,
            Some(&mut |relative, bytes| published.push((relative, bytes.to_vec())))).unwrap();
        assert_eq!(published, [(4, raw[4..].to_vec())]);
        assert_eq!(frame.bytes(), raw);
        assert_eq!(frame.bytes().as_ptr(), before, "copied the whole sample during assembly");
        for (body, cancelled) in [(&raw[4..11], false), (&raw[3..], false), (&raw[4..], true)] {
            let cancel = crate::transport::Cancellation::default();
            if cancelled { cancel.cancel(); }
            let mut prefix = raw[..4].to_vec();
            let mut body = body;
            assert!(read_mp4_body(&mut body, &plan, &mut prefix, 12, &cancel,
                Some(&mut |_, _| panic!("unverified bytes were published"))).is_none());
            assert_eq!(prefix, &raw[..4]);
        }
    }

    #[test]
    fn local_neighbour_requires_the_identical_half_open_interval_and_a_video_keyframe() {
        let header = Arc::new(index::PreviewHeader::parse(MKV_HEAD).unwrap());
        let grid = |from, to, start| SeekIndex { times: vec![from, to], bytes: vec![start, 600],
            total: 1024, duration_s: Some(8.) };
        let video = grid(2., 5., 100);
        let mut plan = SamplePlan::new(&video, None, 2., 1024, SAMPLE_LIMIT, header,
            |_, _| panic!("Matroska needs no MP4 tables")).unwrap();
        let mut other = plan.neighbour(&grid(2., 5., 200), 2., 1024).unwrap();
        let Some(PreviewInput::Local(frame)) = preview_input(&mut plan, Some(&mut other), |at, out|
            slice_read(ORIGINAL, at.checked_sub(200)?, out), || panic!("resident neighbour charged the origin"))
            else { panic!("missing local MKV") };
        let mut wire = Vec::new();
        send_frame(&mut wire, frame.bytes(), "cache", &plan).unwrap();
        let (headers, body) = split_reply(&wire);
        assert!(headers.contains("Content-Type: video/x-matroska\r\n"));
        assert!(headers.contains("X-Fastio-Container: mkv\r\n"));
        assert!(body.ends_with(&[0x81, 0, 0, 0x80, 0x42]));
        assert!(plan.neighbour(&grid(2., 5., 200), 5., 1024).is_none());
        assert!(plan.neighbour(&grid(2., 6., 200), 4., 1024).is_none());
        assert!(plan.neighbour(&grid(1., 5., 200), 4., 1024).is_none());
        assert!(plan.neighbour(&video, 2., 1024).is_none());
        let mut dependent = ORIGINAL.to_vec();
        dependent[10] = 0;
        assert!(preview_input(&mut plan, Some(&mut other), |at, out|
            slice_read(&dependent, at.checked_sub(200)?, out), || false).is_none());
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
        let header = resident_header(1024, |at, out| {
            let n = out.len().min(7);
            slice_read(&head, at, &mut out[..n])
        }, None).unwrap();
        let mut plan = SamplePlan { header, fragment: false, offset: 100, limit: cluster.len(), from: 0., to: 2. };
        let mut run = |have: usize, admit: &mut dyn FnMut() -> bool| {
            preview_input(&mut plan, None, |off, out| {
                let bytes = if off < 100 { head.get(off as usize..)? }
                    else { cluster[..have].get((off - 100) as usize..)? };
                let n = bytes.len().min(out.len()).min(7);
                out[..n].copy_from_slice(&bytes[..n]);
                (n > 0).then_some(n)
            }, admit)
        };
        let mut pressure = PreviewPressure::default();
        let low = playing(10, 0.2);
        pressure.observe(low, 1, 0.0);
        assert!(!pressure.permits(Some(low), 10, 1, true, true, 1));
        let Some(PreviewInput::Local(sample)) = run(cluster.len(), &mut || panic!("local consulted origin"))
            else { panic!("missing local frame") };
        assert!(sample.bytes().ends_with(&[0x81, 0, 0, 0x80, 0x42]));
        assert!(run(9, &mut || pressure.permits(Some(low), 10, 1, true, true, 1)).is_none());
        let full = playing(2010, 10.0);
        pressure.observe(full, 1, 0.0);
        let Some(PreviewInput::Missing(mut prefix)) =
            run(9, &mut || pressure.permits(Some(full), 2010, 1, true, true, 1))
            else { panic!("recovered hover was not admitted") };
        assert_eq!(prefix, cluster[..9]);
        let completed = extend_resident(&mut plan, &mut prefix, |off, out| {
            assert_eq!(off, 109, "the resident prefix must never be fetched twice");
            out.copy_from_slice(&cluster[9..]);
            Some(out.len())
        });
        assert_eq!(completed.unwrap().bytes(), sample.bytes());
    }

    #[test]
    fn throttled_lite_hover_defers_instead_of_falling_back() {
        let mut busy = None;
        LiteRead::Hover { interactive: true, busy: &mut busy }.defer(Miss::Cooldown(8));
        assert_eq!(busy, Some(Miss::Cooldown(8)));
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

    // Warm reads. The title has a cue every two seconds and two mebibytes,
    // offset by 17 bytes, so the cue at four seconds spans CUE..CUE_END.
    const TITLE: u64 = 128 * BLOCK;
    const CUE: u64 = 4 * BLOCK + 17;
    const CUE_END: u64 = 6 * BLOCK + 17;
    const DWELL: &str = "/scene-preview/interactive/4?warm=1";
    const KEYFRAME: usize = 40_000;
    // The first request of an ordinary hover at this title's bitrate.
    const FIRST_READ: u64 = 128 * 1024;

    /// One Matroska cluster that holds a single video keyframe.
    fn keyframe(length: usize) -> Vec<u8> {
        let size = |n: usize| (0x1000_0000 | n as u32).to_be_bytes();
        let mut bytes: Vec<u8> = vec![0x1f, 0x43, 0xb6, 0x75];
        bytes.extend_from_slice(&size(length - 8));
        bytes.push(0xa3);
        bytes.extend_from_slice(&size(length - 13));
        bytes.extend_from_slice(&[0x81, 0x12, 0x34, 0x80]);
        bytes.resize(length, 0x42);
        bytes
    }

    #[derive(Default)]
    struct MediaLog {
        ranges: Vec<(u64, u64)>,
        // Send nothing from this file offset on until the test releases it.
        hold: Option<u64>,
        extra_header: &'static str,
        closed: bool,
    }

    /// Serves `media` as one title, repeated from byte `first` on, so a few
    /// megabytes can stand in for all of it.
    struct MediaServer {
        first: u64,
        media: Vec<u8>,
        log: Mutex<MediaLog>,
        changed: std::sync::Condvar,
    }

    impl MediaServer {
        fn piece(&self, at: u64, end: u64) -> &[u8] {
            let length = self.media.len() as u64;
            let from = (at + length - self.first) % length;
            &self.media[from as usize..(from + (end - at)).min(length) as usize]
        }

        fn answer(&self, stream: std::net::TcpStream) -> std::io::Result<()> {
            stream.set_nodelay(true)?;
            let mut writer = stream.try_clone()?;
            let mut range = None;
            for line in BufReader::new(stream).lines() {
                let line = line?.to_ascii_lowercase();
                if let Some(bytes) = line.strip_prefix("range: bytes=") {
                    let (first, last) = bytes.split_once('-').expect("a closed range");
                    range = Some((first.parse::<u64>().unwrap(), last.parse::<u64>().unwrap() + 1));
                }
                if !line.is_empty() { continue; }
                let (start, end) = range.take().expect("previews only send range requests");
                let extra = {
                    let mut log = self.log.lock().unwrap();
                    log.ranges.push((start, end));
                    log.extra_header
                };
                write!(writer, "HTTP/1.1 206 Partial Content\r\nContent-Type: video/x-matroska\r\n{extra}\
                    Content-Length: {}\r\nContent-Range: bytes {start}-{}/{TITLE}\r\n\r\n", end - start, end - 1)?;
                let mut at = start;
                while at < end {
                    let log = self.log.lock().unwrap();
                    let log = self.changed.wait_while(log, |log| log.hold == Some(at)).unwrap();
                    let stop = log.hold.filter(|&hold| hold > at).map_or(end, |hold| hold.min(end));
                    drop(log);
                    let piece = self.piece(at, stop.min(at + 64 * 1024));
                    writer.write_all(piece)?;
                    at += piece.len() as u64;
                }
            }
            Ok(())
        }
    }

    /// A loopback origin that records every range it is asked for.
    struct RangeOrigin {
        server: Arc<MediaServer>,
        address: std::net::SocketAddr,
        url: String,
        accepting: Option<std::thread::JoinHandle<()>>,
    }

    impl RangeOrigin {
        fn new(first: u64, media: Vec<u8>) -> Self {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let address = listener.local_addr().unwrap();
            let server = Arc::new(MediaServer { first, media, log: Mutex::default(),
                changed: std::sync::Condvar::new() });
            let accepting = std::thread::spawn({
                let server = server.clone();
                move || {
                    for stream in listener.incoming() {
                        if server.log.lock().unwrap().closed { return; }
                        let (server, stream) = (server.clone(), stream.unwrap());
                        // A cancelled read ends in the middle of a write.
                        std::thread::spawn(move || { let _ = server.answer(stream); });
                    }
                }
            });
            Self { server, address, url: format!("http://{address}/title.mkv"), accepting: Some(accepting) }
        }

        /// A keyframe at byte 17 and every `step` bytes after it, each
        /// followed by filler that names its 4 KiB page.
        fn matroska(step: u64, length: usize) -> Self {
            let mut media = keyframe(length);
            let filler = length as u64..step;
            media.extend(filler.map(|at| (at / 4096 % 251) as u8));
            Self::new(17, media)
        }

        fn ranges(&self) -> Vec<(u64, u64)> { self.server.log.lock().unwrap().ranges.clone() }

        fn bytes(&self, start: u64, end: u64) -> Vec<u8> {
            let mut bytes = Vec::new();
            let mut at = start;
            while at < end {
                let piece = self.server.piece(at, end);
                bytes.extend_from_slice(piece);
                at += piece.len() as u64;
            }
            bytes
        }

        fn hold(&self, at: u64) { self.server.log.lock().unwrap().hold = Some(at); }

        fn release(&self) {
            self.server.log.lock().unwrap().hold = None;
            self.server.changed.notify_all();
        }
    }

    impl Drop for RangeOrigin {
        fn drop(&mut self) {
            if let Ok(mut log) = self.server.log.lock() {
                log.closed = true;
                log.hold = None;
            }
            self.server.changed.notify_all();
            // Wake the accept loop so that it sees the flag.
            let _ = std::net::TcpStream::connect(self.address);
            if let Some(accepting) = self.accepting.take() { let _ = accepting.join(); }
        }
    }

    /// A playing title with twelve seconds in reserve and nothing but its
    /// opening bytes in the cache. No test here may start a playback read.
    fn warm_fixture(origin: &RangeOrigin, head: &[u8], check: impl FnOnce(&Cache)) {
        Cache::with_preheat_fixture(&origin.url, |cache| {
            let s = &cache.shared;
            // Preview pacing needs a moving clock for a second request.
            crate::origin::install_test_policy(s.scope, crate::origin::realtime_test_policy());
            s.resize_hot(32);
            s.retain_metadata_span(0, head.to_vec());
            cache.player_reserve(Some(12.0), false, false, true, true);
            check(&cache);
            assert!(s.stream_threads.lock().unwrap().is_empty(), "a preview started a playback read");
        });
    }

    /// Eight mebibytes between cues, so two seconds exceed the byte limit.
    fn spread_cues(s: &Shared) {
        *s.index.lock().unwrap() = Some(Arc::new(SeekIndex {
            times: (0..16).map(|cue| (cue * 2) as f64).collect(),
            bytes: (0..16).map(|cue| cue * 8 * BLOCK + 17).collect(),
            total: TITLE, duration_s: Some(32.0),
        }));
    }

    /// Leave bytes where an earlier ordinary hover would have put them.
    fn retain(s: &Shared, origin: &RangeOrigin, start: u64, length: u64) {
        let file = s.validated_file().unwrap();
        s.retain_original(&file, s.epoch.load(Ordering::Acquire), s.req_gen.load(Ordering::Acquire),
            &crate::transport::Cancellation::default(), start, &origin.bytes(start, start + length));
    }

    fn connection() -> (std::net::TcpStream, std::net::TcpStream) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let peer = std::net::TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        peer.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        (listener.accept().unwrap().0, peer)
    }

    /// Runs the handler to its end, which includes any trailing read.
    fn ask(s: &Shared, path: &str) -> (String, Vec<u8>) {
        let (client, _peer) = connection();
        let mut wire = Vec::new();
        s.serve_scene_preview(path, &client, &mut wire).unwrap();
        let (headers, body) = split_reply(&wire);
        (headers.to_string(), body.to_vec())
    }

    fn warm_bytes(headers: &str) -> u64 {
        headers.lines().find_map(|line| line.strip_prefix("X-Fastio-Warm-Bytes: "))
            .expect("every picture reports its warm bytes").parse().unwrap()
    }

    fn wait_until(failure: &str, mut ready: impl FnMut() -> bool) {
        let deadline = Instant::now() + Duration::from_secs(3);
        while !ready() {
            assert!(Instant::now() < deadline, "{failure}");
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    #[test]
    fn only_an_exact_warm_query_is_accepted_beside_other_parameters() {
        let path = "/scene-preview/interactive/12.5";
        assert_eq!(split_warm(path), (path, false));
        for query in ["warm=1", "warm=1&v=2", "v=2&warm=1", "v=2&warm=1&w=3"] {
            assert_eq!(split_warm(&format!("{path}?{query}")), (path, true), "{query}");
        }
        for query in ["", "warm", "warm=", "warm=0", "warm=10", "warm=true", "Warm=1", "swarm=1",
                      "v=warm=1", "warm=1;v=2"] {
            let whole = format!("{path}?{query}");
            assert_eq!(split_warm(&whole), (whole.as_str(), false), "{query}");
        }
    }

    #[test]
    fn a_dwelled_cue_extends_its_own_get_and_a_click_then_reads_local_bytes() {
        let origin = RangeOrigin::matroska(2 * BLOCK, KEYFRAME);
        let media = origin.bytes(CUE, CUE_END);
        warm_fixture(&origin, MKV_HEAD, |cache| {
            let s = &cache.shared;
            let (headers, body) = ask(s, DWELL);
            assert!(headers.starts_with("HTTP/1.1 200 OK\r\n"), "{headers}");
            assert!(headers.contains("X-Fastio-Preview: network\r\n"));
            assert_eq!(warm_bytes(&headers), CUE_END - CUE - FIRST_READ);
            assert!(body.ends_with(&[0x42; 64]));
            assert_eq!(origin.ranges(), [(CUE, CUE_END)], "one GET for the picture and the warm range");
            assert!(s.passive_spans.lock().unwrap().iter()
                .any(|(at, span)| *at == CUE && span.len() == media.len()));
            assert!(s.read_cached_span(CUE, CUE_END - CUE).unwrap() == media);
            // Playback may take the borrowed RAM back at any moment.
            s.passive_spans.lock().unwrap().clear();
            assert!(s.read_cached_span(CUE, CUE_END - CUE).unwrap() == media);
            // Two seconds are two mebibytes here, so this is one second on.
            let click = CUE + BLOCK;
            let (generation, _) = s.begin_request(click, 1);
            let mut next = [0; 4096];
            let n = s.read_at(click, &mut next, generation, false, false, None).unwrap();
            assert!(n > 0);
            assert_eq!(next[..n], media[BLOCK as usize..][..n]);
            assert_eq!(origin.ranges().len(), 1, "the click went back to the origin");
            assert!(s.streams.regions.lock().unwrap().is_empty());
            let state = s.scene_preview.lock().unwrap();
            assert!(state.warming.is_none() && state.active.is_empty());
        });
    }

    #[test]
    fn a_warm_range_never_exceeds_four_mebibytes_including_the_keyframe() {
        let origin = RangeOrigin::matroska(8 * BLOCK, KEYFRAME);
        let start = 16 * BLOCK + 17;
        warm_fixture(&origin, MKV_HEAD, |cache| {
            let s = &cache.shared;
            spread_cues(s);
            let (headers, body) = ask(s, DWELL);
            assert_eq!(warm_bytes(&headers), 4 * BLOCK - FIRST_READ);
            assert!(body.ends_with(&[0x42; 64]));
            assert_eq!(origin.ranges(), [(start, start + 4 * BLOCK)]);
            assert_eq!(s.resident_end(start, TITLE), start + 4 * BLOCK);
        });
    }

    #[test]
    fn a_remux_dwell_needs_fifty_mbps_and_ten_seconds_for_six_mebibytes() {
        for (bps, reserve, blocks) in [
            (8_388_608, 12.0, 4), (49_999_999, 12.0, 4), (80_000_000, 9.999, 4),
            (50_000_000, 10.0, 6), (80_000_000, 12.0, 6),
        ] {
            assert_eq!(warm_limit(bps, reserve), blocks * BLOCK, "{bps} bps, {reserve} s");
        }
    }

    #[test]
    fn a_remux_dwell_covers_the_restart_in_one_range_including_the_keyframe() {
        let origin = RangeOrigin::matroska(8 * BLOCK, KEYFRAME);
        let start = 16 * BLOCK + 17;
        warm_fixture(&origin, MKV_HEAD, |cache| {
            let s = &cache.shared;
            spread_cues(s);
            s.bitrate.store(80_000_000, Ordering::Release);
            let (headers, body) = ask(s, DWELL);
            assert_eq!(warm_bytes(&headers), 6 * BLOCK - 1_000_000);
            assert!(body.ends_with(&[0x42; 64]));
            assert_eq!(origin.ranges(), [(start, start + 6 * BLOCK)]);
            assert_eq!(s.resident_end(start, TITLE), start + 6 * BLOCK);
            assert!(s.read_cached_span(start, 5_010_000).is_some());
        });
    }

    #[test]
    fn a_keyframe_longer_than_the_warm_range_is_finished_by_one_continuation() {
        let origin = RangeOrigin::matroska(8 * BLOCK, 5 * BLOCK as usize);
        let start = 16 * BLOCK + 17;
        warm_fixture(&origin, MKV_HEAD, |cache| {
            let s = &cache.shared;
            spread_cues(s);
            let (headers, body) = ask(s, DWELL);
            assert!(headers.starts_with("HTTP/1.1 200 OK\r\n"), "{headers}");
            assert_eq!(warm_bytes(&headers), 0);
            assert!(body.len() > 5 * BLOCK as usize - 100 && body.ends_with(&[0x42; 64]));
            assert_eq!(origin.ranges(),
                [(start, start + 4 * BLOCK), (start + 4 * BLOCK, start + 5 * BLOCK)]);
        });
    }

    #[test]
    fn a_resident_keyframe_fetches_only_the_missing_tail_and_then_nothing() {
        let origin = RangeOrigin::matroska(2 * BLOCK, KEYFRAME);
        warm_fixture(&origin, MKV_HEAD, |cache| {
            let s = &cache.shared;
            retain(s, &origin, CUE, FIRST_READ);
            let (headers, body) = ask(s, DWELL);
            assert!(headers.contains("X-Fastio-Preview: cache\r\n"), "{headers}");
            assert_eq!(warm_bytes(&headers), CUE_END - CUE - FIRST_READ);
            assert!(body.ends_with(&[0x42; 64]));
            assert_eq!(origin.ranges(), [(CUE + FIRST_READ, CUE_END)]);
            assert!(s.read_cached_span(CUE, CUE_END - CUE).unwrap() == origin.bytes(CUE, CUE_END));
            // Covered now, so the same dwell needs no origin at all.
            let (headers, body) = ask(s, DWELL);
            assert!(headers.starts_with("HTTP/1.1 200 OK\r\n"), "{headers}");
            assert_eq!(warm_bytes(&headers), 0);
            assert!(body.ends_with(&[0x42; 64]));
            assert_eq!(origin.ranges().len(), 1);
        });
    }

    #[test]
    fn a_partly_resident_keyframe_is_completed_and_extended_by_one_get() {
        let origin = RangeOrigin::matroska(2 * BLOCK, KEYFRAME);
        warm_fixture(&origin, MKV_HEAD, |cache| {
            let s = &cache.shared;
            retain(s, &origin, CUE, 1000);
            let (headers, body) = ask(s, DWELL);
            assert!(headers.contains("X-Fastio-Preview: network\r\n"), "{headers}");
            // The block header already says where this keyframe ends.
            assert_eq!(warm_bytes(&headers), CUE_END - CUE - KEYFRAME as u64);
            assert!(body.ends_with(&[0x42; 64]));
            assert_eq!(origin.ranges(), [(CUE + 1000, CUE_END)]);
            assert!(s.read_cached_span(CUE, CUE_END - CUE).unwrap() == origin.bytes(CUE, CUE_END));
        });
    }

    #[test]
    fn a_dwell_without_headroom_or_under_pressure_keeps_the_ordinary_range() {
        for case in ["reserve", "commit", "pressure", "cooling", "failing", "starved", "sockets", "warming"] {
            let origin = RangeOrigin::matroska(2 * BLOCK, KEYFRAME);
            warm_fixture(&origin, MKV_HEAD, |cache| {
                let s = &cache.shared;
                let policy = crate::origin::policy_for(s.scope);
                let host = crate::origin::key(&origin.url.parse::<ureq::http::Uri>().unwrap());
                let mut held = Vec::new();
                match case {
                    "reserve" => cache.player_reserve(Some(7.9), false, false, true, true),
                    "commit" => cache.commit_seek(crate::origin::new_seek_fence(), Some(50.0), None),
                    "pressure" => policy.note_pressure(host),
                    "cooling" => s.cool_until.store(now_secs() + 60, Ordering::Release),
                    "failing" => s.fail_run.store(1, Ordering::Release),
                    "starved" => cache.decoder_need(true),
                    "sockets" => held.extend((0..2).map(|_|
                        policy.acquire_connection(s.scope, host, 2, 1, || false).unwrap())),
                    _ => s.scene_preview.lock().unwrap().warming = Some((CUE, Arc::default())),
                }
                let (headers, body) = ask(s, DWELL);
                assert!(headers.starts_with("HTTP/1.1 200 OK\r\n"), "{case}: {headers}");
                assert!(headers.contains("X-Fastio-Preview: network\r\n"), "{case}");
                assert_eq!(warm_bytes(&headers), 0, "{case}");
                assert!(body.ends_with(&[0x42; 64]), "{case}");
                assert_eq!(origin.ranges(), [(CUE, CUE + FIRST_READ)], "{case}");
                // A refused run must not release the one that is in progress.
                assert_eq!(s.scene_preview.lock().unwrap().warming.is_some(), case == "warming", "{case}");
            });
        }
    }

    #[test]
    fn a_dwell_during_a_seek_serves_the_local_picture_without_an_origin_read() {
        for case in ["commit", "settling", "seeking"] {
            let origin = RangeOrigin::matroska(2 * BLOCK, KEYFRAME);
            warm_fixture(&origin, MKV_HEAD, |cache| {
                let s = &cache.shared;
                retain(s, &origin, CUE, FIRST_READ);
                match case {
                    "commit" => cache.commit_seek(crate::origin::new_seek_fence(), Some(4.0), None),
                    "settling" => s.settle_until.store(crate::origin::now_ms() + SEEK_SETTLE_MS, Ordering::Release),
                    _ => cache.player_reserve(Some(12.0), false, true, true, true),
                }
                let (headers, body) = ask(s, DWELL);
                assert!(headers.starts_with("HTTP/1.1 200 OK\r\n"), "{case}: {headers}");
                assert!(headers.contains("X-Fastio-Preview: cache\r\n"), "{case}");
                assert_eq!(warm_bytes(&headers), 0, "{case}");
                assert!(body.ends_with(&[0x42; 64]), "{case}");
                if case != "commit" {
                    // A picture that is not local waits, as for any hover.
                    let (headers, _) = ask(s, "/scene-preview/interactive/8?warm=1");
                    assert!(headers.contains("X-Fastio-Preview-Reason: seek-active\r\n"), "{case}: {headers}");
                }
                assert!(origin.ranges().is_empty(), "{case}");
            });
        }
    }

    #[test]
    fn the_thumbnail_is_complete_before_the_rest_of_its_range_arrives() {
        for source in ["network", "cache"] {
            let origin = RangeOrigin::matroska(2 * BLOCK, KEYFRAME);
            warm_fixture(&origin, MKV_HEAD, |cache| {
                let s = &cache.shared;
                // The origin sends nothing beyond what the picture needs.
                if source == "cache" {
                    retain(s, &origin, CUE, FIRST_READ);
                    origin.hold(CUE + FIRST_READ);
                } else {
                    origin.hold(CUE + KEYFRAME as u64);
                }
                let (client, mut peer) = connection();
                std::thread::scope(|scope| {
                    let serving = scope.spawn(|| s.serve_scene_preview(DWELL, &client, &mut &client));
                    // Read to the end of the connection, not to Content-Length.
                    let mut wire = Vec::new();
                    peer.read_to_end(&mut wire).unwrap();
                    assert!(!serving.is_finished(), "{source}: nothing was left to read");
                    let (headers, body) = split_reply(&wire);
                    assert!(headers.contains(&format!("X-Fastio-Preview: {source}\r\n")), "{headers}");
                    assert_eq!(warm_bytes(headers), CUE_END - CUE - FIRST_READ, "{source}");
                    assert!(body.ends_with(&[0x42; 64]), "{source}");
                    assert!(s.resident_end(CUE, CUE_END) < CUE_END, "{source}");
                    origin.release();
                    serving.join().unwrap().unwrap();
                });
                assert_eq!(s.resident_end(CUE, CUE_END), CUE_END, "{source}");
                assert_eq!(origin.ranges().len(), 1, "{source}");
            });
        }
    }

    #[test]
    fn a_seek_a_low_reserve_or_a_closed_source_drops_the_trailing_read_at_once() {
        let received = 5 * BLOCK + BLOCK / 2;
        for case in ["commit", "reserve", "closed"] {
            let origin = RangeOrigin::matroska(2 * BLOCK, KEYFRAME);
            origin.hold(received + 17);
            warm_fixture(&origin, MKV_HEAD, |cache| {
                let s = &cache.shared;
                std::thread::scope(|scope| {
                    let serving = scope.spawn(|| ask(s, DWELL));
                    wait_until("the trailing read never started",
                        || s.resident_end(CUE, CUE_END) >= received);
                    let stopped = Instant::now();
                    match case {
                        "commit" => cache.commit_seek(crate::origin::new_seek_fence(), Some(4.0), None),
                        "reserve" => cache.player_reserve(Some(4.5), false, false, true, true),
                        _ => s.stop_session(),
                    }
                    let (headers, body) = serving.join().unwrap();
                    // Far below WARM_TIME, which would end the read as well.
                    assert!(stopped.elapsed() < Duration::from_secs(1), "{case} left the read running");
                    assert_eq!(warm_bytes(&headers), CUE_END - CUE - FIRST_READ, "{case}");
                    assert!(body.ends_with(&[0x42; 64]), "{case}");
                });
                {
                    let state = s.scene_preview.lock().unwrap();
                    assert!(state.warming.is_none() && state.active.is_empty(), "{case}");
                }
                assert_eq!(origin.ranges(), [(CUE, CUE_END)], "{case}");
                if case != "closed" {
                    assert_eq!(s.resident_end(CUE, CUE_END), received, "{case} lost bytes it already had");
                }
            });
        }
    }

    #[test]
    fn another_cue_takes_the_connection_back_from_a_trailing_read() {
        let origin = RangeOrigin::matroska(2 * BLOCK, KEYFRAME);
        origin.hold(CUE + BLOCK);
        warm_fixture(&origin, MKV_HEAD, |cache| {
            let s = &cache.shared;
            std::thread::scope(|scope| {
                let serving = scope.spawn(|| ask(s, DWELL));
                wait_until("the trailing read never started",
                    || s.resident_end(CUE, CUE_END) >= 5 * BLOCK);
                let (headers, body) = ask(s, "/scene-preview/interactive/8");
                let answered = Instant::now();
                assert!(headers.starts_with("HTTP/1.1 200 OK\r\n"), "{headers}");
                assert_eq!(warm_bytes(&headers), 0);
                assert!(body.ends_with(&[0x42; 64]));
                let (headers, _) = serving.join().unwrap();
                assert!(answered.elapsed() < Duration::from_secs(1), "the passed cue kept its connection");
                assert_eq!(warm_bytes(&headers), CUE_END - CUE - FIRST_READ);
            });
            let ranges = origin.ranges();
            assert_eq!(ranges.len(), 2);
            assert_eq!((ranges[0], ranges[1].0), ((CUE, CUE_END), 8 * BLOCK + 17));
            assert!(ranges[1].1 - ranges[1].0 < BLOCK, "a plain hover was extended");
        });
    }

    #[test]
    fn mp4_samples_and_fragments_are_extended_in_one_get() {
        fn file(parts: [(usize, &[u8]); 2]) -> RangeOrigin {
            let mut bytes = vec![0xab_u8; 4 * BLOCK as usize];
            for (at, part) in parts { bytes[at..at + part.len()].copy_from_slice(part); }
            RangeOrigin::new(0, bytes)
        }
        // The sync sample at two seconds has twelve bytes at offset 1021. The
        // one two seconds later starts at 4027.
        let movie = index::preview_movie_fixture(0, false);
        let HeadPlan::Index(grid) = index::parse_head(&movie, TITLE) else { panic!("no sample grid") };
        let origin = file([(0, &movie), (1021, b"keyframe1234")]);
        warm_fixture(&origin, &movie, |cache| {
            let s = &cache.shared;
            assert!(s.preview_index.set(grid).is_ok());
            let (headers, body) = ask(s, "/scene-preview/interactive/2?warm=1");
            assert!(headers.contains("Content-Type: video/mp4\r\n"), "{headers}");
            assert_eq!(warm_bytes(&headers), 4027 - 1033);
            assert!(body.ends_with(b"keyframe1234"));
            assert_eq!(origin.ranges(), [(1021, 4027)]);
            assert_eq!(s.read_cached_span(1021, 4027 - 1021).unwrap(), origin.bytes(1021, 4027));
        });
        // Half of a four-second segment, after the usual 16 KiB moof probe.
        let (init, segment, _) = index::fragment_fixture();
        let base = init.len() as u64;
        let origin = file([(0, &init), (init.len(), &segment)]);
        warm_fixture(&origin, &init, |cache| {
            let s = &cache.shared;
            let grid = SeekIndex { times: vec![0.0, 4.0], bytes: vec![base, base + 2 * BLOCK],
                total: TITLE, duration_s: Some(8.0) };
            assert!(s.preview_index.set(grid).is_ok());
            let (headers, body) = ask(s, "/scene-preview/interactive/0?warm=1");
            assert!(headers.contains("Content-Type: video/mp4\r\n"), "{headers}");
            assert_eq!(warm_bytes(&headers), BLOCK - 16 * 1024);
            assert!(body.ends_with(b"video!"));
            assert_eq!(origin.ranges(), [(base, base + BLOCK)]);
            assert_eq!(s.resident_end(base, TITLE), base + BLOCK);
        });
    }

    #[test]
    fn only_an_interactive_request_with_an_exact_warm_query_is_extended() {
        let origin = RangeOrigin::matroska(2 * BLOCK, KEYFRAME);
        warm_fixture(&origin, MKV_HEAD, |cache| {
            let s = &cache.shared;
            for query in ["?", "?warm=0", "?warm=10", "?v=2", "?v=warm=1"] {
                let (headers, _) = ask(s, &format!("/scene-preview/interactive/4{query}"));
                assert!(headers.starts_with("HTTP/1.1 204 No Content\r\n"), "{query}: {headers}");
            }
            assert!(origin.ranges().is_empty());
            let (headers, body) = ask(s, "/scene-preview/interactive/4");
            assert!(headers.starts_with("HTTP/1.1 200 OK\r\n"), "{headers}");
            assert_eq!(warm_bytes(&headers), 0);
            assert!(body.ends_with(&[0x42; 64]));
            assert_eq!(origin.ranges(), [(CUE, CUE + FIRST_READ)]);
            // A small rendition has other bytes. Its hover never warms the
            // playing file, not even when it falls back to it.
            let (headers, _) = ask(s, "/scene-preview/lite-b8194311-7870-454d-b91c-d00f48dc54f1/8?warm=1");
            assert!(headers.starts_with("HTTP/1.1 200 OK\r\n"), "{headers}");
            assert_eq!(warm_bytes(&headers), 0);
            let ranges = origin.ranges();
            assert_eq!((ranges.len(), ranges[1].0), (2, 8 * BLOCK + 17));
            assert!(ranges[1].1 - ranges[1].0 < BLOCK);
        });
    }

    #[test]
    fn an_unverified_response_draws_its_picture_and_warms_nothing() {
        let origin = RangeOrigin::matroska(2 * BLOCK, KEYFRAME);
        // The playing file has no validator, so this one names another file.
        origin.server.log.lock().unwrap().extra_header = "ETag: \"another file\"\r\n";
        warm_fixture(&origin, MKV_HEAD, |cache| {
            let s = &cache.shared;
            let (headers, body) = ask(s, DWELL);
            assert!(headers.contains("X-Fastio-Preview: network\r\n"), "{headers}");
            assert_eq!(warm_bytes(&headers), 0);
            assert!(body.ends_with(&[0x42; 64]));
            assert_eq!(origin.ranges(), [(CUE, CUE_END)]);
            assert_eq!(s.resident_end(CUE, CUE_END), CUE);
            assert_eq!(s.cold.written.load(Ordering::Acquire), 0);
        });
    }

    #[test]
    fn a_warm_read_needs_eight_seconds_to_start_and_five_to_continue() {
        let origin = RangeOrigin::matroska(2 * BLOCK, KEYFRAME);
        warm_fixture(&origin, MKV_HEAD, |cache| {
            let s = &cache.shared;
            let file = s.validated_file().unwrap();
            let (epoch, version) = (s.epoch.load(Ordering::Acquire), file.version);
            let warm = Warm { start: CUE, end: CUE_END, uri: file.url.parse().unwrap(), file, epoch,
                generation: s.req_gen.load(Ordering::Acquire) };
            let hover = || s.preview_origin_ready(epoch, version, true);
            let report = |ahead: f64, paused: bool| {
                // Every heartbeat is later than the one before it.
                std::thread::sleep(Duration::from_millis(2));
                cache.player_reserve(Some(ahead), paused, false, true, true);
            };
            report(8.0, false);
            assert!(s.warm_admits(&warm));
            report(7.9, false);
            assert!(!s.warm_admits(&warm) && s.warm_ready(&warm, WARM_STOP));
            // A slow decline, which an ordinary hover survives to 3.5 seconds.
            s.scene_preview.lock().unwrap().pressure = PreviewPressure::default();
            for (ahead, continues) in [(5.1, true), (5.0, true), (4.9, false)] {
                report(ahead, false);
                assert!(hover(), "{ahead}");
                assert_eq!(s.warm_ready(&warm, WARM_STOP), continues, "{ahead}");
            }
            // A paused player spends nothing, but still needs a reserve first.
            report(0.0, true);
            assert!(!s.warm_admits(&warm) && s.warm_ready(&warm, WARM_STOP));
            report(9.0, true);
            assert!(s.warm_admits(&warm));
            report(12.0, false);
            assert!(s.warm_admits(&warm));
            cache.decoder_need(true);
            assert!(hover() && !s.warm_ready(&warm, WARM_STOP), "the decoder is waiting for bytes");
            cache.decoder_need(false);
            // A hover may proceed without a player report. A warm read may not.
            *s.player_reserve.lock().unwrap() = None;
            s.served.store(1, Ordering::Release);
            assert!(hover() && !s.warm_ready(&warm, WARM_STOP));
            assert!(origin.ranges().is_empty());
        });
    }
}
