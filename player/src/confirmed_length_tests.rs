#[test]
fn confirmed_origin_length_replaces_the_pack_hint_on_later_ranges() {
    use std::io::Read as _;
    use std::net::{SocketAddr, TcpStream};
    use std::time::{Duration, Instant};

    // Reuse the offsets of a movie followed by a 68 MiB MP4 free atom.
    // VirtualOrigin generates the payload without allocating the file.
    const HINT: u64 = 94_500_000_000;
    const REAL: u64 = 73_470_897;
    const FREE: u64 = 2_167_729;
    const SAMPLE: u64 = 64;

    fn get(client: &mut BufReader<TcpStream>, range: &str) {
        write!(client.get_mut(), "GET /media HTTP/1.1\r\nHost: localhost\r\n\
            Range: bytes={range}\r\nConnection: keep-alive\r\n\r\n").unwrap();
    }

    fn headers(client: &mut BufReader<TcpStream>) -> String {
        let mut limited = client.take(8192);
        let mut reply = String::new();
        while !reply.ends_with("\r\n\r\n") {
            assert!(limited.read_line(&mut reply).unwrap() > 0, "missing or oversized response headers");
        }
        reply
    }

    fn partial(client: &mut BufReader<TcpStream>, start: u64, end: u64) {
        let reply = headers(client);
        assert!(reply.starts_with("HTTP/1.1 206 "), "{start}: {reply}");
        assert!(reply.contains(&format!("Content-Range: bytes {start}-{end}/{REAL}\r\n")), "{reply}");
        assert!(reply.contains(&format!("Content-Length: {}\r\n", end - start + 1)), "{reply}");
        // Never allocate from the advertised length, even on regression.
        let mut bytes = [0; SAMPLE as usize];
        client.read_exact(&mut bytes).unwrap();
        assert!(bytes.iter().enumerate().all(|(i, b)| *b == ((start + i as u64) % 251) as u8),
            "wrong origin bytes at {start}");
    }

    assert!(proxy_list().is_empty(), "the fixture requires a direct loopback origin");
    let origin = VirtualOrigin::start(REAL, Duration::ZERO, 100_000_000);
    // VirtualOrigin records each GET immediately before writing its headers.
    // Hold that point until the proxy has accepted the still-unconfirmed GET.
    let opening = origin.fetches.lock().unwrap();
    let url = format!("http://127.0.0.1:{}/media", origin.port);
    let dir = std::env::temp_dir().join(format!("nvp-confirmed-{}-{}", std::process::id(), origin.port));
    std::fs::create_dir(&dir).unwrap();
    let cfg = Config { hot_mb: 8, dir: dir.to_string_lossy().into_owned(), ahead_mb: 8, chunk_mb: 2 };
    let cache = Cache::start_key(&url, cfg, Some(45.0), Some(HINT), &url).unwrap();
    cache.prime_resume(17.25);
    let connect = || {
        let addr = SocketAddr::from(([127, 0, 0, 1], cache.port()));
        let timeout = Duration::from_secs(5);
        let stream = TcpStream::connect_timeout(&addr, timeout).unwrap();
        stream.set_read_timeout(Some(timeout)).unwrap();
        stream.set_write_timeout(Some(timeout)).unwrap();
        BufReader::new(stream)
    };

    let mut client = connect();
    get(&mut client, "0-63");
    let deadline = Instant::now() + Duration::from_secs(3);
    while !cache.shared.read_started.load(Ordering::Acquire) && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(1));
    }
    let unconfirmed = cache.shared.read_started.load(Ordering::Acquire)
        && !cache.shared.size_confirmed.load(Ordering::Acquire);
    drop(opening);
    assert!(unconfirmed, "first GET did not reach the proxy before the origin answered");
    partial(&mut client, 0, 63);
    assert!(cache.shared.size_confirmed.load(Ordering::Acquire));
    assert_eq!(cache.shared.real_end(), REAL);
    get(&mut client, &format!("{FREE}-"));
    partial(&mut client, FREE, REAL - 1);
    drop(client); // The demuxer skips the rest of the free atom.

    let mut head = connect();
    write!(head.get_mut(), "HEAD /media HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n").unwrap();
    let reply = headers(&mut head);
    assert!(reply.starts_with("HTTP/1.1 200 "), "{reply}");
    assert!(reply.contains(&format!("Content-Length: {REAL}\r\n")), "{reply}");
    assert_eq!(head.read(&mut [0; 1]).unwrap(), 0, "HEAD sent a body");

    let mut tail = connect();
    get(&mut tail, "-64");
    partial(&mut tail, REAL - SAMPLE, REAL - 1);
    get(&mut tail, &format!("{}-{}", REAL - SAMPLE, HINT - 1));
    partial(&mut tail, REAL - SAMPLE, REAL - 1);
    drop(tail);
    for start in [REAL, 94_428_696_856, HINT] {
        let mut probe = connect();
        get(&mut probe, &format!("{start}-"));
        let reply = headers(&mut probe);
        assert!(reply.starts_with("HTTP/1.1 416 "), "{start}: {reply}");
        assert!(reply.contains(&format!("Content-Range: bytes */{REAL}\r\n")), "{reply}");
        assert!(reply.contains("Content-Length: 0\r\n"), "{reply}");
    }

    // Resume outside both the initial header and the footer probe. A cached
    // header alone would not demonstrate that media reads still work.
    let resume = cache.shared.byte_for_time(17.25);
    assert!((2 * BLOCK..REAL - TAIL_PROBE).contains(&resume), "unexpected resume byte {resume}");
    let mut media = connect();
    get(&mut media, &format!("{resume}-"));
    partial(&mut media, resume, REAL - 1);
    drop(media);
    assert!(cache.shared.origin_reason.lock().unwrap().is_none());
    drop_cache_bounded(cache);
    drop(origin);
    std::fs::remove_dir_all(dir).unwrap();
}
