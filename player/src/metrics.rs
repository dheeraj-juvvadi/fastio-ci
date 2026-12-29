use serde_json::{json, Value};
use crate::diag::{record, PlaybackEvent};
use crate::streaming::Region;
use std::io::Read;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Weak};
use std::time::{Duration, Instant};

/// One cache's published media, independent of global traffic counters.
/// Weak marks distinguish replacement sockets without retaining their rings.
#[derive(Default)]
pub(crate) struct MediaDelivery {
    previous: Option<DeliveryMark>,
}

struct DeliveryMark {
    epoch: u64,
    at: u64,
    cursor: u64,
    lanes: Vec<(Weak<Region>, u64)>,
}

impl MediaDelivery {
    pub(crate) fn observe(&mut self, now: u64, epoch: u64, cursor: u64, lanes: &[Arc<Region>]) -> Option<u64> {
        if self.previous.as_ref().is_some_and(|p| p.epoch == epoch && cursor >= p.cursor
            && now >= p.at && now - p.at < 1000) { return None; }
        let current = DeliveryMark {
            epoch, at: now, cursor,
            lanes: lanes.iter().filter(|r| !r.metadata).map(|r|
                (Arc::downgrade(r), r.position.load(Ordering::Acquire))).collect(),
        };
        let previous = self.previous.replace(current)?;
        let elapsed = now.checked_sub(previous.at)?;
        if epoch != previous.epoch || cursor < previous.cursor || !(1000..=5000).contains(&elapsed) {
            return None;
        }
        let mut spans = Vec::new();
        let mut filling = false;
        for (weak, position) in &self.previous.as_ref()?.lanes {
            let Some(lane) = weak.upgrade() else { continue; };
            let limit = lane.partition_end.load(Ordering::Acquire).min(lane.limit.load(Ordering::Acquire));
            let end = (*position).min(limit);
            if lane.error().is_some() || (lane.cancel.cancelled() && end < limit)
                || (!lane.supply_assist && lane.start > cursor) || end < previous.cursor { continue; }
            let start = previous.lanes.iter().find(|(old, _)| old.ptr_eq(weak))
                .map_or(lane.start, |(_, at)| *at).max(previous.cursor);
            if start < end { spans.push((start, end)); }
            // A parked pump explicitly forgets speed. A reader still waiting
            // for its first byte, or a quiet active socket, really delivered zero.
            filling |= end < limit && !lane.read_ahead_waiting.load(Ordering::Acquire)
                && !lane.awaiting_demand.load(Ordering::Acquire)
                && (end == lane.start || lane.speed(now).is_some());
        }
        if spans.is_empty() && !filling { return None; }
        // A primary/helper hand-off can straddle the heartbeat. Count each
        // byte once even if two overlapping bodies were already in flight.
        spans.sort_unstable();
        let mut through = previous.cursor;
        let mut bytes = 0u64;
        for (start, end) in spans {
            bytes = bytes.saturating_add(end.saturating_sub(through.max(start)));
            through = through.max(end);
        }
        Some(bytes.saturating_mul(8_000) / elapsed)
    }
}

/// Charge actual blocked time once, even when a notification causes the gate
/// to recompute its deadline or a warm is promoted while it waits.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum OriginWait { RequestRate, TcpRate, HostSlot, Cooldown, Priority }

#[derive(Clone, Copy, Default, Debug, Eq, PartialEq)]
struct WaitTimes {
    request_rate: Duration,
    tcp_rate: Duration,
    host_slot: Duration,
    cooldown: Duration,
    priority: Duration,
}

impl WaitTimes {
    fn add(&mut self, kind: OriginWait, elapsed: Duration) {
        let total = match kind {
            OriginWait::RequestRate => &mut self.request_rate,
            OriginWait::TcpRate => &mut self.tcp_rate,
            OriginWait::HostSlot => &mut self.host_slot,
            OriginWait::Cooldown => &mut self.cooldown,
            OriginWait::Priority => &mut self.priority,
        };
        *total = total.saturating_add(elapsed);
    }
}

/// One synchronous ureq call can traverse multiple redirects, TCP dials
/// and pooled sockets. Keep its seek fence across all those gates. Neither
/// the trace nor its log representation accepts origin or title strings.
#[derive(Clone, Copy)]
struct RequestTrace {
    id: u64,
    requested_at: Instant,
    offset: u64,
    length: u64,
    seek_fence: u64,
    waits: WaitTimes,
    withdrawn: bool,
    last_issue: Option<Instant>,
}

thread_local! {
    static REQUEST: std::cell::Cell<Option<RequestTrace>> = const { std::cell::Cell::new(None) };
    static PRE_ADMISSION: std::cell::Cell<Option<WaitTimes>> = const { std::cell::Cell::new(None) };
}

/// Metadata sometimes pays admission before building the HTTP request.
/// Move those waits into the first actual request, or account for them
/// separately if a cache hit or cancellation avoids the send altogether.
pub(crate) struct PreAdmission(Option<WaitTimes>);

impl PreAdmission {
    pub(crate) fn begin() -> Self {
        Self(PRE_ADMISSION.with(|pending| pending.replace(Some(WaitTimes::default()))))
    }
}

impl Drop for PreAdmission {
    fn drop(&mut self) {
        if let Some(waits) = PRE_ADMISSION.with(|pending| pending.replace(self.0)) {
            counters().record_waits(waits);
        }
    }
}

struct RequestScope(Option<RequestTrace>);

impl RequestScope {
    fn enter(requested_at: Instant, offset: u64, length: u64) -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let trace = RequestTrace {
            id: NEXT.fetch_add(1, Ordering::Relaxed), requested_at, offset, length,
            seek_fence: crate::origin::seek_fence(),
            waits: PRE_ADMISSION.with(|pending| pending.take()).unwrap_or_default(),
            withdrawn: false, last_issue: None,
        };
        Self(REQUEST.with(|current| current.replace(Some(trace))))
    }

    fn finish(self) -> RequestTrace {
        REQUEST.with(|current| current.get().expect("active origin request"))
    }
}

impl Drop for RequestScope {
    fn drop(&mut self) { REQUEST.with(|current| current.set(self.0)); }
}

pub(crate) fn request_seek_fence() -> Option<u64> {
    REQUEST.with(|current| current.get().map(|trace| trace.seek_fence))
}

pub(crate) fn origin_wait(kind: OriginWait, elapsed: Duration) {
    REQUEST.with(|current| {
        if let Some(mut trace) = current.get() {
            trace.waits.add(kind, elapsed);
            current.set(Some(trace));
        } else if !PRE_ADMISSION.with(|pending| {
            let Some(mut waits) = pending.get() else { return false; };
            waits.add(kind, elapsed);
            pending.set(Some(waits));
            true
        }) {
            // A standalone admission may have no request at all.
            let mut waits = WaitTimes::default();
            waits.add(kind, elapsed);
            counters().record_waits(waits);
        }
    });
}

pub(crate) fn origin_withdrawn() {
    REQUEST.with(|current| {
        if let Some(mut trace) = current.get() {
            trace.withdrawn = true;
            current.set(Some(trace));
        } else {
            counters().cancelled_before_send.fetch_add(1, Ordering::Relaxed);
        }
    });
}

fn ms(elapsed: Duration) -> f64 { elapsed.as_secs_f64() * 1000.0 }

pub fn issued() {
    REQUEST.with(|current| if let Some(mut trace) = current.get() {
        let now = Instant::now();
        trace.last_issue = Some(now);
        trace.withdrawn = false;
        current.set(Some(trace));
        eprintln!("nvp: origin-issued offset={} length={} dispatch_ms={:.3} request={}",
            trace.offset, trace.length, ms(now.saturating_duration_since(trace.requested_at)), trace.id);
    });
}

#[derive(Default)]
pub struct Counters {
    requests: AtomicU64,
    success: AtomicU64,
    partial: AtomicU64,
    limited: AtomicU64,
    client_error: AtomicU64,
    server_error: AtomicU64,
    early: AtomicU64,
    fetched: AtomicU64,
    served: AtomicU64,
    written: AtomicU64,
    request_rate_us: AtomicU64,
    tcp_rate_us: AtomicU64,
    host_slot_us: AtomicU64,
    cooldown_us: AtomicU64,
    priority_us: AtomicU64,
    cancelled_before_send: AtomicU64,
}

impl Counters {
    fn record_waits(&self, waits: WaitTimes) {
        for (counter, elapsed) in [
            (&self.request_rate_us, waits.request_rate), (&self.tcp_rate_us, waits.tcp_rate),
            (&self.host_slot_us, waits.host_slot), (&self.cooldown_us, waits.cooldown),
            (&self.priority_us, waits.priority),
        ] {
            if !elapsed.is_zero() {
                counter.fetch_add(elapsed.as_micros().min(u64::MAX as u128) as u64, Ordering::Relaxed);
            }
        }
    }

    fn complete(&self, trace: &RequestTrace, status: u16, cancelled: bool) -> bool {
        self.record_waits(trace.waits);
        // A promotion can withdraw from one queue and succeed in another.
        // Never erase a dispatch, including one made before a redirect.
        if status == 0 && trace.last_issue.is_none() && (trace.withdrawn || cancelled) {
            self.cancelled_before_send.fetch_add(1, Ordering::Relaxed);
            return false;
        }
        self.response(status);
        true
    }

    fn response(&self, status: u16) -> u64 {
        let request = self.requests.fetch_add(1, Ordering::Relaxed) + 1;
        let counter = match status {
            200..=299 => Some(&self.success),
            400..=499 => Some(&self.client_error),
            500..=599 => Some(&self.server_error),
            _ => None,
        };
        if let Some(counter) = counter {
            counter.fetch_add(1, Ordering::Relaxed);
        }
        if status == 206 { self.partial.fetch_add(1, Ordering::Relaxed); }
        if status == 429 { self.limited.fetch_add(1, Ordering::Relaxed); }
        request
    }

    pub fn snapshot(&self, ahead_s: f64, hot_bytes: u64) -> Value {
        let load = |counter: &AtomicU64| counter.load(Ordering::Relaxed);
        let host_slot_us = load(&self.host_slot_us);
        let cooldown_us = load(&self.cooldown_us);
        json!({
            "origin_requests": load(&self.requests), "status_2xx": load(&self.success),
            "status_206": load(&self.partial), "status_429": load(&self.limited),
            "status_4xx": load(&self.client_error), "status_5xx": load(&self.server_error),
            "ended_early": load(&self.early), "peak_conns": crate::transport::budget().peak(),
            "bytes_fetched": load(&self.fetched), "bytes_served": load(&self.served),
            "cold_bytes_written": load(&self.written), "ahead_s": ahead_s,
            "hot_bytes": hot_bytes,
            "origin_request_rate_wait_us": load(&self.request_rate_us),
            "origin_tcp_rate_wait_us": load(&self.tcp_rate_us),
            "origin_host_slot_wait_us": host_slot_us,
            "origin_cooldown_wait_us": cooldown_us,
            "origin_host_slot_wait_ms": host_slot_us as f64 / 1000.0,
            "origin_cooldown_wait_ms": cooldown_us as f64 / 1000.0,
            "origin_priority_wait_us": load(&self.priority_us),
            "origin_cancelled_before_send": load(&self.cancelled_before_send),
        })
    }
}

pub fn counters() -> &'static Counters {
    static COUNTERS: std::sync::OnceLock<Counters> = std::sync::OnceLock::new();
    COUNTERS.get_or_init(Counters::default)
}

pub fn served(bytes: u64) { counters().served.fetch_add(bytes, Ordering::Relaxed); }
pub fn written(bytes: u64) { counters().written.fetch_add(bytes, Ordering::Relaxed); }

pub struct Response(ureq::http::Response<ureq::Body>, u64, Instant, u64);

impl std::ops::Deref for Response {
    type Target = ureq::http::Response<ureq::Body>;
    fn deref(&self) -> &Self::Target { &self.0 }
}

impl Response {
    pub fn reader(&mut self) -> Reader<'_> {
        let expected = self.0.body().content_length();
        let (offset, started, request) = (self.1, self.2, self.3);
        Reader { body: self.0.body_mut().as_reader(), expected, received: 0, ended: false,
            offset, started, request }
    }
}

pub struct Reader<'body> {
    body: ureq::BodyReader<'body>,
    expected: Option<u64>,
    received: u64,
    ended: bool,
    offset: u64,
    started: Instant,
    request: u64,
}

impl Reader<'_> {
    fn done(&self, how: &str) {
        let ms = self.started.elapsed().as_secs_f64() * 1000.0;
        let mbps = if ms > 0.0 { self.received as f64 * 8.0 / ms / 1000.0 } else { 0.0 };
        eprintln!("nvp: origin-done offset={} got={} expected={} ms={ms:.0} mbps={mbps:.1} end={how} live_conns={} request={}",
            self.offset, self.received, self.expected.map(|e| e as i64).unwrap_or(-1),
            crate::transport::budget().live(), self.request);
    }
}

impl Drop for Reader<'_> {
    fn drop(&mut self) {
        // Dropped before the body ended: the caller abandoned the transfer
        // (seek, stale window) and the socket closes with bytes unread.
        if !self.ended {
            if self.expected.is_none_or(|expected| self.received < expected) {
                record(PlaybackEvent::Abandoned { request: self.request, received: self.received });
            }
            self.done("dropped");
        }
    }
}

impl Read for Reader<'_> {
    fn read(&mut self, output: &mut [u8]) -> std::io::Result<usize> {
        let result = self.body.read(output);
        if let Ok(amount) = result {
            if amount > 0 && self.received == 0 {
                record(PlaybackEvent::FirstByte { request: self.request,
                    ms: self.started.elapsed().as_millis() as u64 });
                eprintln!("nvp: origin-first-byte offset={} ttfb_ms={:.3} request={}",
                    self.offset, ms(self.started.elapsed()), self.request);
            }
            self.received += amount as u64;
            counters().fetched.fetch_add(amount as u64, Ordering::Relaxed);
        }
        if !output.is_empty() && !self.ended
            && (matches!(result, Ok(0)) || result.is_err()) {
            self.ended = true;
            let short = self.expected.is_some_and(|expected| self.received < expected);
            if short {
                counters().early.fetch_add(1, Ordering::Relaxed);
            }
            self.done(if result.is_err() { "error" } else if short { "short" } else { "eof" });
        }
        result
    }
}

pub fn request(request: ureq::RequestBuilder<ureq::typestate::WithoutBody>,
    offset: u64, length: u64) -> Result<Response, ureq::Error> {
    request_since(request, offset, length, Instant::now())
}

pub fn request_since(request: ureq::RequestBuilder<ureq::typestate::WithoutBody>,
    offset: u64, length: u64, requested_at: Instant) -> Result<Response, ureq::Error> {
    let started = Instant::now();
    let active = RequestScope::enter(requested_at, offset, length);
    let result = request.call();
    let finished = Instant::now();
    let trace = active.finish();
    let elapsed = finished.duration_since(started);
    let headers_ms = elapsed.as_millis() as u64;
    if let Ok(response) = &result { crate::origin::observe_provider_response_at(response, trace.offset); }
    let status = result.as_ref().map(|response| response.status().as_u16()).unwrap_or(0);
    let request = trace.id;
    let cancelled = result.is_err() && crate::transport::current_cancellation()
        .is_some_and(|owner| owner.cancelled());
    let counted = counters().complete(&trace, status, cancelled);
    let waits = trace.waits;
    let after_issue = trace.last_issue.map_or(-1.0, |at| ms(finished.saturating_duration_since(at)));
    eprintln!("nvp: origin-latency request={request} request_rate_wait_ms={:.3} tcp_rate_wait_ms={:.3} host_slot_wait_ms={:.3} cooldown_wait_ms={:.3} priority_wait_ms={:.3} issued={} cancelled_before_send={} elapsed_ms={:.3} after_issue_ms={after_issue:.3}",
        ms(waits.request_rate), ms(waits.tcp_rate), ms(waits.host_slot), ms(waits.cooldown),
        ms(waits.priority), u8::from(trace.last_issue.is_some()), u8::from(!counted), ms(elapsed));
    if counted {
        record(PlaybackEvent::Response { request, priority: crate::transport::priority(), status, headers_ms });
        eprintln!("nvp: origin offset={offset} length={length} status={status} ttfb_ms={:.3} live_conns={} request={request}",
            ms(elapsed), crate::transport::budget().live());
        // ureq's Display can contain the entire request URI, including credentials.
        if result.is_err() { eprintln!("nvp: origin-error offset={offset} request={request}"); }
    }
    result.map(|r| Response(r, offset, started, request))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wait_categories_accumulate_per_request_without_crossing_nested_calls() {
        let counters = Counters::default();
        let outer = RequestScope::enter(Instant::now(), 1, 2);
        origin_wait(OriginWait::RequestRate, Duration::from_micros(1_200));
        origin_wait(OriginWait::RequestRate, Duration::from_micros(130));
        let inner = RequestScope::enter(Instant::now(), 3, 4);
        origin_wait(OriginWait::HostSlot, Duration::from_micros(740));
        origin_withdrawn();
        let inner = inner.finish();
        assert!(inner.withdrawn && inner.last_issue.is_none());
        assert_eq!(inner.waits, WaitTimes { host_slot: Duration::from_micros(740), ..Default::default() });
        assert!(!counters.complete(&inner, 0, false));
        origin_wait(OriginWait::TcpRate, Duration::from_micros(4_201));
        origin_wait(OriginWait::Cooldown, Duration::from_micros(5_002));
        origin_wait(OriginWait::Priority, Duration::from_micros(310));
        issued();
        let outer = outer.finish();
        assert_ne!(outer.id, inner.id);
        assert!(!outer.withdrawn && outer.last_issue.is_some());
        assert!(outer.waits.host_slot.is_zero());
        assert!(counters.complete(&outer, 206, false));
        let stats = counters.snapshot(0.0, 0);
        assert_eq!(stats["origin_request_rate_wait_us"], 1_330);
        assert_eq!(stats["origin_tcp_rate_wait_us"], 4_201);
        assert_eq!(stats["origin_host_slot_wait_us"], 740);
        assert_eq!(stats["origin_cooldown_wait_us"], 5_002);
        assert_eq!(stats["origin_priority_wait_us"], 310);
        assert_eq!(stats["origin_cancelled_before_send"], 1);
        assert_eq!(stats["origin_requests"], 1);
        assert_eq!(stats["status_206"], 1);
        assert!(request_seek_fence().is_none());
        assert!(stats.as_object().unwrap().values().all(Value::is_number));
    }

    #[test]
    fn preadmission_and_cross_process_waits_reach_the_same_trace_exactly_once() {
        let counters = Counters::default();
        let admission = PreAdmission::begin();
        origin_wait(OriginWait::Cooldown, Duration::from_millis(970));
        let request = RequestScope::enter(Instant::now(), 22, 100);
        origin_wait(OriginWait::Cooldown, Duration::from_secs(30));
        origin_wait(OriginWait::HostSlot, Duration::from_micros(12_500));
        let trace = request.finish();
        assert_eq!(ms(trace.waits.cooldown), 30_970.0);
        assert!(counters.complete(&trace, 206, false));
        let next = RequestScope::enter(Instant::now(), 122, 200);
        assert_eq!(next.finish().waits, WaitTimes::default());
        drop(admission);
        let stats = counters.snapshot(0.0, 0);
        assert_eq!(stats["origin_cooldown_wait_us"], 30_970_000);
        assert_eq!(stats["origin_cooldown_wait_ms"], 30_970.0);
        assert_eq!(stats["origin_host_slot_wait_ms"], 12.5);
    }

    #[test]
    fn promotion_and_post_dispatch_cancellation_never_refund_a_start() {
        let counters = Counters::default();
        let promoted = RequestScope::enter(Instant::now(), 0, 100);
        origin_withdrawn();
        issued();
        assert!(counters.complete(&promoted.finish(), 200, false));
        let redirected = RequestScope::enter(Instant::now(), 0, 100);
        issued();
        origin_withdrawn();
        assert!(counters.complete(&redirected.finish(), 0, true));
        let cancelled = RequestScope::enter(Instant::now(), 0, 100);
        assert!(!counters.complete(&cancelled.finish(), 0, true));
        let transport_failure = RequestScope::enter(Instant::now(), 0, 100);
        assert!(counters.complete(&transport_failure.finish(), 0, false));
        let stats = counters.snapshot(0.0, 0);
        assert_eq!(stats["origin_requests"], 3);
        assert_eq!(stats["origin_cancelled_before_send"], 1);
        assert_eq!(stats["status_2xx"], 1);
        assert_eq!(stats["ended_early"], 0);
    }

    #[test]
    fn seek_between_dial_and_get_withdraws_only_the_old_call() {
        let policy = crate::origin::real_test_policy();
        let counters = Counters::default();
        let old = RequestScope::enter(Instant::now(), 0, 100);
        policy.acquire_with_pacing(42, 7, 9, true, false, false, 1, true, || false).unwrap();
        policy.commit_seek(42, crate::origin::new_seek_fence());
        assert!(!policy.is_superseded(43, 1));
        assert!(policy.is_superseded(42, 1));
        assert!(policy.acquire_with_pacing(42, 7, 9, false, false, false, 1, true, || false).is_err());
        assert!(!counters.complete(&old.finish(), 0, false));
        assert_eq!(policy.charged_connections(7), 1);
        let current = RequestScope::enter(Instant::now(), 100, 100);
        assert!(!policy.is_superseded(42, 1));
        policy.acquire_with_pacing(42, 7, 9, false, false, false, 1, true, || false).unwrap();
        issued();
        assert!(counters.complete(&current.finish(), 206, false));
        let stats = counters.snapshot(0.0, 0);
        assert_eq!(stats["origin_cancelled_before_send"], 1);
        assert_eq!(stats["origin_requests"], 1);
    }

    #[test]
    fn useful_delivery_excludes_metadata_and_counts_overlapping_lanes_once() {
        let mut sample = MediaDelivery::default();
        let primary = Arc::new(Region::new(0, 1000, false));
        let helper = Arc::new(Region::supply_partition(100, 500));
        let metadata = Arc::new(Region::new(0, 1000, true));
        let speculative = Arc::new(Region::new(800, 1000, false));
        let lanes = [primary.clone(), helper.clone(), metadata.clone(), speculative.clone()];
        assert_eq!(sample.observe(0, 1, 0, &lanes), None);
        primary.publish(0, &[1; 150]);
        helper.publish(100, &[2; 100]);
        metadata.publish(0, &[3; 200]);
        speculative.publish(800, &[4; 200]);
        assert_eq!(sample.observe(250, 1, 10, &lanes), None);
        assert_eq!(sample.observe(2000, 1, 50, &lanes), Some(800)); // 200 bytes, 2 s
        primary.publish(150, &[5; 10]);
        assert_eq!(sample.observe(4000, 2, 0, &lanes), None, "seek");
        assert_eq!(sample.observe(10000, 2, 0, &lanes), None, "sleep");
    }

    #[test]
    fn quiet_active_and_parked_sockets_are_different_and_samples_retain_no_rings() {
        let mut sample = MediaDelivery::default();
        let lane = Arc::new(Region::new(0, 500, false));
        let weak = Arc::downgrade(&lane);
        let observe = |sample: &mut MediaDelivery, at| sample.observe(at, 1, 0, std::slice::from_ref(&lane));
        assert_eq!(observe(&mut sample, 0), None);
        assert_eq!(observe(&mut sample, 2000), Some(0));
        lane.publish(0, &[8; 100]);
        assert_eq!(observe(&mut sample, 4000), Some(400));
        lane.forget_speed();
        assert_eq!(observe(&mut sample, 6000), None);
        lane.cancel.cancel();
        assert_eq!(observe(&mut sample, 8000), None);
        drop(lane);
        assert!(weak.upgrade().is_none());
    }

    #[test]
    fn status_counts_are_cumulative_and_overlap_correctly() {
        let counters = Counters::default();
        for status in [200, 206, 429, 404, 503, 0] { counters.response(status); }
        let stats = counters.snapshot(120.0, 4096);
        for (name, expected) in [("origin_requests", 6), ("status_2xx", 2),
            ("status_206", 1), ("status_429", 1), ("status_4xx", 2), ("status_5xx", 1)] {
            assert_eq!(stats[name], expected);
        }
        assert_eq!(stats["ahead_s"], 120.0);
        assert_eq!(stats["hot_bytes"], 4096);
    }
}
