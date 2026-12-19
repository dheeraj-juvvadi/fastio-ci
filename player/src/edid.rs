//! Linux display capability from the connector EDID (no external tools).
//! Parses the base block for the monitor name and the CTA-861 extension for
//! HDR static-metadata (PQ/HLG EOTF flags) and the Dolby Vision vendor block.

use crate::color::DisplayCapability;
use std::fs;

/// First DRM connector that is connected and exposes a non-empty EDID.
pub fn first_connected() -> Option<Vec<u8>> {
    let entries = fs::read_dir("/sys/class/drm").ok()?;
    for e in entries.flatten() {
        let p = e.path();
        let status = fs::read_to_string(p.join("status")).unwrap_or_default();
        if status.trim() != "connected" {
            continue;
        }
        if let Ok(raw) = fs::read(p.join("edid")) {
            if raw.len() >= 128 {
                return Some(raw);
            }
        }
    }
    None
}

fn monitor_name(b: &[u8]) -> Option<String> {
    for off in (54..126).step_by(18) {
        if b[off] == 0 && b[off + 1] == 0 && b[off + 2] == 0 && b[off + 3] == 0xfc {
            let s: String = b[off + 5..off + 18]
                .iter()
                .take_while(|&&c| c != 0x0a && c != 0)
                .map(|&c| c as char)
                .collect();
            let s = s.trim().to_string();
            if !s.is_empty() {
                return Some(s);
            }
        }
    }
    None
}

/// nits from an EDID "desired luminance" byte: 50 * 2^(v/32).
fn edid_nits(v: u8) -> f32 {
    50.0 * 2f32.powf(v as f32 / 32.0)
}

pub fn parse(b: &[u8]) -> DisplayCapability {
    let mut d = DisplayCapability::sdr_only(&monitor_name(b).unwrap_or_else(|| "EDID display".into()));
    let ext_count = b[126] as usize;
    for i in 0..ext_count {
        let base = 128 * (i + 1);
        if base + 128 > b.len() {
            break;
        }
        let ext = &b[base..base + 128];
        if ext[0] != 0x02 {
            continue; // not a CTA-861 block
        }
        let dbc = ext[2] as usize; // offset of the data block collection
        let mut o = dbc;
        while o < 127 {
            let hdr = ext[o];
            let len = (hdr & 0x1f) as usize;
            if len == 0 {
                break;
            }
            let tag = hdr >> 5;
            let body = &ext[o + 1..(o + 1 + len).min(128)];
            match tag {
                7 => {
                    // extended tag block
                    if body[0] == 0x06 {
                        // HDR Static Metadata
                        let eotf = body.get(1).copied().unwrap_or(0);
                        d.hdr10 |= eotf & 0b100 != 0; // PQ
                        d.hlg |= eotf & 0b1000 != 0; // HLG
                        d.hdr10 |= d.hlg;
                        if let Some(&max) = body.get(2) {
                            let n = edid_nits(max);
                            if n > d.max_nits {
                                d.max_nits = n;
                            }
                        }
                    }
                }
                3 => {
                    // vendor-specific: OUI is little-endian
                    if len >= 3 && body[0] == 0x00 && body[1] == 0xd0 && body[2] == 0x46 {
                        d.dolby_vision = true;
                    }
                }
                _ => {}
            }
            o += 1 + len;
        }
    }
    d.wide_gamut = d.hdr10 || d.dolby_vision;
    if d.hdr10 && d.max_nits < 100.0 {
        d.max_nits = 1000.0;
    }
    d
}
