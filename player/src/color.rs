//! Colour model and capability types shared by the probe, display detection and
//! the pipeline decision engine. This is the "brain": pure data + small rules,
//! no I/O, so it is unit-testable on a headless box.

/// Electro-optical transfer function of the source.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Transfer {
    /// bt709 / smpte170m / bt2020-10 - classic SDR gamma.
    Sdr,
    /// Hybrid Log-Gamma (broadcast HDR).
    Hlg,
    /// SMPTE ST 2084 (PQ).
    Pq,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Primaries {
    Bt709,
    Bt601,
    Bt2020,
    DisplayP3,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MasteringDisplay {
    pub max_nits: f32,
    pub min_nits: f32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ContentLight {
    pub max_cll: u32,
    pub max_fall: u32,
}

/// Dolby Vision configuration record (from stream side data).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DvInfo {
    /// 5 = IPT/ICtCp single-layer, 7 = BL+EL (UHD BD), 8 = BL(+RPU) HDR10-compatible.
    pub profile: u8,
    pub level: u8,
    pub rpu: bool,
    pub enhancement_layer: bool,
    /// 1 = HDR10, 2 = SDR, 4 = HLG, 6 = BL in UHD-BD HDR10.
    pub bl_signal_compat: u8,
}

#[derive(Debug, Clone, PartialEq)]
pub enum HdrFormat {
    Sdr,
    Hdr10,
    Hdr10Plus,
    Hlg,
    DolbyVision(DvInfo),
}

impl HdrFormat {
    pub fn label(&self) -> String {
        match self {
            HdrFormat::Sdr => "SDR".into(),
            HdrFormat::Hdr10 => "HDR10".into(),
            HdrFormat::Hdr10Plus => "HDR10+".into(),
            HdrFormat::Hlg => "HLG".into(),
            HdrFormat::DolbyVision(d) => format!(
                "Dolby Vision P{} L{}{}{}",
                d.profile,
                d.level,
                if d.rpu { " +RPU" } else { "" },
                if d.enhancement_layer { " +EL" } else { "" }
            ),
        }
    }
}

/// Everything the decision engine needs to know about the decoded video.
#[derive(Debug, Clone)]
pub struct SourceColor {
    pub transfer: Transfer,
    pub primaries: Primaries,
    pub bit_depth: u8,
    pub mastering: Option<MasteringDisplay>,
    pub light: Option<ContentLight>,
    pub hdr: HdrFormat,
    pub codec: String,
    pub width: u32,
    pub height: u32,
}

impl SourceColor {
    /// The conservative assumption for a source we have not probed yet: SDR,
    /// bt709, 8-bit, no HDR/DV. Playback starts on this so the first frame is
    /// never gated on a probe; mpv auto-detects the real signal, so a later
    /// (or rejected) probe can only refine the tone-map flags.
    pub fn sdr_default() -> Self {
        Self {
            transfer: Transfer::Sdr,
            primaries: Primaries::Bt709,
            bit_depth: 8,
            mastering: None,
            light: None,
            hdr: HdrFormat::Sdr,
            codec: String::new(),
            width: 0,
            height: 0,
        }
    }

    pub fn is_hdr(&self) -> bool {
        !matches!(self.hdr, HdrFormat::Sdr)
    }

    /// Best-known peak signal luminance in nits, for tone-mapping targets.
    pub fn peak_nits(&self) -> f32 {
        if let Some(m) = self.mastering {
            return m.max_nits.max(100.0);
        }
        match self.hdr {
            HdrFormat::Hlg => 1000.0,
            HdrFormat::Sdr => 100.0,
            _ => 1000.0,
        }
    }
}

/// What the attached display can accept natively.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct DisplayCapability {
    pub name: String,
    pub hdr10: bool,
    pub hlg: bool,
    pub dolby_vision: bool,
    pub wide_gamut: bool,
    pub max_nits: f32,
    pub min_nits: f32,
}

impl DisplayCapability {
    /// Conservative assumption when we cannot query the display.
    pub fn sdr_only(name: &str) -> Self {
        Self {
            name: name.into(),
            hdr10: false,
            hlg: false,
            dolby_vision: false,
            wide_gamut: false,
            max_nits: 100.0,
            min_nits: 0.0,
        }
    }

    #[allow(dead_code)]
    pub fn standard_hdr(name: &str) -> Self {
        Self {
            name: name.into(),
            hdr10: true,
            hlg: true,
            dolby_vision: false,
            wide_gamut: true,
            max_nits: 1000.0,
            min_nits: 0.0,
        }
    }

    /// Can the display show this source without any tone-mapping?
    pub fn shows_natively(&self, src: &SourceColor) -> bool {
        match &src.hdr {
            HdrFormat::Sdr => true,
            HdrFormat::Hlg => self.hlg,
            HdrFormat::Hdr10 | HdrFormat::Hdr10Plus => self.hdr10,
            HdrFormat::DolbyVision(d) => {
                if self.dolby_vision {
                    return true;
                }
                // A DV stream whose base layer is backward-compatible HDR10 can
                // be shown by an HDR10 display (dynamic RPU metadata is lost).
                d.bl_signal_compat == 1 && self.hdr10
            }
        }
    }
}
