//! Container/stream probing. We shell out to `ffprobe` (always present next to
//! the decode library) and read its JSON, so the crate itself stays tiny.

use crate::color::{
    ContentLight, DvInfo, HdrFormat, MasteringDisplay, Primaries, SourceColor, Transfer,
};
use anyhow::{bail, Context, Result};
use serde_json::Value;
use std::io::Read;
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

/// Hard ceiling on any single ffprobe invocation. `-rw_timeout`, `-probesize`
/// and `-analyzeduration` normally make ffprobe give up on its own, but this
/// watchdog is the backstop: a probe can never hang the caller, whatever the
/// container or the network does.
pub const PROBE_DEADLINE: Duration = Duration::from_secs(15);

// Playback only needs a late colour decision and duration. Keep the stream
// analysis within the usual 2 MiB opening range. Explicit probe/plan commands
// retain the deeper scan for sparse audio tracks and unusual containers.
const PLAYBACK_ARGS: [&str; 6] =
    ["-probesize", "2M", "-analyzeduration", "2M", "-rw_timeout", "5000000"];
const INSPECT_ARGS: [&str; 6] =
    ["-probesize", "20M", "-analyzeduration", "10M", "-rw_timeout", "10000000"];

// Ask for stream and frame side data in the *same* demux pass. A second
// ffprobe would reopen the URL even for ordinary SDR files. Limit packet
// decoding to a short prefix, allowing audio to precede the video keyframe.
// -select_streams v:0 would also discard the audio track descriptions.
const ENTRIES: &str = concat!(
    "format=format_name,duration:",
    "stream=index,codec_type,codec_name,codec_tag_string,pix_fmt,color_transfer,",
    "color_primaries,bits_per_raw_sample,width,height,channels,sample_rate,profile:",
    "stream_side_data:frame=stream_index,media_type:frame_side_data"
);

/// Drain stdout concurrently so a full pipe cannot deadlock the child. EOF
/// wakes the caller immediately, without a 50 ms poll at the end of every run.
fn run_ffprobe(args: &[&str], deadline: Duration) -> Result<Vec<u8>> {
    let start = Instant::now();
    let mut child = Command::new("ffprobe")
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .context("running ffprobe (is it on PATH?)")?;
    let mut out = child.stdout.take().expect("piped stdout");
    let (send, receive) = mpsc::sync_channel(1);
    std::thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = send.send(out.read_to_end(&mut buf).map(|_| buf));
    });
    let result = (|| {
        let output = receive.recv_timeout(deadline.saturating_sub(start.elapsed()));
        if let Ok(output) = output {
            let bytes = output.context("reading ffprobe output")?;
            // A child can close stdout before exiting. Keep the deadline
            // active in that interval, too.
            loop {
                if let Some(status) = child.try_wait().context("waiting for ffprobe")? {
                    if !status.success() { bail!("ffprobe exited with {status}"); }
                    return Ok(bytes);
                }
                let remaining = deadline.saturating_sub(start.elapsed());
                if remaining.is_zero() { break; }
                std::thread::sleep(remaining.min(Duration::from_millis(1)));
            }
        }
        bail!("ffprobe timed out after {}s - source unresponsive or too large to probe",
            deadline.as_secs())
    })();
    if result.is_err() {
        let _ = child.kill();
        let _ = child.wait();
    }
    result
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
    // ffprobe commonly prints bits_per_raw_sample as a JSON string.
    // A short probe can know this before the pixel format is available.
    if let Some(bits) = raw.as_u64().or_else(|| raw.as_str()?.parse().ok()) {
        if (8..=16).contains(&bits) { return bits as u8; }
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

pub fn probe(input: &str) -> Result<MediaInfo> {
    probe_with(input, false, run_ffprobe)
}

fn probe_with(input: &str, playback: bool,
    run: impl FnOnce(&[&str], Duration) -> Result<Vec<u8>>) -> Result<MediaInfo> {
    let mut args = vec![
        "-v", "quiet", "-print_format", "json", "-show_entries", ENTRIES,
        "-read_intervals", "%+#16", "-skip_frame", "nokey", "-threads", "1",
    ];
    args.extend_from_slice(if playback { &PLAYBACK_ARGS } else { &INSPECT_ARGS });
    args.extend(["-i", input]);
    let out = run(&args, PROBE_DEADLINE)?;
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
    // Audio and secondary video frames can come first. Use only this
    // stream's SEI, then prefer any explicit container values (e.g. dvcC).
    if let Some(frame) = j["frames"].as_array().and_then(|frames| frames.iter().find(|frame| {
        frame["media_type"] == "video" && frame["stream_index"] == v["index"]
    })) {
        apply_side(&frame["side_data_list"], &mut sm);
    }
    apply_side(&v["side_data_list"], &mut sm);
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

/// The player starts on a conservative default while this late probe runs.
pub fn spawn_probe(input: String) -> std::sync::mpsc::Receiver<Result<MediaInfo>> {
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(probe_with(&input, true, run_ffprobe));
    });
    rx
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn playback_reads_audio_and_frame_hdr_from_a_single_probe() {
        let input = "http://127.0.0.1:1234/stream";
        let info = probe_with(input, true, |args, deadline| {
            assert_eq!(deadline, PROBE_DEADLINE);
            assert_eq!(args.iter().filter(|&&arg| arg == input).count(), 1);
            assert!(args.windows(2).any(|w| w == ["-probesize", "2M"]));
            assert!(args.windows(2).any(|w| w == ["-read_intervals", "%+#16"]));
            assert!(args.contains(&ENTRIES));
            assert!(!args.contains(&"-select_streams"));
            Ok(serde_json::to_vec(&json!({
                "format": {"format_name":"matroska,webm", "duration":"123.5"},
                "streams": [
                    {"index":0, "codec_type":"audio", "codec_name":"eac3", "channels":6, "sample_rate":"48000"},
                    {"index":1, "codec_type":"video", "codec_name":"hevc", "pix_fmt":"yuv420p10le",
                     "color_transfer":"smpte2084", "color_primaries":"bt2020", "width":3840, "height":2160}
                ],
                "frames": [
                    {"stream_index":0, "media_type":"audio"},
                    {"stream_index":2, "media_type":"video", "side_data_list":[{"side_data_type":"Dolby Vision"}]},
                    {"stream_index":1, "media_type":"video", "side_data_list":[
                        {"side_data_type":"Mastering display metadata", "max_luminance":"10000/10"},
                        {"side_data_type":"Content light level metadata", "max_content":900, "max_average":400},
                        {"side_data_type":"HDR10+"}
                    ]}
                ]
            }))?)
        }).unwrap();
        assert_eq!(info.video.hdr, HdrFormat::Hdr10Plus);
        assert_eq!(info.video.bit_depth, 10);
        assert_eq!(info.video.peak_nits(), 1000.0);
        assert_eq!(info.video.light.unwrap().max_cll, 900);
        assert_eq!(info.audio[0].channels, 6);
        assert_eq!(info.audio[0].sample_rate, 48_000);
        assert_eq!(info.duration_s, 123.5);
    }

    #[test]
    fn inspection_retains_deep_analysis_and_container_dolby_vision() {
        let info = probe_with("movie.mkv", false, |args, _| {
            assert!(args.windows(2).any(|w| w == ["-probesize", "20M"]));
            Ok(br#"{"streams":[{"index":0,"codec_type":"video","bits_per_raw_sample":"10","side_data_list":[
                {"side_data_type":"DOVI configuration record","dv_profile":7,"rpu_present_flag":1}
            ]}],"frames":[{"stream_index":0,"media_type":"video","side_data_list":[
                {"side_data_type":"Dolby Vision RPU Data"}
            ]}]}"#.to_vec())
        }).unwrap();
        assert!(matches!(info.video.hdr, HdrFormat::DolbyVision(d) if d.profile == 7 && d.rpu));
        assert_eq!(info.video.bit_depth, 10);
    }

    #[test]
    fn sdr_or_missing_frame_data_never_requires_another_open() {
        let info = probe_with("movie.mp4", true, |_, _|
            Ok(br#"{"streams":[{"index":0,"codec_type":"video","codec_name":"h264"}]}"#.to_vec())
        ).unwrap();
        assert_eq!(info.video.hdr, HdrFormat::Sdr);
        assert!(probe_with("audio.mka", true, |_, _| Ok(br#"{"streams":[]}"#.to_vec())).is_err());
    }
}
