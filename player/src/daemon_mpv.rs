use crate::daemon::Message;
use anyhow::{bail, Result};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

pub struct Player {
    child: Child,
    writer: mpsc::SyncSender<Value>,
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
            "--force-window=no", "--hwdec=auto-safe", "--cache=yes", "--cache-secs=10",
            "--demuxer-max-bytes=16MiB", "--demuxer-max-back-bytes=8MiB",
            "--msg-level=all=error", "--osd-bar=no",
        ]).arg(format!("--input-ipc-server={socket}"))
            .args(crate::diag::mpv_log_arg())
            .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn()
            .map_err(|_| anyhow::anyhow!("warm player spawn failed"))?;
        crate::diag::sample_mpv(&socket);
        let (writer, commands) = mpsc::sync_channel::<Value>(16);
        let connection = Arc::new(Mutex::new(None));
        let connected = connection.clone();
        let socket_id = Arc::new(Mutex::new(None));
        let identity = socket_id.clone();
        let path = socket.clone();
        std::thread::spawn(move || {
            crate::resources::utility();
            let deadline = Instant::now() + Duration::from_secs(2);
            let mut stream = loop {
                match UnixStream::connect(&path) {
                    Ok(stream) => {
                        *identity.lock().expect("mpv socket identity") =
                            crate::control::SocketId::of(Path::new(&path));
                        break stream;
                    }
                    Err(_) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(10)),
                    Err(_) => {
                        let _ = events.send(Message::Player(json!({"event": "player-error"})));
                        return;
                    }
                }
            };
            let Ok(reader) = stream.try_clone() else { return };
            let Ok(copy) = stream.try_clone() else { return };
            *connected.lock().expect("mpv connection") = Some(copy);
            std::thread::spawn(move || {
                let mut reader = BufReader::new(reader);
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).ok().is_none_or(|amount| amount == 0) { return; }
                    if line.len() > 64 * 1024 { return; }
                    if let Ok(event) = serde_json::from_str::<Value>(&line) {
                        if event.get("event").is_some() && events.send(Message::Player(event)).is_err() {
                            return;
                        }
                    }
                }
            });
            for command in commands {
                let message = json!({"command": command});
                if serde_json::to_writer(&mut stream, &message).is_err()
                    || stream.write_all(b"\n").is_err() { return; }
            }
        });
        writer.try_send(json!(["observe_property", 1, "paused-for-cache"]))?;
        writer.try_send(json!(["observe_property", 2, "time-pos"]))?;
        Ok(Self { child, writer, connection, socket, socket_id })
    }

    pub fn command(&self, command: Value) -> Result<()> {
        self.writer.try_send(command).map_err(|_| anyhow::anyhow!("warm player unavailable"))
    }

    pub fn load(&self, url: &str, start: f64, window: Option<&str>) -> Result<()> {
        self.command(json!(["set_property", "wid", window.unwrap_or("0")]))?;
        self.command(json!(["loadfile", url, "replace", -1, {"start": start.to_string()}]))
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
