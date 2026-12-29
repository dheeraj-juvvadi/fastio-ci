//! nvp - nuvio player control plane.
//!
//!   nvp caps                 print what the display can accept
//!   nvp probe <file>         print source colour/HDR/DV info
//!   nvp plan  <file>         print the chosen render pipeline
//!   nvp play  <file>         play it (mpv/libplacebo preferred, ffmpeg fallback)
//!   nvp convert <file> <out> normalise to SDR (headless verification)

mod diag;
mod cache;
#[cfg(target_os = "macos")]
mod media_pages;
mod color;
mod control;
mod daemon;
mod daemon_mpv;
mod index;
#[cfg(target_os = "linux")]
mod edid;
mod display;
mod engine;
mod ipc;
mod metrics;
mod origin;
mod streaming;
mod startup;
mod media;
mod link;
mod plan;
mod probe;
mod resources;
mod transfer_slots;
mod transport;
mod refetch;

use anyhow::Result;
use plan::{plan, Output, Policy, ToneMapEngine};

fn flag_val(args: &[String], name: &str) -> Option<String> {
    args.iter().position(|a| a == name).and_then(|i| args.get(i + 1)).cloned()
}

fn usage() -> ! {
    eprintln!("{}", include_str!("usage.txt"));
    std::process::exit(2);
}

fn policy_from(args: &[String]) -> Policy {
    let mut p = Policy::default();
    for a in args {
        match a.as_str() {
            "--force-sdr" => p.force_sdr = true,
            "--no-gpu" => p.prefer_gpu = false,
            "--no-dv-fallback" => p.dv_to_hdr10 = false,
            _ => {}
        }
    }
    p
}

fn parse_wh(v: &str) -> Option<(u32, u32)> {
    let (a, b) = v.split_once('x').or_else(|| v.split_once('X'))?;
    Some((a.trim().parse().ok()?, b.trim().parse().ok()?))
}

/// Source colour already known (stamped by the backend), so the player can skip
/// the per-play `ffprobe` child — a ~50 MB transient and ~0.3-0.5 s of startup.
/// Format: `<transfer>:<primaries>:<depth>:<W>x<H>:<codec>`, e.g.
/// `pq:bt2020:10:3840x2160:hevc`, `hlg:bt2020:10:1920x1080:hevc`, `sdr:bt709:8:1920x1080:h264`.
fn src_from_env() -> Option<color::SourceColor> {
    let s = std::env::var("NVP_SRC").ok()?;
    let p: Vec<&str> = s.split(':').collect();
    let transfer = match p.first()?.trim().to_ascii_lowercase().as_str() {
        "pq" | "smpte2084" | "hdr10" => color::Transfer::Pq,
        "hlg" => color::Transfer::Hlg,
        _ => color::Transfer::Sdr,
    };
    let primaries = match p.get(1).copied().unwrap_or("bt709").trim().to_ascii_lowercase().as_str() {
        "bt2020" => color::Primaries::Bt2020,
        "bt601" => color::Primaries::Bt601,
        "p3" | "displayp3" => color::Primaries::DisplayP3,
        _ => color::Primaries::Bt709,
    };
    let bit_depth = p.get(2).and_then(|v| v.trim().parse().ok()).unwrap_or(8);
    let (width, height) = p.get(3).and_then(|v| parse_wh(v)).unwrap_or((0, 0));
    let hdr = match transfer {
        color::Transfer::Pq => color::HdrFormat::Hdr10,
        color::Transfer::Hlg => color::HdrFormat::Hlg,
        color::Transfer::Sdr => color::HdrFormat::Sdr,
    };
    Some(color::SourceColor {
        transfer,
        primaries,
        bit_depth,
        mastering: None,
        light: None,
        hdr,
        codec: p.get(4).copied().unwrap_or("").trim().to_string(),
        width,
        height,
    })
}

fn video_info(file: &str) -> Result<color::SourceColor> {
    if let Some(v) = src_from_env() {
        return Ok(v);
    }
    Ok(probe::probe(file)?.video)
}

/// Cache controls: flags override the environment, which overrides the
/// defaults in `engine::mpv_args`. Users decide the budget; the defaults are
/// the measured balance (256 MB RAM ceiling, 90 s time window, RAM not disk).
fn cache_flags(args: &[String]) -> Result<()> {
    if let Some(v) = flag_val(args, "--cache-mb") {
        let mb: u64 = v.parse().map_err(|_| anyhow::anyhow!("--cache-mb needs a number"))?;
        std::env::set_var("NVP_CACHE_MB", mb.to_string());
    }
    if let Some(v) = flag_val(args, "--cache-secs") {
        let s: u64 = v.parse().map_err(|_| anyhow::anyhow!("--cache-secs needs a number"))?;
        std::env::set_var("NVP_CACHE_SECS", s.to_string());
    }
    if let Some(v) = flag_val(args, "--cache-dir") {
        std::env::set_var("NVP_CACHE_DIR", v);
    }
    if args.iter().any(|a| a == "--cache-on-disk") {
        std::env::set_var("NVP_CACHE_ON_DISK", "1");
    }
    if args.iter().any(|a| a == "--cache-ram") {
        std::env::set_var("NVP_CACHE_ON_DISK", "0");
    }
    Ok(())
}

/// Start the tiered cache in front of a remote stream unless the caller opts
/// out. Returns None for local files, for `--no-proxy`/`NVP_PROXY=0`, and when
/// the origin refuses range requests — direct playback is the honest fallback
/// there, because a proxy that cannot seek is worse than no proxy.
fn start_cache(url: &str, duration_s: Option<f64>) -> Option<startup::Proxy> {
    if !(url.starts_with("http://") || url.starts_with("https://")) {
        return None;
    }
    // The benchmark's synthetic origin has no container duration, so the media
    // rate (L/T) is supplied explicitly. Real probes always win.
    let duration_s = duration_s.or_else(|| {
        std::env::var("NVP_DURATION")
            .ok()
            .and_then(|v| v.parse::<f64>().ok())
            .filter(|d| d.is_finite() && *d > 0.0)
    });
    if std::env::var("NVP_PROXY").map(|v| v == "0" || v == "no" || v == "false").unwrap_or(false) {
        return None;
    }
    match startup::Proxy::start(url, duration_s) {
        Ok(c) => {
            std::env::set_var("NVP_PROXY_URL", c.url());
            Some(c)
        }
        Err(e) => {
            eprintln!("cache  : off ({e})");
            None
        }
    }
}

fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().collect();
    diag::install(args.get(1).map(|s| s.as_str()).unwrap_or("none"));
    if let Ok(socket) = std::env::var("NVP_MPV_IPC") {
        std::env::set_var("NVP_MPV_IPC", control::resolved(&socket));
    }
    resources::configure();
    if let Err(e) = cache_flags(&args) {
        eprintln!("nvp: {e}");
        std::process::exit(2);
    }
    // Window/shell controls. `--fullscreen` makes the player start borderless
    // (TV shells); interactive use just presses `f`, which mpv binds by default.
    if args.iter().any(|a| a == "--fullscreen") {
        std::env::set_var("NVP_FULLSCREEN", "1");
    }
    if args.iter().any(|a| a == "--no-resolve") {
        std::env::set_var("NVP_NO_RESOLVE", "1");
    }
    if args.iter().any(|a| a == "--no-proxy") {
        std::env::set_var("NVP_PROXY", "0");
    }
    let pos: Vec<&String> = args.iter().skip(2).filter(|a| !a.starts_with("--")).collect();
    let file = || -> Result<&String> {
        pos.first()
            .copied()
            .ok_or_else(|| anyhow::anyhow!("missing <file>"))
    };

    match args.get(1).map(|s| s.as_str()) {
        Some("daemon") => {
            let control = flag_val(&args, "--control")
                .ok_or_else(|| anyhow::anyhow!("daemon requires --control"))?;
            daemon::run(&control)?;
        }
        Some("caps") => {
            let d = display::detect();
            println!("display : {}", d.name);
            println!("hdr10   : {}", d.hdr10);
            println!("hlg     : {}", d.hlg);
            println!("dolby   : {}", d.dolby_vision);
            println!("gamut   : {}", if d.wide_gamut { "wide" } else { "bt709" });
            println!("nits    : {:.0} (min {:.2})", d.max_nits, d.min_nits);
        }
        Some("index") => {
            cache::index_report_url(file()?)?;
        }
        Some("probe") => {
            let info = probe::probe(file()?)?;
            println!("container: {} ({:.1}s)", info.container, info.duration_s);
            let v = &info.video;
            println!(
                "video    : {} {}x{} {:?}/{:?} {}-bit -> {}",
                v.codec, v.width, v.height, v.transfer, v.primaries, v.bit_depth, v.hdr.label()
            );
            if let Some(m) = v.mastering {
                println!("mastering: {:.0} nits peak / {:.4} min", m.max_nits, m.min_nits);
            }
            if let Some(l) = v.light {
                println!("maxcll   : {} (fall {})", l.max_cll, l.max_fall);
            }
            for (i, a) in info.audio.iter().enumerate() {
                println!(
                    "audio[{i}]  : {} {}ch {}Hz {}",
                    a.codec, a.channels, a.sample_rate, a.profile
                );
            }
        }
        Some("plan") => {
            let info = probe::probe(file()?)?;
            let disp = display::detect();
            let p = plan(&info.video, &disp, &policy_from(&args));
            print!("{}", p.explain(&info.video, &disp));
            match p.output {
                Output::Tonemap { engine, .. } => {
                    println!("engine : {}", match engine {
                        ToneMapEngine::Gpu => "mpv/libplacebo (gpu-next)",
                        ToneMapEngine::Cpu => "ffmpeg zscale+tonemap (cpu)",
                        ToneMapEngine::None => "none",
                    });
                }
                _ => println!("engine : passthrough"),
            }
            if let Some(f) = engine::ffmpeg_filter(&info.video, &p) {
                println!("vf     : {f}");
            }
        }
        Some("play") => {
            // Start the cache before probing. The probe then reads *through*
            // the cache: it costs no second connection to a CDN that may only
            // be reachable one way (a proxy, a tunnel), it warms the head of
            // the file, and playback gets the same bytes the probe used.
            let proxy = start_cache(file()?, None).map(std::sync::Arc::new);
            let probe_url = proxy.as_ref().map(|c| c.url())
                .unwrap_or_else(|| engine::resolve_stream_url(file().expect("source")));
            // Never gate the first frame on ffprobe or the display probe: mpv
            // launches now on the conservative SDR/bt709/8-bit plan. Both
            // probes run on their own threads, in parallel; engine::play waits
            // for them off the critical path and applies the real plan over
            // mpv's IPC socket. mpv auto-detects HDR, so a late flag changes
            // only the tone-map path, never whether playback starts.
            let known_src = src_from_env();
            let probe_rx = if known_src.is_none() {
                Some(probe::spawn_probe(probe_url.clone()))
            } else {
                None
            };
            let seed_duration = proxy.as_ref().map(|c| {
                let c = std::sync::Arc::clone(c);
                Box::new(move |d: f64| c.seed_rate(d)) as Box<dyn FnOnce(f64) + Send>
            });
            let late = engine::LatePlan {
                probe: probe_rx,
                display: Some(display::spawn_detect()),
                known_src,
                policy: policy_from(&args),
                seed_duration,
            };
            let initial_src = color::SourceColor::sdr_default();
            let initial_disp = color::DisplayCapability::sdr_only("pending");
            let initial_plan = plan(&initial_src, &initial_disp, &policy_from(&args));
            engine::play(&probe_url, &initial_src, &initial_plan, Some(late))?;
            if let Some(c) = &proxy {
                eprintln!("cache  : {}", c.stats());
            }
        }
        Some("preload") => {
            // Buffer + decode the first frame while the user is still on the
            // selection screen, then stay resident and wait for control.
            // Protocol (line-based, on stdin/stdout):
            //   -> READY sock=<path> buffered=<s>
            //   <- resume        (unpause; playback continues under this child)
            //   <- quit / EOF    (stop mpv and exit)
            let sock = flag_val(&args, "--sock")
                .or_else(|| std::env::var("NVP_MPV_IPC").ok())
                .unwrap_or_else(|| format!("/tmp/nvp-preload-{}.sock", std::process::id()));
            let sock = control::resolved(&sock);
            std::env::set_var("NVP_MPV_IPC", &sock);
            std::env::set_var("NVP_PAUSE", "1");
            let ttl: u64 = flag_val(&args, "--ttl").and_then(|v| v.parse().ok()).unwrap_or(300);
            // Same rule as `play`: spawn mpv immediately on the SDR default.
            // The probe (and display query) finish in parallel and the real
            // plan is applied to the still-paused player over IPC.
            let known_src = src_from_env();
            let proxy = start_cache(file()?, None).map(std::sync::Arc::new);
            let target = proxy.as_ref().map(|c| c.url())
                .unwrap_or_else(|| engine::resolve_stream_url(file().expect("source")));
            let probe_rx = if known_src.is_none() {
                Some(probe::spawn_probe(target.clone()))
            } else {
                None
            };
            // Keep the proxy in this scope: it must outlive mpv, and dropping it
            // stops the read-ahead thread and closes the unlinked cold file.
            let seed_duration = proxy.as_ref().map(|c| {
                let c = std::sync::Arc::clone(c);
                Box::new(move |d: f64| c.seed_rate(d)) as Box<dyn FnOnce(f64) + Send>
            });
            let initial_src = color::SourceColor::sdr_default();
            let initial_disp = color::DisplayCapability::sdr_only("pending");
            let initial_plan = plan(&initial_src, &initial_disp, &policy_from(&args));
            let mut child = engine::spawn(&target, &initial_src, &initial_plan)?;
            let mut ctl = ipc::Ipc::connect(&sock, std::time::Duration::from_secs(15))?;
            let late = engine::LatePlan {
                probe: probe_rx,
                display: Some(display::spawn_detect()),
                known_src,
                policy: policy_from(&args),
                seed_duration,
            };
            let sock2 = sock.clone();
            std::thread::spawn(move || engine::apply_late(&sock2, late, None));
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(ttl.max(5));
            let mut buffered;
            loop {
                if std::time::Instant::now() > deadline {
                    let _ = child.kill();
                    anyhow::bail!("preload: no frames within {ttl}s");
                }
                let vo = ctl.get("vo-configured")?.and_then(|v| v.as_bool()).unwrap_or(false);
                buffered = ctl.get("demuxer-cache-duration")?.and_then(|v| v.as_f64()).unwrap_or(0.0);
                // Local/downloaded media has no demuxer cache (mpv disables it
                // for non-network inputs), so `buffered` stays 0 forever there.
                // `eof-reached` is the signal that the whole input is in hand.
                let eof = ctl.get("eof-reached")?.and_then(|v| v.as_bool()).unwrap_or(false);
                if vo && (buffered > 0.0 || eof) {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(50));
            }
            println!("READY sock={sock} buffered={buffered:.1}s");
            use std::io::BufRead as _;
            let stdin = std::io::stdin();
            for line in stdin.lock().lines() {
                match line?.trim() {
                    "resume" => {
                        ctl.unpause()?;
                        println!("RESUMED");
                    }
                    "quit" | "" => break,
                    _ => {}
                }
            }
            let _ = child.kill();
            let _ = child.wait();
            if let Some(c) = &proxy {
                eprintln!("cache  : {}", c.stats());
            }
        }
        Some("resume") => {
            // Unpause an already-preloading player, given its IPC socket.
            let sock = flag_val(&args, "--sock")
                .or_else(|| pos.first().map(|s| s.to_string()))
                .or_else(|| std::env::var("NVP_MPV_IPC").ok())
                .ok_or_else(|| anyhow::anyhow!("missing --sock <path>"))?;
            let mut ctl = ipc::Ipc::connect(&sock, std::time::Duration::from_secs(5))?;
            ctl.unpause()?;
            println!("RESUMED");
        }
        Some("convert") => {
            let out = pos.get(1).ok_or_else(|| anyhow::anyhow!("missing <out>"))?;
            let video = video_info(file()?)?;
            let disp = color::DisplayCapability::sdr_only("file");
            let p = plan(&video, &disp, &policy_from(&args));
            eprintln!("{}", p.explain(&video, &disp));
            engine::convert(file()?, out, &video, &p)?;
        }
        _ => usage(),
    }
    Ok(())
}
