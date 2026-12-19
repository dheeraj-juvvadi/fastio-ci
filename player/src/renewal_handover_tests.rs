//! Test the pumps after the scheduler has already granted a demand partition.
//! Two local ports stand in for successive links to a single synthetic file.
//! No extra route discovery, media probe, provider mint or startup GET.
use super::{head_cache_save, Cache, Config, PlayerReserve, SeekAction, Shared, BLOCK};
use crate::streaming::Region;
use std::io::{BufRead, BufReader, ErrorKind, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::{atomic::Ordering, Arc};
use std::time::{Duration, Instant};

const TOTAL: u64 = 512 * BLOCK;
const START: u64 = 40 * BLOCK;
const SPLIT: u64 = START + BLOCK;
const END: u64 = SPLIT + BLOCK;
const PREFIX: usize = 65_536;
const TIMEOUT: Duration = Duration::from_secs(5);

struct Temp(PathBuf);

impl Drop for Temp {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn origin() -> (TcpListener, String) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let url = format!("http://{}/media", listener.local_addr().unwrap());
    (listener, url)
}

fn accept_range(listener: &TcpListener, range: &str) -> TcpStream {
    let deadline = Instant::now() + TIMEOUT;
    let stream = loop {
        match listener.accept() {
            Ok((socket, _)) => break socket,
            Err(e) if e.kind() == ErrorKind::WouldBlock && Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(3));
            }
            Err(e) => panic!("waiting for range {range}: {e}"),
        }
    };
    stream.set_nonblocking(false).unwrap();
    stream.set_read_timeout(Some(TIMEOUT)).unwrap();
    stream.set_write_timeout(Some(TIMEOUT)).unwrap();
    let mut reader = BufReader::new(stream);
    let mut request = String::new();
    loop {
        assert!(reader.read_line(&mut request).unwrap() > 0);
        assert!(request.len() < 8192);
        if request.ends_with("\r\n\r\n") {
            break;
        }
    }
    assert!(request.starts_with("GET /media HTTP/1.1\r\n"));
    let actual = request.lines().find_map(|line| {
        let (name, value) = line.split_once(':')?;
        name.eq_ignore_ascii_case("range").then(|| value.trim())
    });
    assert_eq!(actual, Some(range));
    reader.into_inner()
}

fn headers(socket: &mut TcpStream, start: u64, end: u64) {
    write!(
        socket,
        "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes {start}-{}/{TOTAL}\r\nConnection: close\r\n\r\n",
        end - start, end - 1
    )
    .unwrap();
}

fn wait_for(shared: &Shared, condition: impl Fn() -> bool) {
    let deadline = Instant::now() + TIMEOUT;
    while !condition() {
        assert!(Instant::now() < deadline, "range pump did not settle");
        assert!(shared.wait(Duration::from_millis(10)));
    }
}

#[derive(Clone, Copy)]
enum Transition {
    Complete,
    Misaligned,
    Pause,
    Seek,
    Recovery,
}

fn exercise(transition: Transition) {
    assert!(
        super::proxy_list().is_empty(),
        "loopback fixture requires no origin proxy"
    );
    let (original, old) = origin();
    let (replacement, fresh) = origin();
    let path = std::env::temp_dir().join(format!(
        "nvp-renew-{}-{}",
        std::process::id(),
        original.local_addr().unwrap().port()
    ));
    std::fs::create_dir(&path).unwrap();
    let temp = Temp(path);
    let dir = temp.0.to_string_lossy().into_owned();
    let key = format!("{}/7/{TOTAL}", "a".repeat(40));
    head_cache_save(&dir, &key, "head", &vec![0; 2 * BLOCK as usize]);
    let cfg = Config {
        hot_mb: 8,
        dir,
        ahead_mb: 8,
        chunk_mb: 2,
    };
    let cache = Cache::start_key(&old, cfg, Some(128.0), Some(TOTAL), &key).unwrap();
    let shared = &cache.shared;
    // Own scheduling for the duration of this test. Policy and socket
    // admission remain live. These are ordinary, literal loopback addresses.
    let request = shared.request_gate.lock().unwrap();
    let policy = crate::origin::realtime_test_policy();
    crate::origin::install_test_policy(shared.scope, policy.clone());
    let (generation, action) = shared.begin_request(START, 1);
    assert_eq!(action, SeekAction::Seek);
    let version = shared.inner.link.version();
    let primary = shared
        .start_stream(START, TOTAL, false, false, Instant::now(), generation)
        .unwrap();
    let mut first = accept_range(&original, &format!("bytes={START}-"));
    let expected: Vec<u8> = (START..END).map(|at| (at % 251) as u8).collect();
    headers(&mut first, START, TOTAL);
    first.write_all(&expected[..PREFIX]).unwrap();
    wait_for(shared, || {
        primary.position.load(Ordering::Acquire) == START + PREFIX as u64
    });

    assert!(cache.renew_url(&fresh));
    assert_eq!(shared.inner.link.version(), version);
    assert_eq!(shared.inner.url_now(), fresh);
    assert!(!primary.cancel.cancelled());
    assert_eq!(
        replacement.accept().unwrap_err().kind(),
        ErrorKind::WouldBlock
    );

    // Reproduce the existing demand-assist ownership boundary. The first
    // body stays open and cannot publish any byte of the second partition.
    primary.partition_end.store(SPLIT, Ordering::Release);
    primary.limit.store(SPLIT, Ordering::Release);
    let lane = Arc::new(Region::supply_partition(SPLIT, END));
    shared.streams.regions.lock().unwrap().push(lane.clone());
    let worker = lane.clone();
    shared.spawn_worker(move |s| {
        crate::transport::scoped_priority(1, || {
            s.receive_stream(worker, Instant::now(), generation)
        })
    });
    let mut second = accept_range(&replacement, &format!("bytes={SPLIT}-{}", END - 1));
    assert_eq!(shared.socket_budget.live(), 2);
    assert_eq!(policy.held_connections(), 2);
    for url in [&old, &fresh] {
        let route = crate::origin::key(&url.parse().unwrap());
        assert_eq!(policy.held_connections_for(route), 1);
        assert_eq!(policy.charged_connections(route), 1);
    }
    match transition {
        Transition::Complete => {
            headers(&mut second, SPLIT, END);
            second.write_all(&expected[BLOCK as usize..]).unwrap();
            wait_for(shared, || lane.position.load(Ordering::Acquire) == END);
        }
        Transition::Misaligned => {
            headers(&mut second, SPLIT + 1, END);
            wait_for(shared, || lane.cancel.cancelled());
            assert_eq!(lane.error(), Some("origin range mismatch"));
        }
        Transition::Pause => {
            let epoch = shared.epoch.load(Ordering::Acquire);
            let report = PlayerReserve {
                epoch,
                observed_ms: 5_000,
                ahead: Some(1.0),
                paused: true,
                seeking: false,
            };
            shared.assist_player_demand(report, 5_000, epoch, 0);
            assert!(lane.cancel.cancelled());
        }
        Transition::Seek => {
            let (newer, action) = shared.begin_request(300 * BLOCK, 2);
            assert_eq!(action, SeekAction::Seek);
            assert!(newer > generation);
            assert!(primary.cancel.cancelled() && lane.cancel.cancelled());
        }
        Transition::Recovery => {
            cache.swap_url(&format!("{fresh}?recovered=1"));
            assert!(shared.inner.link.version() > version);
            assert!(primary.cancel.cancelled() && lane.cancel.cancelled());
        }
    }
    drop(second);
    if !matches!(transition, Transition::Recovery | Transition::Seek) {
        assert!(!primary.cancel.cancelled());
        first.write_all(&expected[PREFIX..BLOCK as usize]).unwrap();
        wait_for(shared, || primary.position.load(Ordering::Acquire) == SPLIT);
        assert_eq!(primary.error(), None);
        assert!(shared.origin_reason.lock().unwrap().is_none());
        assert_eq!(shared.req_gen.load(Ordering::Acquire), generation);
        let count = if matches!(transition, Transition::Complete) {
            2 * BLOCK
        } else {
            BLOCK
        };
        let actual = shared
            .read_cached_span(START, count)
            .expect("resident bytes");
        assert!(
            actual.as_slice() == &expected[..count as usize],
            "wrong bytes at handover"
        );
        if count == BLOCK {
            assert_eq!(lane.position.load(Ordering::Acquire), SPLIT);
            assert!(shared.read_cached_span(SPLIT, 1).is_none());
        }
    }
    drop(first);
    assert_eq!(shared.socket_budget.peak(), 2);
    let scope = shared.scope;
    drop(request);
    drop(cache);
    crate::origin::remove_test_policy(scope);
    assert_eq!(policy.held_connections(), 0);
    // Both fixtures explicitly close their HTTP connection after one response.
    // A second request on either URL would therefore require another accept.
    for listener in [original, replacement] {
        assert_eq!(listener.accept().unwrap_err().kind(), ErrorKind::WouldBlock);
    }
}

#[test]
fn admitted_range_uses_renewed_link_without_reopening_the_old_body() {
    exercise(Transition::Complete);
}

#[test]
fn bad_renewed_range_cannot_poison_the_accepted_primary_body() {
    exercise(Transition::Misaligned);
}

#[test]
fn pause_retires_the_future_partition_and_seek_or_recovery_retires_both() {
    exercise(Transition::Pause);
    exercise(Transition::Seek);
    exercise(Transition::Recovery);
}
