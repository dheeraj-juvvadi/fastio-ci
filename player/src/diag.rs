//! Diagnostic log. Every stdout/stderr line of this process (and of the mpv it
//! spawns) is copied, with wall clock and +ms since start, into
//! ~/Library/Logs/fastio/nvp-<stamp>-<mode>-<pid>.log. Console output stays
//! byte-identical so the app's parsing is unaffected. Non-local URLs are cut
//! to scheme://host/<redacted> before they reach the file. NVP_DIAG=0 disables.
use std::fs::File;
use std::io::{BufRead, BufReader, Write};
use std::os::fd::FromRawFd;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

static START: OnceLock<Instant> = OnceLock::new();
static SESSION: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static DIR: OnceLock<Option<PathBuf>> = OnceLock::new();

pub fn enabled() -> bool {
    std::env::var("NVP_DIAG").map(|v| v != "0").unwrap_or(true)
}

/// Milliseconds since the process installed the diagnostic log.
pub fn ms() -> u64 {
    let elapsed = START.get_or_init(Instant::now).elapsed().as_millis() as u64;
    elapsed.saturating_sub(SESSION.load(std::sync::atomic::Ordering::Relaxed))
}

pub fn session_open() {
    SESSION.store(START.get_or_init(Instant::now).elapsed().as_millis() as u64,
        std::sync::atomic::Ordering::Relaxed);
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

/// Keep scheme and host of remote URLs (the CDN node matters), drop the path
/// and query (that is where tokens live). Loopback URLs are kept whole.
pub fn redact(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut rest = line;
    while let Some(i) = rest.find("http") {
        out.push_str(&rest[..i]);
        let tail = &rest[i..];
        let scheme = if tail.starts_with("https://") { 8 } else if tail.starts_with("http://") { 7 } else { 0 };
        if scheme == 0 {
            out.push_str("http");
            rest = &tail[4..];
            continue;
        }
        let end = tail.find(|c: char| c.is_whitespace() || c == '"' || c == '\'').unwrap_or(tail.len());
        let url = &tail[..end];
        let host_end = url[scheme..].find('/').map(|p| p + scheme).unwrap_or(url.len());
        let host = &url[scheme..host_end];
        let local = host.starts_with("127.0.0.1") || host.starts_with("localhost") || host.starts_with("[::1]");
        if local || host_end == url.len() {
            out.push_str(url);
        } else {
            out.push_str(&url[..host_end]);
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
                let _ = writeln!(console, "+{elapsed}ms {}", redact(text.trim_end()));
                let (_, time) = clock();
                let mut f = file.lock().unwrap_or_else(|e| e.into_inner());
                let _ = writeln!(f, "+{elapsed}ms {time} {tag} {}", redact(text.trim_end()));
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
        const PROPS: [&str; 11] = ["time-pos", "duration", "demuxer-cache-duration",
            "paused-for-cache", "cache-buffering-state", "seeking", "pause", "core-idle",
            "frame-drop-count", "decoder-frame-drop-count", "cache-speed"];
        let mut misses = 0;
        loop {
            std::thread::sleep(std::time::Duration::from_secs(1));
            let mut parts = Vec::with_capacity(PROPS.len());
            let mut ok = false;
            for p in PROPS {
                match ctl.get(p) {
                    Ok(Some(v)) => { ok = true; parts.push(format!("{p}={v}")); }
                    Ok(None) => parts.push(format!("{p}=-")),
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
    #[test]
    fn redact_keeps_host_drops_token_and_keeps_loopback() {
        let line = "open https://nexus-079.example.net/dl/abc?token=SECRET ok http://127.0.0.1:5/x?a=1";
        let out = super::redact(line);
        assert_eq!(out, "open https://nexus-079.example.net/<redacted> ok http://127.0.0.1:5/x?a=1");
        assert_eq!(super::redact("plain httpd text"), "plain httpd text");
    }
}
