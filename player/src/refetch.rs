use std::collections::VecDeque;

/// Count attempts at the first missing byte. The end may move on a split,
/// a corrected file length or a short response. None constitutes progress.
/// Different starts can be legitimate concurrent partitions of an open GET.
#[derive(Default)]
pub struct Guard { attempts: VecDeque<(u64, u8)> }

impl Guard {
    pub fn begin(&mut self, offset: u64, length: u64) -> bool {
        if length == 0 { return false; }
        if let Some(attempt) = self.attempts.iter_mut().find(|entry| entry.0 == offset) {
            if attempt.1 >= 3 { return false; }
            attempt.1 += 1;
        } else {
            if self.attempts.len() >= 64 { self.attempts.pop_front(); }
            self.attempts.push_back((offset, 1));
        }
        true
    }

    pub fn complete(&mut self, start: u64, end: u64) {
        self.attempts.retain(|entry| entry.0 < start || entry.0 >= end);
    }

    pub fn clear(&mut self) { self.attempts.clear(); }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resizing_a_failed_range_never_resets_its_budget() {
        let mut guard = Guard::default();
        assert!(!guard.begin(100, 0));
        for length in [4096, 2048, 8192] { assert!(guard.begin(100, length)); }
        assert!(!guard.begin(100, 1));
        assert!(guard.begin(101, 1000), "independent helper");
        guard.complete(101, 110);
        guard.complete(0, 100);
        assert!(!guard.begin(100, 4096), "neighbouring bytes are not progress");
        guard.complete(99, 101);
        assert!(guard.begin(100, 4096));
    }

    #[test]
    fn repeated_no_progress_range_stops_after_three_and_success_resets() {
        let mut guard = Guard::default();
        for _ in 0..3 { assert!(guard.begin(1024, 716522)); }
        assert!(!guard.begin(1024, 716522));
        guard.complete(1024, 1024 + 716522);
        assert!(guard.begin(1024, 716522));
        for offset in 0..1000 { assert!(guard.begin(offset, 1)); }
        assert_eq!(guard.attempts.len(), 64);
        guard.clear();
        assert!(guard.attempts.is_empty());
    }
}
