//! Diagnostic log. Every stdout/stderr line of this process (and of the mpv it
//! spawns) is copied, with wall clock and +ms since start, into
//! ~/Library/Logs/fastio/nvp-<stamp>-<mode>-<pid>.log. Console output stays
//! byte-identical so the app's parsing is unaffected. Non-local URLs are cut
//! to scheme://host/<redacted> before they reach the file. NVP_DIAG=0 disables.
use std::collections::VecDeque;
use std::fs::File;
use std::io::{BufRead, BufReader, Write};
use std::os::fd::FromRawFd;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

static START: OnceLock<Instant> = OnceLock::new();
static SESSION: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static DIR: OnceLock<Option<PathBuf>> = OnceLock::new();

// Keep the incident trail separate from the text log and the daemon's stats
// response. Its schema has no strings, file identities, hosts or raw payloads.
const HISTORY_LIMIT: usize = 256;
const HISTORY_MS: u64 = 90_000;
const REPORT_INTERVAL_MS: u64 = 10_000;

#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum RetryKind { Transport, Body, Idle, Starvation }

#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum HelperStop { Paused, Seeking, Stale, Epoch, NoDemand }

#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub(crate) enum PlaybackEvent {
    Reserve {
        player_ms: Option<u64>, helper_ms: u64, useful_bps: Option<u64>,
        upcoming_bps: Option<u64>, nominal_bps: u64, helper_active: bool,
        helper_starts: u64, throttled: bool, paused: bool, seeking: bool,
        first_frame: bool, waiting_for_cache: bool,
    },
    Player {
        player_ms: Option<u64>, paused: Option<bool>, seeking: Option<bool>,
        waiting_for_cache: Option<bool>, window_hidden: Option<bool>,
        first_frame: Option<bool>, decoder_drops: Option<u64>, display_drops: Option<u64>,
    },
    Connect { ms: u64, succeeded: bool },
    Response { request: u64, priority: u8, status: u16, headers_ms: u64 },
    FirstByte { request: u64, ms: u64 },
    Abandoned { request: u64, received: u64 },
    Helper { started: bool, predicted: Option<bool>, starved: Option<bool>, stop: Option<HelperStop> },
    Retry { kind: RetryKind, attempt: Option<u64> },
    Cooldown { seconds: u64 },
    CacheWait { ms: u64 },
}

#[derive(Clone, Copy, serde::Serialize)]
struct Observation {
    at_ms: u64,
    #[serde(flatten)]
    event: PlaybackEvent,
}

#[derive(Default)]
struct History {
    events: VecDeque<Observation>,
    waiting: bool,
    inactive_at: Option<u64>,
    pending: bool,
    reported: Option<u64>,
}

impl History {
    fn prune(&mut self, now: u64) {
        while self.events.front().is_some_and(|e| now.saturating_sub(e.at_ms) > HISTORY_MS) {
            self.events.pop_front();
        }
    }

    fn push(&mut self, now: u64, event: PlaybackEvent) {
        self.prune(now);
        if self.events.len() == HISTORY_LIMIT { self.events.pop_front(); }
        let waiting = match event {
            PlaybackEvent::Reserve { paused, seeking, first_frame, waiting_for_cache, .. } => {
                self.inactive_at = (paused || seeking || !first_frame).then_some(now);
                Some(self.inactive_at.is_none() && waiting_for_cache)
            }
            PlaybackEvent::Player { paused, seeking, window_hidden, first_frame, waiting_for_cache, .. } => {
                if paused == Some(true) || seeking == Some(true) || window_hidden == Some(true)
                    || first_frame == Some(false) {
                    self.inactive_at = Some(now);
                    Some(false)
                } else if paused == Some(false) && seeking == Some(false) {
                    self.inactive_at = None;
                    waiting_for_cache
                } else { None }
            }
            _ => None,
        };
        if let Some(waiting) = waiting {
            self.pending |= waiting && !self.waiting;
            self.waiting = waiting;
        }
        // A real proxy wait may start and finish between player reports.
        // Keep its duration distinct from the decoder's buffering flag.
        if let PlaybackEvent::CacheWait { ms } = event {
            self.pending |= ms >= 500 && self.inactive_at.is_none_or(|at| now.saturating_sub(at) > 5_000);
        }
        self.events.push_back(Observation { at_ms: now, event });
    }

    fn take_report(&mut self, now: u64) -> Option<Vec<Observation>> {
        if !self.pending || self.reported.is_some_and(|at| now.saturating_sub(at) < REPORT_INTERVAL_MS) {
            return None;
        }
        self.pending = false;
        self.prune(now);
        if self.events.is_empty() { return None; }
        self.reported = Some(now);
        Some(self.events.iter().copied().collect())
    }
}

fn history() -> &'static Mutex<History> {
    static HISTORY: OnceLock<Mutex<History>> = OnceLock::new();
    HISTORY.get_or_init(|| Mutex::new(History::default()))
}

pub(crate) fn record(event: PlaybackEvent) {
    if enabled() {
        history().lock().unwrap_or_else(|e| e.into_inner()).push(ms(), event);
    }
}

pub(crate) fn seconds_ms(seconds: f64) -> Option<u64> {
    (seconds.is_finite() && seconds >= 0.0).then(|| (seconds * 1000.0).round() as u64)
}

// The cache and transport already emit the measured waits and TCP timings
// on stderr. Only these specific numeric fields cross into the history.
fn diagnostic_event(line: &str) -> Option<PlaybackEvent> {
    use PlaybackEvent::*;
    let (kind, fields) = line.strip_prefix("nvp: ")?.split_once(' ')?;
    let number = |name| field(fields, name)?.parse::<u64>().ok();
    match kind {
        "tcp-connect" | "tcp-connect-failed" =>
            Some(Connect { ms: number("ms")?, succeeded: kind == "tcp-connect" }),
        "client-wait" => Some(CacheWait { ms: number("ms")? }),
        "origin-assist" | "origin-assist-cancel" => {
            let stop = match field(fields, "reason") {
                Some("paused") => Some(HelperStop::Paused),
                Some("seeking") => Some(HelperStop::Seeking),
                Some("stale") => Some(HelperStop::Stale),
                Some("epoch") => Some(HelperStop::Epoch),
                Some("no-demand") => Some(HelperStop::NoDemand),
                _ => None,
            };
            Some(Helper { started: kind == "origin-assist", predicted: flag(fields, "predicted"),
                starved: flag(fields, "starved"), stop })
        }
        "origin-transport-retry" => Some(Retry { kind: RetryKind::Transport, attempt: number("try") }),
        "origin-body-retry" => Some(Retry { kind: RetryKind::Body, attempt: number("try") }),
        "origin-idle-timeout" => Some(Retry { kind: RetryKind::Idle, attempt: None }),
        "origin-reopen" if field(fields, "reason") == Some("decoder-starved") =>
            Some(Retry { kind: RetryKind::Starvation, attempt: None }),
        "mpv-state" => player_event(fields),
        "stats" if fields.contains("\"app_state\"") => {
            let value: serde_json::Value = serde_json::from_str(fields).ok()?;
            player_event(value.get("app_state")?.as_str()?)
        }
        _ => None,
    }
}

fn field<'a>(fields: &'a str, name: &str) -> Option<&'a str> {
    fields.split_ascii_whitespace().find_map(|part| part.strip_prefix(name)?.strip_prefix('='))
}

fn flag(fields: &str, name: &str) -> Option<bool> {
    match field(fields, name)? {
        "1" | "true" => Some(true),
        "0" | "false" => Some(false),
        _ => None,
    }
}

fn player_event(fields: &str) -> Option<PlaybackEvent> {
    let paused = flag(fields, "pause").or_else(|| flag(fields, "paused"));
    let seeking = flag(fields, "seeking");
    let waiting_for_cache = flag(fields, "paused-for-cache").or_else(|| flag(fields, "buffering"));
    let player_ms = field(fields, "demuxer-cache-duration").or_else(|| field(fields, "buffer_ahead_s"))
        .and_then(|v| v.parse().ok()).and_then(seconds_ms);
    let window_hidden = flag(fields, "window_hidden").or_else(|| flag(fields, "hidden"))
        .or_else(|| flag(fields, "window-minimized"));
    let decoder_drops = field(fields, "decoder-frame-drop-count").or_else(|| field(fields, "decoder_drops"))
        .and_then(|v| v.parse().ok());
    let display_drops = field(fields, "frame-drop-count").or_else(|| field(fields, "display_drops"))
        .and_then(|v| v.parse().ok());
    if paused.is_none() && seeking.is_none() && waiting_for_cache.is_none() && player_ms.is_none()
        && window_hidden.is_none() && decoder_drops.is_none() && display_drops.is_none() { return None; }
    Some(PlaybackEvent::Player { player_ms, paused, seeking, waiting_for_cache, window_hidden,
        first_frame: flag(fields, "frame"), decoder_drops, display_drops })
}

pub fn enabled() -> bool {
    std::env::var("NVP_DIAG").map(|v| v != "0").unwrap_or(true)
}

/// Milliseconds since the process installed the diagnostic log.
pub fn ms() -> u64 {
    let elapsed = START.get_or_init(Instant::now).elapsed().as_millis() as u64;
    elapsed.saturating_sub(SESSION.load(std::sync::atomic::Ordering::Relaxed))
}

pub fn session_open() {
    let mut history = history().lock().unwrap_or_else(|e| e.into_inner());
    SESSION.store(START.get_or_init(Instant::now).elapsed().as_millis() as u64,
        std::sync::atomic::Ordering::Relaxed);
    *history = History::default();
}

pub fn dir() -> Option<PathBuf> {
    DIR.get_or_init(|| {
        if !enabled() { return None; }
        let home = std::env::var_os("HOME")?;
        let dir = PathBuf::from(home).join("Library/Logs/fastio");
        std::fs::create_dir_all(&dir).ok()?;
        Some(dir)
    }).clone()
}

/// Local wall clock: (compact file stamp, HH:MM:SS.mmm).
pub fn clock() -> (String, String) {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    let secs = now.as_secs() as libc::time_t;
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    unsafe { libc::localtime_r(&secs, &mut tm) };
    let stamp = format!("{:04}{:02}{:02}-{:02}{:02}{:02}", tm.tm_year + 1900, tm.tm_mon + 1,
        tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec);
    let time = format!("{:02}:{:02}:{:02}.{:03}", tm.tm_hour, tm.tm_min, tm.tm_sec,
        now.subsec_millis());
    (stamp, time)
}

/// The legacy text log retains the CDN host and local proxy address. Strip
/// userinfo and query-only URLs too. The structured history stores no URLs.
pub fn redact(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut rest = line;
    while let Some(i) = rest.find(['h', 'H']) {
        out.push_str(&rest[..i]);
        let tail = &rest[i..];
        let scheme = if tail.get(..8).is_some_and(|s| s.eq_ignore_ascii_case("https://")) { 8 }
        else if tail.get(..7).is_some_and(|s| s.eq_ignore_ascii_case("http://")) { 7 }
        else {
            out.push_str(&tail[..1]);
            rest = &tail[1..];
            continue;
        };
        let end = tail.find(|c: char| c.is_whitespace() || c == '"' || c == '\'').unwrap_or(tail.len());
        let url = &tail[..end];
        let host_end = url[scheme..].find(['/', '?', '#']).map(|p| p + scheme).unwrap_or(url.len());
        let authority = &url[scheme..host_end];
        let host = authority.rsplit('@').next().unwrap_or("");
        let local = ["127.0.0.1", "localhost", "[::1]"].iter().any(|name|
            host == *name || host.strip_prefix(*name).and_then(|tail| tail.strip_prefix(':'))
                .is_some_and(|port| port.parse::<u16>().is_ok()));
        out.push_str(&url[..scheme]);
        out.push_str(host);
        if local && host == authority {
            out.push_str(&url[host_end..]);
        } else if host_end != url.len() {
            out.push_str("/<redacted>");
        }
        rest = &tail[end..];
    }
    out.push_str(rest);
    out
}

/// Route fd 1 and fd 2 through tee threads. Call once, first thing in main.
pub fn install(mode: &str) {
    let _ = ms();
    let Some(dir) = dir() else { return };
    let (stamp, _) = clock();
    let path = dir.join(format!("nvp-{stamp}-{mode}-{}.log", std::process::id()));
    let Ok(file) = File::create(&path) else { return };
    let file = Arc::new(Mutex::new(file));
    for (fd, tag) in [(1, "out"), (2, "err")] {
        tee(fd, tag, file.clone());
    }
    eprintln!("nvp: diag log {} mode={mode} pid={}", path.display(), std::process::id());
}

fn tee(fd: i32, tag: &'static str, file: Arc<Mutex<File>>) {
    unsafe {
        let mut fds = [0i32; 2];
        if libc::pipe(fds.as_mut_ptr()) != 0 { return; }
        let console = libc::dup(fd);
        if console < 0 { return; }
        if libc::dup2(fds[1], fd) < 0 { return; }
        libc::close(fds[1]);
        // Children (mpv) inherit fd 1/2 only, never these two ends.
        libc::fcntl(fds[0], libc::F_SETFD, libc::FD_CLOEXEC);
        libc::fcntl(console, libc::F_SETFD, libc::FD_CLOEXEC);
        let reader = File::from_raw_fd(fds[0]);
        let mut console = File::from_raw_fd(console);
        std::thread::spawn(move || {
            let mut lines = BufReader::new(reader);
            let mut line = Vec::new();
            loop {
                line.clear();
                match lines.read_until(b'\n', &mut line) {
                    Ok(0) | Err(_) => return,
                    Ok(_) => {}
                }
                let text = String::from_utf8_lossy(&line);
                let elapsed = ms();
                // Encode and write on the existing log worker, never on a
                // decoder or HTTP thread. Do not copy the report to stdout.
                let report = if tag == "err" {
                    if let Some(event) = diagnostic_event(text.trim_end()) { record(event); }
                    let report = history().lock().unwrap_or_else(|e| e.into_inner()).take_report(ms());
                    report.and_then(|events| serde_json::to_string(&events).ok())
                } else { None };
                let redacted = redact(text.trim_end());
                let _ = writeln!(console, "+{elapsed}ms {redacted}");
                let (_, time) = clock();
                let mut f = file.lock().unwrap_or_else(|e| e.into_inner());
                let _ = writeln!(f, "+{elapsed}ms {time} {tag} {redacted}");
                if let Some(report) = report {
                    let _ = writeln!(f, "+{elapsed}ms {time} nvp: stall-history {report}");
                }
            }
        });
    }
}

/// Once a second, log the player's own view: position, its demuxer buffer,
/// whether it is stalled on cache, seeking, paused, and dropped frames. Runs on
/// its own IPC connection until mpv goes away.
pub fn sample_mpv(sock: &str) {
    if !enabled() { return; }
    static SEEN: Mutex<Vec<String>> = Mutex::new(Vec::new());
    {
        let mut seen = SEEN.lock().unwrap_or_else(|e| e.into_inner());
        if seen.iter().any(|s| s == sock) { return; }
        seen.push(sock.to_string());
    }
    let sock = sock.to_string();
    std::thread::spawn(move || {
        let Ok(mut ctl) = crate::ipc::Ipc::connect(&sock, std::time::Duration::from_secs(20)) else {
            eprintln!("nvp: mpv-state ipc unavailable");
            return;
        };
        const PROPS: [&str; 12] = ["time-pos", "duration", "demuxer-cache-duration",
            "paused-for-cache", "cache-buffering-state", "seeking", "pause", "core-idle",
            "frame-drop-count", "decoder-frame-drop-count", "cache-speed", "window-minimized"];
        let mut misses = 0;
        loop {
            std::thread::sleep(std::time::Duration::from_secs(1));
            let mut parts = Vec::with_capacity(PROPS.len());
            let mut ok = false;
            for p in PROPS {
                match ctl.get(p) {
                    Ok(Some(v)) if v.is_boolean() || v.is_number() => {
                        ok = true;
                        parts.push(format!("{p}={v}"));
                    }
                    Ok(_) => parts.push(format!("{p}=-")),
                    Err(_) => break,
                }
            }
            if !ok {
                misses += 1;
                if misses >= 3 { eprintln!("nvp: mpv-state end"); return; }
                continue;
            }
            misses = 0;
            // Idle warm player: nothing loaded, nothing worth a line.
            if parts[0].ends_with("=-") { continue; }
            eprintln!("nvp: mpv-state {}", parts.join(" "));
        }
    });
}

/// mpv's own verbose log, next to ours.
pub fn mpv_log_arg() -> Option<String> {
    let dir = dir()?;
    let (stamp, _) = clock();
    Some(format!("--log-file={}", dir.join(format!("mpv-{stamp}-{}.log", std::process::id())).display()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn history_is_bounded_by_count_and_age_and_reports_once_per_incident() {
        let mut history = History::default();
        for at in 0..(HISTORY_LIMIT as u64 + 10) {
            history.push(at, PlaybackEvent::CacheWait { ms: 20 });
        }
        assert_eq!(history.events.len(), HISTORY_LIMIT);
        assert_eq!(history.events.front().unwrap().at_ms, 10);
        assert!(history.take_report(1000).is_none());
        let now = HISTORY_MS + 1000;
        history.push(now, PlaybackEvent::CacheWait { ms: 500 });
        let report = history.take_report(now).unwrap();
        assert_eq!(report.len(), 1);
        assert_eq!(report[0].at_ms, now);
        assert!(history.take_report(now).is_none());
        history.push(now + 1, PlaybackEvent::CacheWait { ms: 1250 });
        assert!(history.take_report(now + 2).is_none());
        assert_eq!(history.take_report(now + REPORT_INTERVAL_MS).unwrap().len(), 2);
    }

    #[test]
    fn incident_schema_cannot_copy_urls_titles_accounts_or_credentials() {
        let mut history = History::default();
        let lines = [
            "nvp: tcp-connect addr=192.0.2.1:42 host=private.example ms=1067 live=2",
            "nvp: origin-assist starved=1 title=PRIVATE_TITLE split=987123",
            "nvp: origin-body-retry reason=https://alice:SECRET@private.example/watch?token=TOKEN try=2",
            "nvp: client-wait gen=3 off=987123 ms=1420 cookie=SECRET",
            r#"nvp: stats {"key":"PRIVATE_ACCOUNT","app_state":"paused=0 seeking=0 buffering=1 hidden=0 decoder_drops=3 token=TOKEN","url":"http://127.0.0.1:123/SECRET"}"#,
            "nvp: mpv-state pause=false seeking=false paused-for-cache=true frame-drop-count=4 decoder-frame-drop-count=2 window-minimized=false",
        ];
        for (i, line) in lines.into_iter().enumerate() {
            history.push(i as u64, diagnostic_event(line).unwrap());
        }
        let serialized = serde_json::to_string(&history.take_report(10).unwrap()).unwrap();
        for banned in ["http", "alice", "SECRET", "TOKEN", "private.example", "PRIVATE_", "192.0.2",
                       "127.0.0.1", "987123", "cookie", "title", "account", "token", "url"] {
            assert!(!serialized.contains(banned), "{serialized}");
        }
        let report: serde_json::Value = serde_json::from_str(&serialized).unwrap();
        assert_eq!(report[0]["ms"], 1067);
        assert_eq!(report[1]["starved"], true);
        assert_eq!(report[2]["attempt"], 2);
        assert_eq!(report[3]["ms"], 1420);
        assert_eq!(report[4]["decoder_drops"], 3);
        assert_eq!(report[5]["display_drops"], 4);
        assert_eq!(report[5]["decoder_drops"], 2);
        assert_eq!(diagnostic_event("nvp: client-wait ms=200?token=SECRET"), None);
        assert_eq!(diagnostic_event("nvp: title https://private.example"), None);
        assert_eq!(player_event("paused=SECRET buffer_ahead_s=NaN"), None);
    }

    #[test]
    fn pause_seek_hidden_and_decoder_drops_do_not_imply_a_cache_stall() {
        let mut history = History::default();
        for fields in ["paused=1 seeking=0 buffering=1", "paused=0 seeking=1 buffering=1",
                       "paused=0 seeking=0 buffering=1 window_hidden=1",
                       "paused=0 seeking=0 buffering=0 decoder_drops=5"] {
            history.push(1000, player_event(fields).unwrap());
            assert!(history.take_report(1000).is_none());
        }
        let buffering = player_event("paused=0 seeking=0 buffering=1 buffer_ahead_s=0.125").unwrap();
        assert!(matches!(buffering, PlaybackEvent::Player { player_ms: Some(125),
            window_hidden: None, decoder_drops: None, .. }));
        history.push(2000, buffering);
        assert_eq!(history.take_report(2000).unwrap().len(), 5);
        history.push(15_000, buffering);
        assert!(history.take_report(15_000).is_none());
        history.push(16_000, player_event("paused=0 seeking=0 buffering=0").unwrap());
        history.push(17_000, buffering);
        assert!(history.take_report(17_000).is_some());
    }

    #[test]
    fn observed_waits_during_startup_seek_pause_or_hidden_playback_are_kept_separate() {
        for state in ["frame=0 paused=0 seeking=0 buffering=1", "paused=1 seeking=0",
                      "paused=0 seeking=1", "pause=false seeking=false window-minimized=true"] {
            let mut history = History::default();
            history.push(10, player_event(state).unwrap());
            history.push(1010, PlaybackEvent::CacheWait { ms: 925 });
            assert!(history.take_report(1010).is_none());
            history.push(2010, player_event("frame=1 paused=0 seeking=0 buffering=0").unwrap());
            history.push(3010, PlaybackEvent::CacheWait { ms: 825 });
            let report = history.take_report(3010).unwrap();
            assert_eq!(report.len(), 4);
            assert_eq!(report[1].event, PlaybackEvent::CacheWait { ms: 925 });
        }
    }

    #[test]
    fn reserve_samples_keep_unknown_delivery_distinct_from_zero_and_trigger_on_real_waits() {
        let mut history = History::default();
        let reserve = |waiting_for_cache: bool, useful_bps: Option<u64>| PlaybackEvent::Reserve {
            player_ms: (!waiting_for_cache).then_some(10_000), helper_ms: 4500, useful_bps,
            upcoming_bps: Some(90_000_000), nominal_bps: 79_580_000, helper_active: true,
            helper_starts: 1, throttled: false, paused: false, seeking: false, first_frame: true,
            waiting_for_cache,
        };
        history.push(0, reserve(false, None));
        history.push(2000, reserve(true, Some(0)));
        let report = serde_json::to_value(history.take_report(2000).unwrap()).unwrap();
        assert_eq!(report[0]["player_ms"], 10_000);
        assert_eq!(report[0]["helper_ms"], 4500);
        assert!(report[0]["useful_bps"].is_null());
        assert_eq!(report[1]["useful_bps"], 0);
        assert!(report[1]["player_ms"].is_null());
        assert_eq!(report[1]["upcoming_bps"], 90_000_000);
        assert_eq!(report[1]["helper_active"], true);
    }

    #[test]
    fn diagnostic_tokens_distinguish_retries_and_ignore_arbitrary_text() {
        for (line, expected) in [
            ("nvp: origin-transport-retry offset=4 try=1", RetryKind::Transport),
            ("nvp: origin-body-retry offset=7 reason=short origin body try=2", RetryKind::Body),
            ("nvp: origin-idle-timeout offset=7 idle_ms=8000", RetryKind::Idle),
            ("nvp: origin-reopen reason=decoder-starved offset=99", RetryKind::Starvation),
        ] {
            assert!(matches!(diagnostic_event(line), Some(PlaybackEvent::Retry { kind, .. }) if kind == expected));
        }
        assert_eq!(diagnostic_event("nvp: origin-assist-cancel reason=paused at=100 end=500"),
            Some(PlaybackEvent::Helper { started: false, predicted: None, starved: None,
                stop: Some(HelperStop::Paused) }));
        assert_eq!(diagnostic_event("nvp: mpv-state ipc unavailable"), None);
        assert_eq!(diagnostic_event("log: nvp: client-wait ms=1000"), None);
    }

    #[test]
    fn redact_keeps_host_drops_token_and_keeps_loopback() {
        let line = "open https://nexus-079.example.net/dl/abc?token=SECRET ok http://127.0.0.1:5/x?a=1";
        let out = super::redact(line);
        assert_eq!(out, "open https://nexus-079.example.net/<redacted> ok http://127.0.0.1:5/x?a=1");
        assert_eq!(super::redact("plain httpd text"), "plain httpd text");
        assert_eq!(redact("HTTPS://alice:SECRET@example.org?token=TOKEN"),
            "HTTPS://example.org/<redacted>");
        assert_eq!(redact("http://localhost.example.org/SECRET http://127.0.0.10/SECRET"),
            "http://localhost.example.org/<redacted> http://127.0.0.10/<redacted>");
        assert_eq!(redact("échange http://alice:SECRET@host"),
            "échange http://host");
    }
}
