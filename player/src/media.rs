use crate::index::SeekIndex;
use std::collections::VecDeque;

#[derive(Default)]
pub struct Rate {
    observations: VecDeque<(u64, u64, f64)>,
}

impl Rate {
    pub fn observe(&mut self, wall_second: u64, bytes: u64, media_seconds: f64) {
        if media_seconds <= 0.0 || !media_seconds.is_finite() { return; }
        if let Some(last) = self.observations.back_mut().filter(|last| last.0 == wall_second) {
            last.1 = last.1.saturating_add(bytes);
            last.2 += media_seconds;
        } else { self.observations.push_back((wall_second, bytes, media_seconds)); }
        self.prune(wall_second);
    }

    fn prune(&mut self, now: u64) {
        while self.observations.front().is_some_and(|sample| now.saturating_sub(sample.0) > 60)
            || self.observations.len() > 61 { self.observations.pop_front(); }
    }

    pub fn bytes_per_sec(&mut self, now: u64, seed: f64) -> f64 {
        self.prune(now);
        let bytes = self.observations.iter().map(|sample| sample.1 as f64).sum::<f64>();
        let seconds = self.observations.iter().map(|sample| sample.2).sum::<f64>();
        if seconds > 0.0 { (bytes / seconds).max(seed) * 1.5 } else { seed * 1.5 }
    }
}

pub fn bounds(index: Option<&SeekIndex>, cursor: u64, total: u64, bytes_per_sec: f64,
    back_s: f64, ahead_s: f64) -> (u64, u64) {
    match index.filter(|index| !index.is_empty()) {
        Some(index) => {
            let time = index.media_time_at_byte(cursor);
            (index.byte_at((time - back_s).max(0.0)), index.byte_after(time + ahead_s))
        }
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
}
