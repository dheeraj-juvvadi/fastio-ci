//! Line-delimited mpv IPC shared by the preload and standalone players.

use anyhow::{bail, Result};
use serde_json::{json, Value};
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

/// Retry only while the player is creating its socket. Avoid a fixed 30 ms
/// tax on fast starts, without spinning for the entire startup timeout.
pub(crate) fn connect_stream(path: &str, timeout: Duration) -> io::Result<UnixStream> {
    let start = Instant::now();
    let mut delay = Duration::from_millis(1);
    loop {
        match UnixStream::connect(path) {
            Ok(sock) => return Ok(sock),
            Err(error) => {
                let left = timeout.saturating_sub(start.elapsed());
                if left.is_zero() || !matches!(error.kind(), io::ErrorKind::NotFound
                    | io::ErrorKind::ConnectionRefused | io::ErrorKind::Interrupted
                    | io::ErrorKind::WouldBlock) { return Err(error); }
                std::thread::sleep(delay.min(left));
                delay = (delay * 2).min(Duration::from_millis(8));
            }
        }
    }
}

/// Encode complete lines before touching the socket. Serializing directly
/// into a UnixStream issues a write for nearly every JSON token.
pub(crate) fn append_command(out: &mut Vec<u8>, command: &Value, id: Option<u64>) -> Result<()> {
    out.extend_from_slice(b"{\"command\":");
    serde_json::to_writer(&mut *out, command)?;
    if let Some(id) = id { write!(out, ",\"request_id\":{id}")?; }
    out.extend_from_slice(b"}\n");
    Ok(())
}

/// Most messages are wholly in BufReader. Parse those in place and use the
/// same scratch buffer only for split lines. Bound even an unterminated line.
pub(crate) fn read_json(reader: &mut impl BufRead, scratch: &mut Vec<u8>) -> Result<Option<Value>> {
    scratch.clear();
    loop {
        let input = reader.fill_buf()?;
        if input.is_empty() { return Ok(None); }
        let newline = input.iter().position(|&b| b == b'\n');
        let n = newline.map_or(input.len(), |i| i + 1);
        if n > 64 * 1024 - scratch.len() { bail!("control message too large"); }
        if newline.is_some() && scratch.is_empty() {
            let value = serde_json::from_slice(&input[..n]);
            reader.consume(n);
            return Ok(Some(value?));
        }
        scratch.extend_from_slice(&input[..n]);
        reader.consume(n);
        if newline.is_some() { return Ok(Some(serde_json::from_slice(scratch)?)); }
    }
}

// mpv can interleave unrelated log/event lines with command responses.
// Skip malformed complete lines, while keeping transport and size errors
// fatal. Control clients use the strict reader above.
pub(crate) fn read_mpv(reader: &mut impl BufRead, scratch: &mut Vec<u8>) -> Result<Option<Value>> {
    loop {
        match read_json(reader, scratch) {
            Err(error) if error.is::<serde_json::Error>() => continue,
            result => return result,
        }
    }
}

pub struct Ipc {
    sock: UnixStream,
    rd: BufReader<UnixStream>,
    next_id: u64,
    scratch: Vec<u8>,
}

impl Ipc {
    pub fn connect(path: &str, timeout: Duration) -> Result<Ipc> {
        let sock = connect_stream(path, timeout)
            .map_err(|error| anyhow::anyhow!("ipc connect {path}: {error}"))?;
        Self::from_stream(sock)
    }

    pub(crate) fn from_stream(sock: UnixStream) -> Result<Ipc> {
        // A dead player must not strand preload or the late-plan thread.
        sock.set_read_timeout(Some(Duration::from_secs(5)))?;
        sock.set_write_timeout(Some(Duration::from_secs(5)))?;
        let rd = BufReader::new(sock.try_clone()?);
        Ok(Ipc { sock, rd, next_id: 1, scratch: Vec::with_capacity(256) })
    }

    fn enqueue(&mut self, command: &Value) -> Result<u64> {
        let id = self.next_id;
        self.next_id += 1;
        append_command(&mut self.scratch, command, Some(id))?;
        Ok(id)
    }

    fn reply(&mut self, deadline: Instant) -> Result<(u64, Value)> {
        loop {
            if Instant::now() >= deadline { bail!("ipc reply timed out"); }
            let Some(v) = read_mpv(&mut self.rd, &mut self.scratch)? else { bail!("ipc closed") };
            if v.get("event").is_none() {
                if let Some(id) = v["request_id"].as_u64() { return Ok((id, v)); }
            }
        }
    }

    /// Wait for this specific request. Late replies to earlier commands and
    /// unsolicited property events cannot complete a new unpause.
    pub fn request(&mut self, command: Value) -> Result<Value> {
        self.scratch.clear();
        let id = self.enqueue(&command)?;
        self.sock.write_all(&self.scratch)?;
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let (received, value) = self.reply(deadline)?;
            if received == id { return Ok(value); }
        }
    }

    pub fn get(&mut self, prop: &str) -> Result<Option<Value>> {
        let mut reply = self.request(json!(["get_property", prop]))?;
        if reply["error"] != "success" { return Ok(None); }
        Ok(reply.get_mut("data").map(Value::take))
    }

    pub fn set(&mut self, prop: &str, value: Value) -> Result<()> {
        let r = self.request(json!(["set_property", prop, value]))?;
        if r["error"] != "success" { bail!("set_property {prop} rejected: {r}"); }
        Ok(())
    }

    /// Independent late display settings can be sent together. Drain all
    /// responses, including rejected settings, before reusing this socket.
    pub(crate) fn set_many(&mut self, properties: &[(&str, Value)]) -> Result<()> {
        self.scratch.clear();
        let mut pending = Vec::with_capacity(properties.len());
        for (name, value) in properties {
            let id = self.enqueue(&json!(["set_property", name, value]))?;
            pending.push(id);
        }
        self.sock.write_all(&self.scratch)?;
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut rejected = false;
        while !pending.is_empty() {
            let (id, reply) = self.reply(deadline)?;
            if let Some(i) = pending.iter().position(|&expected| expected == id) {
                pending.swap_remove(i);
                rejected |= reply["error"] != "success";
            }
        }
        if rejected { bail!("mpv rejected a display property"); }
        Ok(())
    }

    pub fn unpause(&mut self) -> Result<()> {
        let r = self.request(json!(["set_property", "pause", false]))?;
        if r["error"] != "success" { bail!("unpause rejected: {r}"); }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inline_and_split_lines_are_bounded_and_keep_the_next_reply() {
        let lines = b"{\"request_id\":1}\n{\"request_id\":2}\n";
        for capacity in [1, 7, 17, 128] {
            let mut reader = BufReader::with_capacity(capacity, lines.as_slice());
            let mut scratch = Vec::new();
            for id in [1, 2] {
                assert_eq!(read_json(&mut reader, &mut scratch).unwrap().unwrap()["request_id"], id);
            }
            if capacity == 128 { assert_eq!(scratch.capacity(), 0); }
            assert!(read_json(&mut reader, &mut scratch).unwrap().is_none());
        }
        let mut reader = BufReader::with_capacity(4096, io::Cursor::new(vec![b'x'; 65_537]));
        assert!(read_json(&mut reader, &mut Vec::new()).is_err());
    }

    #[test]
    fn stale_replies_and_events_cannot_unpause_the_next_request() {
        let (client, mut mpv) = UnixStream::pair().unwrap();
        let mut ipc = Ipc::from_stream(client).unwrap();
        mpv.write_all(b"invalid event\n{\"request_id\":99,\"error\":\"wrong\"}\n\
                        {\"event\":\"seek\",\"request_id\":1}\n\
                        {\"request_id\":1,\"error\":\"success\"}\n\
                        {\"request_id\":1,\"error\":\"success\",\"data\":10}\n\
                        {\"request_id\":2,\"error\":\"success\",\"data\":4700}\n").unwrap();
        ipc.unpause().unwrap();
        assert_eq!(ipc.get("time-pos").unwrap(), Some(json!(4700)));
        let mut reader = BufReader::new(mpv);
        let mut scratch = Vec::new();
        assert_eq!(read_json(&mut reader, &mut scratch).unwrap().unwrap(),
            json!({"command":["set_property","pause",false],"request_id":1}));
        assert_eq!(read_json(&mut reader, &mut scratch).unwrap().unwrap(),
            json!({"command":["get_property","time-pos"],"request_id":2}));
    }

    #[test]
    fn display_batch_is_sent_before_first_ack_and_drains_reordered_errors() {
        let (client, server) = UnixStream::pair().unwrap();
        let mut ipc = Ipc::from_stream(client).unwrap();
        server.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let peer = std::thread::spawn(move || {
            let mut mpv = BufReader::new(server);
            for id in 1..=3 {
                let cmd = read_json(&mut mpv, &mut Vec::new()).unwrap().unwrap();
                assert_eq!(cmd["request_id"], id);
                assert_eq!(cmd["command"][0], "set_property");
            }
            mpv.get_mut().write_all(b"{\"request_id\":3,\"error\":\"success\"}\n\
                {\"request_id\":1,\"error\":\"unsupported\"}\n\
                {\"request_id\":3,\"error\":\"success\"}\n\
                {\"request_id\":2,\"error\":\"success\"}\n\
                {\"request_id\":4,\"error\":\"success\"}\n").unwrap();
            let next = read_json(&mut mpv, &mut Vec::new()).unwrap().unwrap();
            assert_eq!(next["request_id"], 4);
        });
        assert!(ipc.set_many(&[("a", json!(1)), ("b", json!(true)), ("c", json!("x"))]).is_err());
        ipc.unpause().unwrap();
        peer.join().unwrap();
    }
}
