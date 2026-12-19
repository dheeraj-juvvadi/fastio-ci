use std::collections::VecDeque;

#[derive(Default)]
pub struct Guard { attempts: VecDeque<(u64, u64, u8)> }

impl Guard {
    pub fn begin(&mut self, offset: u64, length: u64) -> bool {
        if let Some(attempt) = self.attempts.iter_mut().find(|entry| entry.0 == offset && entry.1 == length) {
            if attempt.2 >= 3 { return false; }
            attempt.2 += 1;
        } else {
            if self.attempts.len() >= 64 { self.attempts.pop_front(); }
            self.attempts.push_back((offset, length, 1));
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
