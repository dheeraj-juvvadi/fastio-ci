//! Container/stream probing. We shell out to `ffprobe` (always present next to
//! the decode library) and read its JSON, so the crate itself stays tiny.

use crate::color::{
    ContentLight, DvInfo, HdrFormat, MasteringDisplay, Primaries, SourceColor, Transfer,
};
use anyhow::{bail, Context, Result};
use serde_json::Value;
use std::io::Read;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

/// Hard ceiling on any single ffprobe invocation. `-rw_timeout`, `-probesize`
/// and `-analyzeduration` normally make ffprobe give up on its own, but this
/// watchdog is the backstop: a probe can never hang the caller, whatever the
/// container or the network does.
pub const PROBE_DEADLINE: Duration = Duration::from_secs(15);

/// Limits applied to every ffprobe call. Without them ffprobe will read as much
/// of a *remote* file as it takes to identify the streams — through a proxy that
/// is minutes for a large remux. `20M` probesize and `10M` (µs) analyzeduration
/// bound the read; `-rw_timeout` (µs) bounds a single stalled socket so the
/// child exits instead of blocking on a dead connection.
const PROBE_ARGS: [&str; 6] =
    ["-probesize", "20M", "-analyzeduration", "10M", "-rw_timeout", "10000000"];

/// Run ffprobe with a hard wall-clock deadline. The child is polled rather than
/// waited on, killed at the deadline, and a clear timeout error is returned, so
/// no caller can block on a wedged probe. stdout is drained on a helper thread:
/// a body larger than the pipe buffer would otherwise keep the child alive past
/// the deadline and defeat the watchdog.
fn run_ffprobe(args: &[&str], deadline: Duration) -> Result<Vec<u8>> {
    let mut child = Command::new("ffprobe")
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .context("running ffprobe (is it on PATH?)")?;
    let mut out = child.stdout.take().expect("piped stdout");
    let reader = std::thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = out.read_to_end(&mut buf);
        buf
    });
    let start = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(st)) => {
                let buf = reader.join().unwrap_or_default();
                if !st.success() {
                    bail!("ffprobe exited with {st}");
                }
                return Ok(buf);
            }
            Ok(None) => {
                if start.elapsed() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    let _ = reader.join();
                    bail!(
                        "ffprobe timed out after {}s - source unresponsive or too large to probe",
                        deadline.as_secs()
                    );
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            Err(e) => {
                let _ = child.kill();
                let _ = child.wait();
                let _ = reader.join();
                return Err(e).context("waiting for ffprobe");
            }
        }
    }
}

#[derive(Debug, Clone)]
pub struct AudioTrack {
    pub codec: String,
    pub channels: u32,
    pub sample_rate: u32,
    pub profile: String,
}

#[derive(Debug, Clone)]
pub struct MediaInfo {
    pub container: String,
    pub duration_s: f64,
    pub video: SourceColor,
    pub audio: Vec<AudioTrack>,
}

/// Parse an ffprobe rational ("1000/1", "0.0050", 1000) to f32.
fn rational(v: &Value) -> f32 {
    match v {
        Value::Number(n) => n.as_f64().unwrap_or(0.0) as f32,
        Value::String(s) => {
            if let Some((a, b)) = s.split_once('/') {
                let d: f32 = b.parse().unwrap_or(1.0);
                if d == 0.0 {
                    return 0.0;
                }
                a.parse::<f32>().unwrap_or(0.0) / d
            } else {
                s.parse().unwrap_or(0.0)
            }
        }
        _ => 0.0,
    }
}

fn transfer_of(v: &str) -> Transfer {
    match v {
        "smpte2084" => Transfer::Pq,
        "arib-std-b67" => Transfer::Hlg,
        _ => Transfer::Sdr,
    }
}

fn primaries_of(v: &str) -> Primaries {
    match v {
        "bt2020" => Primaries::Bt2020,
        "bt601" | "smpte170m" | "smpte240m" => Primaries::Bt601,
        "smpte432" | "display-p3" => Primaries::DisplayP3,
        _ => Primaries::Bt709,
    }
}

fn bit_depth(pix: &str, raw: &Value) -> u8 {
    if let Some(b) = raw.as_u64() {
        if b >= 8 {
            return b as u8;
        }
    }
    if pix.contains("12") {
        12
    } else if pix.contains("10") {
        10
    } else if pix.contains("9") {
        9
    } else {
        8
    }
}

/// Accumulated HDR side data from either the stream or a decoded frame.
#[derive(Default)]
struct SideCtx {
    mastering: Option<MasteringDisplay>,
    light: Option<ContentLight>,
    dv: Option<DvInfo>,
    hdr10plus: bool,
}

impl SideCtx {
    fn is_empty(&self) -> bool {
        self.mastering.is_none() && self.light.is_none() && self.dv.is_none() && !self.hdr10plus
    }
}

fn apply_side(v: &Value, c: &mut SideCtx) {
    let Some(list) = v.as_array() else { return };
    for sd in list {
        let kind = sd["side_data_type"].as_str().unwrap_or("");
        if kind.contains("Mastering display") {
            c.mastering = Some(MasteringDisplay {
                max_nits: rational(&sd["max_luminance"]),
                min_nits: rational(&sd["min_luminance"]),
            });
        } else if kind.contains("Content light") {
            c.light = Some(ContentLight {
                max_cll: sd["max_content"].as_u64().unwrap_or(0) as u32,
                max_fall: sd["max_average"].as_u64().unwrap_or(0) as u32,
            });
        } else if kind.contains("DOVI") || kind.contains("Dolby Vision") {
            let g = |k: &str| sd[k].as_u64().unwrap_or(0) as u8;
            c.dv = Some(DvInfo {
                profile: g("dv_profile"),
                level: g("dv_level"),
                rpu: sd["rpu_present_flag"].as_u64().unwrap_or(0) == 1,
                enhancement_layer: sd["el_present_flag"].as_u64().unwrap_or(0) == 1,
                bl_signal_compat: g("dv_bl_signal_compatibility_id"),
            });
        } else if kind.contains("SMPTE2094-40") || kind.contains("HDR10+") {
            c.hdr10plus = true;
        }
    }
}

/// Read side data from the first decoded frame (one frame only, cheap).
fn frame_side(input: &str) -> Option<Value> {
    let mut args: Vec<&str> = vec![
        "-v", "quiet", "-print_format", "json", "-select_streams", "v:0",
        "-show_frames", "-read_intervals", "%+#1", "-show_entries",
        "frame=side_data_list",
    ];
    args.extend_from_slice(&PROBE_ARGS);
    args.push(input);
    let out = run_ffprobe(&args, PROBE_DEADLINE).ok()?;
    let j: Value = serde_json::from_slice(&out).ok()?;
    Some(j["frames"][0]["side_data_list"].clone())
}

pub fn probe(input: &str) -> Result<MediaInfo> {
    let mut args: Vec<&str> =
        vec!["-v", "quiet", "-print_format", "json", "-show_streams", "-show_format"];
    args.extend_from_slice(&PROBE_ARGS);
    args.push(input);
    let out = run_ffprobe(&args, PROBE_DEADLINE)?;
    let j: Value = serde_json::from_slice(&out).context("parsing ffprobe json")?;

    let container = j["format"]["format_name"].as_str().unwrap_or("?").to_string();
    let duration_s = j["format"]["duration"]
        .as_str()
        .and_then(|s| s.parse().ok())
        .unwrap_or(0.0);

    let streams = j["streams"].as_array().context("no streams")?;
    let v = streams
        .iter()
        .find(|s| s["codec_type"] == "video")
        .context("no video stream")?;

    let codec = v["codec_name"].as_str().unwrap_or("?").to_string();
    let pix = v["pix_fmt"].as_str().unwrap_or("");
    let transfer = transfer_of(v["color_transfer"].as_str().unwrap_or(""));
    let primaries = primaries_of(v["color_primaries"].as_str().unwrap_or(""));
    let depth = bit_depth(pix, &v["bits_per_raw_sample"]);

    let mut sm = SideCtx::default();
    apply_side(&v["side_data_list"], &mut sm);
    // Many muxers keep the HDR SEI in the bitstream rather than the container,
    // so if the stream-level side data was empty we decode one frame and re-read.
    if sm.is_empty() {
        if let Some(list) = frame_side(input) {
            apply_side(&list, &mut sm);
        }
    }
    let SideCtx { mastering, light, mut dv, hdr10plus } = sm;
    let tag = v["codec_tag_string"].as_str().unwrap_or("");
    if dv.is_none() && (tag == "dvh1" || tag == "dvhe") {
        dv = Some(DvInfo {
            profile: 8,
            level: 0,
            rpu: true,
            enhancement_layer: false,
            bl_signal_compat: 0,
        });
    }

    let hdr = if let Some(d) = dv {
        HdrFormat::DolbyVision(d)
    } else if hdr10plus {
        HdrFormat::Hdr10Plus
    } else {
        match transfer {
            Transfer::Pq => HdrFormat::Hdr10,
            Transfer::Hlg => HdrFormat::Hlg,
            Transfer::Sdr => HdrFormat::Sdr,
        }
    };

    let audio = streams
        .iter()
        .filter(|s| s["codec_type"] == "audio")
        .map(|s| AudioTrack {
            codec: s["codec_name"].as_str().unwrap_or("?").into(),
            channels: s["channels"].as_u64().unwrap_or(0) as u32,
            sample_rate: s["sample_rate"].as_str().and_then(|x| x.parse().ok()).unwrap_or(0),
            profile: s["profile"].as_str().unwrap_or("").into(),
        })
        .collect();

    Ok(MediaInfo {
        container,
        duration_s,
        video: SourceColor {
            transfer,
            primaries,
            bit_depth: depth,
            mastering,
            light,
            hdr,
            codec,
            width: v["width"].as_u64().unwrap_or(0) as u32,
            height: v["height"].as_u64().unwrap_or(0) as u32,
        },
        audio,
    })
}

/// Kick a bounded probe off on its own thread and hand back a receiver. The
/// playback path uses this so it can wait a short budget for the colour
/// decision and otherwise start immediately on a conservative default, rather
/// than ever blocking the first frame on ffprobe.
pub fn spawn_probe(input: String) -> std::sync::mpsc::Receiver<Result<MediaInfo>> {
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(probe(&input));
    });
    rx
}
