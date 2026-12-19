use serde_json::Value;
use std::fs;
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

struct Fixture(PathBuf);

impl Fixture {
    fn new(case: &str) -> Self {
        // Keep the AF_UNIX path short even when the system temp dir is deep.
        let path = PathBuf::from(format!("/tmp/nvp-takeover-{}-{case}", std::process::id()));
        fs::create_dir(&path).unwrap();
        Self(path)
    }
}

impl Drop for Fixture {
    fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); }
}

struct Daemon(Child);

impl Daemon {
    fn spawn(path: &Path, mpv: &str) -> Self {
        Self(Command::new(env!("CARGO_BIN_EXE_nvp"))
            .args(["daemon", "--control"]).arg(path)
            .env_clear().env("NVP_MPV", mpv).env("HOME", path.parent().unwrap())
            .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::piped())
            .spawn().unwrap())
    }

    fn connect(&mut self, path: &Path) -> UnixStream {
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            if let Ok(mut stream) = UnixStream::connect(path) {
                stream.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
                assert_eq!(request(&mut stream, "stats")["ok"], true);
                return stream;
            }
            assert!(self.0.try_wait().unwrap().is_none(), "helper exited during startup");
            assert!(Instant::now() < deadline, "helper never accepted a client");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    fn wait(&mut self) -> bool {
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            if let Some(status) = self.0.try_wait().unwrap() { return status.success(); }
            assert!(Instant::now() < deadline, "helper failed to exit after takeover");
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn request(stream: &mut UnixStream, op: &str) -> Value {
    writeln!(stream, "{{\"op\":\"{op}\"}}").unwrap();
    let mut line = String::new();
    BufReader::new(stream).read_line(&mut line).unwrap();
    serde_json::from_str(&line).unwrap()
}

#[test]
fn shutdown_after_rebind_never_connects_to_replacement_listener() {
    let dir = Fixture::new("listener");
    let path = dir.0.join("d.sock");
    let mut old = Daemon::spawn(&path, "/usr/bin/true");
    let mut client = old.connect(&path);
    fs::remove_file(&path).unwrap();
    let replacement = UnixListener::bind(&path).unwrap();
    replacement.set_nonblocking(true).unwrap();
    assert_eq!(request(&mut client, "quit")["ok"], true);
    assert!(old.wait());
    assert_eq!(replacement.accept().unwrap_err().kind(), io::ErrorKind::WouldBlock);
    assert!(path.exists());
}

#[test]
fn sigterm_exits_old_daemon_and_replacement_still_serves_clients() {
    let dir = Fixture::new("generation");
    let path = dir.0.join("d.sock");
    let mut old = Daemon::spawn(&path, "/usr/bin/true");
    let _idle_client = old.connect(&path);
    fs::remove_file(&path).unwrap();
    let mut replacement = Daemon::spawn(&path, "/usr/bin/true");
    let _persistent_client = replacement.connect(&path);
    let inode = fs::metadata(&path).unwrap().ino();
    assert_eq!(unsafe { libc::kill(old.0.id() as _, libc::SIGTERM) }, 0);
    assert!(old.wait());
    assert_eq!(fs::metadata(&path).unwrap().ino(), inode);
    let mut new_client = replacement.connect(&path);
    assert_eq!(request(&mut new_client, "quit")["ok"], true);
    assert!(replacement.wait());
    assert!(!path.exists());
}

#[test]
fn warm_player_start_failure_removes_bound_control_socket() {
    let dir = Fixture::new("startup");
    let path = dir.0.join("d.sock");
    let mut failed = Daemon::spawn(&path, dir.0.join("absent").to_str().unwrap());
    assert!(!failed.wait());
    assert!(!path.exists());
}

#[test]
fn startup_recovers_stale_socket_but_preserves_regular_file() {
    let dir = Fixture::new("stale");
    let path = dir.0.join("d.sock");
    fs::write(&path, b"keep").unwrap();
    let mut failed = Daemon::spawn(&path, "/usr/bin/true");
    assert!(!failed.wait());
    assert_eq!(fs::read(&path).unwrap(), b"keep");

    fs::remove_file(&path).unwrap();
    drop(UnixListener::bind(&path).unwrap());
    let mut daemon = Daemon::spawn(&path, "/usr/bin/true");
    let mut client = daemon.connect(&path);
    let mut duplicate = Daemon::spawn(&path, "/usr/bin/true");
    assert!(!duplicate.wait());
    assert_eq!(request(&mut client, "quit")["ok"], true);
    assert!(daemon.wait());
    assert!(!path.exists());
}
