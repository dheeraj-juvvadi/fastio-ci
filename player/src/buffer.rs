//! Reduce the existing playback lead only after a sustained fast fill.
//! All inputs belong to the current title. No probes or extra range jobs.

use super::{bytes_for_seconds, demand_ahead_bytes, demand_ahead_seconds, SeekIndex, BLOCK};
use crate::streaming::Region;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Weak};

/// A single sample of a running primary body. Process counters include
/// metadata, thumbnails, passive readers and other titles, so they cannot
/// establish that this body can refill the playback buffer.
#[derive(Default)]
pub(super) struct FillRate {
    stream: Weak<Region>,
    epoch: u64,
    start: Option<(u64, u64)>,
    bytes_per_second: Option<u64>,
}

impl FillRate {
    fn observe(
        &mut self,
        region: &Arc<Region>,
        epoch: u64,
        now_ms: u64,
        position: u64,
        parked: bool,
    ) -> Option<u64> {
        let stream = Arc::downgrade(region);
        if self.epoch != epoch || !self.stream.ptr_eq(&stream) || position <= region.start {
            *self = Self {
                stream,
                epoch,
                ..Self::default()
            };
        }
        // A full pump measures the decoder's consumption. Keep the last
        // proved rate, but never charge it for time waiting on the decoder.
        if position <= region.start || parked {
            self.start = None;
            return self.bytes_per_second;
        }
        let (since, first) = *self.start.get_or_insert((now_ms, position));
        let elapsed = now_ms.saturating_sub(since);
        if elapsed >= 2_000 {
            self.start = Some((now_ms, position));
            // A delayed tick after sleep is not a measurement.
            self.bytes_per_second = (elapsed <= 5_000 && position >= first)
                .then(|| (position - first).saturating_mul(1000) / elapsed);
        }
        self.bytes_per_second
    }
}

impl super::Shared {
    /// Run on the existing half-second control tick, never per packet.
    /// Keep the larger watch window for speculative admission. A smaller
    /// playback target is not permission to start a grid or a prediction.
    pub(super) fn update_playback_cap(
        &self,
        sample: &mut FillRate,
        now: u64,
        cursor: u64,
        buffered: f64,
        watch_blocks: Option<u64>,
    ) {
        let epoch = self.epoch.load(Ordering::Acquire);
        let (clean_ms, last) = {
            let progress = self.watch_progress.lock().expect("watch progress");
            (progress.clean_ms(now), progress.last)
        };
        let report = *self.player_reserve.lock().expect("player reserve");
        // Never expand a previously reduced lead just because the player
        // paused or stopped reporting. A real seek resets the cap directly.
        if last.is_none_or(|(at, _)| now.saturating_sub(at) > 5_000)
            || report.is_some_and(|r| {
                r.paused
                    || r.seeking
                    || r.epoch != epoch
                    || now.saturating_sub(r.observed_ms) > 5_000
            })
        {
            *sample = FillRate::default();
            return;
        }
        let eligible = watch_blocks.is_some()
            && self.startup.frame_seen()
            && clean_ms >= 20_000
            && now >= self.settle_until.load(Ordering::Relaxed)
            && buffered >= 4.0
            && report.is_none_or(|r| r.ahead.is_some_and(|seconds| seconds >= 4.0))
            && !self.throttled()
            && self.origin_reason.lock().expect("origin reason").is_none()
            && crate::origin::policy_for(self.scope).wait_remaining(self.scope, None)
                == (None, None);
        let primary = eligible
            .then(|| {
                let regions = self.streams.regions.lock().expect("origin streams");
                let mut active = regions.iter().filter(|r| {
                    !r.metadata
                        && !r.cancel.cancelled()
                        && r.error().is_none()
                        && r.position.load(Ordering::Acquire) < r.limit.load(Ordering::Acquire)
                });
                let first = active.next()?;
                (active.next().is_none()
                    && first.start <= cursor
                    && first.position.load(Ordering::Acquire) >= cursor
                    && first.partition_end.load(Ordering::Acquire) == u64::MAX
                    && !first.supply_assist
                    && !first.read_ahead_waiting.load(Ordering::Acquire)
                    && !first.awaiting_demand.load(Ordering::Acquire))
                .then(|| first.clone())
            })
            .flatten();
        let mut cap = u64::MAX;
        if let Some(region) = primary {
            let position = region.position.load(Ordering::Acquire);
            let target = self
                .pump_target(cursor, watch_blocks)
                .max(region.demand_end.load(Ordering::Acquire));
            let rate = sample.observe(&region, epoch, now, position, position >= target);
            let bitrate = self.seed.load(Ordering::Relaxed);
            let index = self.index.lock().expect("index").clone();
            let lead = playback_lead(bitrate, clean_ms, rate, index.as_deref(), cursor);
            if lead < demand_ahead_bytes(bitrate, clean_ms) {
                cap = lead;
            }
        } else {
            *sample = FillRate::default();
        }
        if self.epoch.load(Ordering::Acquire) == epoch {
            self.playback_cap.store(cap, Ordering::Relaxed);
        }
    }
}

/// Estimate the reserve needed before each upcoming scene. Preserve the
/// existing full byte allowance on a tight or unmeasured link. Aim for at
/// least 16 seconds on a fast link, within the earned byte ceiling.
fn playback_lead(
    bitrate: u64,
    clean_ms: u64,
    bytes_per_second: Option<u64>,
    index: Option<&SeekIndex>,
    cursor: u64,
) -> u64 {
    let earned = demand_ahead_bytes(bitrate, clean_ms);
    let Some(rate) = bytes_per_second else {
        return earned;
    };
    let average = bytes_for_seconds(bitrate, 1);
    if average == 0 || rate < average.saturating_add(average.div_ceil(2)) {
        return earned;
    }
    let reserve = if rate >= average.saturating_mul(2) {
        16
    } else {
        24
    };
    let horizon = demand_ahead_seconds(clean_ms);
    if horizon <= reserve {
        return earned;
    }
    let Some(index) = index.filter(|index| index.len() >= 2 && cursor < index.total) else {
        return bytes_for_seconds(bitrate, reserve).clamp(BLOCK, earned);
    };
    let time = index.media_time_at_byte(cursor);
    // Keep the cluster covering each endpoint. Look only as far as the
    // earned time window (at most 60 s). Discount measured delivery by 25%
    // for jitter and retain the largest deficit, including short VBR peaks.
    let supply = rate.saturating_sub(rate.div_ceil(4));
    let mut needed = BLOCK;
    for seconds in reserve..=horizon {
        let end = index.byte_after(time + seconds as f64);
        let delivered = supply.saturating_mul(seconds - reserve);
        needed = needed.max(end.saturating_sub(cursor).saturating_sub(delivered));
        if needed >= earned {
            return earned;
        }
    }
    needed
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slow_or_unknown_supply_never_loses_earned_reserve() {
        let bps = 8 * BLOCK;
        for ms in [0, 9_999, 10_000, 30_000, 49_999, 50_000, 119_999, 120_000] {
            for rate in [None, Some(0), Some(BLOCK), Some(BLOCK * 3 / 2 - 1)] {
                assert_eq!(
                    playback_lead(bps, ms, rate, None, 0),
                    demand_ahead_bytes(bps, ms)
                );
            }
        }
        let lead = |ms, rate| playback_lead(bps, ms, Some(rate), None, 0);
        assert_eq!(lead(0, 30 * BLOCK), BLOCK);
        assert_eq!(lead(30_000, 30 * BLOCK), 8 * BLOCK);
        assert_eq!(lead(120_000, BLOCK * 3 / 2), 24 * BLOCK);
        assert_eq!(lead(120_000, 2 * BLOCK), 16 * BLOCK);
        assert_eq!(lead(120_000, u64::MAX), 16 * BLOCK);
    }

    #[test]
    fn cue_map_builds_reserve_before_a_short_peak_and_releases_it_afterwards() {
        // The first 20 seconds are quiet. A four-second scene then needs
        // 20 MiB. The measured 2 MiB/s supply is discounted to 1.5 MiB/s.
        let index = SeekIndex {
            times: (0..=100).map(f64::from).collect(),
            bytes: (0..=100u64)
                .map(|second| (second + 4 * second.saturating_sub(20).min(4)) * BLOCK)
                .collect(),
            total: 116 * BLOCK,
            duration_s: Some(100.0),
        };
        let lead =
            |cursor| playback_lead(8 * BLOCK, 120_000, Some(2 * BLOCK), Some(&index), cursor);
        assert_eq!(
            lead(0),
            28 * BLOCK,
            "40 MiB required by 24 s, 12 MiB can still arrive"
        );
        assert_eq!(
            lead(8 * BLOCK),
            32 * BLOCK,
            "the peak is inside the reserve"
        );
        assert_eq!(lead(40 * BLOCK), 16 * BLOCK);
        assert_eq!(lead(40 * BLOCK + BLOCK / 2), 16 * BLOCK + BLOCK / 2);
    }

    #[test]
    fn extreme_cues_and_rates_never_increase_the_old_byte_ceiling() {
        let sparse = SeekIndex {
            times: vec![0.0, 120.0],
            bytes: vec![0, 1 << 40],
            total: 1 << 41,
            duration_s: Some(240.0),
        };
        for bitrate in [0, 1, 8_000_000, 85_000_000, u64::MAX] {
            for clean_ms in [0, 20_000, 50_000, 120_000, u64::MAX] {
                let earned = demand_ahead_bytes(bitrate, clean_ms);
                for cursor in [0, 1 << 40, sparse.total - 1, u64::MAX] {
                    let lead =
                        playback_lead(bitrate, clean_ms, Some(u64::MAX), Some(&sparse), cursor);
                    assert!((BLOCK..=earned).contains(&lead));
                }
            }
        }
        assert_eq!(
            playback_lead(8 * BLOCK, 50_000, Some(2 * BLOCK), Some(&sparse), 0),
            32 * BLOCK
        );
    }

    #[test]
    fn delivery_proof_excludes_queue_time_parking_old_bodies_and_clock_gaps() {
        let a = Arc::new(Region::new(0, 128 * BLOCK, false));
        let b = Arc::new(Region::new(0, 128 * BLOCK, false));
        let mut rate = FillRate::default();
        assert_eq!(rate.observe(&a, 1, 0, 0, false), None);
        assert_eq!(rate.observe(&a, 1, 8_000, BLOCK, false), None);
        assert_eq!(rate.observe(&a, 1, 9_999, 5 * BLOCK, false), None);
        assert_eq!(
            rate.observe(&a, 1, 10_000, 5 * BLOCK, false),
            Some(2 * BLOCK)
        );
        assert_eq!(
            rate.observe(&a, 1, 13_000, 6 * BLOCK, true),
            Some(2 * BLOCK)
        );
        assert_eq!(
            rate.observe(&a, 1, 20_000, 6 * BLOCK, false),
            Some(2 * BLOCK)
        );
        assert_eq!(
            rate.observe(&a, 1, 22_000, 7 * BLOCK, false),
            Some(BLOCK / 2)
        );
        assert_eq!(rate.observe(&a, 2, 23_000, 8 * BLOCK, false), None);
        assert_eq!(rate.observe(&b, 2, 25_000, 18 * BLOCK, false), None);
        assert_eq!(rate.observe(&b, 2, 31_000, 30 * BLOCK, false), None);
    }
}
