use crate::daemon::Message;
use std::collections::VecDeque;
use std::sync::{mpsc, Condvar, Mutex};
use std::time::{Duration, Instant};

const REFRESH_AGE: Duration = Duration::from_secs(2 * 3600 + 15 * 60);
const NOTICE_GAP: Duration = Duration::from_secs(45);
static NOTICES: Mutex<VecDeque<Instant>> = Mutex::new(VecDeque::new());

struct State {
    version: u64,
    minted: Instant,
    notified: Option<Instant>,
    sink: Option<(String, mpsc::SyncSender<Message>)>,
    stopped: bool,
}

pub struct Link {
    state: Mutex<State>,
    changed: Condvar,
}

impl Default for Link {
    fn default() -> Self {
        Self { state: Mutex::new(State { version: 0, minted: Instant::now(),
            notified: None, sink: None, stopped: false }), changed: Condvar::new() }
    }
}

pub fn expired_status(status: u16) -> bool { matches!(status, 401 | 403 | 404 | 410) }
pub fn age_due(age: Duration) -> bool { age >= REFRESH_AGE }

impl Link {
    pub fn subscribe(&self, key: String, sender: mpsc::SyncSender<Message>) {
        self.state.lock().expect("link state").sink = Some((key, sender));
    }

    pub fn version(&self) -> u64 { self.state.lock().expect("link state").version }
    pub fn stop(&self) {
        self.state.lock().expect("link state").stopped = true;
        self.changed.notify_all();
    }

    pub fn swapped(&self) {
        let mut state = self.state.lock().expect("link state");
        state.version += 1;
        state.minted = Instant::now();
        state.notified = None;
        self.changed.notify_all();
    }

    /// A proactive renewal: the app minted the same file again before the old
    /// link expired. Restart the expiry clock without bumping `version`, so
    /// response bodies already streaming on the old (still valid) link keep
    /// running instead of breaking and re-requesting their ranges.
    pub fn renewed(&self) {
        let mut state = self.state.lock().expect("link state");
        state.minted = Instant::now();
        state.notified = None;
    }

    #[cfg(test)]
    pub fn age(&self) -> Duration { self.state.lock().expect("link state").minted.elapsed() }

    /// Wake reads parked on an origin failure so they fetch again, without
    /// claiming a fresh link: the expiry clock (`minted`) keeps running.
    pub fn retry(&self) {
        let mut state = self.state.lock().expect("link state");
        state.version += 1;
        self.changed.notify_all();
    }

    pub fn notice_status(&self, status: u16) {
        if expired_status(status) { self.notice(false); }
    }

    pub fn check_age(&self) { self.notice(true); }

    /// `reason` tells the app whether the link already failed ("status": an
    /// expiry status came back) or is only old ("age"), so it can renew
    /// gently while the old link still works.
    fn notice(&self, age_only: bool) {
        let mut state = self.state.lock().expect("link state");
        if age_only && !age_due(state.minted.elapsed()) { return; }
        if state.notified.is_some_and(|last| last.elapsed() < NOTICE_GAP) { return; }
        let Some((key, sender)) = state.sink.as_ref() else { return };
        let mut notices = NOTICES.lock().expect("link notice budget");
        while notices.front().is_some_and(|last| last.elapsed() >= Duration::from_secs(60)) {
            notices.pop_front();
        }
        if notices.len() >= 20 { return; }
        let reason = if age_only { "age" } else { "status" };
        if sender.try_send(Message::Link(key.clone(), reason)).is_ok() {
            notices.push_back(Instant::now());
            state.notified = Some(Instant::now());
        }
    }

    #[cfg(test)]
    pub fn wait_for_swap(&self, version: u64, timeout: Duration) -> bool {
        let state = self.state.lock().expect("link state");
        let (state, _) = self.changed.wait_timeout_while(state, timeout,
            |state| state.version == version && !state.stopped).expect("link swap");
        state.version != version
    }

    pub fn wait_for_swap_until(&self, version: u64, cancelled: impl Fn() -> bool) -> bool {
        let mut state = self.state.lock().expect("link state");
        loop {
            if state.stopped || cancelled() { return false; }
            if state.version != version { return true; }
            let (next, _) = self.changed.wait_timeout(state, Duration::from_millis(100))
                .expect("link swap");
            state = next;
        }
    }

    pub fn origin_down(&self, reason: &'static str) {
        let state = self.state.lock().expect("link state");
        if let Some((key, sender)) = &state.sink {
            let _ = sender.try_send(Message::OriginDown(key.clone(), reason));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_expiry_statuses_and_two_hours_fifteen_trigger_refresh() {
        for status in [401, 403, 404, 410] { assert!(expired_status(status)); }
        for status in [200, 206, 408, 429, 500, 503] { assert!(!expired_status(status)); }
        assert!(!age_due(Duration::from_secs(8099)));
        assert!(age_due(Duration::from_secs(8100)));
    }
    #[test]
    fn duplicate_notices_are_coalesced_and_swap_wakes_waiters() {
        let link = std::sync::Arc::new(Link::default());
        let (sender, receiver) = mpsc::sync_channel(4);
        link.subscribe("test-key".to_string(), sender);
        link.notice_status(403);
        link.notice_status(410);
        assert!(matches!(receiver.try_recv(), Ok(Message::Link(_, "status"))));
        assert!(receiver.try_recv().is_err());
        let waiting = link.clone();
        let waiter = std::thread::spawn(move || waiting.wait_for_swap(0, Duration::from_secs(1)));
        link.swapped();
        assert!(waiter.join().unwrap());
    }

    #[test]
    fn swap_wait_ends_on_stop_cancellation_and_version_change() {
        let link = std::sync::Arc::new(Link::default());
        let cancelled = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let (sender, receiver) = mpsc::sync_channel(1);
        let waiting = link.clone();
        let flag = cancelled.clone();
        let waiter = std::thread::spawn(move || {
            let result = waiting.wait_for_swap_until(0, || flag.load(std::sync::atomic::Ordering::Acquire));
            let _ = sender.send(result);
        });
        cancelled.store(true, std::sync::atomic::Ordering::Release);
        assert!(!receiver.recv_timeout(Duration::from_secs(1)).unwrap());
        waiter.join().unwrap();
        link.swapped();
        assert!(link.wait_for_swap_until(0, || false));
        link.stop();
        assert!(!link.wait_for_swap_until(0, || false));
    }

    #[test]
    fn renewal_restarts_the_expiry_clock_without_breaking_streams() {
        let link = Link::default();
        {
            let mut state = link.state.lock().unwrap();
            state.minted = Instant::now() - Duration::from_secs(8200);
            state.notified = Some(Instant::now());
        }
        let version = link.version();
        assert!(age_due(link.age()));
        link.renewed();
        assert_eq!(link.version(), version, "a renewal must not break bodies on the old link");
        assert!(!age_due(link.age()));
        assert!(link.state.lock().unwrap().notified.is_none());
    }

    #[test]
    fn age_notices_say_age_and_status_notices_say_status() {
        let link = Link::default();
        let (sender, receiver) = mpsc::sync_channel(4);
        link.subscribe("reason-key".to_string(), sender);
        link.state.lock().unwrap().minted = Instant::now() - Duration::from_secs(8100);
        link.check_age();
        assert!(matches!(receiver.try_recv(), Ok(Message::Link(_, "age"))));
        // A fresh link is not age-due, so check_age stays quiet after a renewal.
        link.renewed();
        link.check_age();
        assert!(receiver.try_recv().is_err());
        link.notice_status(410);
        assert!(matches!(receiver.try_recv(), Ok(Message::Link(_, "status"))));
    }
}
