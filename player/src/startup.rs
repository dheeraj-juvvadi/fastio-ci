use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Instant;
use std::net::TcpListener;
use std::sync::{Arc, Condvar, Mutex};

struct Opening {
    result: Mutex<Option<Option<Arc<crate::cache::Cache>>>>,
    ready: Condvar,
    stopped: AtomicBool,
}

/// Bind before resolving the origin. The kernel queues mpv's first connection
/// until the cache takes this same listener; no second local proxy is needed.
pub struct Proxy {
    opening: Arc<Opening>,
    port: u16,
}

impl Proxy {
    pub fn start(url: &str, duration: Option<f64>) -> std::io::Result<Self> {
        let socket = std::env::var("NVP_MPV_IPC")
            .unwrap_or_else(|_| format!("/tmp/nvp-play-{}.sock", std::process::id()));
        let socket = crate::control::resolved(&socket);
        std::env::set_var("NVP_MPV_IPC", &socket);
        let url = url.to_string();
        let proxy = Self::open_with(move |listener| {
            crate::cache::Cache::start_bound(&url, crate::cache::Config::from_env(), duration, listener)
        })?;
        let opening = proxy.opening.clone();
        std::thread::spawn(move || observe_mpv(opening, socket));
        Ok(proxy)
    }

    fn open_with<F>(open: F) -> std::io::Result<Self>
    where F: FnOnce(TcpListener) -> anyhow::Result<crate::cache::Cache> + Send + 'static {
        let listener = TcpListener::bind("127.0.0.1:0")?;
        let port = listener.local_addr()?.port();
        let opening = Arc::new(Opening { result: Mutex::new(None), ready: Condvar::new(),
            stopped: AtomicBool::new(false) });
        let state = opening.clone();
        std::thread::Builder::new().name("nvp-open".into()).spawn(move || {
            let cache = match open(listener) {
                Ok(cache) => Some(Arc::new(cache)),
                Err(_) => {
                    eprintln!("nvp: origin_down reason=cache-open-failed; proxy listener closed; playback must fail over");
                    None
                }
            };
            let mut result = state.result.lock().expect("cache opening");
            if !state.stopped.load(Ordering::Acquire) { *result = Some(cache); }
            state.ready.notify_all();
        })?;
        eprintln!("nvp: proxy-listening port={port} resolving=background");
        Ok(Self { opening, port })
    }

    pub fn url(&self) -> String { format!("http://127.0.0.1:{}/stream", self.port) }

    pub fn seed_rate(&self, duration: f64) {
        let mut result = self.opening.result.lock().expect("cache opening");
        while result.is_none() && !self.opening.stopped.load(Ordering::Acquire) {
            result = self.opening.ready.wait(result).expect("cache opening");
        }
        if let Some(Some(cache)) = result.as_ref() { cache.seed_rate(duration); }
    }

    pub fn stats(&self) -> String {
        match self.opening.result.lock().expect("cache opening").as_ref() {
            Some(Some(cache)) => cache.stats(),
            Some(None) => "unavailable".into(),
            None => "opening".into(),
        }
    }
}

fn observe_mpv(opening: Arc<Opening>, socket: String) {
    use std::io::{BufRead, Write};
    let deadline = Instant::now() + std::time::Duration::from_secs(30);
    let mut connection = loop {
        if opening.stopped.load(Ordering::Acquire) || Instant::now() >= deadline { return; }
        if let Ok(connection) = std::os::unix::net::UnixStream::connect(&socket) { break connection; }
        std::thread::sleep(std::time::Duration::from_millis(10));
    };
    let _ = connection.set_read_timeout(Some(std::time::Duration::from_millis(500)));
    for (id, property) in [(1, "time-pos"), (2, "duration"), (3, "core-idle")] {
        let request = serde_json::json!({"command": ["observe_property", id, property]});
        if writeln!(connection, "{request}").is_err() { return; }
    }
    let mut reader = std::io::BufReader::new(connection);
    let mut line = String::new();
    while !opening.stopped.load(Ordering::Acquire) {
        match reader.read_line(&mut line) {
            Ok(0) => return,
            Ok(_) => {}
            Err(error) if matches!(error.kind(), std::io::ErrorKind::WouldBlock
                | std::io::ErrorKind::TimedOut) => continue,
            Err(_) => return,
        }
        let message = serde_json::from_str::<serde_json::Value>(&line);
        line.clear();
        let Ok(message) = message else { continue; };
        let cache = opening.result.lock().expect("cache opening").as_ref().cloned().flatten();
        let Some(cache) = cache else { continue; };
        if message["event"] == "playback-restart" { cache.first_frame(); }
        match message["name"].as_str() {
            Some("duration") => { if let Some(duration) = message["data"].as_f64() { cache.seed_rate(duration); } }
            Some("time-pos") => { if let Some(time) = message["data"].as_f64() { cache.observe_media(time); } }
            Some("core-idle") if message["data"] == false => cache.first_frame(),
            _ => {}
        }
    }
}

impl Drop for Proxy {
    fn drop(&mut self) {
        self.opening.stopped.store(true, Ordering::Release);
        let cache = self.opening.result.lock().expect("cache opening").take();
        self.opening.ready.notify_all();
        drop(cache);
    }
}

pub struct Startup {
    opened: Instant,
    points: [AtomicU64; 5],
    reported: AtomicBool,
}

impl Default for Startup {
    fn default() -> Self {
        Self { opened: Instant::now(), points: std::array::from_fn(|_| AtomicU64::new(u64::MAX)),
            reported: AtomicBool::new(false) }
    }
}

impl Startup {
    pub fn opened(opened: Instant) -> Self { Self { opened, ..Self::default() } }

    pub fn mark(&self, point: usize) {
        let _ = self.points[point].compare_exchange(u64::MAX,
            self.opened.elapsed().as_millis() as u64, Ordering::Relaxed, Ordering::Relaxed);
    }

    pub fn frame(&self) {
        self.mark(4);
        if self.reported.swap(true, Ordering::Relaxed) { return; }
        let point = |index: usize| match self.points[index].load(Ordering::Relaxed) {
            u64::MAX => "-".to_string(), value => format!("{value}ms"),
        };
        eprintln!("nvp: startup: open=0ms -> first_origin_byte={} -> tail/index_done={} -> first_mpv_byte={} -> resume_seek_served={} -> first_frame={}",
            point(0), point(1), point(2), point(3), point(4));
    }

    /// The head parse and Cues load have finished (with or without an index).
    pub fn index_done(&self) -> bool { self.points[1].load(Ordering::Relaxed) != u64::MAX }

    pub fn frame_seen(&self) -> bool { self.points[4].load(Ordering::Relaxed) != u64::MAX }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn proxy_accepts_connections_while_origin_open_is_blocked() {
        let (ready_tx, ready_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let (done_tx, done_rx) = std::sync::mpsc::channel();
        let proxy = Proxy::open_with(move |listener| {
            ready_tx.send(()).unwrap();
            release_rx.recv().unwrap();
            listener.accept().unwrap();
            done_tx.send(()).unwrap();
            anyhow::bail!("synthetic origin unavailable")
        }).unwrap();
        ready_rx.recv_timeout(std::time::Duration::from_secs(1)).unwrap();
        let client = std::net::TcpStream::connect(("127.0.0.1", proxy.port)).unwrap();
        assert!(proxy.opening.result.lock().unwrap().is_none());
        release_tx.send(()).unwrap();
        done_rx.recv_timeout(std::time::Duration::from_secs(1)).unwrap();
        drop(client);
    }

    #[test]
    fn startup_points_are_recorded_once_and_frame_is_idempotent() {
        let startup = Startup::default();
        startup.mark(0);
        let original = startup.points[0].load(Ordering::Relaxed);
        startup.mark(0);
        assert_eq!(startup.points[0].load(Ordering::Relaxed), original);
        assert!(!startup.frame_seen());
        startup.frame();
        startup.frame();
        assert!(startup.frame_seen());
        assert!(startup.reported.load(Ordering::Relaxed));
    }
}
