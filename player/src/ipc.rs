//! Minimal mpv IPC client for the preload control path.
//!
//! mpv exposes a line-delimited JSON protocol over a unix socket
//! (`--input-ipc-server`). We need exactly two things from it: read a property
//! (is a frame ready?) and send a command (unpause). Keeping it this small
//! means no protocol crate and no background threads.

use anyhow::{bail, Result};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

pub struct Ipc {
    sock: UnixStream,
    rd: BufReader<UnixStream>,
    next_id: u64,
}

impl Ipc {
    /// Connect to mpv's socket, retrying until `timeout` (mpv creates it a
    /// moment after launch).
    pub fn connect(path: &str, timeout: Duration) -> Result<Ipc> {
        let end = Instant::now() + timeout;
        loop {
            match UnixStream::connect(path) {
                Ok(sock) => {
                    let rd = BufReader::new(sock.try_clone()?);
                    return Ok(Ipc { sock, rd, next_id: 1 });
                }
                Err(_) if Instant::now() < end => {
                    std::thread::sleep(Duration::from_millis(30));
                }
                Err(e) => return Err(anyhow::anyhow!("ipc connect {path}: {e}")),
            }
        }
    }

    /// Send one command and wait for its reply. mpv echoes `request_id` on the
    /// reply, so events (if any) are skipped.
    pub fn request(&mut self, command: Value) -> Result<Value> {
        let id = self.next_id;
        self.next_id += 1;
        let msg = json!({ "command": command, "request_id": id });
        self.sock.write_all(msg.to_string().as_bytes())?;
        self.sock.write_all(b"\n")?;
        self.sock.flush()?;
        loop {
            let mut line = String::new();
            if self.rd.read_line(&mut line)? == 0 {
                bail!("ipc closed");
            }
            match serde_json::from_str::<Value>(line.trim()) {
                Ok(v) if v.get("request_id").is_some() => return Ok(v),
                _ => continue,
            }
        }
    }

    /// Read a property. `None` when mpv reports the property is unavailable.
    pub fn get(&mut self, prop: &str) -> Result<Option<Value>> {
        let reply = self.request(json!(["get_property", prop]))?;
        if reply.get("error").and_then(Value::as_str) != Some("success") {
            return Ok(None);
        }
        Ok(reply.get("data").cloned())
    }

    /// Set a property at runtime (used to apply a probe-derived plan after mpv
    /// has already started).
    pub fn set(&mut self, prop: &str, value: Value) -> Result<()> {
        let r = self.request(json!(["set_property", prop, value]))?;
        if r.get("error").and_then(Value::as_str) != Some("success") {
            bail!("set_property {prop} rejected: {r}");
        }
        Ok(())
    }

    pub fn unpause(&mut self) -> Result<()> {
        let r = self.request(json!(["set_property", "pause", false]))?;
        if r.get("error").and_then(Value::as_str) != Some("success") {
            bail!("unpause rejected: {r}");
        }
        Ok(())
    }
}
