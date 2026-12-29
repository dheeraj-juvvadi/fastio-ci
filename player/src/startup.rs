use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Instant;
use std::net::TcpListener;
use std::sync::{Arc, Mutex};

struct Opening {
    state: Mutex<OpenState>,
    cancel: Arc<crate::transport::Cancellation>,
}

enum OpenState {
    Waiting(Observations),
    Ready(Arc<crate::cache::Cache>),
    Closed,
}

// mpv can receive bytes from the bound listener before start_bound returns.
// Coalesce early events instead of losing first-frame or blocking the late
// colour plan on an origin that has not finished opening.
#[derive(Default)]
struct Observations {
    duration: Option<f64>,
    position: Option<f64>,
    frame: bool,
}

impl Observations {
    fn apply(self, cache: &crate::cache::Cache) {
        if self.frame { cache.first_frame(); }
        if let Some(duration) = self.duration { cache.seed_rate(duration); }
        if let Some(time) = self.position { cache.observe_media(time); }
    }
}

impl Opening {
    fn observe(&self, event: Observations) {
        let cache = {
            let mut state = self.state.lock().expect("cache opening");
            match &mut *state {
                OpenState::Waiting(pending) => {
                    pending.duration = event.duration.or(pending.duration);
                    pending.position = event.position.or(pending.position);
                    pending.frame |= event.frame;
                    return;
                }
                OpenState::Ready(cache) => cache.clone(),
                OpenState::Closed => return,
            }
        };
        event.apply(&cache);
    }

    fn publish(&self, cache: Option<Arc<crate::cache::Cache>>) {
        let mut state = self.state.lock().expect("cache opening");
        if self.cancel.cancelled() { return; }
        let previous = std::mem::replace(&mut *state, OpenState::Closed);
        if let (OpenState::Waiting(pending), Some(cache)) = (previous, cache) {
            // Replay before publishing so a newer time-pos cannot be overwritten.
            pending.apply(&cache);
            *state = OpenState::Ready(cache);
        }
    }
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
        let opening = Arc::new(Opening {
            state: Mutex::new(OpenState::Waiting(Observations::default())),
            cancel: Arc::new(crate::transport::Cancellation::default()),
        });
        let state = opening.clone();
        std::thread::Builder::new().name("nvp-open".into()).spawn(move || {
            crate::resources::interactive();
            let cache = match crate::transport::owned(state.cancel.clone(), || open(listener)) {
                Ok(cache) => Some(Arc::new(cache)),
                Err(_) if state.cancel.cancelled() => return,
                Err(_) => {
                    eprintln!("nvp: origin_down reason=cache-open-failed; proxy listener closed; playback must fail over");
                    None
                }
            };
            state.publish(cache);
        })?;
        eprintln!("nvp: proxy-listening port={port} resolving=background");
        Ok(Self { opening, port })
    }

    pub fn url(&self) -> String { format!("http://127.0.0.1:{}/stream", self.port) }

    pub fn seed_rate(&self, duration: f64) {
        if duration.is_finite() && duration > 0.0 {
            self.opening.observe(Observations { duration: Some(duration), ..Default::default() });
        }
    }

    pub fn stats(&self) -> String {
        let cache = match &*self.opening.state.lock().expect("cache opening") {
            OpenState::Ready(cache) => cache.clone(),
            OpenState::Closed => return "unavailable".into(),
            OpenState::Waiting(_) => return "opening".into(),
        };
        cache.stats()
    }
}

fn observe_mpv(opening: Arc<Opening>, socket: String) {
    use std::io::{BufRead, Write};
    let deadline = Instant::now() + std::time::Duration::from_secs(30);
    let mut connection = loop {
        if opening.cancel.cancelled() || Instant::now() >= deadline { return; }
        if let Ok(connection) = std::os::unix::net::UnixStream::connect(&socket) { break connection; }
        std::thread::sleep(std::time::Duration::from_millis(10));
    };
    let _ = connection.set_read_timeout(Some(std::time::Duration::from_millis(500)));
    let subscribe = b"{\"command\":[\"observe_property\",1,\"time-pos\"]}\n\
                      {\"command\":[\"observe_property\",2,\"duration\"]}\n\
                      {\"command\":[\"observe_property\",3,\"core-idle\"]}\n";
    if connection.write_all(subscribe).is_err() { return; }
    let mut reader = std::io::BufReader::new(connection);
    let mut line = String::new();
    while !opening.cancel.cancelled() {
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
        let name = message["name"].as_str();
        let data = message["data"].as_f64();
        let event = Observations {
            frame: message["event"] == "playback-restart"
                || (name == Some("core-idle") && message["data"] == false),
            duration: data.filter(|&d| name == Some("duration") && d > 0.0),
            position: data.filter(|_| name == Some("time-pos")),
        };
        if event.frame || event.duration.is_some() || event.position.is_some() { opening.observe(event); }
    }
}

impl Drop for Proxy {
    fn drop(&mut self) {
        self.opening.cancel.cancel();
        let cache = std::mem::replace(&mut *self.opening.state.lock().expect("cache opening"), OpenState::Closed);
        drop(cache);
    }
}

pub struct Startup {
    opened: Instant,
    points: [AtomicU64; 7],
    reported: AtomicBool,
    indexed: AtomicBool,
}

impl Default for Startup {
    fn default() -> Self {
        Self { opened: Instant::now(), points: std::array::from_fn(|_| AtomicU64::new(u64::MAX)),
            reported: AtomicBool::new(false), indexed: AtomicBool::new(false) }
    }
}

impl Startup {
    pub fn opened(opened: Instant) -> Self { Self { opened, ..Self::default() } }

    pub fn mark(&self, point: usize) {
        if self.points[point].load(Ordering::Relaxed) != u64::MAX { return; }
        let _ = self.points[point].compare_exchange(u64::MAX,
            self.opened.elapsed().as_millis() as u64, Ordering::Relaxed, Ordering::Relaxed);
    }

    pub fn frame(&self) {
        self.mark(4);
        if self.reported.swap(true, Ordering::Relaxed) { return; }
        let point = |index: usize| match self.points[index].load(Ordering::Relaxed) {
            u64::MAX => "-".to_string(), value => format!("{value}ms"),
        };
        eprintln!("nvp: startup: open=0ms -> first_origin_byte={} -> tail/index_done={} -> first_mpv_byte={} -> resume_seek_served={} -> first_frame={} | index_ready={} resume_requested={}",
            point(0), point(1), point(2), point(3), point(4), point(5), point(6));
    }

    /// Point 1 also fires when any tail read completes, which can be before the
    /// index is parsed. Waiting on that made a warm guess its byte.
    pub fn finish_index(&self) {
        self.mark(5);
        self.indexed.store(true, Ordering::Release);
    }

    #[cfg(test)]
    pub fn forget_index(&self) { self.indexed.store(false, Ordering::Release); }

    /// The head parse and Cues load have finished (with or without an index).
    pub fn index_done(&self) -> bool { self.indexed.load(Ordering::Acquire) }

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
        assert_eq!(proxy.stats(), "opening");
        release_tx.send(()).unwrap();
        done_rx.recv_timeout(std::time::Duration::from_secs(1)).unwrap();
        drop(client);
    }

    #[test]
    fn early_events_coalesce_and_dropping_the_proxy_cancels_the_open() {
        let (ready_tx, ready_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let proxy = Proxy::open_with(move |_listener| {
            ready_tx.send(crate::transport::current_cancellation().unwrap()).unwrap();
            release_rx.recv_timeout(std::time::Duration::from_secs(2)).unwrap();
            anyhow::bail!("cancelled fixture")
        }).unwrap();
        let owner = ready_rx.recv_timeout(std::time::Duration::from_secs(1)).unwrap();
        proxy.seed_rate(60.0);
        proxy.seed_rate(75.0);
        proxy.seed_rate(0.0);
        proxy.opening.observe(Observations { frame: true, position: Some(12.0), ..Default::default() });
        proxy.opening.observe(Observations { position: Some(12.5), ..Default::default() });
        {
            let state = proxy.opening.state.lock().unwrap();
            let OpenState::Waiting(pending) = &*state else { panic!("premature open"); };
            assert_eq!(pending.duration, Some(75.0));
            assert_eq!(pending.position, Some(12.5));
            assert!(pending.frame);
        }
        assert!(!owner.cancelled());
        drop(proxy);
        assert!(owner.cancelled());
        release_tx.send(()).unwrap();
    }

    #[test]
    fn opening_range_follows_redirect_once_and_serves_the_same_body_without_head() {
        use std::io::{BufRead, BufReader, Read, Write};
        use std::net::TcpStream;
        use std::time::Duration;

        let origin = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = origin.local_addr().unwrap();
        let server = std::thread::spawn(move || {
            for path in ["/start", "/media"] {
                let (stream, _) = origin.accept().unwrap();
                stream.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
                let mut stream = BufReader::new(stream);
                let mut line = String::new();
                stream.read_line(&mut line).unwrap();
                assert!(line.starts_with(&format!("GET {path} ")), "{line}");
                let mut ranged = false;
                loop {
                    line.clear();
                    assert_ne!(stream.read_line(&mut line).unwrap(), 0);
                    if line == "\r\n" { break; }
                    ranged |= line.to_ascii_lowercase().starts_with("range: bytes=0-");
                }
                assert!(ranged, "every hop must carry the opening range");
                if path == "/start" {
                    stream.get_mut().write_all(b"HTTP/1.1 302 Found\r\nLocation: /media\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
                } else {
                    stream.get_mut().write_all(b"HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-7/8\r\nContent-Length: 8\r\nETag: \"fixture\"\r\nConnection: close\r\n\r\nabcdefgh").unwrap();
                }
            }
            // No listener remains for a second media open.
        });
        let dir = std::env::temp_dir().join(format!("nvp-open-{}-{}", std::process::id(), address.port()));
        let config = crate::cache::Config { dir: dir.to_string_lossy().into_owned(), hot_mb: 16,
            ahead_mb: 8, chunk_mb: 1 };
        let cache = crate::cache::Cache::start_bound(&format!("http://{address}/start"), config,
            None, TcpListener::bind("127.0.0.1:0").unwrap()).unwrap();
        server.join().unwrap();
        assert_eq!(cache.measured_packet_length(), Some(8));
        let mut client = TcpStream::connect(("127.0.0.1", cache.port())).unwrap();
        client.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        client.write_all(b"GET /stream HTTP/1.1\r\nHost: localhost\r\nRange: bytes=0-7\r\nConnection: close\r\n\r\n").unwrap();
        let mut data = Vec::new();
        client.read_to_end(&mut data).unwrap();
        assert!(data.ends_with(b"\r\n\r\nabcdefgh"));
        drop(cache);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn one_ranged_get_reports_the_representation_size_not_the_probe_size() {
        use std::io::{BufRead, BufReader, Write};
        let origin = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = origin.local_addr().unwrap();
        let server = std::thread::spawn(move || {
            let (mut stream, _) = origin.accept().unwrap();
            drop(origin); // A second metadata request cannot succeed.
            stream.set_read_timeout(Some(std::time::Duration::from_secs(2))).unwrap();
            let mut reader = BufReader::new(&stream);
            let mut request = String::new();
            while !request.ends_with("\r\n\r\n") {
                assert_ne!(reader.read_line(&mut request).unwrap(), 0);
            }
            assert!(request.starts_with("GET /metadata "));
            assert!(request.to_ascii_lowercase().contains("\r\nrange: bytes=0-0\r\n"));
            stream.write_all(b"HTTP/1.1 206 Partial Content\r\nContent-Type: video/x-matroska\r\n\
                Content-Length: 1\r\nContent-Range: bytes 0-0/9876543210\r\nETag: \"fixture\"\r\n\
                Connection: close\r\n\r\nx").unwrap();
        });
        let info = crate::cache::origin_info(&format!("http://{address}/metadata")).unwrap();
        server.join().unwrap();
        assert_eq!(info.len, 9_876_543_210);
        assert_eq!(info.ctype, "video/x-matroska");
        assert!(info.measured);
    }

    #[test]
    fn a_finished_tail_read_is_not_a_finished_index() {
        let startup = Startup::default();
        startup.mark(1);
        assert!(!startup.index_done());
        startup.finish_index();
        assert!(startup.index_done());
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
