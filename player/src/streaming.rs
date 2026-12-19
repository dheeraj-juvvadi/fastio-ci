use crate::transport::Cancellation;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

const RING_BYTES: usize = 2 * 1048576;

struct Ring {
    start: u64,
    end: u64,
    bytes: Vec<u8>,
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
            ring: Mutex::new(Ring { start, end: start, bytes: vec![0; RING_BYTES] }),
            error: Mutex::new(None) }
    }

    pub fn supply_partition(start: u64, end: u64) -> Self {
        let mut region = Self::new(start, end, false);
        region.supply_assist = true;
        region.partition_end.store(end, Ordering::Relaxed);
        region.demand_end.store(end, Ordering::Relaxed);
        region
    }

    pub fn pending(&self, offset: u64) -> bool {
        let ring = self.ring.lock().expect("stream ring");
        (offset >= ring.start && offset < ring.end)
            || (!self.cancel.cancelled() && self.error().is_none() && offset >= ring.start
            && !self.read_ahead_waiting.load(Ordering::Acquire)
            && offset < self.limit.load(Ordering::Acquire)
            && offset <= ring.end.saturating_add(RING_BYTES as u64))
    }

    /// Reuse test for a seek inside the open stream's forward window. The
    /// ring still serves any resident bytes; beyond it the window is time
    /// based (120 s of measured bitrate), clamped up to one ring so startup
    /// with an unknown bitrate keeps today's cut-through allowance.
    pub fn pending_window(&self, offset: u64, ahead: u64) -> bool {
        let ring = self.ring.lock().expect("stream ring");
        (offset >= ring.start && offset < ring.end)
            || (!self.cancel.cancelled() && self.error().is_none() && offset >= ring.start
            && !self.read_ahead_waiting.load(Ordering::Acquire)
            && offset < self.limit.load(Ordering::Acquire)
            && offset <= ring.end.saturating_add(ahead.max(RING_BYTES as u64)))
    }

    pub fn publish(&self, offset: u64, input: &[u8]) {
        let mut ring = self.ring.lock().expect("stream ring");
        let index = ((offset - self.start) % RING_BYTES as u64) as usize;
        let first = input.len().min(RING_BYTES - index);
        ring.bytes[index..index + first].copy_from_slice(&input[..first]);
        if first < input.len() { ring.bytes[..input.len() - first].copy_from_slice(&input[first..]); }
        ring.end = offset + input.len() as u64;
        ring.start = self.start.max(ring.end.saturating_sub(RING_BYTES as u64));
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
        let mut regions = self.regions.lock().expect("origin streams");
        for region in regions.iter().filter(|region| metadata || !region.metadata) {
            region.cancel.cancel();
        }
        regions.retain(|region| !region.cancel.cancelled());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
