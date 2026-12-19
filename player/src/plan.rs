//! The pipeline decision engine: given the source colour and the display's
//! capability, choose the cheapest correct output path. Passthrough is free;
//! tone-mapping is only paid when the display truly cannot take the source.

use crate::color::{DisplayCapability, HdrFormat, SourceColor};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToneMapEngine {
    /// Reserved for "no engine applicable" (e.g. a P5 stream with no GPU).
    #[allow(dead_code)]
    None,
    /// GPU (libplacebo/Vulkan/Metal): DV P5/P8 reshaping, HDR10+ dynamic
    /// metadata, scene-adaptive tone-mapping. Preferred.
    Gpu,
    /// CPU libavfilter chain (zscale + tonemap). No GPU required.
    Cpu,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Output {
    /// Hand the decoded HDR frames straight to the swapchain untouched.
    Passthrough,
    /// Rebuild a static-metadata HDR10 signal (e.g. strip a DV RPU so a plain
    /// HDR10 panel gets the base layer).
    Hdr10 { from_dolby_vision: bool },
    /// Convert to SDR for an SDR display.
    Tonemap { engine: ToneMapEngine, target_nits: u32 },
}

#[derive(Debug, Clone, Copy)]
pub struct Policy {
    /// Prefer the GPU tone-mapper when available.
    pub prefer_gpu: bool,
    /// Always output SDR regardless of the display.
    pub force_sdr: bool,
    /// Allow DV -> HDR10 base-layer fallback on HDR10-only panels.
    pub dv_to_hdr10: bool,
}

impl Default for Policy {
    fn default() -> Self {
        Self { prefer_gpu: true, force_sdr: false, dv_to_hdr10: true }
    }
}

#[derive(Debug, Clone)]
pub struct RenderPlan {
    pub output: Output,
    /// True when a per-frame colour transform is needed (the costly path).
    pub requires_tonemap: bool,
    pub notes: Vec<String>,
}

impl RenderPlan {
    pub fn explain(&self, src: &SourceColor, disp: &DisplayCapability) -> String {
        let mut s = String::new();
        s.push_str(&format!(
            "source : {} {}x{} {} {}\n",
            src.codec,
            src.width,
            src.height,
            src.hdr.label(),
            match src.bit_depth {
                10 => "10-bit",
                12 => "12-bit",
                _ => "8-bit",
            }
        ));
        s.push_str(&format!("display: {}\n", disp.name));
        let out = match self.output {
            Output::Passthrough => "passthrough (no colour work)".to_string(),
            Output::Hdr10 { from_dolby_vision } => {
                if from_dolby_vision {
                    "HDR10 base layer (DV RPU stripped)".to_string()
                } else {
                    "HDR10 output".to_string()
                }
            }
            Output::Tonemap { engine, target_nits } => format!(
                "tone-map -> SDR {} nits via {}",
                target_nits,
                match engine {
                    ToneMapEngine::Gpu => "libplacebo (GPU)",
                    ToneMapEngine::Cpu => "zscale+tonemap (CPU)",
                    ToneMapEngine::None => "none",
                }
            ),
        };
        s.push_str(&format!("output : {out}\n"));
        s.push_str(&format!(
            "cost   : {}\n",
            if self.requires_tonemap { "per-frame tone-map" } else { "free (no colour work)" }
        ));
        for n in &self.notes {
            s.push_str(&format!("note   : {n}\n"));
        }
        s
    }
}

/// Core decision, kept pure so it can be exhaustively unit-tested.
pub fn plan(src: &SourceColor, disp: &DisplayCapability, pol: &Policy) -> RenderPlan {
    let mut notes = Vec::new();

    if !src.is_hdr() {
        return RenderPlan { output: Output::Passthrough, requires_tonemap: false, notes };
    }

    let sdr = |notes: Vec<String>| RenderPlan {
        output: Output::Tonemap {
            engine: if pol.prefer_gpu { ToneMapEngine::Gpu } else { ToneMapEngine::Cpu },
            target_nits: disp.max_nits.clamp(48.0, 300.0) as u32,
        },
        requires_tonemap: true,
        notes,
    };

    if pol.force_sdr {
        notes.push("policy: force SDR".into());
        return sdr(notes);
    }

    if disp.shows_natively(src) {
        if matches!(src.hdr, HdrFormat::DolbyVision(_)) {
            if !disp.dolby_vision {
                notes.push("display is not Dolby Vision; base layer only".into());
                notes.push(format!(
                    "DV dynamic metadata not applied (peak {} nits)",
                    src.peak_nits()
                ));
                return RenderPlan {
                    output: Output::Hdr10 { from_dolby_vision: true },
                    requires_tonemap: false,
                    notes,
                };
            }
        }
        if matches!(src.hdr, HdrFormat::Hdr10Plus) && !disp.hdr10 {
            notes.push("HDR10+ dynamic metadata ignored".into());
        }
        return RenderPlan { output: Output::Passthrough, requires_tonemap: false, notes };
    }

    // Display cannot take the source as-is.
    if let HdrFormat::DolbyVision(d) = &src.hdr {
        if pol.dv_to_hdr10 && d.bl_signal_compat == 1 && disp.hdr10 {
            notes.push("DV -> HDR10 base layer on HDR10 panel".into());
            return RenderPlan {
                output: Output::Hdr10 { from_dolby_vision: true },
                requires_tonemap: false,
                notes,
            };
        }
        if d.profile == 5 {
            notes.push("DV Profile 5 (ICtCp): needs reshaping before display".into());
        }
        if d.enhancement_layer && !disp.dolby_vision {
            notes.push("DV enhancement layer dropped".into());
        }
    }
    notes.push(format!(
        "display peak {} nits < source peak {} nits",
        disp.max_nits as u32,
        src.peak_nits() as u32
    ));
    sdr(notes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::color::{DvInfo, Transfer};

    fn hdr10(peak: f32) -> SourceColor {
        SourceColor {
            transfer: Transfer::Pq,
            primaries: crate::color::Primaries::Bt2020,
            bit_depth: 10,
            mastering: Some(crate::color::MasteringDisplay { max_nits: peak, min_nits: 0.005 }),
            light: None,
            hdr: HdrFormat::Hdr10,
            codec: "hevc".into(),
            width: 3840,
            height: 2160,
        }
    }

    #[test]
    fn sdr_source_is_passthrough() {
        let mut s = hdr10(1000.0);
        s.hdr = HdrFormat::Sdr;
        s.transfer = Transfer::Sdr;
        let d = DisplayCapability::sdr_only("tv");
        let p = plan(&s, &d, &Policy::default());
        assert_eq!(p.output, Output::Passthrough);
        assert!(!p.requires_tonemap);
    }

    #[test]
    fn hdr10_on_sdr_display_tonemaps() {
        let p = plan(&hdr10(1000.0), &DisplayCapability::sdr_only("tv"), &Policy::default());
        assert!(p.requires_tonemap);
        assert!(matches!(p.output, Output::Tonemap { engine: ToneMapEngine::Gpu, .. }));
    }

    #[test]
    fn hdr10_on_hdr_display_passes() {
        let p = plan(&hdr10(1000.0), &DisplayCapability::standard_hdr("tv"), &Policy::default());
        assert_eq!(p.output, Output::Passthrough);
        assert!(!p.requires_tonemap);
    }

    #[test]
    fn dv_p8_hdr10_panel_uses_base_layer() {
        let mut s = hdr10(1000.0);
        s.hdr = HdrFormat::DolbyVision(DvInfo {
            profile: 8,
            level: 6,
            rpu: true,
            enhancement_layer: false,
            bl_signal_compat: 1,
        });
        let p = plan(&s, &DisplayCapability::standard_hdr("tv"), &Policy::default());
        assert_eq!(p.output, Output::Hdr10 { from_dolby_vision: true });
        assert!(!p.requires_tonemap);
    }

    #[test]
    fn dv_p5_sdr_panel_tonemaps() {
        let mut s = hdr10(1000.0);
        s.hdr = HdrFormat::DolbyVision(DvInfo {
            profile: 5,
            level: 6,
            rpu: true,
            enhancement_layer: false,
            bl_signal_compat: 0,
        });
        let p = plan(&s, &DisplayCapability::sdr_only("tv"), &Policy::default());
        assert!(p.requires_tonemap);
        assert!(p.notes.iter().any(|n| n.contains("Profile 5")));
    }

    #[test]
    fn cpu_engine_when_gpu_disabled() {
        let pol = Policy { prefer_gpu: false, ..Policy::default() };
        let p = plan(&hdr10(4000.0), &DisplayCapability::sdr_only("tv"), &pol);
        assert!(matches!(p.output, Output::Tonemap { engine: ToneMapEngine::Cpu, .. }));
    }
}
