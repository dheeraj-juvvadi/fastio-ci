use crate::index::SeekIndex;
use std::collections::VecDeque;

#[derive(Default)]
pub struct Rate {
    observations: VecDeque<(u64, u64, f64)>,
    bytes: u128,
    seconds: f64,
}

impl Rate {
    pub fn observe(&mut self, wall_second: u64, bytes: u64, media_seconds: f64) {
        if media_seconds <= 0.0 || !media_seconds.is_finite() { return; }
        self.prune(wall_second);
        if let Some(last) = self.observations.back_mut().filter(|last| last.0 == wall_second) {
            let previous = last.1;
            last.1 = last.1.saturating_add(bytes);
            self.bytes += u128::from(last.1 - previous);
            last.2 += media_seconds;
        } else {
            self.observations.push_back((wall_second, bytes, media_seconds));
            self.bytes += u128::from(bytes);
        }
        self.seconds += media_seconds;
    }

    fn prune(&mut self, now: u64) {
        while self.observations.front().is_some_and(|sample| now.saturating_sub(sample.0) > 60)
            || self.observations.len() > 61 {
            let (_, bytes, seconds) = self.observations.pop_front().expect("expired observation");
            self.bytes -= u128::from(bytes);
            self.seconds -= seconds;
        }
        if self.observations.is_empty() { self.seconds = 0.0; }
    }

    pub fn bytes_per_sec(&mut self, now: u64, seed: f64) -> f64 {
        self.prune(now);
        // Called with the cache's media_rate lock held. Each observation is
        // added and expired once, irrespective of how often the window moves.
        if self.seconds > 0.0 { (self.bytes as f64 / self.seconds).max(seed) * 1.5 }
        else { seed * 1.5 }
    }
}

pub fn bounds(index: Option<&SeekIndex>, cursor: u64, total: u64, bytes_per_sec: f64,
    back_s: f64, ahead_s: f64) -> (u64, u64) {
    match index.filter(|index| !index.is_empty()) {
        Some(index) => index.bounds_at_byte(cursor, back_s, ahead_s),
        None => (cursor.saturating_sub((bytes_per_sec * back_s) as u64),
            cursor.saturating_add((bytes_per_sec * ahead_s).ceil() as u64).min(total)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn vbr() -> SeekIndex {
        SeekIndex { times: vec![0., 10., 30., 60., 120., 150., 600.],
            bytes: vec![0, 10, 50, 400, 900, 950, 1000], total: 1050, duration_s: None }
    }
    #[test]
    fn every_window_uses_media_endpoints_through_vbr_spikes() {
        let index = vbr();
        assert_eq!(bounds(Some(&index), 10, 1050, 1., 420., 120.), (0, 950));
        assert_eq!(bounds(Some(&index), 10, 1050, 1., 0., 30.), (10, 400));
        assert_eq!(index.window_bytes(10., 120.), 940);
        assert_eq!(index.window_bytes(0., 5.), 10);
        assert_eq!(index.media_time_at_byte(225), 45.);
    }
    #[test]
    fn fallback_tracks_sixty_seconds_of_media_not_bulk_read_speed() {
        let mut rate = Rate::default();
        rate.observe(10, 1000, 10.);
        rate.observe(11, 6000, 20.);
        assert_eq!(rate.bytes_per_sec(11, 1.), 350.);
        assert_eq!(rate.bytes_per_sec(72, 100.), 150.);
        assert_eq!(bounds(None, 10000, 100000, 150., 10., 120.), (8500, 28000));
    }

    #[test]
    fn rolling_rate_counts_the_inclusive_last_minute_and_expires_whole_buckets() {
        let mut rate = Rate::default();
        for wall in 1..=240 {
            rate.observe(wall, wall, 0.25);
            rate.observe(wall, wall * 3, 0.75);
            rate.observe(wall, u64::MAX, f64::NAN);
            let first = wall.saturating_sub(60).max(1);
            let expected = (first + wall) as f64 * 3.0;
            assert_eq!(rate.bytes_per_sec(wall, 1.0), expected);
            assert_eq!(rate.bytes_per_sec(wall, 1.0), expected);
        }
        rate.observe(301, u64::MAX, 1.0);
        rate.observe(301, 1, 1.0);
        assert_eq!(rate.bytes_per_sec(301, 1.0), u64::MAX as f64 * 0.75);
        assert_eq!(rate.bytes_per_sec(362, 100.0), 150.0);
    }

    #[test]
    fn random_seek_windows_match_independent_floor_and_ceiling_lookups() {
        let mut index = vbr();
        index.duration_s = Some(650.);
        for cursor in [1001, 9, 949, 0, 400, 50, 1050, 10, 1049, 1] {
            let time = index.media_time_at_byte(cursor);
            for (back, ahead) in [(0., 0.), (420., 0.), (0., 120.), (18., 30.)] {
                assert_eq!(bounds(Some(&index), cursor, index.total, 1.0, back, ahead),
                    (index.byte_at((time - back).max(0.0)), index.byte_after(time + ahead)));
            }
        }
    }

    #[test]
    fn far_page_hits_share_storage_and_an_evicted_read_keeps_its_bytes() {
        use crate::cache::{Hot, BLOCK};
        use std::sync::Arc;
        let mut hot = Hot::new(4);
        let page = Arc::new(vec![0x71; BLOCK as usize]);
        let far = 55_123;
        assert!(hot.get(far).is_none());
        assert!(hot.insert(far, page.clone(), far, 2).is_none());
        let pinned = hot.get(far).unwrap();
        assert!(Arc::ptr_eq(&page, &pinned));
        assert!(hot.get(far + 1).is_none());
        for n in 1..=4 {
            hot.insert(far + n, Arc::new(vec![n as u8; 64]), far + 10_000, 2);
        }
        assert!(hot.get(far).is_none());
        assert_eq!(pinned[BLOCK as usize - 1], 0x71);
        assert_eq!(hot.get(far + 4).unwrap()[0], 4);
    }
}
