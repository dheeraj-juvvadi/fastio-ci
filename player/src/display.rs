//! Display capability detection. Best-effort and always overridable, because
//! getting this wrong is the difference between a correct picture and a washed
//! out one. Priority: explicit env override -> cache -> platform probe -> SDR.
//!
//! The probe result is cached in the shared probe cache (`probes.json`). On a
//! cache hit the value is used immediately; macOS then refreshes it in the
//! background (a monitor hot-plug changes what it reports, and there is no
//! cheap way to notice). On Linux the EDID read is cheap enough to key on
//! directly, so a connector change invalidates the entry.

use crate::color::DisplayCapability;
use crate::engine;
#[cfg(target_os = "macos")]
use std::process::Command;

#[cfg(target_os = "linux")]
use crate::edid;

/// Query the active display. Never fails: falls back to SDR.
pub fn detect() -> DisplayCapability {
    if let Some(d) = from_env() {
        return d;
    }
    detect_cached()
}

/// Run `detect` on a thread so it can overlap another first-run probe (ffprobe).
pub fn spawn_detect() -> std::sync::mpsc::Receiver<DisplayCapability> {
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(detect());
    });
    rx
}

/// `NVP_DISPLAY=sdr|hdr10|hlg|dv|dv+hdr10` and optional `NVP_DISPLAY_NITS`.
fn from_env() -> Option<DisplayCapability> {
    let spec = std::env::var("NVP_DISPLAY").ok()?;
    let nits: f32 = std::env::var("NVP_DISPLAY_NITS")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or_else(|| if spec.contains("hdr") || spec.contains("dv") { 1000.0 } else { 100.0 });
    let s = spec.to_ascii_lowercase();
    let mut d = DisplayCapability::sdr_only("env override");
    d.max_nits = nits;
    d.hdr10 = s.contains("hdr10") || s.contains("hdr");
    d.hlg = s.contains("hlg") || d.hdr10;
    d.dolby_vision = s.contains("dv") || s.contains("dolby");
    d.wide_gamut = d.hdr10 || d.dolby_vision;
    Some(d)
}

fn fallback() -> DisplayCapability {
    DisplayCapability::sdr_only("unknown (assumed SDR)")
}

#[cfg(target_os = "linux")]
fn detect_cached() -> DisplayCapability {
    let raw = edid::first_connected();
    let key = match &raw {
        Some(b) => edid_key(b),
        None => "linux:none".to_string(),
    };
    if let Some(d) = engine::display_get(&key) {
        return d;
    }
    let d = raw
        .as_deref()
        .map(edid::parse)
        .unwrap_or_else(fallback);
    engine::display_put(&key, &d);
    d
}

#[cfg(target_os = "linux")]
fn edid_key(raw: &[u8]) -> String {
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    raw.hash(&mut h);
    format!("linux:{:x}:{}", h.finish(), raw.len())
}

#[cfg(target_os = "macos")]
fn detect_cached() -> DisplayCapability {
    const KEY: &str = "macos";
    if let Some(d) = engine::display_get(KEY) {
        refresh_in_background();
        return d;
    }
    let d = platform_detect().unwrap_or_else(fallback);
    engine::display_put(KEY, &d);
    d
}

#[cfg(target_os = "macos")]
fn refresh_in_background() {
    use std::sync::atomic::{AtomicBool, Ordering};
    static RUNNING: AtomicBool = AtomicBool::new(false);
    if RUNNING.swap(true, Ordering::AcqRel) {
        return;
    }
    std::thread::spawn(|| {
        if let Some(d) = platform_detect() {
            engine::display_put("macos", &d);
        }
        RUNNING.store(false, Ordering::Release);
    });
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn detect_cached() -> DisplayCapability {
    platform_detect().unwrap_or_else(fallback)
}

#[cfg(target_os = "macos")]
fn platform_detect() -> Option<DisplayCapability> {
    // system_profiler is slow but dependency-free. We only look for the
    // capability strings macOS exposes for EDR/HDR/Dolby.
    let out = Command::new("system_profiler")
        .args(["SPDisplaysDataType"])
        .output()
        .ok()?;
    let text = String::from_utf8_lossy(&out.stdout).to_ascii_lowercase();
    if text.is_empty() {
        return None;
    }
    let mut d = DisplayCapability::sdr_only("macOS display");
    d.dolby_vision = text.contains("dolby vision");
    d.hdr10 = d.dolby_vision || text.contains("hdr") || text.contains("extended dynamic range");
    d.hlg = d.hdr10;
    d.wide_gamut = d.hdr10 || text.contains("p3") || text.contains("wide color");
    d.max_nits = if d.hdr10 { 1000.0 } else { 100.0 };
    Some(d)
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn platform_detect() -> Option<DisplayCapability> {
    None
}
