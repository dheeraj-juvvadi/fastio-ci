//! Size playback reserves and predict a shortage from the active title's
//! media, delivery and player observations. These calculations do no I/O.

use super::{
    bytes_for_seconds, demand_ahead_bytes, demand_ahead_seconds, SeekIndex, BLOCK, DISK_HEAD_BYTES,
};
use crate::streaming::Region;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Weak};

const REMUX_BPS: u64 = 48_000_000;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) enum AssistLink {
    #[default]
    Unknown,
    Shared,
    Independent,
}

/// Compare simultaneous body progress with the last unsplit primary
/// measurement. Positions are bytes, rates are bytes/s. The first helper
/// byte starts the clock so DNS, admission and setup cannot look like loss.
#[derive(Clone, Copy, Default)]
pub(super) struct AssistProbe {
    before: u64,
    required: u64,
    mark: Option<(u64, u64, u64)>,
    independent: Option<(u64, u64)>,
}

impl AssistProbe {
    pub(super) fn new(before: u64, required: u64) -> Self {
        Self {
            before,
            required,
            mark: None,
            independent: None,
        }
    }

    pub(super) fn reset(&mut self) {
        self.mark = None;
        self.independent = None;
    }

    /// Only a recent simultaneous measurement can justify a third socket.
    /// A proof inherited across a partition boundary alone is insufficient.
    pub(super) fn pair_rate(self, now: u64) -> Option<u64> {
        let (at, rate) = self.independent?;
        (now.checked_sub(at)? <= 2_000).then_some(rate)
    }

    pub(super) fn payload(
        &mut self,
        now: u64,
        primary: u64,
        start: u64,
        helper: u64,
    ) -> AssistLink {
        if helper <= start || self.before == 0 || self.required == 0 {
            self.reset();
            return AssistLink::Unknown;
        }
        let current = Some((now, primary, helper));
        let Some((at, first, second)) = self.mark else {
            self.mark = current;
            return AssistLink::Unknown;
        };
        let elapsed = now.saturating_sub(at);
        if now < at || elapsed > 2_000 || primary < first || helper < second {
            self.mark = current;
            self.independent = None;
            return AssistLink::Unknown;
        }
        if elapsed < 500 {
            return AssistLink::Unknown;
        }
        let main = primary - first;
        let extra = helper - second;
        // Keep the baseline until both sockets have supplied a useful
        // sample. At 80 kB/s a half-second tick only has 40 kB. Resetting
        // here would permanently hide both contention and independence.
        // The two-second expiry above still rejects gaps and stalls.
        if main < 64 * 1024 || extra < 64 * 1024 {
            return AssistLink::Unknown;
        }
        self.mark = current;
        self.independent = None;
        let rate = |bytes: u64| u128::from(bytes) * 1_000 / u128::from(elapsed);
        let main = rate(main);
        let extra = rate(extra);
        let before = u128::from(self.before);
        let total = main + extra;
        // A collapse on both sockets can be a new upstream dip. Only a
        // redistribution of the old rate justifies a route-wide cooldown.
        if main * 100 <= before * 72
            && extra * 100 >= before * 15
            && total * 100 >= before * 85
            && total * 100 <= before * 112
            && total < u128::from(self.required)
        {
            AssistLink::Shared
        } else if main * 100 >= before * 75
            && extra * 100 >= before * 35
            && total * 100 >= before * 130
        {
            self.independent = Some((now, total.min(u128::from(u64::MAX)) as u64));
            AssistLink::Independent
        } else {
            AssistLink::Unknown
        }
    }

    #[cfg(test)]
    pub(super) fn observe(&mut self, now: u64, primary: u64, helper: u64) -> bool {
        self.payload(now, primary, 0, helper) == AssistLink::Shared
    }
}

/// One observation per distinct player heartbeat. The pump clears this
/// baseline on every voluntary wait, body change and retry. A blocked body
/// read, including the very first one after the headers, remains observable.
#[derive(Default)]
pub(super) struct Drain {
    previous: Option<(u64, u64, u64, f64)>,
    forecast: Option<Shortfall>,
    consecutive: bool,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct Shortfall {
    pub(super) rate: f64,
    pub(super) tail_bytes: u64,
}

/// The first picture has no playback clock yet. Compare only payload
/// from the same unparked 206. An unknown duration permits a conservative
/// trickle test, never a bitrate inferred from a speculative file size.
pub(super) fn opening_shortfall(
    measured: f64,
    recent: Option<u64>,
    bitrate: Option<u64>,
    setup_ms: u64,
) -> Option<Shortfall> {
    let threshold = bitrate.map_or(2_500_000.0, |bps| bps as f64 / 8.0 * 0.90);
    if measured >= threshold || recent.is_some_and(|rate| rate as f64 >= threshold) {
        return None;
    }
    // At 80 kB/s a normal 10 MiB stride strands the first useful helper
    // byte for over two minutes. Keep just setup plus a concurrent sample
    // on the old socket, with room for an in-flight read.
    let overlap_ms = setup_ms.clamp(500, 2_500) + 2_000;
    let tail_bytes = ((measured * overlap_ms as f64 / 1_000.0) as u64).max(128 * 1024);
    Some(Shortfall { rate: measured, tail_bytes })
}

impl Shortfall {
    /// An open-ended primary cannot be pooled at an internal byte fence.
    /// Size the first bounded helper to cover the primary's useful tail
    /// plus a cold replacement and one concurrent measurement. The caller
    /// still clips the reservation to the forward lead and local storage.
    pub(super) fn helper_bytes(self, stride: u64, setup_ms: u64) -> u64 {
        let cold = setup_ms.clamp(1_000, 5_000) as f64 / 1_000.0;
        let cover = self
            .tail_bytes
            .saturating_add((self.rate * (cold + 0.65)) as u64);
        super::align_up(cover).clamp(2 * stride, 3 * stride)
    }

    /// A recently assisted player normally waits for the split to settle.
    /// Override that pause when waiting one heartbeat and the next control
    /// tick would leave too little time to open and join the helper.
    pub(super) fn urgent(self, combined: f64, required: f64, setup_ms: u64) -> bool {
        if self.rate <= 0.0 || self.rate >= required {
            return false;
        }
        let setup = setup_ms.clamp(1_000, 5_000) as f64 / 1_000.0;
        let join = (self.tail_bytes as f64 / self.rate).max(setup + BLOCK as f64 / self.rate);
        combined <= (1.0 - self.rate / required) * (join + 2.5)
    }
}

impl Drain {
    pub(super) fn sustained(&self) -> bool {
        self.consecutive && self.forecast.is_some()
    }

    pub(super) fn observe(
        &mut self,
        now: u64,
        reported: u64,
        position: u64,
        combined: f64,
        required: f64,
        setup_ms: u64,
    ) -> Option<Shortfall> {
        let current = (now, reported, position, combined);
        let Some((at, report, from, reserve)) = self.previous else {
            self.previous = Some(current);
            return None;
        };
        let elapsed = now.saturating_sub(at);
        if now < at || elapsed > 5_000 || reported < report || position < from {
            self.previous = Some(current);
            self.forecast = None;
            return None;
        }
        // The control tick is faster than the player. A transfer from the
        // helper cache into mpv between reports is not lost playable time.
        if reported == report {
            // A temporarily busy admission gate must not cost a whole new
            // heartbeat. Reuse only a measured, still-draining interval.
            if elapsed > 2_500
                || combined > reserve + 0.25
                || elapsed >= 250 && (position - from) as f64 * 1_000.0 >= required * elapsed as f64
            {
                self.forecast = None;
            }
            return self.forecast;
        }
        if elapsed < 1_000 {
            return None;
        }
        self.previous = Some(current);
        self.consecutive = self.forecast.take().is_some();
        let rate = (position - from) as f64 * 1_000.0 / elapsed as f64;
        if !combined.is_finite()
            || !required.is_finite()
            || required <= 0.0
            || rate >= required
            || combined + 0.25 > reserve
        {
            return None;
        }
        // The helper cannot contribute until the primary reaches the split
        // AND a block arrives on the new response. These happen in parallel.
        // Leave two playable seconds at that point, allowing for the next
        // two-second heartbeat plus the half-second control tick.
        let deficit = 1.0 - rate / required;
        let empty_in = combined / deficit;
        let first_block = BLOCK as f64 / rate.max(required / 4.0);
        let setup = setup_ms.clamp(1_000, 5_000) as f64 / 1_000.0;
        // On a thin reserve allow just enough overlap to measure the two
        // bodies together. A fixed 1.5 s minimum could strand the seam
        // beyond the predicted underrun even after a successful setup.
        let tail = (empty_in - 0.25).clamp(setup + 0.65, setup + 2.5);
        let tail_bytes = (rate * tail).min(2.0 * required) as u64;
        let tail = if rate > 0.0 {
            tail_bytes as f64 / rate
        } else {
            0.0
        };
        let useful_in = tail.max(setup + first_block);
        self.forecast =
            (empty_in <= useful_in + 2.5 + 2.0 / deficit).then_some(Shortfall { rate, tail_bytes });
        self.forecast
    }
}

/// Average over the clusters covering the next six media seconds. Use
/// their actual duration so a sparse map cannot invent a bitrate spike.
pub(super) fn scene_rate(index: Option<&SeekIndex>, position: u64, average: f64) -> f64 {
    let Some(index) = index.filter(|i| i.len() >= 2 && position < i.total) else {
        return average;
    };
    let start = index.media_time_at_byte(position);
    let end = index.byte_after(start + 6.0);
    let seconds = index.media_time_at_byte(end) - start;
    if seconds >= 1.0 {
        (end.saturating_sub(position) as f64 / seconds).max(average)
    } else {
        average
    }
}

/// Absolute append offsets. With a long remux the device allowance may
/// cover only a few minutes of the film. Release it in useful scene-sized
/// increments as the playhead advances. A rewind cannot spend the current
/// increment, even when it races the writer through the bounded queue.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct WriteLimits {
    pub(super) ahead: u64,
    pub(super) history: u64,
}

impl WriteLimits {
    pub(super) fn for_span(self, start: u64, cursor: u64, ceiling: u64) -> u64 {
        // Append current and future media straight away. Delaying until
        // the RAM edge would leave holes as the played pages are evicted.
        if start / BLOCK >= cursor / BLOCK && start < cursor.saturating_add(ceiling) {
            self.ahead
        } else {
            self.history
        }
    }
}

pub(super) fn write_limits(
    total: u64,
    cursor: u64,
    bitrate: u64,
    budget: u64,
    ceiling: u64,
) -> WriteLimits {
    if total <= budget || cursor >= total || ceiling < BLOCK {
        return WriteLimits {
            ahead: budget,
            history: budget,
        };
    }
    let head = DISK_HEAD_BYTES.min(budget);
    // Reserve room for a two-minute skip plus its first response, without
    // increasing the session write allowance. Additional space still opens
    // in 30-second increments throughout a long title.
    let scene = bytes_for_seconds(bitrate, 30).min(ceiling).max(BLOCK);
    let forward = bytes_for_seconds(bitrate, 120)
        .saturating_add(super::SEEK_BODY)
        .min(ceiling)
        .max(BLOCK)
        .min(budget - head);
    let available = budget - head - forward;
    let earned = (u128::from(available) * u128::from(cursor.min(total)) / u128::from(total)) as u64;
    let released = if available.saturating_sub(earned) < scene {
        available
    } else {
        (earned / scene) * scene
    };
    let ahead = if bitrate >= REMUX_BPS {
        head.saturating_add(released)
            .saturating_add(forward)
            .min(budget)
    } else {
        budget
    };
    let protected = forward.min(total.saturating_sub(cursor));
    WriteLimits {
        ahead,
        history: ahead.saturating_sub(protected),
    }
}

/// A fast socket can fill the initial window between control ticks. Measure
/// only contiguous, unparked payload time, excluding setup and other lanes.
#[derive(Default)]
pub(super) struct PayloadRate(Option<(u64, u64)>);

impl PayloadRate {
    pub(super) fn note(&mut self, now: u64, position: u64) -> Option<u64> {
        let (at, from) = *self.0.get_or_insert((now, position));
        let elapsed = now.saturating_sub(at);
        let bytes = position.saturating_sub(from);
        if elapsed < 250 && (bytes < 2 * BLOCK || elapsed < 32) {
            return None;
        }
        self.0 = Some((now, position));
        (elapsed <= 5_000).then(|| bytes.saturating_mul(1000) / elapsed)
    }
}

pub(super) struct Supply {
    pub(super) stream: Weak<Region>,
    pub(super) epoch: u64,
    pub(super) at: u64,
    pub(super) rate: u64,
}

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
    /// Accelerate only the active reader. Neither seek reuse nor speculative
    /// requests inherit a deep disk lead. Pausing, thermal pressure or a
    /// changed route immediately disqualifies the optional fill.
    fn steady_reader_lead(
        &self,
        now: u64,
        epoch: u64,
        clean_ms: u64,
        cursor: u64,
        report: Option<super::PlayerReserve>,
    ) -> u64 {
        let bitrate = self.seed.load(Ordering::Relaxed);
        if clean_ms < 1_000
            || self.cold.file.is_none()
            || !self.startup.frame_seen()
            || now < self.settle_until.load(Ordering::Relaxed)
            || report.is_some_and(|r| !r.playing(now, epoch) || !r.ahead.is_some_and(|s| s >= 1.0))
            || self.throttled()
            || super::now_secs() < self.cool_until.load(Ordering::Relaxed)
            || self.real_total.load(Ordering::Relaxed) != u64::MAX
            || self.origin_reason.lock().expect("origin reason").is_some()
            || crate::origin::policy_for(self.scope).wait_remaining(self.scope, None)
                != (None, None)
        {
            return 0;
        }
        let Ok(regions) = self.streams.regions.try_lock() else {
            return 0;
        };
        if self.assist_partition.lock().expect("assist partition").as_ref().is_some_and(|p|
            p.epoch == epoch && p.independent.is_some() && super::active_lane(&p.helper)
                && super::active_lane(&p.primary)) {
            return bytes_for_seconds(bitrate, super::ASSIST_AHEAD_S).min(self.ahead_byte_ceiling);
        }
        if report.is_some() && !self.steady_allowed.load(Ordering::Acquire) {
            return 0;
        }
        let active = regions.iter().find(|r| !r.metadata && !r.supply_assist && super::active_lane(r)
            && r.position.load(Ordering::Acquire) >= cursor && !r.awaiting_demand.load(Ordering::Acquire))
            .cloned();
        drop(regions);
        let Some(active) = active else { return 0; };
        if active.start > cursor && self.resident_end(cursor, active.start) < active.start { return 0; }
        let measured = self.primary_supply.lock().expect("primary supply").as_ref()
            .filter(|s| s.epoch == epoch && now.saturating_sub(s.at) <= 5_000
                && s.stream.ptr_eq(&Arc::downgrade(&active)))
            .map(|s| s.rate).or_else(|| active.speed(now));
        let index = self.index.lock().expect("index").clone();
        if measured.is_some_and(|rate| rate > bytes_for_seconds(bitrate, 1)) {
            let seconds = forward_seconds(clean_ms);
            let lead = combined_lead(bitrate, index.as_deref(), cursor, 0.0, seconds);
            return lead.saturating_add(super::SEEK_BODY).min(self.ahead_byte_ceiling);
        }
        // A short bootstrap window lets a newly started remux collect an
        // unparked measurement before deciding whether to fill deeply.
        if bitrate < REMUX_BPS || report.is_none() { return 0; }
        let ceiling = steady_bytes(bitrate, clean_ms, self.ahead_byte_ceiling);
        let player = report.and_then(|r| r.ahead).unwrap_or_default();
        let goal = if clean_ms >= 20_000 { 30 } else { 20 };
        combined_lead(bitrate, index.as_deref(), cursor, player, goal).min(ceiling)
    }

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
            self.steady_lead.store(0, Ordering::Relaxed);
            *sample = FillRate::default();
            return;
        }
        let steady = if watch_blocks.is_some() {
            self.steady_reader_lead(now, epoch, clean_ms, cursor, report)
        } else {
            0
        };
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
                .playback_target(cursor, watch_blocks)
                .max(region.demand_end.load(Ordering::Acquire));
            let active = self
                .assist_readers
                .lock()
                .expect("assist readers")
                .iter()
                .any(|reader| reader.owns(&region));
            let rate = sample.observe(&region, epoch, now, position, !active || position >= target);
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
            self.steady_lead.store(steady, Ordering::Relaxed);
        }
    }
}

/// 20 s at two clean seconds, 60 s at ten and 120 s at twenty-two.
/// A measured link earns space continuously between the player reports.
fn forward_seconds(clean_ms: u64) -> u64 {
    (10 + clean_ms / 200).min(120)
}

/// A ceiling on the existing reader, never a new allocation. After 20
/// seconds the ceiling allows up to 32 average-rate seconds to cover a
/// peak within the 30-second combined target.
fn steady_bytes(bitrate: u64, clean_ms: u64, ceiling: u64) -> u64 {
    let seconds = match clean_ms {
        0..4_000 => 0,
        4_000..10_000 => 12,
        10_000..20_000 => 24,
        _ => 32,
    };
    bytes_for_seconds(bitrate, seconds).min(ceiling)
}

/// The byte cursor follows the demuxer. Its queued packets already cover
/// the first part of the target, so only size the scenes after the cursor.
fn combined_lead(
    bitrate: u64,
    index: Option<&SeekIndex>,
    cursor: u64,
    player: f64,
    goal: u64,
) -> u64 {
    let seconds = goal.saturating_sub(player.floor() as u64);
    if seconds == 0 {
        return 0;
    }
    if let Some(index) = index.filter(|i| i.len() >= 2 && cursor < i.total) {
        let time = index.media_time_at_byte(cursor);
        return index
            .byte_after(time + seconds as f64)
            .saturating_sub(cursor);
    }
    bytes_for_seconds(bitrate, seconds)
}

/// Estimate the reserve needed before each upcoming scene. Preserve the
/// existing full byte allowance on a tight or unmeasured link. A fast link
/// retains a 20-second remux floor within the earned byte ceiling.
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
    let reserve = if rate < average.saturating_mul(2) {
        24
    } else if bitrate >= REMUX_BPS {
        20
    } else {
        16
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
    fn opening_trickle_leaves_a_short_tail_and_healthy_supply_stays_silent() {
        let movie = Some(73_700_000);
        let slow = opening_shortfall(80_000.0, Some(80_000), movie, 1_000).unwrap();
        assert_eq!(slow.tail_bytes, 240_000);
        assert!(opening_shortfall(80_000.0, None, None, 1_000).is_some());
        assert!(opening_shortfall(2_500_000.0, None, None, 1_000).is_none());
        assert!(opening_shortfall(11_055_000.0, None, movie, 1_000).is_none());
        assert!(opening_shortfall(80_000.0, Some(11_055_000), movie, 1_000).is_none());
        assert!(opening_shortfall(500_000.0, None, Some(3_000_000), 1_000).is_none());
    }

    #[test]
    fn a_slow_pair_must_still_prove_independence_or_contention() {
        for (main, helper, expected) in [
            (80_000, 3_000_000, AssistLink::Independent),
            (40_000, 40_000, AssistLink::Shared),
            (0, 3_000_000, AssistLink::Unknown),
        ] {
            let mut probe = AssistProbe::new(80_000, 73_700_000 / 8);
            let split = 500_000;
            let sample = |probe: &mut AssistProbe, ms| {
                probe.payload(ms, main * ms / 1_000, split, split + 1 + helper * ms / 1_000)
            };
            assert_eq!(sample(&mut probe, 0), AssistLink::Unknown);
            assert_eq!(sample(&mut probe, 500), AssistLink::Unknown);
            assert_eq!(probe.pair_rate(500), None);
            let mut result = AssistLink::Unknown;
            for ms in [1_000, 1_500, 2_000] {
                result = sample(&mut probe, ms);
                if result != AssistLink::Unknown { break; }
            }
            assert_eq!(result, expected);
            assert_eq!(probe.pair_rate(2_000).is_some(), expected == AssistLink::Independent);
        }
    }

    #[test]
    fn the_link_clock_starts_at_payload_and_only_flat_aggregate_is_shared() {
        let before = 46_000_000 / 8;
        let split = 49_283_072;
        for (main, extra, expected) in [
            (before, before, AssistLink::Independent),
            (before / 2, before / 2, AssistLink::Shared),
            (before / 4, before / 4, AssistLink::Unknown),
            (before, 0, AssistLink::Unknown),
        ] {
            let mut probe = AssistProbe::new(before, 80_000_000 / 8);
            for now in [0, 500, 1_000] {
                assert_eq!(
                    probe.payload(now, before * now / 1_000, split, split),
                    AssistLink::Unknown
                );
            }
            // Count neither the 1 s dial nor the first coalesced read.
            let first = split + 65_536;
            assert_eq!(
                probe.payload(1_120, before, split, first),
                AssistLink::Unknown
            );
            assert_eq!(
                probe.payload(1_619, before + main / 2, split, first + extra / 2),
                AssistLink::Unknown
            );
            assert_eq!(
                probe.payload(1_620, before + main / 2, split, first + extra / 2),
                expected
            );
        }
    }

    #[test]
    fn forecast_survives_a_busy_control_tick_but_not_recovery_or_a_full_reserve() {
        let mut drain = Drain::default();
        let mut tick = |now, report, position, ahead| {
            drain.observe(now, report, position, ahead, 10_000_000.0, 1_000)
        };
        assert_eq!(tick(4_000, 4_000, 40_000_000, 2.6), None);
        assert_eq!(tick(6_000, 6_000, 60_000_000, 2.6), None);
        let risk = tick(8_000, 8_000, 71_500_000, 1.75).unwrap();
        assert_eq!(risk.rate, 46_000_000.0 / 8.0);
        assert!(risk.urgent(1.75, 10_000_000.0, 1_000));
        assert!(!risk.urgent(8.0, 10_000_000.0, 1_000));
        let helper = risk.helper_bytes(10 * BLOCK, 1_000);
        assert!(helper <= 30 * BLOCK);
        assert!(helper - risk.tail_bytes >= (1.65 * risk.rate) as u64);
        assert!(helper.is_multiple_of(BLOCK));
        assert_eq!(tick(8_500, 8_000, 74_375_000, 1.75), Some(risk));
        assert_eq!(tick(9_000, 8_000, 81_500_000, 1.75), None);
        assert_eq!(tick(10_000, 10_000, 91_500_000, 1.0), None);
        assert_eq!(tick(12_000, 12_000, 111_500_000, 0.5), None);
        assert_eq!(tick(14_000, 14_000, 123_000_000, 11.0), None);
        assert_eq!(tick(16_000, 16_000, 134_500_000, 10.15), None);
    }

    #[test]
    fn shared_46_mbps_is_detected_while_independent_caps_keep_both_lanes() {
        let check = |before, main, helper, demand| {
            let mut probe = AssistProbe::new(before, demand);
            assert!(!probe.observe(10_000, 20_000_019, 95_000_000));
            assert!(!probe.observe(10_499, 20_000_019 + main / 2, 95_000_000 + helper / 2));
            probe.observe(10_500, 20_000_019 + main / 2, 95_000_000 + helper / 2)
        };
        let cap = 46_000_000 / 8;
        assert!(check(cap, cap / 2, cap / 2, 10_000_000));
        assert!(!check(cap, cap, cap, 10_000_000));
        assert!(!check(cap, cap, cap, 16_000_000));
        assert!(!check(cap, cap / 2, cap, 10_000_000));
        assert!(!check(cap, cap / 2, cap / 2, cap));
        assert!(!check(cap, 0, cap, 10_000_000));
        assert!(!check(cap, cap / 2, 0, 10_000_000));
        assert!(!check(0, cap / 2, cap / 2, 10_000_000));
    }

    #[test]
    fn assist_never_counts_parking_retries_or_clock_gaps_as_competing_progress() {
        let mut probe = AssistProbe::new(6_000_000, 10_000_000);
        assert!(!probe.observe(100, 0, 10_000_000));
        probe.reset();
        assert!(!probe.observe(600, 1_500_000, 11_500_000));
        assert!(!probe.observe(5_600, 16_500_000, 26_500_000));
        assert!(!probe.observe(6_100, 0, 1));
        assert!(!probe.observe(5_000, 1, 2));
        assert!(probe.observe(5_500, 1_500_001, 1_500_002));
        assert!(!probe.observe(6_000, u64::MAX - 1, u64::MAX));
    }

    #[test]
    fn a_falling_reserve_is_measured_across_distinct_active_heartbeats() {
        let mut drain = Drain::default();
        let mut tick = |now, report, position, reserve| {
            drain.observe(now, report, position, reserve, 10_000_000.0, 1_000)
        };
        assert_eq!(tick(0, 0, 0, 5.0), None);
        assert_eq!(tick(500, 500, 1_000_000, 4.5), None, "one short read");
        assert_eq!(tick(1_000, 0, 5_750_000, 3.0), None, "same mpv report");
        let early = tick(2_000, 2_000, 11_500_000, 4.15).unwrap();
        assert_eq!(early.rate, 5_750_000.0);
        assert!(early.tail_bytes > 10_000_000);
        assert_eq!(tick(4_000, 4_000, 31_500_000, 3.5), None, "recovered");
        assert_eq!(tick(6_000, 6_000, 31_500_000, 3.5), None, "flat reserve");
        assert_eq!(tick(12_000, 12_000, 31_500_000, 1.5), None, "sleep");
        assert_eq!(tick(13_000, 13_000, 0, 1.0), None, "backwards");
    }

    #[test]
    fn measured_setup_and_both_reserves_change_the_deadline() {
        let check = |setup, player, helper| {
            let mut drain = Drain::default();
            drain.observe(0, 0, 0, player + helper + 0.85, 10e6, setup);
            drain.observe(2_000, 2_000, 11_500_000, player + helper, 10e6, setup)
        };
        assert!(check(1_000, 4.0, 0.0).is_some());
        assert!(check(1_000, 1.0, 3.0).is_some());
        assert!(check(1_000, 1.0, 4.0).is_none());
        assert!(
            check(5_000, 1.0, 4.0).is_some(),
            "long setup needs an earlier start"
        );
        assert!(check(u64::MAX, 10.0, 0.0).is_none());
    }

    #[test]
    fn no_delivery_can_be_a_stalled_body_or_a_full_player() {
        let mut drain = Drain::default();
        for now in (0..=10_000).step_by(500) {
            assert_eq!(drain.observe(now, now, 0, 10.0, 10e6, 1_000), None);
        }
        assert_eq!(drain.observe(12_000, 12_000, 0, 8.0, 10e6, 1_000), None);
        let stalled = drain.observe(14_500, 14_500, 0, 5.5, 10e6, 1_000).unwrap();
        assert_eq!(
            stalled,
            Shortfall {
                rate: 0.0,
                tail_bytes: 0
            }
        );
        // A voluntary wait clears the baseline, even if the body is reused.
        drain = Drain::default();
        assert!(drain.observe(16_000, 16_000, 0, 2.0, 10e6, 1_000).is_none());
        assert!(drain
            .observe(18_000, 18_000, 20_000_000, 2.0, 10e6, 1_000)
            .is_none());
    }

    #[test]
    fn combined_twenty_and_thirty_second_targets_cover_the_upcoming_peak() {
        // At the byte cursor ten seconds are queued in mpv. The next six
        // seconds run at 128 Mbps, followed by ordinary 80 Mbps playback.
        let index = SeekIndex {
            times: (0..=100).map(f64::from).collect(),
            bytes: (0..=100u64)
                .map(|s| s * 10_000_000 + s.saturating_sub(10).min(6) * 6_000_000)
                .collect(),
            total: 1_036_000_000,
            duration_s: Some(100.0),
        };
        let rate = 80_000_000;
        let cursor = 100_000_000;
        assert_eq!(scene_rate(Some(&index), cursor, 10e6), 16e6);
        assert_eq!(scene_rate(Some(&index), 196_000_000, 10e6), 10e6);
        assert_eq!(scene_rate(None, cursor, 10e6), 10e6);
        for (seconds, bytes) in [(20, 136_000_000), (30, 236_000_000)] {
            let lead = combined_lead(rate, Some(&index), cursor, 10.0, seconds);
            assert_eq!(lead, bytes);
            assert_eq!(index.media_time_at_byte(cursor + lead), seconds as f64);
            assert_eq!(
                combined_lead(rate, None, cursor, 10.0, seconds),
                bytes - 36_000_000
            );
        }
        assert_eq!(combined_lead(rate, Some(&index), cursor, 30.0, 30), 0);
        assert_eq!(
            playback_lead(rate, 120_000, Some(25_000_000), None, cursor),
            200_000_000
        );
        assert_eq!(
            playback_lead(rate, 120_000, Some(25_000_000), Some(&index), cursor),
            236_000_000
        );
    }

    #[test]
    fn long_film_grants_future_scenes_before_rewind_and_obeys_lowered_limits() {
        let total = 72_000_000_000; // two hours at 80 Mbps
        let budget = 4 << 30;
        let limits = |cursor, budget| write_limits(total, cursor, 80_000_000, budget, 384 * BLOCK);
        let first = limits(0, budget);
        assert_eq!(first.history, DISK_HEAD_BYTES);
        assert_eq!(first.ahead, DISK_HEAD_BYTES + 384 * BLOCK);
        // At 429.5 seconds the old all-blocks policy would be out of space.
        assert!(limits(budget, budget).ahead < budget / 4);
        let middle = limits(total / 2, budget);
        assert!(middle.ahead > first.ahead && middle.ahead < budget);
        assert_eq!(middle.ahead - middle.history, 384 * BLOCK);
        let at = total / 2;
        let cap = |offset| middle.for_span(offset, at, 384 * BLOCK);
        assert_eq!(cap(at - BLOCK), middle.history, "rewind");
        assert_eq!(cap(at), middle.ahead, "current page is written promptly");
        assert_eq!(cap(at + 47 * BLOCK), middle.ahead);
        assert_eq!(cap(at + 383 * BLOCK), middle.ahead);
        assert_eq!(cap(at + 384 * BLOCK), middle.history, "unrelated probe");
        assert!(limits(total * 9 / 10, budget).ahead > middle.ahead);
        assert_eq!(
            limits(total, budget),
            WriteLimits {
                ahead: budget,
                history: budget
            }
        );
        assert_eq!(
            limits(total / 2, 32 * BLOCK),
            WriteLimits {
                ahead: 32 * BLOCK,
                history: DISK_HEAD_BYTES
            }
        );
        assert_eq!(
            limits(0, 0),
            WriteLimits {
                ahead: 0,
                history: 0
            }
        );
        for cursor in [0, total / 3, total, u64::MAX] {
            for budget in [0, BLOCK - 1, 128 * BLOCK, 4 << 30, total] {
                let cap = limits(cursor, budget);
                assert!(cap.history <= cap.ahead && cap.ahead <= budget);
            }
        }
    }

    #[test]
    fn rewind_pressure_does_not_spend_the_next_scene_early() {
        let total = 72_000_000_000;
        let budget = 4 << 30;
        let mut written = 0;
        let mut future = [0; 4];
        // Try a rewind before every forward block through a two-hour film.
        // A simulated write is one full block, never a recycled offset.
        for b in 0..total / BLOCK {
            let cursor = b * BLOCK;
            let limits = write_limits(total, cursor, 80_000_000, budget, 384 * BLOCK);
            if written + BLOCK <= limits.history {
                written += BLOCK;
            }
            if written + BLOCK <= limits.ahead {
                written += BLOCK;
                future[(cursor * 4 / total) as usize] += BLOCK;
            }
            assert!(written <= budget);
            if cursor == budget {
                assert!(written < budget / 4);
            }
        }
        assert!(
            future.iter().all(|bytes| *bytes >= 600_000_000),
            "{future:?}"
        );
        assert!(written > budget - BLOCK);
    }

    #[test]
    fn measured_primary_opens_two_minutes_inside_the_device_write_budget() {
        for bps in [80_000_000, 120_000_000] {
            let total = bytes_for_seconds(bps, 7_200);
            let budget = 4 << 30;
            let limits = write_limits(total, 0, bps, budget, 2048 * BLOCK);
            assert_eq!(limits.history, DISK_HEAD_BYTES);
            assert_eq!(limits.ahead, DISK_HEAD_BYTES + bytes_for_seconds(bps, 120) + super::super::SEEK_BODY);
            assert!(limits.ahead < budget);
            for (ms, seconds) in [(2_000, 20), (10_000, 60), (22_000, 120), (u64::MAX, 120)] {
                assert_eq!(forward_seconds(ms), seconds);
                assert!(bytes_for_seconds(bps, seconds) <= limits.ahead);
            }
        }
        let mut sample = PayloadRate::default();
        assert_eq!(sample.note(5_000, BLOCK), None, "exclude setup");
        assert_eq!(sample.note(5_010, 2 * BLOCK), None, "one short burst");
        assert_eq!(sample.note(5_250, 6 * BLOCK), Some(20 * BLOCK));
        assert_eq!(sample.note(20_000, 16 * BLOCK), None, "clock gap");
    }

    #[test]
    fn steady_reader_advances_only_inside_the_existing_storage_window() {
        let remux = 95_000_000;
        let cap = 384 * BLOCK;
        assert_eq!(steady_bytes(remux, 3_999, cap), 0);
        assert_eq!(steady_bytes(remux, 4_000, cap), 142_500_000);
        assert_eq!(steady_bytes(remux, 10_000, cap), 285_000_000);
        assert_eq!(steady_bytes(remux, 20_000, cap), 380_000_000);
        assert_eq!(steady_bytes(remux, 60_000, 8 * BLOCK), 8 * BLOCK);
        assert_eq!(steady_bytes(u64::MAX, u64::MAX, cap), cap);
        assert_eq!(steady_bytes(remux, u64::MAX, 0), 0);
    }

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
