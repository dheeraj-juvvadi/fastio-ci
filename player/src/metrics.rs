use serde_json::{json, Value};
use std::io::Read;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;

thread_local! {
    static REQUEST: std::cell::Cell<Option<(Instant, u64, u64)>> = const { std::cell::Cell::new(None) };
}

pub fn issued() {
    REQUEST.with(|request| if let Some((started, offset, length)) = request.get() {
        eprintln!("nvp: origin-issued offset={offset} length={length} dispatch_ms={:.3}",
            started.elapsed().as_secs_f64() * 1000.0);
    });
}

#[derive(Default)]
pub struct Counters {
    requests: AtomicU64,
    success: AtomicU64,
    partial: AtomicU64,
    limited: AtomicU64,
    client_error: AtomicU64,
    server_error: AtomicU64,
    early: AtomicU64,
    fetched: AtomicU64,
    served: AtomicU64,
    written: AtomicU64,
}

impl Counters {
    fn response(&self, status: u16) {
        self.requests.fetch_add(1, Ordering::Relaxed);
        let counter = match status {
            200..=299 => Some(&self.success),
            400..=499 => Some(&self.client_error),
            500..=599 => Some(&self.server_error),
            _ => None,
        };
        if let Some(counter) = counter {
            counter.fetch_add(1, Ordering::Relaxed);
        }
        if status == 206 { self.partial.fetch_add(1, Ordering::Relaxed); }
        if status == 429 { self.limited.fetch_add(1, Ordering::Relaxed); }
    }

    pub fn snapshot(&self, ahead_s: f64, hot_bytes: u64) -> Value {
        let load = |counter: &AtomicU64| counter.load(Ordering::Relaxed);
        json!({
            "origin_requests": load(&self.requests), "status_2xx": load(&self.success),
            "status_206": load(&self.partial), "status_429": load(&self.limited),
            "status_4xx": load(&self.client_error), "status_5xx": load(&self.server_error),
            "ended_early": load(&self.early), "peak_conns": crate::transport::budget().peak(),
            "bytes_fetched": load(&self.fetched), "bytes_served": load(&self.served),
            "cold_bytes_written": load(&self.written), "ahead_s": ahead_s,
            "hot_bytes": hot_bytes,
        })
    }
}

pub fn counters() -> &'static Counters {
    static COUNTERS: std::sync::OnceLock<Counters> = std::sync::OnceLock::new();
    COUNTERS.get_or_init(Counters::default)
}

pub fn served(bytes: u64) { counters().served.fetch_add(bytes, Ordering::Relaxed); }
pub fn written(bytes: u64) { counters().written.fetch_add(bytes, Ordering::Relaxed); }

pub struct Response(ureq::http::Response<ureq::Body>, u64, Instant);

impl std::ops::Deref for Response {
    type Target = ureq::http::Response<ureq::Body>;
    fn deref(&self) -> &Self::Target { &self.0 }
}

impl Response {
    pub fn reader(&mut self) -> Reader<'_> {
        let expected = self.0.body().content_length();
        let (offset, started) = (self.1, self.2);
        Reader { body: self.0.body_mut().as_reader(), expected, received: 0, ended: false,
            offset, started }
    }
}

pub struct Reader<'body> {
    body: ureq::BodyReader<'body>,
    expected: Option<u64>,
    received: u64,
    ended: bool,
    offset: u64,
    started: Instant,
}

impl Reader<'_> {
    fn done(&self, how: &str) {
        let ms = self.started.elapsed().as_secs_f64() * 1000.0;
        let mbps = if ms > 0.0 { self.received as f64 * 8.0 / ms / 1000.0 } else { 0.0 };
        eprintln!("nvp: origin-done offset={} got={} expected={} ms={ms:.0} mbps={mbps:.1} end={how} live_conns={}",
            self.offset, self.received, self.expected.map(|e| e as i64).unwrap_or(-1),
            crate::transport::budget().live());
    }
}

impl Drop for Reader<'_> {
    fn drop(&mut self) {
        // Dropped before the body ended: the caller abandoned the transfer
        // (seek, stale window) and the socket closes with bytes unread.
        if !self.ended { self.done("dropped"); }
    }
}

impl Read for Reader<'_> {
    fn read(&mut self, output: &mut [u8]) -> std::io::Result<usize> {
        let result = self.body.read(output);
        if let Ok(amount) = result {
            if amount > 0 && self.received == 0 {
                eprintln!("nvp: origin-first-byte offset={} ttfb_ms={:.3}",
                    self.offset, self.started.elapsed().as_secs_f64() * 1000.0);
            }
            self.received += amount as u64;
            counters().fetched.fetch_add(amount as u64, Ordering::Relaxed);
        }
        if !output.is_empty() && !self.ended
            && (matches!(result, Ok(0)) || result.is_err()) {
            self.ended = true;
            let short = self.expected.is_some_and(|expected| self.received < expected);
            if short {
                counters().early.fetch_add(1, Ordering::Relaxed);
            }
            self.done(if result.is_err() { "error" } else if short { "short" } else { "eof" });
        }
        result
    }
}

pub fn request(request: ureq::RequestBuilder<ureq::typestate::WithoutBody>,
    offset: u64, length: u64) -> Result<Response, ureq::Error> {
    request_since(request, offset, length, Instant::now())
}

pub fn request_since(request: ureq::RequestBuilder<ureq::typestate::WithoutBody>,
    offset: u64, length: u64, requested_at: Instant) -> Result<Response, ureq::Error> {
    let started = Instant::now();
    REQUEST.with(|current| current.set(Some((requested_at, offset, length))));
    let result = request.call();
    REQUEST.with(|current| current.set(None));
    let status = result.as_ref().map(|response| response.status().as_u16()).unwrap_or(0);
    counters().response(status);
    eprintln!("nvp: origin offset={offset} length={length} status={status} ttfb_ms={:.3} live_conns={}",
        started.elapsed().as_secs_f64() * 1000.0, crate::transport::budget().live());
    if let Err(e) = &result { eprintln!("nvp: origin-error offset={offset} {e}"); }
    result.map(|r| Response(r, offset, started))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn status_counts_are_cumulative_and_overlap_correctly() {
        let counters = Counters::default();
        for status in [200, 206, 429, 404, 503, 0] { counters.response(status); }
        let stats = counters.snapshot(120.0, 4096);
        for (name, expected) in [("origin_requests", 6), ("status_2xx", 2),
            ("status_206", 1), ("status_429", 1), ("status_4xx", 2), ("status_5xx", 1)] {
            assert_eq!(stats[name], expected);
        }
        assert_eq!(stats["ahead_s"], 120.0);
        assert_eq!(stats["hot_bytes"], 4096);
    }
}
