//! Turns a `RenderPlan` into an actual playback command.
//!
//! Three engines, cheapest-correct-first:
//!   1. mpv  -> `--vo=gpu-next` (libplacebo): DV P5/P8 reshaping, HDR10+/PQ
//!      dynamic tone-mapping, ~60 MB. Preferred when present.
//!   2. ffmpeg libavfilter: CPU zscale+tonemap to SDR, or plain passthrough.
//!      No GPU needed; the lightest possible correct fallback.
//!   3. (feature `placebo`) a native libplacebo/Vulkan renderer.
//!
//! Everything here is argv construction, so it is easy to audit and dry-run.
//!
//! Startup sequence (process -> mpv spawn), what used to be serial:
//!   main      parse argv, cache flags                    ~0 ms
//!   play      resolve_stream_url -> curl -L range        0.3-12 s
//!   play      start_cache -> origin HEAD                 ~0.1-0.5 s
//!   play      display::detect -> system_profiler (mac)   0.5-2 s (first run)
//!   play      ffprobe (2 s budget, otherwise SDR default) 0.3-2 s
//!   play      plan
//!   play_inner has("mpv") -> sh -c command -v            ~5 ms
//!   play_inner mpv --version                             ~20-50 ms
//!   play_inner mpv --vo=help                             ~30-100 ms
//!   play_inner cache_plan -> df                          ~10-30 ms
//!   play_inner mpv --list-options (called twice!)        2 x 50-300 ms
//!   -> mpv spawn
//!
//! Now the mpv capability probes live in one JSON cache keyed by the binary's
//! path+mtime+size, display capabilities are cached and refreshed in the
//! background, `--list-options` is asked once, and first-run probes run in
//! parallel. In `play`, ffprobe/display no longer gate the spawn: mpv starts on
//! the conservative SDR plan and the real plan is applied over IPC when ready.
//! (`curl` stays: resolving an HTTPS redirect chain needs TLS, which std lacks.)

use crate::color::{DisplayCapability, HdrFormat, SourceColor};
use crate::plan::{Output, RenderPlan, ToneMapEngine};
use anyhow::{bail, Result};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Mutex;

/// Video filter chain for ffmpeg, or None when the frames pass untouched.
pub fn ffmpeg_filter(src: &SourceColor, plan: &RenderPlan) -> Option<String> {
    match plan.output {
        Output::Passthrough => None,
        // ffmpeg has no DV-aware filter; a non-DV renderer ignores the RPU and
        // shows the plain HDR10 base layer anyway, so no filter is needed.
        // (mpv needs an explicit strip; that is handled in mpv_args.)
        Output::Hdr10 { from_dolby_vision: true } => None,
        Output::Hdr10 { from_dolby_vision: false } => None,
        Output::Tonemap { .. } => {
            if let HdrFormat::DolbyVision(d) = &src.hdr {
                if d.profile == 5 {
                    // ICtCp is not expressible as a zscale matrix; the GPU path
                    // (mpv/libplacebo) is required for a correct P5 conversion.
                    return None;
                }
            }
            let peak = src.peak_nits().round() as u32;
            Some(format!(
                "zscale=t=linear:npl={peak},format=gbrpf32le,\
                 zscale=p=bt709,tonemap=tonemap=hable:desat=0,\
                 zscale=t=bt709:m=bt709:r=tv:p=bt709,format=yuv420p"
            ))
        }
    }
}

/// Resolve a command in PATH without spawning a shell (`sh -c command -v`).
fn which(cmd: &str) -> Option<PathBuf> {
    if cmd.contains('/') {
        let p = PathBuf::from(cmd);
        return p.is_file().then_some(p);
    }
    std::env::var_os("PATH").and_then(|paths| {
        std::env::split_paths(&paths)
            .map(|d| d.join(cmd))
            .find(|p| p.is_file())
    })
}

fn has(cmd: &str) -> bool {
    which(cmd).is_some()
}

/// The cache key for an mpv binary: identity changes whenever it is replaced or
/// upgraded. Kept pure so invalidation is unit-tested (`cache_key_invalidation`).
fn cache_key(path: &str, mtime_s: u64, size: u64) -> String {
    format!("{path}|{mtime_s}|{size}")
}

fn mpv_key(path: &Path) -> Option<String> {
    let m = std::fs::metadata(path).ok()?;
    let mtime = m.modified().ok()?.duration_since(std::time::UNIX_EPOCH).ok()?.as_secs();
    Some(cache_key(&path.display().to_string(), mtime, m.len()))
}

/// What this mpv build can do: which VO, and whether the newer tone-mapping
/// options exist (gpu-next landed ~0.36, some options later still).
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct MpvCaps {
    #[serde(default)]
    key: String,
    #[serde(default)]
    vo: Option<String>,
    #[serde(default)]
    modern: bool,
    #[serde(default = "yes")]
    cache_dir_modern: bool,
    #[serde(default = "yes")]
    cache_unlink_modern: bool,
}

fn yes() -> bool {
    true
}

impl MpvCaps {
    fn unavailable() -> Self {
        Self { key: String::new(), vo: None, modern: false, cache_dir_modern: true, cache_unlink_modern: true }
    }

    fn from_version(o: &std::process::Output) -> bool {
        let v = String::from_utf8_lossy(&o.stdout);
        let mut it = v.split_whitespace();
        let _ = it.next();
        let Some(num) = it.next() else { return false };
        let mut parts = num.split('.');
        let maj: u32 = parts.next().and_then(|x| x.parse().ok()).unwrap_or(0);
        let min: u32 = parts.next().and_then(|x| x.parse().ok()).unwrap_or(0);
        (maj, min) >= (0, 36)
    }

    fn from_vo(o: &std::process::Output) -> Option<String> {
        let t = String::from_utf8_lossy(&o.stdout);
        if t.contains("gpu-next") {
            Some("gpu-next".into())
        } else if t.contains("gpu") {
            Some("gpu".into())
        } else {
            None
        }
    }

    /// Option spellings changed in 0.36; derive both from the single
    /// `--list-options` dump.
    fn from_options(o: &std::process::Output) -> (bool, bool) {
        let t = String::from_utf8_lossy(&o.stdout);
        if t.is_empty() {
            return (true, true);
        }
        let cd = t.contains("--demuxer-cache-dir") || !t.contains("--cache-dir");
        let cu = t.contains("--demuxer-cache-unlink-files") || !t.contains("--cache-unlink-files");
        (cd, cu)
    }
}

fn mpv_caps() -> MpvCaps {
    // Headless/test override, e.g. NVP_MPV_VO=x11 on an Xvfb box.
    if let Ok(v) = std::env::var("NVP_MPV_VO") {
        let mut c = MpvCaps::unavailable();
        c.key = format!("env:{v}");
        c.vo = Some(v);
        return c;
    }
    let Some(path) = which("mpv") else { return MpvCaps::unavailable() };
    let Some(key) = mpv_key(&path) else { return MpvCaps::unavailable() };
    if let Some(c) = cache_read().mpv {
        if c.key == key {
            return c;
        }
    }

    // First run for this binary: the three probes are independent, so overlap
    // them instead of paying --version + --vo=help + --list-options serially.
    let p1 = path.clone();
    let p2 = path.clone();
    let p3 = path;
    let version = std::thread::spawn(move || Command::new(p1).arg("--version").output());
    let vo = std::thread::spawn(move || Command::new(p2).arg("--vo=help").output());
    let opts = std::thread::spawn(move || Command::new(p3).arg("--list-options").output());
    let version = version.join().ok().and_then(|r| r.ok());
    let vo = vo.join().ok().and_then(|r| r.ok());
    let opts = opts.join().ok().and_then(|r| r.ok());

    let mut caps = MpvCaps {
        key,
        vo: vo.as_ref().and_then(MpvCaps::from_vo),
        modern: version.as_ref().map(MpvCaps::from_version).unwrap_or(false),
        cache_dir_modern: true,
        cache_unlink_modern: true,
    };
    if let Some(o) = &opts {
        let (cd, cu) = MpvCaps::from_options(o);
        caps.cache_dir_modern = cd;
        caps.cache_unlink_modern = cu;
    }
    // Only cache a real result: if every probe failed to even run (transient
    // fork failure), leave no entry so the next launch retries.
    if version.is_some() || vo.is_some() || opts.is_some() {
        cache_update(|c| c.mpv = Some(caps.clone()));
    }
    caps
}

// Keep the warm standalone player and the CLI on the same small proxy
// queue. The proxy already holds the history and the forward window.
pub(crate) const PROXY_QUEUE_ARGS: [&str; 3] = [
    "--demuxer-max-bytes=16MiB", "--demuxer-max-back-bytes=8MiB", "--cache-secs=10",
];

/// mpv arguments implementing the plan.
pub fn mpv_args(src: &SourceColor, plan: &RenderPlan, caps: &MpvCaps) -> Vec<String> {
    let mut a = Vec::new();
    if let Some(vo) = &caps.vo {
        a.push(format!("--vo={vo}"));
    }
    a.push("--hwdec=auto-safe".into());
    if std::env::var("NVP_PROXY_URL").is_ok() {
        a.extend(PROXY_QUEUE_ARGS.map(String::from));
    } else {
        // footprint is *dynamic with the stream*: two knobs, whichever runs out
        // first binds. A 3 Mbps file caches ~34 MB at 90 s rather than filling
        // the byte ceiling; a 60 Mbps remux stops at the ceiling with less time.
        let cache = cache_plan();
        a.push(format!("--demuxer-max-bytes={}MiB", cache.mb));
        a.push(format!("--demuxer-max-back-bytes={}MiB", (cache.mb / 2).max(8)));
        a.push(format!("--cache-secs={}", cache.secs));
        if cache.on_disk {
            let dir = cache_session_dir();
            let _ = std::fs::create_dir_all(&dir);
            a.push("--cache-on-disk=yes".into());
            a.push(cache_dir_arg(&dir, caps));
            a.push(cache_unlink_arg(caps));
        }
    }
    // Lean software-decode mode (fewer frame/thread pools): NVP_VD_THREADS=1
    // trades decode throughput for ~100 MB less RSS on a 4K stream.
    if let Some(n) = std::env::var("NVP_VD_THREADS").ok().and_then(|v| v.parse::<u32>().ok()) {
        a.push(format!("--vd-lavc-threads={n}"));
    }
    // Fast start: no config/scripts, don't over-read the demuxer before the
    // first frame, and allow the app to preload paused then unpause over IPC.
    a.push("--no-config".into());
    a.push("--load-scripts=no".into());
    a.push("--terminal=no".into());
    a.push("--cache-pause-initial=no".into());
    a.push("--hr-seek=no".into());
    if env_true("NVP_PAUSE") {
        a.push("--pause=yes".into());
    }
    if let Ok(sock) = std::env::var("NVP_MPV_IPC") {
        a.push(format!("--input-ipc-server={sock}"));
        crate::diag::sample_mpv(&sock);
    }
    if let Some(arg) = crate::diag::mpv_log_arg() {
        a.push(arg);
    }
    // Escape hatch for experiments/tuning: NVP_MPV_EXTRA="--flag=1 --flag2".
    if let Ok(x) = std::env::var("NVP_MPV_EXTRA") {
        for t in x.split_whitespace() {
            a.push(t.to_string());
        }
    }
    a.push("--force-window=yes".into());
    // Size the window to the *screen*, not the file. mpv's default is the video
    // resolution, so a 3832x1600 stream opens a window larger than a laptop
    // panel and the OSC ends up off-screen until the user drags it.
    // autofit-larger only shrinks: a 720p file keeps its own size.
    a.push("--autofit-larger=90%x90%".into());
    // Stay on the last frame at end-of-file instead of making the window vanish
    // mid-session; the app owns the player's lifetime (and still quits it on
    // quit/EOF of the control channel).
    a.push("--keep-open=yes".into());
    // Keep mpv's OSC and built-in key bindings: the OSC supplies the on-screen
    // controls (play/seek/fullscreen button) and `f` still toggles fullscreen.
    // NVP_FULLSCREEN=1 / `nvp play --fullscreen` starts fullscreen (apps that
    // want a borderless start, e.g. a TV shell).
    if env_true("NVP_FULLSCREEN") {
        a.push("--fullscreen=yes".into());
    }
    match plan.output {
        Output::Passthrough => {}
        Output::Hdr10 { from_dolby_vision } => {
            if from_dolby_vision {
                a.push("--vf=format=dolbyvision=no".into());
            }
        }
        Output::Tonemap { target_nits, .. } => {
            a.push(format!("--target-peak={target_nits}"));
            if caps.modern {
                a.push("--target-colorspace-hint=no".into());
            }
            let tm = if matches!(src.hdr, HdrFormat::Hdr10Plus) && caps.modern {
                "st2094-40"
            } else if caps.modern {
                "spline"
            } else {
                "hable"
            };
            a.push(format!("--tone-mapping={tm}"));
            a.push(format!(
                "--hdr-compute-peak={}",
                if matches!(src.hdr, HdrFormat::Hdr10Plus | HdrFormat::DolbyVision(_)) {
                    "no"
                } else {
                    "yes"
                }
            ));
        }
    }
    a
}

/// The mpv command line for a source, without running it. `play` waits on it;
/// the preload path spawns it and keeps the child, because control (unpause)
/// arrives later over IPC.
pub fn mpv_command(input: &str, src: &SourceColor, plan: &RenderPlan, caps: &MpvCaps) -> Command {
    let mut c = Command::new("mpv");
    c.args(mpv_args(src, plan, caps)).arg(input);
    c
}

/// Spawn mpv and return the child immediately (preload path). Requires mpv:
/// there is nothing to control if only ffplay is present.
pub fn spawn(input: &str, src: &SourceColor, plan: &RenderPlan) -> Result<std::process::Child> {
    let caps = mpv_caps();
    if caps.vo.is_none() {
        bail!("mpv not available (preload needs the mpv IPC control path)");
    }
    let mut c = mpv_command(input, src, plan, &caps);
    c.stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null());
    Ok(c.spawn()?)
}

/// Probe/display work that is allowed to finish *after* mpv has started. The
/// playback path launches on the conservative SDR plan so neither ffprobe nor
/// the display probe gates the first frame; whichever result is missing is
/// applied over mpv's IPC socket once available.
pub struct LatePlan {
    pub probe: Option<std::sync::mpsc::Receiver<Result<crate::probe::MediaInfo>>>,
    pub display: Option<std::sync::mpsc::Receiver<DisplayCapability>>,
    /// Source colour already stamped by the backend (no ffprobe needed).
    pub known_src: Option<SourceColor>,
    pub policy: crate::plan::Policy,
    /// Seed the cache's bitrate estimate as soon as the duration is known.
    pub seed_duration: Option<Box<dyn FnOnce(f64) + Send>>,
}

type Resolved = (SourceColor, DisplayCapability, RenderPlan);

/// Wait for a `LatePlan`'s inputs, then apply the resulting plan to the mpv
/// listening on `sock`. Safe to call on a helper thread; a dead socket is not
/// an error (mpv may already have exited). `publish` lets the caller reuse the
/// resolved plan if mpv dies before it could be applied.
pub fn apply_late(
    sock: &str,
    late: LatePlan,
    publish: Option<&std::sync::Arc<Mutex<Option<Resolved>>>>,
) {
    apply_late_with_caps(sock, late, publish, None);
}

fn apply_late_with_caps(
    sock: &str,
    mut late: LatePlan,
    publish: Option<&std::sync::Arc<Mutex<Option<Resolved>>>>,
    caps: Option<MpvCaps>,
) {
    if let Some((s, d, p)) = resolve_late(&mut late) {
        if let Some(slot) = publish {
            *slot.lock().unwrap_or_else(|e| e.into_inner()) =
                Some((s.clone(), d.clone(), p.clone()));
        }
        eprintln!("{}", p.explain(&s, &d));
        let caps = caps.unwrap_or_else(mpv_caps);
        if let Ok(mut ctl) = crate::ipc::Ipc::connect(sock, std::time::Duration::from_secs(10)) {
            apply_plan_ipc(&mut ctl, &s, &p, &caps);
        }
    } else {
        eprintln!("probe  : no result; keeping SDR default");
    }
}

fn resolve_late(late: &mut LatePlan) -> Option<(SourceColor, DisplayCapability, RenderPlan)> {
    let (src, dur) = match late.known_src.take() {
        Some(s) => (s, None),
        None => match late.probe.take()?.recv() {
            Ok(Ok(info)) => (info.video, Some(info.duration_s)),
            _ => (SourceColor::sdr_default(), None),
        },
    };
    if let (Some(seed), Some(d)) = (late.seed_duration.take(), dur) {
        seed(d);
    }
    let disp = late
        .display
        .take()
        .and_then(|rx| rx.recv().ok())
        .unwrap_or_else(|| DisplayCapability::sdr_only("unknown (assumed SDR)"));
    let p = crate::plan::plan(&src, &disp, &late.policy);
    Some((src, disp, p))
}

/// Apply the late plan through mpv IPC. Only options whose values differ from
/// the SDR default are sent; the launch itself used no HDR flags.
fn apply_plan_ipc(ctl: &mut crate::ipc::Ipc, src: &SourceColor, plan: &RenderPlan, caps: &MpvCaps) {
    match plan.output {
        Output::Passthrough => {}
        Output::Hdr10 { from_dolby_vision: true } => {
            let _ = ctl.set("vf", serde_json::json!("format=dolbyvision=no"));
        }
        Output::Hdr10 { from_dolby_vision: false } => {}
        Output::Tonemap { target_nits, .. } => {
            let mut properties = Vec::with_capacity(4);
            properties.push(("target-peak", serde_json::json!(target_nits)));
            if caps.modern {
                properties.push(("target-colorspace-hint", serde_json::json!(false)));
            }
            let tm = if matches!(src.hdr, HdrFormat::Hdr10Plus) && caps.modern {
                "st2094-40"
            } else if caps.modern {
                "spline"
            } else {
                "hable"
            };
            properties.push(("tone-mapping", serde_json::json!(tm)));
            let compute = !matches!(
                src.hdr,
                HdrFormat::Hdr10Plus | HdrFormat::DolbyVision(_)
            );
            properties.push(("hdr-compute-peak", serde_json::json!(compute)));
            let _ = ctl.set_many(&properties);
        }
    }
}

/// Play, using the best engine present. mpv (libplacebo) when it is available
/// and a GPU path is wanted; otherwise ffplay, which ships with ffmpeg.
pub fn play(
    input: &str,
    src: &SourceColor,
    plan: &RenderPlan,
    late: Option<LatePlan>,
) -> Result<()> {
    let r = play_inner(input, src, plan, late);
    // mpv unlinks its own cache file; this removes the now-empty per-pid dir so
    // no trace of the cold tier survives the session.
    if let Some(d) = active_cache_dir() {
        let _ = std::fs::remove_dir_all(d);
    }
    r
}

fn play_inner(
    input: &str,
    src: &SourceColor,
    plan: &RenderPlan,
    mut late: Option<LatePlan>,
) -> Result<()> {
    let cpu_requested = matches!(plan.output, Output::Tonemap { engine: ToneMapEngine::Cpu, .. });

    let caps = if has("mpv") { Some(mpv_caps()) } else { None };
    // If mpv's GPU path will not be used, the fallback engine (ffplay) still
    // needs the real source/plan for its filter chain, so resolve the late
    // inputs before falling through rather than start SDR-mapped.
    let mut resolved: Option<Resolved> = None;
    let mpv_usable = caps.as_ref().is_some_and(|c| c.vo.is_some()) && !cpu_requested;
    if late.is_some() && !mpv_usable {
        resolved = late.take().and_then(|mut l| resolve_late(&mut l));
        if let Some((s, d, p)) = &resolved {
            eprintln!("{}", p.explain(s, d));
        }
    }
    let (src, plan) = match &resolved {
        Some((s, _, p)) => (s, p),
        None => (src, plan),
    };
    // Shared with the resolver thread so a fast mpv failure can still fall
    // back to ffplay with the real (rather than SDR-default) plan.
    let shared: Option<std::sync::Arc<Mutex<Option<Resolved>>>> =
        late.is_some().then(|| std::sync::Arc::new(Mutex::new(None)));
    if let Some(c) = &caps {
        if !cpu_requested && c.vo.is_some() {
            let t0 = std::time::Instant::now();
            let result = if late.is_some() {
                // mpv starts now; the resolver thread waits for probe/display
                // and applies the real plan over IPC when both are in.
                // Reuse a caller-provided socket; otherwise make our own. Only
                // a socket we created is removed afterwards.
                let (sock, own_socket) = match std::env::var("NVP_MPV_IPC") {
                    Ok(s) => (s, false),
                    Err(_) => (format!("/tmp/nvp-play-{}.sock", std::process::id()), true),
                };
                if own_socket {
                    let _ = std::fs::remove_file(&sock);
                    std::env::set_var("NVP_MPV_IPC", &sock);
                }
                let mut cmd = mpv_command(input, src, plan, c);
                eprintln!("nvp: mpv-spawn-begin elapsed_ms={}", crate::diag::ms());
                let mut child = cmd.spawn()?;
                eprintln!("nvp: mpv-spawned elapsed_ms={}", crate::diag::ms());
                if let Some(late) = late.take() {
                    let sock2 = sock.clone();
                    let slot = shared.clone();
                    let caps = c.clone();
                    std::thread::spawn(move || apply_late_with_caps(&sock2, late, slot.as_ref(), Some(caps)));
                }
                let st = child.wait()?;
                if own_socket {
                    let _ = std::fs::remove_file(&sock);
                }
                if st.success() {
                    Ok(())
                } else {
                    Err(anyhow::anyhow!("mpv exited with {st}"))
                }
            } else {
                exec("mpv", &mpv_args(src, plan, c), input)
            };
            match result {
                Ok(()) => return Ok(()),
                // A quick failure is almost always a VO init problem (headless
                // box, old mpv): fall through to ffplay rather than lose playback.
                Err(e) => {
                    if t0.elapsed().as_secs() >= 5 {
                        return Err(e);
                    }
                    eprintln!("nvp: mpv failed fast ({e}); trying ffplay");
                }
            }
        }
    }
    // If the resolver finished before mpv failed, use the real plan for the
    // fallback engine too.
    let late_resolved = shared.as_ref().and_then(|m| m.lock().ok().and_then(|g| g.clone()));
    let (src, plan) = match late_resolved.as_ref().or(resolved.as_ref()) {
        Some((s, _, p)) => (s, p),
        None => (src, plan),
    };
    let gpu_required =
        matches!(plan.output, Output::Tonemap { .. }) && ffmpeg_filter(src, plan).is_none();
    if has("ffplay") {
        if gpu_required {
            bail!("this source needs the GPU (libplacebo) tone-mapper; install a newer mpv");
        }
        let mut args = vec!["-hide_banner".to_string(), "-autoexit".to_string()];
        if let Some(f) = ffmpeg_filter(src, plan) {
            args.push("-vf".into());
            args.push(f);
        }
        return exec("ffplay", &args, input);
    }
    if let Some(c) = &caps {
        return exec("mpv", &mpv_args(src, plan, c), input);
    }
    bail!("no playback engine available (install ffmpeg or mpv)")
}

fn exec(bin: &str, args: &[String], input: &str) -> Result<()> {
    let st = Command::new(bin).args(args).arg(input).status()?;
    if !st.success() {
        bail!("{bin} exited with {st}");
    }
    Ok(())
}

/// Transcode to a normalised SDR file. Used to verify the tone-map pipeline
/// on headless machines.
pub fn convert(input: &str, out: &str, src: &SourceColor, plan: &RenderPlan) -> Result<()> {
    let f = ffmpeg_filter(src, plan);
    if matches!(plan.output, Output::Tonemap { .. }) && f.is_none() {
        bail!("this source needs the GPU (libplacebo) tone-mapper for conversion");
    }
    let mut cmd = Command::new("ffmpeg");
    cmd.args(["-nostdin", "-hide_banner", "-y", "-i", input]);
    if let Some(f) = f {
        cmd.args(["-vf", &f]);
    }
    cmd.args(["-c:v", "libx264", "-crf", "18", "-preset", "veryfast", "-c:a", "copy", out]);
    let st = cmd.status()?;
    if !st.success() {
        bail!("ffmpeg convert exited with {st}");
    }
    Ok(())
}

/// Whether the block device backing `dir` is rotating. None if it cannot be
/// determined (overlayfs, tmpfs, unknown device) — callers treat that as SSD.
/// Streaming URLs arrive as short-lived redirectors (addon -> debrid -> CDN).
/// ffmpeg follows the whole chain on *every* new range request, which is what
/// makes an out-of-cache seek cost seconds: measured 1.2-9.5 s for a 100-byte
/// range through the chain vs 88 ms straight at the final CDN host. Walk the
/// chain once here (curl -L, 100-byte range so the link is activated) and hand
/// mpv the final URL; any failure returns the input unchanged, and
/// NVP_NO_RESOLVE=1 (or `play --no-resolve`) keeps the original for A/B.
pub fn resolve_stream_url(url: &str) -> String {
    if !(url.starts_with("http://") || url.starts_with("https://"))
        || env_true("NVP_NO_RESOLVE")
    {
        return url.to_string();
    }
    // --max-filesize makes curl abort *before* downloading if a server ignores
    // the range and answers 200 with the whole (17 GB) file; url_effective is
    // still printed on that error, which is all we need.
    let out = Command::new("curl")
        .args(["-sL", "--max-time", "12", "--max-filesize", "1048576", "-r", "0-100",
               "-o", "/dev/null", "-w", "%{url_effective}", url])
        .output();
    match out {
        Ok(o) if o.status.success() || !o.stdout.is_empty() => {
            let final_url = String::from_utf8_lossy(&o.stdout).trim().to_string();
            if final_url.starts_with("http") && final_url != url {
                final_url
            } else {
                url.to_string()
            }
        }
        _ => url.to_string(),
    }
}

/// The on-disk cache directory option was renamed: `--cache-dir` up to mpv
/// 0.35, `--demuxer-cache-dir` from 0.36 (where the old name is *rejected*, so
/// mpv exits before it creates the IPC socket). The spelling was captured by
/// the single cached `--list-options` probe.
fn cache_dir_arg(dir: &str, caps: &MpvCaps) -> String {
    if caps.cache_dir_modern {
        format!("--demuxer-cache-dir={dir}")
    } else {
        format!("--cache-dir={dir}")
    }
}

/// Cache placement, decided once per process.
struct CachePlan {
    on_disk: bool,
    mb: u64,
    secs: u64,
}

/// Writing to a user's disk is only defensible while it stays inside what the
/// machine does on its own: a laptop's OS writes tens of GB a day, and one title
/// through this cache writes *bytes watched*, once, with no rewrite (mpv appends
/// to a single file and evicts by trimming it). These guards keep us in that
/// envelope — never more than a quarter of the free space, never when free space
/// is short, never for a budget too small to be worth the write — and the cache
/// file is unlinked the moment it is created, so nothing is ever visible.
pub(crate) const MIN_FREE_MB: u64 = 4096;
const SMALL_BUDGET_MB: u64 = 384;

fn cache_plan() -> &'static CachePlan {
    static PLAN: std::sync::OnceLock<CachePlan> = std::sync::OnceLock::new();
    PLAN.get_or_init(|| {
        let mb_env = std::env::var("NVP_CACHE_MB")
            .ok()
            .and_then(|v| v.parse::<u64>().ok());
        let secs_env = std::env::var("NVP_CACHE_SECS")
            .ok()
            .and_then(|v| v.parse::<u64>().ok());
        let mut on_disk = match std::env::var("NVP_CACHE_ON_DISK").ok().as_deref() {
            Some("1") | Some("yes") | Some("true") => true,
            Some("0") | Some("no") | Some("false") => false,
            // Default: the cold tier goes on disk. RAM stays flat as the window
            // grows, and only disk can hold minutes of 4K without minutes of
            // RAM. We deliberately do NOT infer this from the block device's
            // "rotational" flag: virtual disks routinely report 1.
            _ => true,
        };
        let free = free_mb(&cache_root());
        if on_disk {
            if free.is_some_and(|m| m < MIN_FREE_MB) {
                on_disk = false;
                eprintln!(
                    "nvp: disk cache off, only {} MB free",
                    free.unwrap_or(0)
                );
            } else {
                clean_stale(&cache_root());
            }
        }
        let mut mb = mb_env.unwrap_or(if on_disk { 1024 } else { 256 }).min(10240);
        let secs = secs_env.unwrap_or(if on_disk { 420 } else { 90 }).max(5);
        if let Some(f) = free {
            mb = mb.min((f / 4).max(64));
        }
        // Below this the write buys nothing RAM does not already cover.
        if on_disk && mb < SMALL_BUDGET_MB && mb_env.is_none() {
            on_disk = false;
        }
        if !on_disk && mb_env.is_some() && mb >= 512 {
            eprintln!(
                "nvp: {mb} MB RAM cache -> ~{} MB RSS while playing; \
                 leave NVP_CACHE_ON_DISK unset for a flat footprint",
                mb + 450
            );
        }
        CachePlan { on_disk, mb, secs }
    })
}

pub(crate) fn cache_root() -> String {
    std::env::var("NVP_CACHE_DIR")
        .unwrap_or_else(|_| std::env::temp_dir().join("nvp-cache").to_string_lossy().into_owned())
}

/// One JSON file holds every cached probe. It is advisory: a corrupt or
/// unreadable file just means "probe again", never a failure.
#[derive(Default, serde::Serialize, serde::Deserialize)]
pub(crate) struct ProbeCache {
    #[serde(default)]
    pub mpv: Option<MpvCaps>,
    #[serde(default)]
    pub display: Option<DisplayEntry>,
}

#[derive(Clone, serde::Serialize, serde::Deserialize)]
pub(crate) struct DisplayEntry {
    pub key: String,
    pub value: DisplayCapability,
}

static PROBE_CACHE_LOCK: Mutex<()> = Mutex::new(());

fn probe_cache_path() -> PathBuf {
    Path::new(&cache_root()).join("probes.json")
}

pub(crate) fn cache_read() -> ProbeCache {
    let _g = PROBE_CACHE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    std::fs::read_to_string(probe_cache_path())
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

/// Read-modify-write under one process-wide lock. Probes run outside the lock;
/// only the short JSON update is serialised.
pub(crate) fn cache_update(f: impl FnOnce(&mut ProbeCache)) {
    let _g = PROBE_CACHE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let path = probe_cache_path();
    let mut c = std::fs::read_to_string(&path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default();
    f(&mut c);
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    if let Ok(json) = serde_json::to_vec(&c) {
        let _ = std::fs::write(&path, json);
    }
}

pub(crate) fn display_get(key: &str) -> Option<DisplayCapability> {
    cache_read().display.filter(|d| d.key == key).map(|d| d.value)
}

pub(crate) fn display_put(key: &str, value: &DisplayCapability) {
    cache_update(|c| c.display = Some(DisplayEntry { key: key.into(), value: value.clone() }));
}

/// Per-process cache dir, so two players never share a file and a crash leaves
/// at most one removable directory behind.
fn cache_session_dir() -> String {
    format!("{}/{}", cache_root().trim_end_matches('/'), std::process::id())
}

/// The directory to remove once playback ends, if the disk tier was used.
pub fn active_cache_dir() -> Option<String> {
    cache_plan().on_disk.then(cache_session_dir)
}

/// Space available to this user in MiB. Avoid starting a separate process
/// for each cache check. A missing filesystem must not imply free space.
pub(crate) fn free_mb(dir: &str) -> Option<u64> {
    let path = std::ffi::CString::new(dir).ok()?;
    let mut stats = std::mem::MaybeUninit::<libc::statvfs>::uninit();
    // SAFETY: path is NUL-terminated and stays alive through the call.
    // Only a successful statvfs initializes the complete output structure.
    let fs = unsafe {
        if libc::statvfs(path.as_ptr(), stats.as_mut_ptr()) != 0 { return None; }
        stats.assume_init()
    };
    let unit = if fs.f_frsize != 0 { fs.f_frsize } else { fs.f_bsize };
    let bytes = u128::from(fs.f_bavail) * u128::from(unit);
    u64::try_from(bytes >> 20).ok()
}

/// Remove leftover per-pid cache dirs from runs that were killed. Numeric names
/// only, older than a day, so a live player's cache is never touched.
fn clean_stale(root: &str) {
    let Ok(rd) = std::fs::read_dir(root) else { return };
    let cutoff = std::time::SystemTime::now() - std::time::Duration::from_secs(86_400);
    for e in rd.flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        if name.bytes().all(|b| b.is_ascii_digit()) && !name.is_empty() {
            let old = e.metadata().and_then(|m| m.modified()).map(|m| m < cutoff).unwrap_or(false);
            if old {
                let _ = std::fs::remove_dir_all(e.path());
            }
        }
    }
}

/// The cache file must never be visible, and a kill -9 must not leave one
/// behind: unlink at creation. Renamed in 0.36 alongside the dir option; the
/// spelling comes from the same cached `--list-options` probe.
fn cache_unlink_arg(caps: &MpvCaps) -> String {
    if caps.cache_unlink_modern {
        "--demuxer-cache-unlink-files=immediate".into()
    } else {
        "--cache-unlink-files=immediate".into()
    }
}

fn env_true(name: &str) -> bool {
    matches!(
        std::env::var(name).ok().as_deref(),
        Some("1") | Some("yes") | Some("true") | Some("on")
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn late_tonemap_preserves_property_order_and_legacy_capabilities() {
        use std::io::{BufReader, Write};
        use std::os::unix::net::UnixStream;
        for modern in [false, true] {
            let (client, mut server) = UnixStream::pair().unwrap();
            let mut ctl = crate::ipc::Ipc::from_stream(client).unwrap();
            let mut caps = MpvCaps::unavailable();
            caps.modern = modern;
            let src = SourceColor::sdr_default();
            let plan = RenderPlan { output: Output::Tonemap {
                target_nits: 180, engine: ToneMapEngine::Gpu,
            }, requires_tonemap: true, notes: Vec::new() };
            let mut names = vec!["target-peak", "tone-mapping", "hdr-compute-peak"];
            if modern { names.insert(1, "target-colorspace-hint"); }
            for id in 1..=names.len() {
                writeln!(server, "{}", serde_json::json!({"error":"success","request_id":id})).unwrap();
            }
            apply_plan_ipc(&mut ctl, &src, &plan, &caps);
            drop(ctl);
            let mut reader = BufReader::new(server);
            for name in names {
                let message = crate::ipc::read_json(&mut reader, &mut Vec::new()).unwrap().unwrap();
                assert_eq!(message["command"][1], name);
                if name == "tone-mapping" {
                    assert_eq!(message["command"][2], if modern { "spline" } else { "hable" });
                }
            }
            assert!(crate::ipc::read_json(&mut reader, &mut Vec::new()).unwrap().is_none());
        }
    }

    /// A cached mpv probe must be discarded when the binary changes. Any of the
    /// three identity components changing yields a different key.
    #[test]
    fn cache_key_invalidation() {
        let base = cache_key("/opt/homebrew/bin/mpv", 1_700_000_000, 42_000_000);
        assert_eq!(base, cache_key("/opt/homebrew/bin/mpv", 1_700_000_000, 42_000_000));
        assert_ne!(base, cache_key("/usr/local/bin/mpv", 1_700_000_000, 42_000_000));
        assert_ne!(base, cache_key("/opt/homebrew/bin/mpv", 1_700_000_001, 42_000_000));
        assert_ne!(base, cache_key("/opt/homebrew/bin/mpv", 1_700_000_000, 42_000_001));
    }
}
