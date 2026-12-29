//! Recover a nearly idle Range that is still returning bytes. The ordinary
//! idle watchdog handles complete silence. Only the decoder can arm recovery.
use super::{Cache, PlayerReserve, SeekIndex, Shared, BLOCK};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Mutex,
};

const MIN_OBSERVATION_MS: u64 = 3_000;
const MAX_SAMPLE_GAP_MS: u64 = 5_000;
const COOLDOWN_MS: u64 = 45_000;
/// A reopen that restored the movie's rate proved the server is fine and the
/// socket was not. If the next socket decays too, do not make the viewer wait
/// the full cooldown again. At most `FAST_RETRIES` of these in a minute.
const RESTORED_COOLDOWN_MS: u64 = 12_000;
const FAST_RETRIES: usize = 3;
const FAST_WINDOW_MS: u64 = 60_000;
const RESTORE_OBSERVATION_MS: u64 = 2_000;
/// The last 200 KB of one lane once held a finished 18 MB behind it for five
/// seconds, so a bounded lane is worth replacing almost to its end.
const MIN_REST: u64 = 64 * 1024;

#[derive(Default)]
pub(super) struct Recovery {
    armed: AtomicBool,
    samples: Mutex<Samples>,
    delivery: Mutex<crate::metrics::MediaDelivery>,
}

/// Use actual cue positions at both ends. The last cue may be several
/// seconds beyond the six-second lookahead. Dividing by exactly six would
/// turn sparse cues into a bitrate spike. Unknown is distinct from zero.
fn upcoming_bps(index: &SeekIndex, cursor: u64) -> Option<u64> {
    if index.len() < 2 || index.bytes.len() != index.len() || cursor >= index.total { return None; }
    let start = cursor.max(index.bytes[0]);
    let time = index.media_time_at_byte(start);
    let mut end = index.byte_after(time + 6.0);
    if index.duration_s.is_none() { end = end.min(*index.bytes.last()?); }
    let seconds = index.media_time_at_byte(end) - time;
    if !seconds.is_finite() || seconds < 1.0 || end <= start { return None; }
    Some(((end - start) as f64 * 8.0 / seconds).round() as u64)
}

#[derive(Default)]
struct Samples {
    run: Option<Run>,
    last_retry: Option<u64>,
    /// A seek opens another socket, which proves nothing about the reopened one.
    retry_epoch: u64,
    recent: [Option<u64>; FAST_RETRIES],
    /// (epoch, time, cursor) at the start of the current look at whether the
    /// last reopen delivered the movie's rate.
    proof: Option<(u64, u64, u64)>,
    restored: bool,
}

impl Samples {
    fn cooldown(&self, now: u64) -> u64 {
        let capped = self.recent.iter()
            .all(|at| at.is_some_and(|at| now.saturating_sub(at) < FAST_WINDOW_MS));
        if self.restored && !capped { RESTORED_COOLDOWN_MS } else { COOLDOWN_MS }
    }
}

struct Run {
    epoch: u64,
    first: u64,
    latest: u64,
    offset: u64,
    retried: bool,
}

impl Recovery {
    pub(super) fn pending(&self) -> bool {
        self.armed.load(Ordering::Acquire)
    }

    // Reuse the app's ordinary two-second heartbeat. The cursor advances
    // only when the actual playhead consumes bytes, unlike total traffic.
    fn observe(&self, stalled: bool, epoch: u64, now: u64, cursor: u64, bits: u64) {
        let mut samples = self.samples.lock().expect("decoder wait");
        self.armed.store(false, Ordering::Release);
        if !stalled || bits < 1_000_000 {
            samples.run = None;
            return;
        }
        let cooling = samples
            .last_retry
            .is_some_and(|t| now.saturating_sub(t) < samples.cooldown(now));
        if samples.run.as_ref().is_none_or(|run| {
            run.epoch != epoch
                || now < run.latest
                || now - run.latest > MAX_SAMPLE_GAP_MS
                || cursor < run.offset
        }) {
            samples.run = Some(Run {
                epoch,
                first: now,
                latest: now,
                offset: cursor,
                retried: false,
            });
            return;
        }
        let run = samples.run.as_mut().unwrap();
        run.latest = now;
        let elapsed = now - run.first;
        if run.retried || cooling || elapsed < MIN_OBSERVATION_MS {
            return;
        }
        // Less than half the measured movie rate, including a trickle that
        // keeps resetting the socket timeout. Do not count an idle socket.
        let bytes = cursor - run.offset;
        if bytes > 0 && (bytes as u128) * 16_000 < bits as u128 * elapsed as u128 {
            self.armed.store(true, Ordering::Release);
        } else {
            run.offset = cursor;
            run.first = now;
        }
    }

    /// Playback is running again. Only bytes actually consumed at the movie's
    /// own rate count, so a briefly refilled buffer proves nothing.
    fn playing(&self, epoch: u64, now: u64, cursor: u64, bits: u64) {
        let mut samples = self.samples.lock().expect("decoder wait");
        if samples.last_retry.is_none() || samples.retry_epoch != epoch
            || samples.restored || bits < 1_000_000 { return; }
        match samples.proof {
            Some((at_epoch, at, from)) if at_epoch == epoch && cursor >= from && now >= at
                && now - at <= 2 * MAX_SAMPLE_GAP_MS => {
                let elapsed = now - at;
                if elapsed < RESTORE_OBSERVATION_MS { return; }
                if (cursor - from) as u128 * 80_000 >= bits as u128 * elapsed as u128 * 9 {
                    samples.restored = true;
                    samples.proof = None;
                } else { samples.proof = Some((epoch, now, cursor)); }
            }
            _ => samples.proof = Some((epoch, now, cursor)),
        }
    }

    fn take(&self, epoch: u64, now: u64) -> bool {
        let mut samples = self.samples.lock().expect("decoder wait");
        if !self.armed.swap(false, Ordering::AcqRel) {
            return false;
        }
        let Some(run) = samples.run.as_mut() else {
            return false;
        };
        if run.epoch != epoch
            || run.retried
            || now < run.latest
            || now - run.latest > MAX_SAMPLE_GAP_MS
        {
            return false;
        }
        run.retried = true;
        samples.last_retry = Some(now);
        samples.retry_epoch = epoch;
        samples.recent.rotate_left(1);
        samples.recent[FAST_RETRIES - 1] = Some(now);
        samples.proof = None;
        samples.restored = false;
        true
    }
}

impl Cache {
    pub(crate) fn decoder_wait(&self, stalled: bool) {
        let s = &self.shared;
        let now = crate::origin::now_ms();
        let epoch = s.epoch.load(Ordering::Acquire);
        let eligible = stalled
            && s.startup.frame_seen()
            && s.duration_us.load(Ordering::Relaxed) > 0
            && !s.throttled()
            && now >= s.settle_until.load(Ordering::Acquire);
        s.starvation.observe(
            eligible,
            epoch,
            now,
            s.cursor.load(Ordering::Acquire),
            s.seed.load(Ordering::Relaxed),
        );
        let report = *s.player_reserve.lock().expect("player reserve");
        let playing = !stalled && report.is_some_and(|report|
            report.playing(now, epoch) && report.ahead.is_some_and(|s| s > 0.5));
        if playing {
            s.starvation.playing(epoch, now, s.cursor.load(Ordering::Acquire), s.seed.load(Ordering::Relaxed));
        }
        if let Some(report) = report.filter(|r| r.epoch == epoch && now.saturating_sub(r.observed_ms) <= MAX_SAMPLE_GAP_MS) {
            let version = s.inner.link.version();
            let helper = s.buffered_ahead_secs();
            if s.startup.frame_seen() { s.note_preview_reserve(report, version, helper); }
            if crate::diag::enabled() && s.epoch.load(Ordering::Acquire) == epoch
                && s.inner.link.version() == version {
                s.record_reserve(report, now, helper, stalled);
            }
        }
    }
}

impl Shared {
    fn record_reserve(&self, report: PlayerReserve, now: u64, helper: f64, stalled: bool) {
        let cursor = self.cursor.load(Ordering::Acquire);
        // Release the table before looking at any individual lane. This
        // sample is independent of the starvation watchdog's rate history.
        let lanes = self.streams.regions.lock().expect("origin streams").clone();
        let helper_active = lanes.iter().any(|r| r.supply_assist && !r.cancel.cancelled()
            && r.error().is_none() && r.position.load(Ordering::Acquire) < r.limit.load(Ordering::Acquire));
        let useful_bps = self.starvation.delivery.lock().expect("media delivery")
            .observe(now, report.epoch, cursor, &lanes);
        let upcoming_bps = self.index.lock().expect("index").as_deref()
            .and_then(|index| upcoming_bps(index, cursor));
        let waiting_for_cache = stalled || self.decoder_starved(report, now, report.epoch);
        if self.epoch.load(Ordering::Acquire) != report.epoch { return; }
        crate::diag::record(crate::diag::PlaybackEvent::Reserve {
            player_ms: report.ahead.and_then(crate::diag::seconds_ms),
            helper_ms: crate::diag::seconds_ms(helper).unwrap_or_default(),
            useful_bps, upcoming_bps, nominal_bps: self.seed.load(Ordering::Relaxed),
            helper_active, helper_starts: self.supply_assists.load(Ordering::Relaxed),
            throttled: self.throttled(), paused: report.paused, seeking: report.seeking,
            first_frame: self.startup.frame_seen(), waiting_for_cache,
        });
    }

    pub(super) fn resume_starved_reader(&self, url: &str, position: u64, limit: u64) -> bool {
        let now = crate::origin::now_ms();
        let epoch = self.epoch.load(Ordering::Acquire);
        let cursor = self.cursor.load(Ordering::Acquire);
        if position < cursor
            || position - cursor > BLOCK
            || limit.saturating_sub(position) < MIN_REST
            || now < self.settle_until.load(Ordering::Acquire)
            || self.throttled()
            || self.origin_reason.lock().expect("origin reason").is_some()
            || self.inner.url_now() != url
        {
            return false;
        }
        let Ok(uri) = url.parse::<ureq::http::Uri>() else {
            return false;
        };
        let host = uri.host().unwrap_or("");
        let policy = crate::origin::policy_for(self.scope);
        // The current response already passed the same final-206 check as
        // normal playback. Respect the temporary demotion after 429/503.
        if !policy.is_media_host(&uri)
            || crate::transfer_slots::cooling_down(host)
            || !policy.can_reopen_media(
                self.scope,
                crate::origin::key(&uri),
                crate::origin::file_identity(url),
            )
        {
            return false;
        }
        self.starvation.take(epoch, now)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const RATE: u64 = 73_188_576;

    #[test]
    fn indexed_upcoming_rate_tracks_vbr_and_uses_actual_cue_duration() {
        let mut index = SeekIndex {
            times: vec![0.0, 6.0, 18.0, 24.0],
            bytes: vec![0, 6_000_000, 126_000_000, 132_000_000],
            total: 140_000_000, duration_s: Some(28.0),
        };
        assert_eq!(upcoming_bps(&index, 0), Some(8_000_000));
        assert_eq!(upcoming_bps(&index, 6_000_000), Some(80_000_000));
        assert_eq!(upcoming_bps(&index, 66_000_000), Some(80_000_000));
        assert_eq!(upcoming_bps(&index, 132_000_000), Some(16_000_000));
        index.duration_s = None;
        assert_eq!(upcoming_bps(&index, 132_000_000), None);
        assert_eq!(upcoming_bps(&index, index.total), None);
        assert_eq!(upcoming_bps(&SeekIndex::default(), 0), None);
    }

    #[test]
    fn trickle_reopens_once_and_obeys_cooldown_across_seek() {
        let policy = Recovery::default();
        for ms in [0, 2_000] {
            policy.observe(true, 4, ms, 10_000_000 + ms * 30, RATE);
            assert!(!policy.pending());
        }
        policy.observe(true, 4, 4_000, 10_120_000, RATE);
        assert!(policy.take(4, 4_001));
        assert!(!policy.take(4, 4_002));
        for ms in (6_000..=60_000).step_by(2_000) {
            policy.observe(true, 4, ms, 10_000_000 + ms * 30, RATE);
            assert!(!policy.pending());
        }
        policy.observe(false, 4, 60_100, 13_000_000, RATE);
        for ms in [61_000, 63_000, 65_000] {
            policy.observe(true, 5, ms, ms, RATE);
        }
        assert!(policy.take(5, 65_200));
        for ms in [67_000, 69_000, 71_000] {
            policy.observe(true, 6, ms, ms, RATE);
        }
        assert!(!policy.pending());
    }

    const RATE_BYTES_MS: u64 = RATE / 8_000;

    fn starve(policy: &Recovery, epoch: u64, from: u64) {
        for step in 0..3 { policy.observe(true, epoch, from + step * 2_000, step * 60, RATE); }
    }

    fn play(policy: &Recovery, epoch: u64, from: u64, bytes_ms: u64) {
        policy.observe(false, epoch, from, 0, RATE);
        for step in 0..3 {
            policy.playing(epoch, from + step * 2_000, 1_000 + step * 2_000 * bytes_ms, RATE);
        }
    }

    #[test]
    fn a_reopen_that_restored_the_rate_allows_an_earlier_second_one() {
        let policy = Recovery::default();
        starve(&policy, 1, 0);
        assert!(policy.take(1, 4_001));
        play(&policy, 1, 6_000, RATE_BYTES_MS);
        starve(&policy, 1, 11_000);
        assert!(!policy.pending(), "15 s is still inside the 12 s cooldown from 4 s");
        policy.observe(false, 1, 15_500, 0, RATE);
        starve(&policy, 1, 16_100);
        assert!(policy.take(1, 20_200), "a proven server must not cost another 45 s");
    }

    #[test]
    fn playback_after_a_seek_says_nothing_about_the_reopened_socket() {
        let policy = Recovery::default();
        starve(&policy, 1, 0);
        assert!(policy.take(1, 4_001));
        play(&policy, 2, 6_000, RATE_BYTES_MS);
        policy.observe(false, 2, 15_500, 0, RATE);
        starve(&policy, 2, 16_100);
        assert!(!policy.pending());
    }

    #[test]
    fn a_reopen_that_did_not_help_keeps_the_full_cooldown() {
        let policy = Recovery::default();
        starve(&policy, 1, 0);
        assert!(policy.take(1, 4_001));
        play(&policy, 1, 6_000, RATE_BYTES_MS / 2);
        starve(&policy, 1, 20_000);
        assert!(!policy.pending());
        policy.observe(false, 1, 44_000, 0, RATE);
        starve(&policy, 1, 49_100);
        assert!(policy.take(1, 53_200));
    }

    #[test]
    fn early_reopens_are_capped_per_minute() {
        let policy = Recovery::default();
        let mut retries = Vec::new();
        for cycle in 0..12u64 {
            let at = cycle * 16_000;
            starve(&policy, 1, at);
            if policy.take(1, at + 4_001) { retries.push(at + 4_001); }
            play(&policy, 1, at + 6_000, RATE_BYTES_MS);
        }
        assert!(retries.len() >= 4, "{retries:?}");
        for (index, at) in retries.iter().enumerate() {
            let minute = retries[index..].iter().take_while(|next| **next - at < FAST_WINDOW_MS).count();
            assert!(minute <= FAST_RETRIES, "{retries:?}");
        }
    }

    #[test]
    fn silence_healthy_reads_partial_samples_and_stale_epochs_stay_passive() {
        let policy = Recovery::default();
        for (i, speed) in [0, 9_200, 4_575].into_iter().enumerate() {
            for ms in [0, 2_000, 4_000] {
                policy.observe(true, i as u64, ms, ms * speed, RATE);
                assert!(!policy.pending());
            }
        }
        for (epoch, now, offset) in [
            (10, 0, 5),
            (10, 5_001, 8),
            (11, 7_000, 15),
            (11, 9_000, 1),
            (11, 11_000, 8),
        ] {
            policy.observe(true, epoch, now, offset, RATE);
            assert!(!policy.pending());
        }
        policy.observe(true, 11, 13_000, 25, RATE);
        assert!(policy.pending());
        assert!(!policy.take(12, 13_010));
        policy.observe(true, 11, 15_000, 30, RATE);
        assert!(!policy.take(11, 20_001));
        policy.observe(true, 11, 17_000, 36, RATE);
        assert!(policy.pending());
        policy.observe(false, 11, 17_050, 36, RATE);
        assert!(!policy.take(11, 17_200));
    }
}
