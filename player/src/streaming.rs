use crate::transport::Cancellation;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

const RING_BYTES: usize = 2 * 1048576;

struct Ring {
    start: u64,
    end: u64,
    bytes: Vec<u8>,
    speed: Speed,
}

/// Bytes per second over the last full second this socket was free to read.
#[derive(Default)]
struct Speed {
    mark: Option<(u64, u64)>,
    last: Option<u64>,
}

impl Speed {
    fn note(&mut self, now: u64, position: u64) {
        match self.mark {
            Some((at, from)) if now.saturating_sub(at) >= 1_000 => {
                self.last = Some((position - from).saturating_mul(1_000) / (now - at));
                self.mark = Some((now, position));
            }
            None => self.mark = Some((now, position)),
            _ => {}
        }
    }
}

pub struct Region {
    pub start: u64,
    pub limit: AtomicU64,
    /// A demand-assist split is an ownership boundary. Reusing a nearby
    /// stream must never extend it into the other connection's bytes.
    pub partition_end: AtomicU64,
    pub supply_assist: bool,
    pub position: AtomicU64,
    pub demand_end: AtomicU64,
    pub cancel: Arc<Cancellation>,
    pub metadata: bool,
    pub read_ahead_waiting: AtomicBool,
    pub awaiting_demand: AtomicBool,
    /// Last time (origin::now_ms) a client read landed in this stream's
    /// range. A playback stream left behind the playhead with no reader is
    /// closed instead of pumping on toward the cursor.
    pub last_use: AtomicU64,
    /// Previous (time, position) seen by the diagnostic rate sample.
    sampled: Mutex<Option<(u64, u64)>>,
    ring: Mutex<Ring>,
    error: Mutex<Option<&'static str>>,
}

impl Region {
    pub fn new(start: u64, total: u64, metadata: bool) -> Self {
        Self { start, limit: AtomicU64::new(total), partition_end: AtomicU64::new(u64::MAX), supply_assist: false, position: AtomicU64::new(start),
            demand_end: AtomicU64::new(start),
            cancel: Arc::new(Cancellation::default()), metadata,
            read_ahead_waiting: AtomicBool::new(false),
            awaiting_demand: AtomicBool::new(false),
            last_use: AtomicU64::new(crate::origin::now_ms()),
            sampled: Mutex::new(None),
            ring: Mutex::new(Ring { start, end: start, bytes: vec![0; RING_BYTES], speed: Speed::default() }),
            error: Mutex::new(None) }
    }

    pub fn supply_partition(start: u64, end: u64) -> Self {
        let mut region = Self::new(start, end, false);
        region.supply_assist = true;
        region.partition_end.store(end, Ordering::Relaxed);
        region.demand_end.store(end, Ordering::Relaxed);
        region
    }

    /// Bytes per second since the previous sample: `None` on the first call
    /// and after a gap too long to describe one stall. Under a second a few
    /// chunks decide the result, so the earlier sample stays the baseline.
    pub fn sample_rate(&self, now: u64, position: u64) -> Option<u64> {
        let mut sampled = self.sampled.lock().expect("lane sample");
        if sampled.is_some_and(|(at, _)| now >= at && now - at < 1_000) { return None; }
        let (at, from) = sampled.replace((now, position))?;
        let elapsed = now.checked_sub(at).filter(|ms| *ms <= 5_000)?;
        Some(position.saturating_sub(from).saturating_mul(1000) / elapsed)
    }

    /// How fast this connection delivers right now, `None` in its first second.
    /// A socket that has gone quiet since its last full second reads as slow.
    pub fn speed(&self, now: u64) -> Option<u64> {
        let ring = self.ring.lock().expect("stream ring");
        match ring.speed.mark {
            Some((at, from)) if now.saturating_sub(at) >= 1_000 =>
                Some((ring.end - from).saturating_mul(1_000) / (now - at)),
            _ => ring.speed.last,
        }
    }

    /// We chose not to read, which says nothing about the connection.
    pub fn forget_speed(&self) {
        self.ring.lock().expect("stream ring").speed = Speed::default();
    }

    pub fn pending(&self, offset: u64) -> bool {
        self.pending_window(offset, RING_BYTES as u64)
    }

    /// Reuse test for a seek inside the open stream's forward window. The
    /// ring still serves any resident bytes; beyond it the window is time
    /// based (120 s of measured bitrate), clamped up to one ring so startup
    /// with an unknown bitrate keeps today's cut-through allowance.
    pub fn pending_window(&self, offset: u64, ahead: u64) -> bool {
        let ring = self.ring.lock().expect("stream ring");
        if offset < ring.start { return false; }
        if offset < ring.end { return true; }
        // A split may be published before the old limit is shortened. Only
        // the owner of the half-open partition may promise a missing byte.
        self.can_deliver() && offset < self.owned_end()
            && (self.supply_assist || self.metadata ||
                offset <= ring.end.saturating_add(ahead.max(RING_BYTES as u64)))
    }

    fn can_deliver(&self) -> bool {
        !self.cancel.cancelled() && self.error().is_none()
            && !self.read_ahead_waiting.load(Ordering::Acquire)
            && !self.awaiting_demand.load(Ordering::Acquire)
    }

    fn owned_end(&self) -> u64 {
        self.limit.load(Ordering::Acquire).min(self.partition_end.load(Ordering::Acquire))
    }

    /// Optional reads yield to the part of this body actually being filled.
    /// An open-ended GET does not own every distant hover for the whole film.
    pub(crate) fn filling(&self, start: u64, end: u64) -> bool {
        if start >= end || !self.can_deliver() { return false; }
        let next = self.position.load(Ordering::Acquire);
        let mut stop = self.owned_end();
        if !self.metadata && !self.supply_assist {
            stop = stop.min(next.saturating_add(RING_BYTES as u64)
                .max(self.demand_end.load(Ordering::Acquire)));
        }
        next < stop && start < stop && next < end
    }

    pub fn publish(&self, offset: u64, input: &[u8]) {
        let mut ring = self.ring.lock().expect("stream ring");
        // A read already in flight at a split can finish late. Never publish
        // its neighbour's bytes or move the contiguous frontier backwards.
        let end = offset.saturating_add(input.len() as u64).min(self.owned_end());
        if self.cancel.cancelled() || end <= ring.end || end <= offset { return; }
        if offset > ring.end {
            ring.start = offset;
            ring.speed = Speed::default();
        }
        let start = offset.max(ring.end).max(end.saturating_sub(RING_BYTES as u64));
        let input = &input[(start - offset) as usize..(end - offset) as usize];
        let index = ((start - self.start) % RING_BYTES as u64) as usize;
        let first = input.len().min(RING_BYTES - index);
        ring.bytes[index..index + first].copy_from_slice(&input[..first]);
        if first < input.len() { ring.bytes[..input.len() - first].copy_from_slice(&input[first..]); }
        ring.end = end;
        ring.start = ring.start.max(end.saturating_sub(RING_BYTES as u64));
        ring.speed.note(crate::origin::now_ms(), end);
        self.position.store(ring.end, Ordering::Release);
        self.read_ahead_waiting.store(false, Ordering::Release);
    }

    pub fn read(&self, offset: u64, output: &mut [u8]) -> usize {
        let ring = self.ring.lock().expect("stream ring");
        if offset < ring.start || offset >= ring.end { return 0; }
        let amount = output.len().min((ring.end - offset) as usize);
        let index = ((offset - self.start) % RING_BYTES as u64) as usize;
        let first = amount.min(RING_BYTES - index);
        output[..first].copy_from_slice(&ring.bytes[index..index + first]);
        if first < amount { output[first..amount].copy_from_slice(&ring.bytes[..amount - first]); }
        amount
    }

    pub fn fail(&self, reason: &'static str) { *self.error.lock().expect("stream error") = Some(reason); }
    pub fn error(&self) -> Option<&'static str> { *self.error.lock().expect("stream error") }
}

#[derive(Default)]
pub struct Streams { pub regions: Mutex<Vec<Arc<Region>>> }

impl Streams {
    pub fn cancel(&self, metadata: bool) {
        // Detach first. Socket shutdown can wait for an in-flight read and
        // must never hold the table needed for resident playback or a seek.
        let mut retired = Vec::new();
        {
            let mut regions = self.regions.lock().expect("origin streams");
            regions.retain(|region| {
                if metadata || !region.metadata {
                    retired.push(region.clone());
                    false
                } else { !region.cancel.cancelled() }
            });
        }
        for region in retired { region.cancel.cancel(); }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn split_owns_a_half_open_range_even_before_the_old_limit_changes() {
        let primary = Region::new(0, 100, false);
        primary.publish(0, &[1; 8]);
        primary.partition_end.store(12, Ordering::Release);
        assert!(primary.pending(11));
        assert!(!primary.pending_window(12, 1000));
        assert!(primary.filling(11, 12));
        assert!(!primary.filling(12, 20));
        primary.publish(8, &[2; 8]);
        assert_eq!(primary.position.load(Ordering::Acquire), 12);
        assert_eq!(primary.read(12, &mut [0; 1]), 0);
        let helper = Region::supply_partition(12, 12 + 4 * RING_BYTES as u64);
        assert!(helper.pending(12 + 3 * RING_BYTES as u64));
        assert!(!helper.filling(0, 12));
        assert!(helper.filling(0, 13));
        let end = helper.partition_end.load(Ordering::Acquire);
        assert!(!helper.filling(end, end + 1));
        assert!(!helper.filling(13, 13));
        helper.cancel.cancel();
        assert!(!helper.filling(12, 13));
        helper.publish(12, &[4]);
        assert_eq!(helper.read(12, &mut [0]), 0);
    }

    #[test]
    fn optional_reads_yield_only_to_live_nearby_or_explicitly_requested_bytes() {
        let region = Region::new(100, 1 << 30, false);
        let distant = 4 * RING_BYTES as u64;
        assert!(region.filling(99, 101));
        assert!(!region.filling(distant, distant + 1));
        region.demand_end.store(distant + 1, Ordering::Release);
        assert!(region.filling(distant, distant + 1));
        region.awaiting_demand.store(true, Ordering::Release);
        assert!(!region.filling(101, 102));
        region.awaiting_demand.store(false, Ordering::Release);
        region.fail("fixture failure");
        assert!(!region.filling(101, 102));
    }

    #[test]
    fn overlapping_publications_never_rewind_or_invent_resident_bytes() {
        let region = Region::new(10, 100, false);
        region.publish(10, &[1, 2, 3]);
        region.publish(11, &[9, 9, 4]);
        region.publish(10, &[0, 0]);
        let mut bytes = [0; 4];
        assert_eq!(region.read(10, &mut bytes), 4);
        assert_eq!(bytes, [1, 2, 3, 4]);
        region.publish(30, &[5]);
        assert_eq!(region.read(29, &mut bytes), 0);
        assert_eq!(region.read(30, &mut bytes), 1);
        assert_eq!(bytes[0], 5);
    }

    #[test]
    fn cancelling_media_detaches_only_matching_lanes_and_preserves_resident_bytes() {
        let streams = Streams::default();
        let media = Arc::new(Region::supply_partition(10, 20));
        let header = Arc::new(Region::new(0, 10, true));
        media.publish(10, &[7]);
        streams.regions.lock().unwrap().extend([media.clone(), header.clone()]);
        streams.cancel(false);
        assert!(media.cancel.cancelled());
        assert!(!media.pending(11));
        assert!(media.pending(10));
        assert!(!header.cancel.cancelled());
        assert_eq!(streams.regions.lock().unwrap().len(), 1);
        streams.cancel(true);
        streams.cancel(true);
        assert!(header.cancel.cancelled());
        assert!(streams.regions.lock().unwrap().is_empty());
    }

    #[test]
    fn queued_read_ahead_serves_resident_bytes_but_never_owns_missing_foreground_bytes() {
        let region = Region::new(40 * 1048576, 128 * 1048576, false);
        region.publish(region.start, &[7; 65536]);
        let position = region.position.load(Ordering::Acquire);
        region.read_ahead_waiting.store(true, Ordering::Release);
        assert!(region.pending(region.start));
        assert!(region.pending_window(region.start, 16 * 1048576));
        assert!(!region.pending(position));
        assert!(!region.pending_window(position, 16 * 1048576));
        region.publish(position, &[8; 65536]);
        assert!(!region.read_ahead_waiting.load(Ordering::Acquire));
        assert!(region.pending(position + 65536));
    }


    #[test]
    fn speed_covers_the_last_second_and_ignores_our_own_pauses() {
        let mut speed = Speed::default();
        speed.note(1_000, 0);
        speed.note(1_900, 9_000);
        assert_eq!(speed.last, None);
        speed.note(2_000, 10_000);
        assert_eq!(speed.last, Some(10_000));
        speed.note(3_000, 50_000);
        assert_eq!(speed.last, Some(40_000));
        let region = Region::new(0, 1 << 30, false);
        region.publish(0, &[1; 1000]);
        let now = crate::origin::now_ms();
        assert_eq!(region.speed(now), None);
        assert_eq!(region.speed(now + 5_000), Some(0), "a quiet socket is a slow one");
        region.forget_speed();
        assert_eq!(region.speed(now + 5_000), None);
    }

    #[test]
    fn forward_window_reuses_an_open_stream_but_not_behind_or_far_ahead() {
        let start = 4 << 20;
        let region = Region::new(start, 10_000_000_000, false);
        region.publish(start, &vec![1u8; 65536]);
        let position = region.position.load(Ordering::Relaxed);
        assert!(region.pending_window(position + 120_000_000, 120_000_000));
        assert!(!region.pending_window(position + 121_000_000, 120_000_000));
        assert!(!region.pending_window(start.saturating_sub(1), 120_000_000));
        assert!(region.pending_window(position + RING_BYTES as u64, 1));
        assert!(!region.pending_window(position + RING_BYTES as u64 + 1, 1));
    }

    #[test]
    fn ring_serves_cut_through_and_wraps_without_allocating() {
        let region = Region::new(143569, 10_000_000, false);
        let capacity = region.ring.lock().unwrap().bytes.capacity();
        let chunk = vec![7; 65536];
        for index in 0..40 { region.publish(region.start + index * 65536, &chunk); }
        let mut output = [0; 65536];
        assert_eq!(region.read(region.start, &mut output), 0);
        assert!(!region.pending(region.start));
        assert_eq!(region.read(region.start + 39 * 65536, &mut output), 65536);
        assert!(output.iter().all(|byte| *byte == 7));
        assert_eq!(region.ring.lock().unwrap().bytes.capacity(), capacity);
        assert!(!region.pending(10_000_000));
        region.cancel.cancel();
        assert!(!region.pending(region.position.load(Ordering::Relaxed)));
        assert!(region.pending(region.position.load(Ordering::Relaxed) - 1));
    }
}
