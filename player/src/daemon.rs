use crate::{cache, metrics};
use anyhow::{bail, Context, Result};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{self, BufRead, BufReader, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

type Peer = Arc<Mutex<UnixStream>>;

pub enum Message {
    Request(Value, Peer),
    Ready(String, u64, Result<cache::Cache>),
    Player(Value),
    Link(String, &'static str),
    OriginDown(String, &'static str),
    ParentGone,
    AcceptorFailed(io::Error),
}

struct Preparation {
    placeholder: cache::PlaceholderCheck,
    key: String,
    url: String,
    generation: u64,
    duration: Option<f64>,
    size: Option<u64>,
    cancel: Arc<crate::transport::Cancellation>,
}

struct Entry {
    url: String,
    cache: Option<cache::Cache>,
    used: u64,
    prepared_at: u64,
    cancel: Arc<crate::transport::Cancellation>,
}

impl Drop for Entry {
    fn drop(&mut self) { self.cancel.cancel(); }
}

struct Session {
    sender: mpsc::SyncSender<Message>,
    entries: HashMap<String, Entry>,
    active: Option<String>,
    generation: u64,
    start: f64,
    duration: Option<f64>,
    size: Option<u64>,
    window: Option<String>,
    embedded: bool,
    app_state: String,
    /// Last embedded state line: the app sends one every 2 s while a player
    /// is open, and never sends `stop` when the embedded window closes.
    state_at: Option<Instant>,
    first_pending: bool,
    pending_prefetch: HashMap<String, (f64, u64)>,
    /// Warm requests waiting for their cache to finish preparing.
    pending_warm: HashMap<String, (f64, bool)>,
    peers: Vec<Peer>,
    prepare: mpsc::SyncSender<Preparation>,
    player: crate::daemon_mpv::Player,
}

fn send(peer: &Peer, value: &Value) -> bool {
    let Ok(mut writer) = peer.lock() else { return false };
    serde_json::to_writer(&mut *writer, value).is_ok() && writer.write_all(b"\n").is_ok()
}

fn read_line(reader: &mut impl BufRead) -> Result<Option<Value>> {
    let mut line = Vec::new();
    loop {
        let input = reader.fill_buf()?;
        if input.is_empty() { return Ok(None); }
        let amount = input.iter().position(|byte| *byte == b'\n').map(|index| index + 1)
            .unwrap_or(input.len());
        if line.len() + amount > 64 * 1024 { bail!("control message too large"); }
        line.extend_from_slice(&input[..amount]);
        reader.consume(amount);
        if line.last() == Some(&b'\n') { return Ok(Some(serde_json::from_slice(&line)?)); }
    }
}

fn placeholder_check(value: &Value, allow_force: bool) -> cache::PlaceholderCheck {
    let tag = value["source_measurement"].as_str().filter(|tag|
        tag.len() == 64 && tag.bytes().all(|byte| byte.is_ascii_hexdigit())).map(str::to_owned);
    cache::PlaceholderCheck { force: allow_force && value["recheck_placeholder"].as_bool().unwrap_or(false), tag }
}

fn valid_key(key: &str) -> bool {
    let parts: Vec<_> = key.split('/').collect();
    key.len() <= 160 && parts.len() == 3
        && (parts[0] == "-" || ((32..=64).contains(&parts[0].len())
            && parts[0].bytes().all(|byte| byte.is_ascii_hexdigit())))
        && parts[1..].iter().all(|part| *part == "-"
            || (!part.is_empty() && part.len() <= 20 && part.bytes().all(|byte| byte.is_ascii_digit())))
}

fn key(value: &Value) -> Result<String> {
    let key = value["key"].as_str().context("missing cache key")?;
    if !valid_key(key) { bail!("invalid cache key"); }
    Ok(key.to_ascii_lowercase())
}

fn url(value: &Value) -> Result<String> {
    let url = value["url"].as_str().context("missing stream link")?;
    let parsed: ureq::http::Uri = url.parse().map_err(|_| anyhow::anyhow!("invalid stream link"))?;
    if url.len() > 16 * 1024 || !matches!(parsed.scheme_str(), Some("http" | "https"))
        || parsed.host().is_none() { bail!("invalid stream link"); }
    Ok(url.to_string())
}

fn seconds(value: &Value, field: &str) -> Result<f64> {
    let time = value[field].as_f64().unwrap_or(0.0);
    if !time.is_finite() || !(0.0..=604800.0).contains(&time) { bail!("invalid media time"); }
    Ok(time)
}

fn prepare_loop(receiver: mpsc::Receiver<Preparation>, sender: mpsc::SyncSender<Message>) {
    crate::resources::utility();
    for job in receiver {
        let duration = job.duration.or_else(|| std::env::var("NVP_DURATION").ok()
            .and_then(|value| value.parse().ok()));
        let result = cache::Cache::start_key_cancellable(&job.url, cache::Config::from_env(),
            duration, job.size, &job.key, job.cancel, job.placeholder);
        if sender.send(Message::Ready(job.key, job.generation, result)).is_err() { return; }
    }
}

impl Session {
    fn load(&mut self) -> Result<()> {
        let Some(key) = self.active.as_ref() else { return Ok(()) };
        let Some(cache) = self.entries.get(key).and_then(|entry| entry.cache.as_ref()) else {
            return Ok(());
        };
        cache.prime_resume(self.start);
        if self.embedded {
            // The app owns libmpv; nvp only prepares and serves the proxy.
            self.first_pending = false;
            return Ok(());
        }
        self.player.load(&cache.url(), self.start, self.window.as_deref())?;
        self.first_pending = true;
        Ok(())
    }

    fn request(&mut self, value: Value, peer: Peer) -> Result<bool> {
        match value["op"].as_str().context("missing operation")? {
            "transfer_slots" => {
                let dir = crate::transfer_slots::directory();
                let expected = value["directory"].as_str().map(std::path::Path::new);
                send(&peer, &json!({"ok": dir.is_some() && dir.as_deref() == expected}));
                return Ok(false);
            }
            "stats" => { send(&peer, &self.stats()); return Ok(false); }
            "embedded" => {
                self.embedded = value["on"].as_bool().unwrap_or(false);
                if self.embedded { self.first_pending = false; }
                send(&peer, &json!({"ok": true}));
                return Ok(false);
            }
            "proxy" => {
                let url = self.active.as_ref().and_then(|key| self.entries.get(key))
                    .and_then(|entry| entry.cache.as_ref()).map(cache::Cache::url);
                send(&peer, &json!({"ok": true, "url": url}));
                return Ok(false);
            }
            "mpv_state" => {
                let line = value["line"].as_str().context("missing mpv state")?;
                if line.len() > 4096 { bail!("mpv state too large"); }
                let reported_key = value["key"].as_str();
                if reported_key.is_some() && reported_key != self.active.as_deref() {
                    send(&peer, &json!({"ok":true}));
                    return Ok(false);
                }
                self.app_state = line.to_string();
                self.state_at = Some(Instant::now());
                // Embedded playback has no mpv IPC here: the app's 2 s state
                // line is the only position and first-frame signal. Without
                // it the cache stayed in startup mode for the whole session.
                let field = |name: &str| line.split_whitespace()
                    .find_map(|part| part.strip_prefix(name)?.strip_prefix('='))
                    .and_then(|value| value.parse::<f64>().ok());
                if let Some(cache) = self.active.as_ref().and_then(|key| self.entries.get(key))
                    .and_then(|entry| entry.cache.as_ref()) {
                    if reported_key.is_some() {
                        let ahead = (field("frame") == Some(1.0) && field("buffering") != Some(1.0))
                            .then(|| field("buffer_ahead_s").or_else(|| {
                                // mpv can omit the duration while paused. A known pause
                                // may preview, but supplies no headroom for playback.
                                (field("paused") == Some(1.0) && field("buffering") == Some(0.0)).then_some(0.0)
                            })).flatten();
                        let progressing = field("preview_progress") == Some(1.0)
                            && field("frame") == Some(1.0) && field("buffering") == Some(0.0)
                            && field("paused") == Some(0.0) && field("seeking") == Some(0.0);
                        cache.player_reserve(ahead, field("paused") != Some(0.0),
                            field("seeking") != Some(0.0), progressing);
                    }
                    if self.embedded && field("frame") == Some(1.0) {
                        cache.first_frame();
                        if let Some(time) = field("position").filter(|time| time.is_finite() && *time >= 0.0) {
                            cache.observe_media(time);
                        }
                    }
                }
                send(&peer, &json!({"ok": true}));
                return Ok(false);
            }
            "open" => {
                crate::diag::session_open();
                let key = key(&value)?;
                let url = url(&value)?;
                let start = seconds(&value, "start")?;
                let window = value["wid"].as_str().map(str::to_string);
                if window.as_ref().is_some_and(|window| window.parse::<u64>().is_err()) {
                    bail!("invalid window identifier");
                }
                self.generation += 1;
                self.duration = value["duration_s"].as_f64().or_else(|| value["duration"].as_f64())
                    .filter(|duration| duration.is_finite() && *duration > 1.0);
                self.size = value["size_bytes"].as_u64().filter(|size| *size > 0);
                let check = placeholder_check(&value, true);
                let previous = self.active.take();
                self.entries.retain(|entry, stored| !check.force && entry == &key && Some(entry) != previous.as_ref()
                    && !stored.cache.as_ref().is_some_and(cache::Cache::rejected_placeholder)
                    && (stored.cache.is_some() || stored.url == url));
                self.pending_warm.clear();
                self.pending_prefetch.clear();
                let ready = self.install(key.clone(), url, check)?;
                self.active = Some(key);
                // Counts as playing until the first 2 s state line arrives.
                self.state_at = Some(Instant::now());
                self.start = start;
                self.window = window;
                if ready { self.load()?; }
            }
            "prefetch" => {
                let key = key(&value)?;
                let url = url(&value)?;
                let at = seconds(&value, "at")?;
                let bytes = value["bytes"].as_u64().context("invalid prefetch size")?
                    .min(3 * cache::BLOCK);
                self.generation += 1;
                if self.install(key.clone(), url, placeholder_check(&value, false))? {
                    self.entries[&key].cache.as_ref().expect("ready cache").prefetch(at, bytes);
                } else { self.pending_prefetch.insert(key, (at, bytes)); }
            }
            "warm" => {
                // Details page / source hover: prepare the title before Play
                // so the click is served from cache on a kept-open stream.
                let key = key(&value)?;
                let url = url(&value)?;
                let at = seconds(&value, "at")?;
                if self.active.as_ref() == Some(&key) {
                    send(&peer, &json!({"ok": true}));
                    return Ok(false);
                }
                // While a title plays, a warm of another source spends the
                // same host's 6-per-minute connection budget the player's next
                // seek needs (seen: a 50 s seek wait right after start).
                let playing = self.active.is_some()
                    && self.state_at.is_some_and(|at| at.elapsed() < Duration::from_secs(6));
                // Quick-start upgrade (docs/plan/quickstart-upgrade.md): the app
                // plays a moderate source and warms the picked one ahead of the
                // playhead, once per play, on the background budget.
                let upgrade = value["upgrade"].as_bool().unwrap_or(false);
                if upgrade { eprintln!("nvp: warm-upgrade at={at:.1}"); }
                // Zero-wait next episode: prepare only the head and the seek
                // index (the cache's own preparation) while the current
                // episode plays. No parked stream, never a quick-start
                // entry's place, and only with two of the four shared slots
                // spare so the playing title's next seek keeps its socket.
                let next = value["next"].as_bool().unwrap_or(false);
                if next {
                    let full = self.entries.len() >= 2 && !self.entries.contains_key(&key);
                    // Any active title counts, embedded or not: `playing`
                    // above only knows embedded state lines.
                    let room = self.active.is_none() || crate::transfer_slots::room_for_assist();
                    if let Err(reason) = next_warm_admit(full, room) {
                        eprintln!("nvp: warm-next-skip {reason}");
                        send(&peer, &json!({"ok": true, "warmed": false}));
                        return Ok(false);
                    }
                    eprintln!("nvp: warm-next");
                    let saved = (self.duration, self.size);
                    self.duration = value["duration_s"].as_f64()
                        .filter(|duration| duration.is_finite() && *duration > 1.0);
                    self.size = value["size_bytes"].as_u64().filter(|size| *size > 0);
                    let installed = self.install(key.clone(), url, placeholder_check(&value, false));
                    (self.duration, self.size) = saved;
                    installed?;
                    send(&peer, &json!({"ok": true, "warmed": true}));
                    return Ok(false);
                }
                if playing && !upgrade {
                    eprintln!("nvp: warm-skip playing");
                    send(&peer, &json!({"ok": true}));
                    return Ok(false);
                }
                self.generation += 1;
                // The hints describe the warmed title only; the playing
                // session keeps its own.
                let saved = (self.duration, self.size);
                self.duration = value["duration_s"].as_f64()
                    .filter(|duration| duration.is_finite() && *duration > 1.0);
                self.size = value["size_bytes"].as_u64().filter(|size| *size > 0);
                let installed = self.install(key.clone(), url, placeholder_check(&value, false));
                (self.duration, self.size) = saved;
                if installed? {
                    self.entries[&key].cache.as_ref().expect("ready cache").warm_at(at, upgrade);
                } else { self.pending_warm.insert(key, (at, upgrade)); }
            }
            "forget" => {
                // Quick-start switch done: drop the start source's cache (and
                // its kept-open connection). Never the active title.
                let key = key(&value)?;
                if self.active.as_ref() != Some(&key) {
                    self.entries.remove(&key);
                    self.pending_warm.remove(&key);
                    self.pending_prefetch.remove(&key);
                }
            }
            "warm_status" => {
                let key = key(&value)?;
                let at = seconds(&value, "at")?;
                let cache = self.entries.get(&key).and_then(|entry| entry.cache.as_ref());
                let ready = cache.is_some_and(|cache| cache.ready_at(at));
                let duration = cache.map(|cache| cache.duration_s()).unwrap_or(0.0);
                send(&peer, &json!({"ok": true, "ready": ready, "duration_s": duration}));
                return Ok(false);
            }
            "preview_lite" => {
                let key = key(&value)?;
                let url = url(&value)?;
                let port = value["port"].as_u64();
                let token = value["token"].as_str().unwrap_or_default();
                let total = value["size_bytes"].as_u64().unwrap_or(0);
                let duration = seconds(&value, "duration_s")?;
                let accepted = self.active.as_ref() == Some(&key)
                    && self.entries.get(&key).and_then(|e| e.cache.as_ref()).is_some_and(|cache|
                        port == Some(u64::from(cache.port())) && cache.prepare_lite(token.to_owned(), url, total, duration));
                send(&peer, &json!({"ok": accepted}));
                return Ok(false);
            }
            "preview_url" => {
                let key = key(&value)?;
                let url = url(&value)?;
                let port = value["port"].as_u64();
                let accepted = self.active.as_ref() == Some(&key)
                    && self.entries.get(&key).and_then(|e| e.cache.as_ref()).is_some_and(|cache|
                        port == Some(u64::from(cache.port())) && cache.update_preview_url(url));
                send(&peer, &json!({"ok": accepted}));
                return Ok(false);
            }
            "swap_url" => {
                let key = key(&value)?;
                let url = url(&value)?;
                let entry = self.entries.get_mut(&key).context("unknown cache key")?;
                entry.url = url;
                if let Some(cache) = &entry.cache { cache.swap_url(&entry.url); }
                else {
                    self.generation += 1;
                    entry.cancel.cancel();
                    entry.cancel = Arc::new(crate::transport::Cancellation::default());
                    entry.prepared_at = self.generation;
                    self.prepare.try_send(Preparation { placeholder: Default::default(), key, url: entry.url.clone(),
                        generation: self.generation, duration: self.duration, size: self.size,
                        cancel: entry.cancel.clone() })
                        .map_err(|_| anyhow::anyhow!("cache preparation busy"))?;
                }
            }
            // Proactive renewal of the same file (the app checks file, account
            // and profile before minting). Unlike swap_url it keeps response
            // bodies already streaming on the old, still valid link. An entry
            // still preparing only records the link: ready() swaps it in.
            "renew_url" => {
                let key = key(&value)?;
                let url = url(&value)?;
                let entry = self.entries.get_mut(&key).context("unknown cache key")?;
                let accepted = match &entry.cache {
                    Some(cache) => cache.renew_url(&url),
                    None => true,
                };
                if accepted { entry.url = url; }
                send(&peer, &json!({"ok": accepted}));
                return Ok(false);
            }
            "grid" => {
                let key = key(&value)?;
                let times = value["times"].as_array().context("invalid grid")?;
                if times.len() > 256 { bail!("grid budget exceeded"); }
                let times: Vec<f64> = times.iter().map(|time| time.as_f64()
                    .filter(|time| time.is_finite() && *time >= 0.0)
                    .context("invalid grid time")).collect::<Result<_>>()?;
                self.entries.get(&key).and_then(|entry| entry.cache.as_ref())
                    .context("cache not ready")?.grid(&times);
            }
            "stop" => {
                self.player.command(json!(["stop"]))?;
                self.active = None;
                self.first_pending = false;
                self.pending_prefetch.clear();
                self.pending_warm.clear();
                self.entries.clear();
            }
            "quit" => { send(&peer, &json!({"ok": true})); return Ok(true); }
            _ => bail!("unknown operation"),
        }
        send(&peer, &json!({"ok": true}));
        Ok(false)
    }

    fn ready(&mut self, key: String, generation: u64, result: Result<cache::Cache>) {
        let Some(entry) = self.entries.get_mut(&key) else { return };
        if entry.prepared_at != generation { return; }
        match result {
            Ok(cache) => {
                cache.subscribe_link(key.clone(), self.sender.clone());
                // Only a link that changed while preparing is swapped in. The
                // unconditional swap raced the head pump: when the pump had
                // already pinned the CDN, it un-pinned it and cancelled the head.
                if entry.url != cache.origin_url() { cache.swap_url(&entry.url); }
                if let Some((at, bytes)) = self.pending_prefetch.remove(&key) {
                    cache.prefetch(at, bytes);
                }
                if let Some((at, upgrade)) = self.pending_warm.remove(&key) {
                    if self.active.as_ref() != Some(&key) { cache.warm_at(at, upgrade); }
                }
                entry.cache = Some(cache);
                if self.active.as_ref() == Some(&key) && self.load().is_err() {
                    self.event("stall", Some(self.start));
                }
            }
            Err(error) => {
                self.pending_prefetch.remove(&key);
                self.pending_warm.remove(&key);
                let value = json!({"event": "origin_down", "key": key,
                    "reason": if error.to_string() == cache::PLACEHOLDER_SOURCE {
                        cache::PLACEHOLDER_SOURCE
                    } else { "origin preparation failed" }});
                self.peers.retain(|peer| send(peer, &value));
                if self.active.as_ref() == Some(&key) { self.event("stall", Some(self.start)); }
                eprintln!("nvp: cache preparation failed");
            }
        }
    }

    fn player_event(&mut self, value: Value) {
        match value["event"].as_str() {
            Some("playback-restart") if self.first_pending => {
                self.first_pending = false;
                if let Some(cache) = self.active.as_ref().and_then(|key| self.entries.get(key))
                    .and_then(|entry| entry.cache.as_ref()) { cache.first_frame(); }
                self.event("first_frame", Some(self.start));
            }
            Some("end-file") => self.event("ended", value["at"].as_f64()),
            Some("player-error") => self.event("stall", Some(self.start)),
            Some("property-change") if value["name"] == "paused-for-cache" && value["data"] == true => {
                self.event("stall", value["at"].as_f64());
            }
            Some("property-change") if value["name"] == "time-pos" => {
                if let Some(time) = value["data"].as_f64() {
                    if let Some(cache) = self.active.as_ref().and_then(|key| self.entries.get(key))
                        .and_then(|entry| entry.cache.as_ref()) { cache.observe_media(time); }
                }
            }
            _ => {}
        }
    }
    fn event(&mut self, name: &str, at: Option<f64>) {
        let value = json!({"event": name, "key": self.active, "at": at});
        self.peers.retain(|peer| send(peer, &value));
    }

    fn stats(&self) -> Value {
        let mut value = self.active.as_ref().and_then(|key| self.entries.get(key))
            .and_then(|entry| entry.cache.as_ref()).map(cache::Cache::stats_json)
            .unwrap_or_else(|| metrics::counters().snapshot(0.0, 0));
        value["ok"] = json!(true);
        value["key"] = json!(self.active);
        value["cached_titles"] = json!(self.entries.len());
        value["proxy_port"] = json!(self.active.as_ref().and_then(|key| self.entries.get(key))
            .and_then(|entry| entry.cache.as_ref()).map(cache::Cache::port));
        let hot_bytes = self.entries.values().filter_map(|entry| entry.cache.as_ref())
            .map(|cache| cache.stats_json()["hot_bytes"].as_u64().unwrap_or(0)).sum::<u64>();
        value["hot_bytes"] = json!(hot_bytes);
        value["embedded"] = json!(self.embedded);
        value["app_state"] = json!(self.app_state);
        value
    }

    fn install(&mut self, key: String, url: String, placeholder: cache::PlaceholderCheck) -> Result<bool> {
        if let Some(entry) = self.entries.get_mut(&key) {
            // The same link again (a warm cache being opened) keeps the CDN
            // pin: swapping to the addon URL un-pinned it and the click
            // walked the redirect chain once more.
            let changed = entry.url != url;
            entry.url = url;
            entry.used = self.generation;
            if let Some(cache) = &entry.cache {
                if changed { cache.swap_url(&entry.url); }
                if let Some(tag) = placeholder.tag { cache.set_measurement_tag(tag); }
            }
            if let (Some(cache), Some(duration)) = (&entry.cache, self.duration) { cache.seed_rate(duration); }
            return Ok(entry.cache.is_some());
        }
        if self.entries.len() >= 2 {
            let victim = self.entries.iter().filter(|(key, _)| Some(*key) != self.active.as_ref())
                .min_by_key(|(_, entry)| entry.used).map(|(key, _)| key.clone())
                .context("cache title budget busy")?;
            self.entries.remove(&victim);
        }
        let cancel = Arc::new(crate::transport::Cancellation::default());
        self.prepare.try_send(Preparation { placeholder, key: key.clone(), url: url.clone(), generation: self.generation,
            duration: self.duration, size: self.size, cancel: cancel.clone() })
            .map_err(|_| anyhow::anyhow!("cache preparation busy"))?;
        self.entries.insert(key, Entry { url, cache: None, used: self.generation,
            prepared_at: self.generation, cancel });
        Ok(false)
    }
}

/// Next-episode warm admission. `full`: both cache titles are taken by other
/// keys (the playing title and a quick-start source), so a warm would evict
/// one. `room`: the shared four-slot budget has two spare, or nothing plays.
fn next_warm_admit(full: bool, room: bool) -> std::result::Result<(), &'static str> {
    if full { return Err("titles"); }
    if !room { return Err("slots"); }
    Ok(())
}

fn watched_parent(value: Option<&str>) -> Option<i32> {
    value?.parse::<i32>().ok().filter(|pid| *pid > 1)
}

/// Exit when the app that spawned us is gone. The control socket alone is not
/// enough: an app crash leaves no client to send `stop`, and an orphaned
/// daemon keeps mpv and its cache alive until the next launch replaces it.
fn watch_parent(sender: mpsc::SyncSender<Message>) {
    let Some(pid) = watched_parent(std::env::var("NVP_PARENT_PID").ok().as_deref()) else { return; };
    let original_ppid = unsafe { libc::getppid() };
    loop {
        std::thread::sleep(Duration::from_secs(1));
        if unsafe { libc::getppid() } != original_ppid {
            let _ = sender.send(Message::ParentGone);
            return;
        }
        let alive = unsafe { libc::kill(pid, 0) } == 0;
        if !alive {
            let error = std::io::Error::last_os_error().raw_os_error();
            if error == Some(libc::ESRCH) {
                let _ = sender.send(Message::ParentGone);
                return;
            }
        }
    }
}

/// SIGTERM/SIGINT must take the same graceful path as the app leaving:
/// dropping the session kills the owned mpv and unlinks only the socket this
/// process bound. A handler may only write to a pipe; the reader thread turns
/// that byte into the ordinary ParentGone message.
static SHUTDOWN_PIPE: std::sync::OnceLock<(std::os::fd::RawFd, std::os::fd::RawFd)> =
    std::sync::OnceLock::new();

extern "C" fn shutdown_signal(_: libc::c_int) {
    if let Some(&(_, write)) = SHUTDOWN_PIPE.get() {
        let byte = 1u8;
        unsafe { libc::write(write, (&byte as *const u8).cast(), 1) };
    }
}

fn shutdown_loop(fd: std::os::fd::RawFd, sender: mpsc::SyncSender<Message>) {
    let mut buf = [0u8; 16];
    loop {
        let read = unsafe { libc::read(fd, buf.as_mut_ptr().cast(), buf.len()) };
        if read > 0 {
            if sender.send(Message::ParentGone).is_err() { break; }
        } else if read == 0 {
            break;
        } else if std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
            break;
        }
    }
    unsafe { libc::close(fd) };
}

fn install_shutdown(sender: mpsc::SyncSender<Message>) {
    let &(read, _) = SHUTDOWN_PIPE.get_or_init(|| {
        let mut fds = [0; 2];
        if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 { return (-1, -1); }
        let mut action: libc::sigaction = unsafe { std::mem::zeroed() };
        action.sa_sigaction = shutdown_signal as extern "C" fn(libc::c_int) as usize;
        action.sa_flags = libc::SA_RESTART;
        unsafe {
            libc::sigemptyset(&mut action.sa_mask);
            libc::sigaction(libc::SIGTERM, &action, std::ptr::null_mut());
            libc::sigaction(libc::SIGINT, &action, std::ptr::null_mut());
        }
        (fds[0], fds[1])
    });
    if read < 0 { return; }
    std::thread::spawn(move || shutdown_loop(read, sender));
}

// The private endpoint is owned by this process for the entire session. EOF
// wakes poll even after another daemon takes over the public control path.
fn accept_until_closed(
    listener: UnixListener,
    wake: UnixStream,
    mut connected: impl FnMut(UnixStream),
) -> io::Result<()> {
    let mut fds = [
        libc::pollfd { fd: wake.as_raw_fd(), events: libc::POLLIN, revents: 0 },
        libc::pollfd { fd: listener.as_raw_fd(), events: libc::POLLIN, revents: 0 },
    ];
    loop {
        if unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as _, -1) } == -1 {
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::Interrupted { continue; }
            return Err(err);
        }
        if fds[0].revents != 0 { return Ok(()); }
        if fds[1].revents & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL) != 0 {
            return Err(io::Error::other("control listener closed unexpectedly"));
        }
        if fds[1].revents & libc::POLLIN != 0 {
            match listener.accept() {
                Ok((stream, _)) => {
                    // Make client reads blocking on platforms where accept
                    // inherits the listener's O_NONBLOCK setting.
                    stream.set_nonblocking(false)?;
                    connected(stream);
                }
                Err(err) if matches!(err.kind(), io::ErrorKind::Interrupted
                    | io::ErrorKind::WouldBlock | io::ErrorKind::ConnectionAborted) => {}
                Err(err) => return Err(err),
            }
        }
    }
}

fn bind_control(path: &std::path::Path) -> Result<UnixListener> {
    use std::os::unix::fs::FileTypeExt;
    match UnixListener::bind(path) {
        Ok(listener) => return Ok(listener),
        Err(err) if err.kind() == io::ErrorKind::AddrInUse => {}
        Err(err) => return Err(err.into()),
    }
    let id = crate::control::SocketId::of(path);
    match UnixStream::connect(path) {
        Ok(_) => bail!("daemon already running"),
        // Only a refused connection on the original socket means it is stale.
        Err(err) if err.kind() == io::ErrorKind::ConnectionRefused
            && std::fs::symlink_metadata(path).is_ok_and(|m| m.file_type().is_socket()) => {
                crate::control::unlink_if_ours(path, id);
            }
        Err(err) if err.kind() == io::ErrorKind::NotFound => {}
        Err(err) => return Err(err.into()),
    }
    Ok(UnixListener::bind(path)?)
}

struct BoundSocket<'a> {
    path: &'a std::path::Path,
    id: Option<crate::control::SocketId>,
}

impl Drop for BoundSocket<'_> {
    fn drop(&mut self) { crate::control::unlink_if_ours(self.path, self.id); }
}

pub fn run(control: &str) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let control = crate::control::resolved(control);
    let path = std::path::Path::new(&control);
    if let Some(parent) = path.parent() { std::fs::create_dir_all(parent)?; }
    let listener = bind_control(path)?;
    // Record the inode immediately after bind. Shutdown compares it so a
    // replacement daemon that already rebound the path keeps its socket.
    let _bound_socket = BoundSocket { path, id: crate::control::SocketId::of(path) };
    listener.set_nonblocking(true)?;
    let (stop_accepting, wake) = UnixStream::pair()?;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    let (sender, receiver) = mpsc::sync_channel::<Message>(64);
    install_shutdown(sender.clone());
    let (prepare, jobs) = mpsc::sync_channel::<Preparation>(2);
    let prepared = sender.clone();
    let preparer = std::thread::spawn(move || prepare_loop(jobs, prepared));
    let player = crate::daemon_mpv::Player::start(&control, sender.clone())?;
    std::thread::spawn({ let sender = sender.clone(); move || watch_parent(sender) });
    let requests = sender.clone();
    let peers = Arc::new(Mutex::new(Vec::<Peer>::new()));
    let connections = peers.clone();
    let live = Arc::new(AtomicUsize::new(0));
    let acceptor = std::thread::spawn(move || {
        let result = accept_until_closed(listener, wake, |stream| {
            if live.fetch_add(1, Ordering::Relaxed) >= 4 {
                live.fetch_sub(1, Ordering::Relaxed);
                return;
            }
            let Ok(writer) = stream.try_clone() else {
                live.fetch_sub(1, Ordering::Relaxed);
                return;
            };
            let _ = writer.set_write_timeout(Some(Duration::from_millis(100)));
            let peer = Arc::new(Mutex::new(writer));
            let mut peers = connections.lock().expect("daemon peers");
            peers.retain(|peer| Arc::strong_count(peer) > 1);
            peers.push(peer.clone());
            drop(peers);
            let requests = requests.clone();
            let count = live.clone();
            std::thread::spawn(move || {
                let mut reader = BufReader::new(stream);
                while let Ok(Some(value)) = read_line(&mut reader) {
                    if requests.send(Message::Request(value, peer.clone())).is_err() { break; }
                }
                count.fetch_sub(1, Ordering::Relaxed);
            });
        });
        if let Err(err) = result { let _ = requests.send(Message::AcceptorFailed(err)); }
    });
    let mut session = Session { entries: HashMap::new(), active: None, generation: 0,
        start: 0.0, duration: None, size: None, window: None, embedded: false, app_state: String::new(),
        state_at: None, first_pending: false, pending_prefetch: HashMap::new(), pending_warm: HashMap::new(),
        peers: Vec::new(), prepare, player, sender: sender.clone() };
    let mut logged = Instant::now();
    let result = loop {
        match receiver.recv_timeout(Duration::from_secs(30)) {
            Ok(Message::Request(value, peer)) => {
                if !session.peers.iter().any(|known| Arc::ptr_eq(known, &peer)) {
                    session.peers.retain(|known| Arc::strong_count(known) > 1);
                    if session.peers.len() < 4 { session.peers.push(peer.clone()); }
                }
                match session.request(value, peer.clone()) {
                    Ok(true) => break Ok(()),
                    Err(error) => { send(&peer, &json!({"ok": false, "err": error.to_string()})); }
                    _ => {}
                }
            }
            Ok(Message::Ready(key, generation, result)) => session.ready(key, generation, result),
            Ok(Message::Player(value)) => session.player_event(value),
            Ok(Message::Link(key, reason)) => {
                let value = json!({"event": "link_expiring", "key": key,
                    "at": session.start, "reason": reason});
                session.peers.retain(|peer| send(peer, &value));
            }
            Ok(Message::OriginDown(key, reason)) => {
                let value = json!({"event": "origin_down", "key": key, "reason": reason});
                session.peers.retain(|peer| send(peer, &value));
            }
            Ok(Message::ParentGone) => break Ok(()),
            Ok(Message::AcceptorFailed(err)) => break Err(err).context("accept control connection"),
            Err(mpsc::RecvTimeoutError::Disconnected) => break Ok(()),
            Err(_) => {}
        }
        if logged.elapsed() >= Duration::from_secs(30) {
            eprintln!("nvp: stats {}", session.stats());
            logged = Instant::now();
        }
    };
    drop(stop_accepting);
    // Drop the receiver before joining so a full request queue cannot hold a
    // reader (or a failed acceptor reporting its error) during teardown.
    drop(receiver);
    let _ = acceptor.join();
    for peer in peers.lock().expect("daemon peers").iter() {
        let _ = peer.lock().expect("daemon peer").shutdown(std::net::Shutdown::Both);
    }
    // Kill the warm player before cache teardown joins origin threads: the app
    // sends SIGKILL 1.5 s after SIGTERM, and an orphaned mpv would outlive us.
    session.player.shutdown();
    drop(session);
    let _ = preparer.join();
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn replacing_an_unready_entry_cancels_its_queued_preparation() {
        let cancel = Arc::new(crate::transport::Cancellation::default());
        let entry = Entry { url: String::new(), cache: None, used: 0,
            prepared_at: 0, cancel: cancel.clone() };
        drop(entry);
        assert!(cancel.cancelled());
    }

    #[test]
    fn keys_follow_the_app_identity_including_placeholders() {
        assert!(valid_key(&format!("{}/3/1073741824", "a".repeat(40))));
        assert!(valid_key(&format!("{}/-/-", "a".repeat(40))));
        assert!(valid_key("-/-/-"));
        for invalid in ["", "../../secret", "stream/key/10", "http://origin/1"] {
            assert!(!valid_key(invalid));
        }
    }
    #[test]
    fn parent_watch_only_accepts_a_real_parent_pid() {
        assert_eq!(watched_parent(Some("1234")), Some(1234));
        assert_eq!(watched_parent(Some("1")), None);
        assert_eq!(watched_parent(Some("0")), None);
        assert_eq!(watched_parent(Some("pid")), None);
        assert_eq!(watched_parent(None), None);
    }
    #[test]
    fn a_shutdown_signal_becomes_the_graceful_parent_gone_message() {
        let mut fds = [0; 2];
        assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
        let (read, write) = (fds[0], fds[1]);
        let (sender, receiver) = mpsc::sync_channel(1);
        let reader = std::thread::spawn(move || shutdown_loop(read, sender));
        assert_eq!(unsafe { libc::write(write, b"x".as_ptr().cast(), 1) }, 1);
        assert!(matches!(receiver.recv_timeout(Duration::from_secs(2)), Ok(Message::ParentGone)));
        unsafe { libc::close(write) };
        reader.join().unwrap();
    }

    #[test]
    fn next_episode_warm_never_takes_a_title_or_the_last_spare_slots() {
        assert_eq!(next_warm_admit(false, true), Ok(()));
        // Playing title + quick-start source: a next warm would evict one.
        assert_eq!(next_warm_admit(true, true), Err("titles"));
        // Fewer than two of the four shared slots spare while playing.
        assert_eq!(next_warm_admit(false, false), Err("slots"));
        assert_eq!(next_warm_admit(true, false), Err("titles"));
    }

    #[test]
    fn newline_json_is_bounded_and_ordered() {
        let mut input = std::io::Cursor::new(b"{\"op\":\"stats\"}\n{\"op\":\"stop\"}\n");
        assert_eq!(read_line(&mut input).unwrap().unwrap()["op"], "stats");
        assert_eq!(read_line(&mut input).unwrap().unwrap()["op"], "stop");
        assert!(read_line(&mut std::io::Cursor::new(vec![b'x'; 65537])).is_err());
    }
}
