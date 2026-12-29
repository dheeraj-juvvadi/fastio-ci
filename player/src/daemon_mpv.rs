use crate::daemon::{job_queue, JobSender, Message};
use crate::ipc::{append_command, connect_stream, read_mpv};
use anyhow::{bail, Result};
use serde_json::{json, Value};
use std::io::{BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Clone, Copy)]
struct SeekDestination {
    generation: u64,
    sent: Instant,
    amount: f64,
    percent: bool,
}

struct Packet {
    generation: u64,
    command: Value,
    window: Option<String>,
}

impl Packet {
    fn encode(&self, out: &mut Vec<u8>) -> Result<()> {
        out.clear();
        // Window selection and load are indivisible in the bounded queue.
        // mpv still receives two newline-delimited commands, in order.
        if let Some(window) = &self.window {
            append_command(out, &json!(["set_property", "wid", window]), None)?;
            append_command(out, &self.command, Some(self.generation))
        } else {
            append_command(out, &self.command, None)
        }
    }

    fn absolute_seek(&self) -> bool {
        self.command[0] == "seek" && self.command[2].as_str().is_some_and(|mode|
            mode.split('+').any(|flag| matches!(flag, "absolute" | "absolute-percent")))
    }

    fn destination(&self) -> Option<SeekDestination> {
        if !self.absolute_seek() { return None; }
        let amount = self.command[1].as_f64()
            .or_else(|| self.command[1].as_str()?.parse().ok())?;
        let percent = self.command[2].as_str()?.split('+').any(|flag| flag == "absolute-percent");
        (amount.is_finite() && amount >= 0.0 && (!percent || amount <= 100.0))
            .then(|| SeekDestination { generation: self.generation, sent: Instant::now(), amount, percent })
    }

    fn superseded(&self, current: u64, pending: &crate::daemon::Jobs<Packet>) -> bool {
        // A second absolute target can arrive after dequeue but before
        // write. Never look past a pause, relative seek or other barrier.
        self.generation != current || (self.absolute_seek() && pending.next_matches(|next|
            next.generation == current && next.absolute_seek()))
    }
}

struct Commands {
    sender: JobSender<Packet>,
    generation: Arc<AtomicU64>,
}

impl Commands {
    fn new() -> (Self, crate::daemon::Jobs<Packet>) {
        let (sender, jobs) = job_queue(16);
        (Self { sender, generation: Arc::new(AtomicU64::new(0)) }, jobs)
    }

    fn invalidate(&self) -> u64 {
        self.generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    fn send(&self, command: Value, window: Option<String>) -> Result<()> {
        let replacing = window.is_some() || command[0] == "stop";
        let packet = Packet { generation: 0, command, window };
        if !self.sender.offer(packet, |pending, packet| {
            if replacing {
                packet.generation = self.invalidate();
                pending.clear();
            } else {
                packet.generation = self.generation.load(Ordering::Acquire);
                if packet.absolute_seek() && pending.back().is_some_and(|last|
                    last.generation == packet.generation && last.absolute_seek()) {
                    // Relative steps, pauses and other commands are barriers.
                    pending.pop_back();
                }
            }
        }) { bail!("warm player unavailable"); }
        Ok(())
    }
}

/// A loadfile reply identifies which load mpv accepted. An old end-file
/// may follow that reply, so also correlate the playlist entry when mpv
/// reports it. Older builds can omit the entry number.
#[derive(Default)]
struct PlaybackEvents {
    generation: u64,
    expected: Option<i64>,
    started: Option<i64>,
    seeking: bool,
    playing: bool,
    seek_serial: u64,
    // mpv's seek event has no target on most builds. Record only commands
    // actually written after coalescing, with the same playlist generation.
    destination: Arc<Mutex<Option<SeekDestination>>>,
}

impl PlaybackEvents {
    /// Only accepted, current-playlist seek events commit a new target.
    /// Stamp in the reader so a queued event cannot withdraw a request
    /// which began after the seek. Startup's automatic resume is excluded.
    fn dispatch(&mut self, value: Value, current: u64) -> Option<Message> {
        let previous = self.seek_serial;
        let explicit = value["target_s"].as_f64();
        let routed = self.route(value, current);
        if self.seek_serial == previous { return routed; }
        let mut event = json!({"event": "seek", "seek_serial": self.seek_serial,
            "fence": crate::origin::new_seek_fence()});
        let pending = self.destination.lock().expect("mpv destination").take();
        if let Some(seconds) = explicit {
            event["target_s"] = json!(seconds);
        } else if let Some(target) = pending.filter(|d| d.generation == current
            && d.sent.elapsed() < Duration::from_secs(5)) {
            let key = if target.percent { "target_percent" } else { "target_s" };
            event[key] = json!(target.amount);
        }
        Some(Message::PlayerLoad(current, event))
    }

    fn route(&mut self, value: Value, current: u64) -> Option<Message> {
        let Some(event) = value["event"].as_str() else {
            let id = value["request_id"].as_u64()?;
            if id == 0 || id != current { return None; }
            if value["error"] != "success" {
                return Some(Message::PlayerLoad(id, json!({"event": "player-error"})));
            }
            self.generation = id;
            self.expected = value["data"]["playlist_entry_id"].as_i64();
            self.seeking = false;
            self.playing = false;
            return None;
        };
        if event == "start-file" {
            let entry = value["playlist_entry_id"].as_i64();
            // start-file may precede its own reply. Once acknowledged, an
            // older start must not hide every event from the current file.
            if self.generation != current || self.expected.is_none() || self.expected == entry {
                self.started = entry;
                self.seeking = false;
                self.playing = false;
            }
            return None;
        }
        if self.generation != current { return None; }
        let entry = value["playlist_entry_id"].as_i64().or(self.started);
        if self.expected.is_some() && self.expected != entry { return None; }
        match event {
            "seek" => {
                self.seeking = true;
                if self.playing && current != 0 { self.seek_serial += 1; }
                return None;
            }
            "playback-restart" => { self.seeking = false; self.playing = true; }
            "end-file" => self.playing = false,
            "property-change" if !self.seeking && (value["name"] == "time-pos" ||
                (value["name"] == "paused-for-cache" && value["data"] == true)) => {}
            _ => return None,
        }
        Some(Message::PlayerLoad(self.generation, value))
    }
}

pub struct Player {
    child: Child,
    writer: Commands,
    connection: Arc<Mutex<Option<UnixStream>>>,
    socket: String,
    socket_id: Arc<Mutex<Option<crate::control::SocketId>>>,
}

impl Player {
    pub fn start(control: &str, events: mpsc::SyncSender<Message>) -> Result<Self> {
        let binary = std::env::var("NVP_MPV").unwrap_or_else(|_| "mpv".to_string());
        if cfg!(target_os = "linux") && std::env::var_os("NVP_MPV").is_none() {
            bail!("Linux daemon verification requires an mpv simulation");
        }
        // The subprocess IPC belongs to this daemon generation. A replacement
        // can start while this player is still connecting or shutting down.
        let socket = crate::control::resolved(&format!("{control}.{}.mpv", std::process::id()));
        crate::control::remove_stale_socket(Path::new(&socket));
        let child = Command::new(binary).args([
            "--no-config", "--load-scripts=no", "--idle=yes", "--keep-open=no",
            "--force-window=no", "--hwdec=auto-safe", "--cache=yes", "--cache-pause-initial=no",
            "--msg-level=all=error", "--osd-bar=no",
        ]).args(crate::engine::PROXY_QUEUE_ARGS)
            .arg(format!("--input-ipc-server={socket}"))
            .args(crate::diag::mpv_log_arg())
            .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn()
            .map_err(|_| anyhow::anyhow!("warm player spawn failed"))?;
        crate::diag::sample_mpv(&socket);
        let (writer, mut commands) = Commands::new();
        let generation = writer.generation.clone();
        let connection = Arc::new(Mutex::new(None));
        let connected = connection.clone();
        let socket_id = Arc::new(Mutex::new(None));
        let identity = socket_id.clone();
        let path = socket.clone();
        std::thread::spawn(move || {
            crate::resources::interactive();
            let Ok(mut stream) = connect_stream(&path, Duration::from_secs(2)) else {
                let _ = events.send(Message::Player(json!({"event": "player-error"})));
                return;
            };
            *identity.lock().expect("mpv socket identity") = crate::control::SocketId::of(Path::new(&path));
            let Ok(reader) = stream.try_clone() else { return };
            let Ok(copy) = stream.try_clone() else { return };
            *connected.lock().expect("mpv connection") = Some(copy);
            let current = generation.clone();
            let destination = Arc::new(Mutex::new(None));
            let reader_destination = destination.clone();
            std::thread::spawn(move || {
                let mut reader = BufReader::new(reader);
                let mut scratch = Vec::new();
                let mut playback = PlaybackEvents { destination: reader_destination, ..Default::default() };
                while let Ok(Some(value)) = read_mpv(&mut reader, &mut scratch) {
                    if let Some(message) = playback.dispatch(value, current.load(Ordering::Acquire)) {
                        // A saturated control loop already has fresher work.
                        // Never let telemetry block a following load reply.
                        if matches!(&message, Message::PlayerLoad(_, v) if v["name"] == "time-pos") {
                            if let Err(mpsc::TrySendError::Disconnected(_)) = events.try_send(message) { return; }
                        } else if events.send(message).is_err() { return; }
                    }
                }
            });
            let mut out = Vec::with_capacity(256);
            for (id, name) in [(1, "paused-for-cache"), (2, "time-pos")] {
                if append_command(&mut out, &json!(["observe_property", id, name]), None).is_err() { return; }
            }
            if stream.write_all(&out).is_err() { return; }
            while let Some(packet) = commands.next() {
                if packet.encode(&mut out).is_err() { return; }
                if packet.superseded(generation.load(Ordering::Acquire), &commands) { continue; }
                if packet.command[0] == "seek" || packet.command[0] == "stop" || packet.window.is_some() {
                    *destination.lock().expect("mpv destination") = packet.destination();
                }
                if stream.write_all(&out).is_err() { return; }
            }
        });
        Ok(Self { child, writer, connection, socket, socket_id })
    }

    pub fn socket(&self) -> &str { &self.socket }

    pub(crate) fn invalidate(&self) { self.writer.invalidate(); }

    pub(crate) fn is_current(&self, generation: u64) -> bool {
        self.writer.generation.load(Ordering::Acquire) == generation
    }

    pub fn command(&self, command: Value) -> Result<()> {
        self.writer.send(command, None)
    }

    pub fn load(&self, url: &str, start: f64, window: Option<&str>) -> Result<()> {
        self.writer.send(json!(["loadfile", url, "replace", -1, {"start": start.to_string()}]),
            Some(window.unwrap_or("0").to_owned()))
    }
}

impl Player {
    /// Release the warm player now instead of in Drop. The app SIGKILLs this
    /// process 1.5 s after SIGTERM, so a slow cache teardown must not be what
    /// keeps mpv alive.
    pub fn shutdown(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(stream) = self.connection.lock().expect("mpv connection").take() {
            let _ = stream.shutdown(std::net::Shutdown::Both);
        }
        let id = self.socket_id.lock().expect("mpv socket identity").take();
        crate::control::unlink_if_ours(Path::new(&self.socket), id);
    }
}

impl Drop for Player {
    fn drop(&mut self) { self.shutdown(); }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ipc::read_json;

    #[test]
    fn a_dequeued_absolute_seek_yields_only_to_an_adjacent_newer_target() {
        let (writer, mut jobs) = Commands::new();
        let seek = |at| json!(["seek", at, "absolute+exact"]);
        writer.send(seek(1), None).unwrap();
        let old = jobs.next().unwrap();
        assert!(!old.superseded(0, &jobs));
        writer.send(seek(2), None).unwrap();
        assert!(old.superseded(0, &jobs));
        let second = jobs.next().unwrap();
        writer.send(json!(["seek", -10, "relative"]), None).unwrap();
        writer.send(seek(3), None).unwrap();
        assert!(!second.superseded(0, &jobs), "relative step must retain its base");
        let relative = jobs.next().unwrap();
        assert!(!relative.superseded(0, &jobs));
        let third = jobs.next().unwrap();
        writer.send(json!(["set_property", "pause", true]), None).unwrap();
        writer.send(seek(4), None).unwrap();
        assert!(!third.superseded(0, &jobs));
        writer.send(json!(["stop"]), None).unwrap();
        assert!(third.superseded(writer.generation.load(Ordering::Acquire), &jobs));
    }

    #[test]
    fn only_a_sent_absolute_destination_is_attached_to_the_matching_seek() {
        let mut events = PlaybackEvents { generation: 3, playing: true, ..Default::default() };
        let packet = |generation, value, mode| Packet {
            generation, window: None, command: json!(["seek", value, mode]),
        };
        let seek = json!({"event": "seek"});
        for (generation, mode, key) in [
            (3, "absolute+exact", Some("target_s")), (3, "absolute-percent", Some("target_percent")),
            (3, "relative", None), (2, "absolute", None),
        ] {
            *events.destination.lock().unwrap() = packet(generation, 45.25, mode).destination();
            let Some(Message::PlayerLoad(3, value)) = events.dispatch(seek.clone(), 3) else { panic!() };
            if let Some(key) = key { assert_eq!(value[key], 45.25); }
            else { assert!(value["target_s"].is_null() && value["target_percent"].is_null()); }
            assert!(events.destination.lock().unwrap().is_none());
        }
    }

    #[test]
    fn only_a_current_playing_load_commits_seeks_and_stamps_them_in_order() {
        let mut state = PlaybackEvents::default();
        let seek = |id| json!({"event": "seek", "playlist_entry_id": id});
        let ack = json!({"request_id": 7, "error":"success", "data":{"playlist_entry_id": 17}});
        assert!(state.dispatch(ack, 7).is_none());
        assert!(state.dispatch(json!({"event":"start-file","playlist_entry_id":17}), 7).is_none());
        assert!(state.dispatch(seek(17), 7).is_none(), "startup resume");
        assert!(state.dispatch(json!({"event":"playback-restart"}), 7).is_some());
        assert!(state.dispatch(seek(16), 7).is_none(), "retired playlist entry");
        let mut last = 0;
        for expected in 1..=4 {
            let Some(Message::PlayerLoad(7, event)) = state.dispatch(seek(17), 7) else {
                panic!("seek from current load was lost");
            };
            assert_eq!(event["event"], "seek");
            assert_eq!(event["seek_serial"], expected);
            let fence = event["fence"].as_u64().unwrap();
            assert!(fence > last);
            last = fence;
            assert!(state.dispatch(json!({"event":"property-change","name":"time-pos","data":8}), 7).is_none());
        }
        assert!(state.dispatch(seek(17), 8).is_none(), "old load after invalidate");
        assert!(state.dispatch(json!({"event":"end-file","playlist_entry_id":17}), 7).is_some());
        assert!(state.dispatch(seek(17), 7).is_none(), "ended entry");
    }

    #[test]
    fn rapid_absolute_seeks_keep_only_the_latest_target_between_ordering_barriers() {
        let (writer, jobs) = Commands::new();
        for at in [5200., 33., 8900., 200., 4291.] {
            writer.send(json!(["seek", at, "absolute+exact"]), None).unwrap();
        }
        writer.send(json!(["seek", -10, "relative"]), None).unwrap();
        writer.send(json!(["seek", -5, "relative"]), None).unwrap();
        writer.send(json!(["seek", 8700, "absolute"]), None).unwrap();
        writer.send(json!(["set_property", "pause", false]), None).unwrap();
        writer.send(json!(["seek", 120, "absolute"]), None).unwrap();
        drop(writer);
        assert_eq!(jobs.map(|job| job.command).collect::<Vec<_>>(), vec![
            json!(["seek",4291.,"absolute+exact"]), json!(["seek",-10,"relative"]),
            json!(["seek",-5,"relative"]), json!(["seek",8700,"absolute"]),
            json!(["set_property","pause",false]), json!(["seek",120,"absolute"]),
        ]);
    }

    #[test]
    fn load_supersedes_stale_packets_and_writes_window_and_url_in_one_buffer() {
        let (writer, jobs) = Commands::new();
        for n in 1..=64 {
            writer.send(json!(["loadfile", format!("file-{n}"), "replace"]), Some(n.to_string())).unwrap();
            writer.send(json!(["seek", n * 100, "absolute"]), None).unwrap();
        }
        drop(writer);
        let jobs = jobs.collect::<Vec<_>>();
        assert_eq!(jobs.len(), 2);
        assert_eq!(jobs[1].generation, 64);
        let mut wire = Vec::new();
        jobs[0].encode(&mut wire).unwrap();
        let mut reader = wire.as_slice();
        let mut scratch = Vec::new();
        assert_eq!(read_json(&mut reader, &mut scratch).unwrap().unwrap(),
            json!({"command":["set_property","wid","64"]}));
        assert_eq!(read_json(&mut reader, &mut scratch).unwrap().unwrap(),
            json!({"command":["loadfile","file-64","replace"],"request_id":64}));
        assert!(reader.is_empty());
        jobs[1].encode(&mut wire).unwrap();
        assert_eq!(wire.iter().filter(|&&b| b == b'\n').count(), 1);
    }

    #[test]
    fn seek_discards_transient_old_positions_until_playback_restarts() {
        let mut state = PlaybackEvents::default();
        let position = json!({"event":"property-change","name":"time-pos","data":9});
        let stall = json!({"event":"property-change","name":"paused-for-cache","data":true});
        assert!(state.route(json!({"request_id":7,"error":"success"}), 7).is_none());
        for _ in 0..3 {
            assert!(state.route(json!({"event":"seek"}), 7).is_none());
            assert!(state.route(position.clone(), 7).is_none());
            assert!(state.route(stall.clone(), 7).is_none());
        }
        assert!(matches!(state.route(json!({"event":"playback-restart"}), 7),
            Some(Message::PlayerLoad(7, _))));
        assert!(matches!(state.route(position, 7), Some(Message::PlayerLoad(7, _))));
        assert!(matches!(state.route(stall, 7), Some(Message::PlayerLoad(7, _))));
    }

    #[test]
    fn old_replies_restarts_and_end_events_cannot_claim_a_new_load() {
        let mut state = PlaybackEvents::default();
        let ack = |id, entry| json!({"request_id":id,"data":{"playlist_entry_id":entry},"error":"success"});
        let start = |id| json!({"event":"start-file","playlist_entry_id":id});
        let frame = json!({"event":"playback-restart"});
        assert!(state.route(start(9), 1).is_none());
        assert!(state.route(ack(1, 9), 1).is_none());
        assert!(matches!(state.route(frame.clone(), 1), Some(Message::PlayerLoad(1, _))));
        assert!(state.route(frame.clone(), 2).is_none());
        assert!(state.route(ack(2, 10), 2).is_none());
        assert!(state.route(frame.clone(), 2).is_none());
        assert!(state.route(start(10), 2).is_none());
        assert!(state.route(start(9), 2).is_none());
        assert!(state.route(ack(1, 9), 2).is_none());
        assert!(state.route(json!({"event":"end-file","playlist_entry_id":9}), 2).is_none());
        assert!(matches!(state.route(frame, 2), Some(Message::PlayerLoad(2, _))));
        assert!(state.route(json!({"event":"property-change","name":"time-pos","data":10}), 3).is_none());
        assert!(matches!(state.route(json!({"request_id":3,"error":"failed"}), 3),
            Some(Message::PlayerLoad(3, _))));
    }
}
