//! Container index parsing: the difference between guessing where a seek lands
//! and knowing.
//!
//! A Matroska file keeps a Cues index mapping timestamps to the byte offset of
//! the cluster that holds the keyframe. When the index is reachable — in the
//! head, or pointed at by the SeekHead at a known offset — a player can convert
//! "go to 1h22m" into "fetch these bytes" in one step, and can size its fetch
//! window by real cluster sizes instead of by an average bitrate, which is
//! exactly what variable-bitrate remuxes punish. The Cues for a feature-length
//! remux are tens of kilobytes; the clusters they point at are megabytes.
//!
//! Only Matroska is parsed here. MP4 stays on the rate estimate: its index
//! lives in `moov`, whose sample tables are a larger job than the value they
//! add while the MKV path is what the heavy files use.

use crate::color::{ContentLight, DvInfo, HdrFormat, Primaries, SourceColor, Transfer};

/// Sorted, parallel arrays: cue time in seconds, and the absolute byte offset
/// of the cluster that cue points at (ascending).
#[derive(Clone, Default)]
pub struct SeekIndex {
    pub times: Vec<f64>,
    pub bytes: Vec<u64>,
    pub total: u64,
    pub duration_s: Option<f64>,
}

impl SeekIndex {
    pub fn len(&self) -> usize {
        self.times.len()
    }

    pub fn is_empty(&self) -> bool {
        self.times.is_empty()
    }

    /// Index of the last cue at or before `t`.
    pub fn cluster_at(&self, t: f64) -> usize {
        match self.times.binary_search_by(|p| p.partial_cmp(&t).unwrap_or(std::cmp::Ordering::Equal)) {
            Ok(i) => i,
            Err(0) => 0,
            Err(i) => i - 1,
        }
    }

    /// Byte offset of the cluster covering `t`, clamped to the file.
    pub fn byte_at(&self, t: f64) -> u64 {
        if self.is_empty() {
            return 0;
        }
        self.bytes[self.cluster_at(t)].min(self.total.saturating_sub(1))
    }

    /// A2: the cue at or before `t`, as (media time, byte offset). mpv is told
    /// to seek to this exact time, so the first range it asks for is the one a
    /// hover prefetch already fetched.
    pub fn snap(&self, t: f64) -> (f64, u64) {
        if self.is_empty() {
            return (t, 0);
        }
        let i = self.cluster_at(t);
        (self.times[i], self.bytes[i])
    }

    /// Bytes needed to reach `secs` past `t`, measured across the clusters that
    /// actually lie in that span. This is what a VBR remux needs: a fixed
    /// average under-covers the peak scenes and over-fetches the quiet ones.
    pub fn window_bytes(&self, t: f64, secs: f64) -> u64 {
        if self.times.len() < 2 || secs <= 0.0 {
            return 0;
        }
        self.byte_after(t + secs).saturating_sub(self.byte_at(t))
    }

    pub fn byte_after(&self, time: f64) -> u64 {
        let index = self.times.partition_point(|cue| *cue < time);
        self.bytes.get(index).copied().unwrap_or(self.total).min(self.total)
    }

    pub fn media_time_at_byte(&self, offset: u64) -> f64 {
        if self.is_empty() { return 0.0; }
        let next = self.bytes.partition_point(|position| *position <= offset);
        if next == 0 { return self.times[0]; }
        if next >= self.bytes.len() {
            let last = self.bytes.len() - 1;
            let start = self.times[last];
            let end = self.duration_s.unwrap_or(start);
            let fraction = offset.min(self.total).saturating_sub(self.bytes[last]) as f64
                / self.total.saturating_sub(self.bytes[last]).max(1) as f64;
            return start + fraction * (end - start).max(0.0);
        }
        let first = next - 1;
        let span = self.bytes[next].saturating_sub(self.bytes[first]);
        let fraction = offset.saturating_sub(self.bytes[first]) as f64 / span.max(1) as f64;
        self.times[first] + fraction * (self.times[next] - self.times[first])
    }

    pub fn avg_cluster(&self) -> f64 {
        if self.times.len() < 2 {
            return 0.0;
        }
        (self.bytes[self.bytes.len() - 1] - self.bytes[0]) as f64 / (self.times.len() - 1) as f64
    }

    /// Whole-file bitrate implied by the index, if it spans the file.
    pub fn implied_bps(&self) -> u64 {
        if let Some(duration) = self.duration_s.filter(|duration| *duration > 1.0) {
            return (self.total as f64 * 8.0 / duration) as u64;
        }
        let span = self.times.last().copied().unwrap_or(0.0)
            - self.times.first().copied().unwrap_or(0.0);
        let bytes = self.bytes.last().copied().unwrap_or(0)
            .saturating_sub(self.bytes.first().copied().unwrap_or(0));
        if span <= 1.0 { 0 } else { (bytes as f64 * 8.0 / span) as u64 }
    }
}

/// Where the Cues turned out to be, or that the file is not indexed this way.
pub enum HeadPlan {
    /// Cues were inside the head buffer we were given.
    Index(SeekIndex),
    /// Cues are elsewhere: fetch this range and hand it to `parse_cues`.
    NeedCues { off: u64, len: u64, scale_ns: u64, seg_start: u64 },
    None,
}

/// The codec setup and first video track for a standalone preview sample.
/// Keep the original Info/Tracks (including codec private data and color
/// metadata), but omit the original file's offsets, attachments and cues.
pub(crate) struct PreviewHeader {
    bytes: Vec<u8>,
    pub(crate) video: u64,
}

impl PreviewHeader {
    pub(crate) fn parse(head: &[u8]) -> Option<Self> {
        let mut cursor = Cursor::new(head);
        let (0x1A45_DFA3, _, ebml_end) = complete_element(&mut cursor, head.len())? else { return None };
        let (0x1853_8067, _) = cursor.vint(true)? else { return None };
        cursor.vint(false)?;
        let mut info = None;
        let mut tracks = None;
        while cursor.p < head.len() && (info.is_none() || tracks.is_none()) {
            let start = cursor.p;
            let (id, data, end) = complete_element(&mut cursor, head.len())?;
            match id {
                0x1549_A966 => info = Some(&head[start..end]),
                0x1654_AE6B => tracks = Some((&head[start..end], data, end)),
                _ => {}
            }
        }
        let (track_bytes, start, end) = tracks?;
        let mut track = Cursor { b: head, p: start };
        let video = loop {
            let (id, start, stop) = complete_element(&mut track, end)?;
            if id != 0xAE { continue; }
            let mut properties = Cursor { b: head, p: start };
            let mut kind = None;
            let mut number = None;
            while let Some((id, data, end)) = complete_element(&mut properties, stop) {
                match id {
                    0x83 => kind = read_uint(head, data, end),
                    0xD7 => number = read_uint(head, data, end),
                    _ => {}
                }
            }
            if kind == Some(1) { break number?; }
        };
        let segment = [0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF];
        let bytes = [&head[..ebml_end], &segment, info?, track_bytes].concat();
        Some(Self { bytes, video })
    }

    /// If the range stopped inside a video keyframe, the block header
    /// already tells us exactly where to end the continuation. Never trust
    /// a size beyond the cluster, the next cue or the sample byte budget.
    pub(crate) fn continuation_end(&self, prefix: &[u8], limit: usize) -> Option<usize> {
        let mut cursor = Cursor::new(prefix);
        let (0x1F43_B675, _) = cursor.vint(true)? else { return None };
        let (size, width) = cursor.vint(false)?;
        let bound = elem_end(cursor.p, size, width, limit);
        while cursor.p < bound {
            let (id, _) = cursor.vint(true)?;
            let (size, width) = cursor.vint(false)?;
            if size == (1u64 << (7 * width)) - 1 { return None; }
            let end = cursor.p.checked_add(usize::try_from(size).ok()?)?;
            if end > bound { return None; }
            if end > prefix.len() {
                if id != 0xA3 || cursor.vint(false)?.0 != self.video { return None; }
                let flags = *prefix.get(cursor.p.checked_add(2)?)?;
                return (flags & 0x86 == 0x80).then_some(end);
            }
            cursor.p = end;
        }
        None
    }

    pub(crate) fn sample(&self, cluster: &[u8]) -> Option<Vec<u8>> {
        let mut cursor = Cursor::new(cluster);
        let (0x1F43_B675, _) = cursor.vint(true)? else { return None };
        let (length, width) = cursor.vint(false)?;
        let limit = elem_end(cursor.p, length, width, cluster.len());
        while let Some((id, data, end)) = complete_element(&mut cursor, limit) {
            let (start, stop, simple) = match id {
                0xA3 => (data, end, true),
                0xA0 => {
                    let mut group = Cursor { b: cluster, p: data };
                    let mut block = None;
                    let mut dependent = false;
                    while let Some((id, start, stop)) = complete_element(&mut group, end) {
                        if id == 0xA1 { block = Some((start, stop)); }
                        if id == 0xFB { dependent = true; }
                    }
                    match block {
                        Some((start, stop)) if !dependent && group.p == end => (start, stop, false),
                        _ => continue,
                    }
                }
                _ => continue,
            };
            let mut block = Cursor { b: &cluster[..stop], p: start };
            let Some((track, _)) = block.vint(false) else { continue };
            let time = block.p;
            let Some(&flags) = block.b.get(time + 2) else { continue };
            if track != self.video || flags & 0x06 != 0 || (simple && flags & 0x80 == 0) {
                continue;
            }
            let mut bytes = self.bytes.clone();
            // Unknown-size Cluster, followed by Timestamp=0 and one keyframe.
            bytes.extend_from_slice(&[0x1F, 0x43, 0xB6, 0x75, 0xFF, 0xE7, 0x81, 0]);
            bytes.push(0xA3);
            // Four-byte size, bounded by the daemon preview byte limit.
            bytes.extend_from_slice(&(0x1000_0000 | (stop - start) as u32).to_be_bytes());
            bytes.extend_from_slice(&cluster[start..time]);
            bytes.extend_from_slice(&[0, 0, 0x80]);
            bytes.extend_from_slice(&cluster[time + 3..stop]);
            return Some(bytes);
        }
        None
    }
}

/// Unlike the streaming index scanner, a preview can only copy complete
/// elements. The next cache read may complete a partial block.
fn complete_element(cursor: &mut Cursor<'_>, limit: usize) -> Option<(u64, usize, usize)> {
    if cursor.p >= limit { return None; }
    let mut header = Cursor { b: &cursor.b[..limit], p: cursor.p };
    let (id, _) = header.vint(true)?;
    let (size, width) = header.vint(false)?;
    if size == (1u64 << (7 * width)) - 1 { return None; }
    let start = header.p;
    let end = start.checked_add(usize::try_from(size).ok()?)?;
    if end > limit { return None; }
    cursor.p = end;
    Some((id, start, end))
}

pub fn parse_head_duration(buf: &[u8]) -> Option<f64> {
    let mut root = Cursor::new(buf);
    while let Some((id, data, end)) = next_elem(&mut root, buf.len()) {
        if id != 0x1853_8067 { continue; }
        let mut segment = Cursor { b: buf, p: data };
        while let Some((id, data, end)) = next_elem(&mut segment, end) {
            if id != 0x1549_A966 { continue; }
            let mut info = Cursor { b: buf, p: data };
            let mut scale = 1_000_000u64;
            let mut duration = None;
            while let Some((id, data, end)) = next_elem(&mut info, end) {
                let bytes = &buf[data..end];
                match (id, bytes.len()) {
                    (0x2AD7_B1, 1..=8) => {
                        scale = bytes.iter().fold(0u64, |value, byte| value << 8 | *byte as u64).max(1);
                    }
                    (0x4489, 4) => duration = Some(f32::from_be_bytes(bytes.try_into().ok()?) as f64),
                    (0x4489, 8) => duration = Some(f64::from_be_bytes(bytes.try_into().ok()?)),
                    _ => {}
                }
            }
            return duration.map(|value| value * scale as f64 / 1e9)
                .filter(|value| value.is_finite() && *value > 0.0);
        }
    }
    None
}

struct Cursor<'a> {
    b: &'a [u8],
    p: usize,
}

impl<'a> Cursor<'a> {
    fn new(b: &'a [u8]) -> Self {
        Cursor { b, p: 0 }
    }

    fn u8(&mut self) -> Option<u8> {
        let v = *self.b.get(self.p)?;
        self.p += 1;
        Some(v)
    }

    /// EBML variable-length integer. `keep` keeps the length marker, which is
    /// how element ids are read; sizes strip it.
    fn vint(&mut self, keep: bool) -> Option<(u64, usize)> {
        let first = self.u8()?;
        let mut len = 1usize;
        let mut mask = 0x80u8;
        while len <= 8 && first & mask == 0 {
            mask >>= 1;
            len += 1;
        }
        if len > 8 {
            return None;
        }
        let mut val = if keep { first as u64 } else { (first & (mask - 1)) as u64 };
        for _ in 1..len {
            val = (val << 8) | self.u8()? as u64;
        }
        Some((val, len))
    }

    fn uint(&mut self, n: usize) -> Option<u64> {
        let mut v = 0u64;
        for _ in 0..n {
            v = (v << 8) | self.u8()? as u64;
        }
        Some(v)
    }
}

/// End offset of one element, clamped to its parent. Unknown-size elements
/// (the all-ones VINT sentinel) run to the end of the parent.
fn elem_end(data: usize, size: u64, slen: usize, limit: usize) -> usize {
    let unknown = (1..=8).contains(&slen) && size == (1u64 << (7 * slen)) - 1;
    if unknown {
        return limit;
    }
    let span = usize::try_from(size).unwrap_or(limit);
    data.saturating_add(span).min(limit)
}

/// Read one child element, leaving the cursor just past it.
fn next_elem(c: &mut Cursor<'_>, limit: usize) -> Option<(u64, usize, usize)> {
    if c.p >= limit {
        return None;
    }
    let (id, _) = c.vint(true)?;
    let (size, slen) = c.vint(false)?;
    let data = c.p;
    let end = elem_end(data, size, slen, limit);
    if end < data {
        return None;
    }
    c.p = end;
    Some((id, data, end))
}

#[derive(Default)]
struct VideoMeta {
    transfer: Option<u64>,
    primaries: Option<u64>,
    max_cll: Option<u64>,
    max_fall: Option<u64>,
    bit_depth: Option<u64>,
    codec: Option<String>,
    width: Option<u64>,
    height: Option<u64>,
    dv: Option<DvInfo>,
}

/// Parse the colour description of the first video track directly out of an
/// EBML head. Only the ranges already present in `buf` are read, so a short
/// (256 KiB) or truncated head simply yields `None`.
#[allow(dead_code)]
pub fn parse_head_color(buf: &[u8]) -> Option<SourceColor> {
    let mut c = Cursor::new(buf);
    while c.p < buf.len() {
        let (id, data, end) = next_elem(&mut c, buf.len())?;
        if id == 0x1853_8067 {
            return segment_color(buf, data, end);
        }
    }
    None
}

fn segment_color(b: &[u8], start: usize, end: usize) -> Option<SourceColor> {
    let mut c = Cursor { b: &b[..end], p: start };
    while let Some((id, data, cend)) = next_elem(&mut c, end) {
        if id == 0x1654_AE6B {
            if let Some(color) = tracks_color(b, data, cend) {
                return Some(color);
            }
        }
    }
    None
}

fn tracks_color(b: &[u8], start: usize, end: usize) -> Option<SourceColor> {
    let mut c = Cursor { b: &b[..end], p: start };
    while let Some((id, data, cend)) = next_elem(&mut c, end) {
        if id == 0xAE {
            match track_color(b, data, cend) {
                Track::NotVideo => {}
                Track::Video(color) => return color,
            }
        }
    }
    None
}

enum Track {
    NotVideo,
    Video(Option<SourceColor>),
}

fn track_color(b: &[u8], start: usize, end: usize) -> Track {
    let mut c = Cursor { b: &b[..end], p: start };
    let mut track_type = None;
    let mut video: Option<VideoMeta> = None;
    let mut dv = None;
    while let Some((id, data, cend)) = next_elem(&mut c, end) {
        match id {
            0x83 => track_type = read_uint(b, data, cend),
            0xE0 => video = Some(parse_video(b, data, cend)),
            0x41E4 => {
                if let Some(d) = parse_block_addition(b, data, cend) {
                    dv = Some(d);
                }
            }
            _ => {}
        }
    }
    if track_type != Some(1) {
        return Track::NotVideo;
    }
    let mut v = video.unwrap_or_default();
    if dv.is_some() {
        v.dv = dv;
    }
    Track::Video(build_color(v))
}

fn read_uint(b: &[u8], start: usize, end: usize) -> Option<u64> {
    let mut c = Cursor { b: &b[..end], p: start };
    c.uint((end - start).min(8))
}

fn parse_video(b: &[u8], start: usize, end: usize) -> VideoMeta {
    let mut v = VideoMeta::default();
    let mut c = Cursor { b: &b[..end], p: start };
    while let Some((id, data, cend)) = next_elem(&mut c, end) {
        match id {
            0x55B0 => parse_colour(b, data, cend, &mut v),
            0x6264 => v.bit_depth = read_uint(b, data, cend),
            0x53B0 => v.width = read_uint(b, data, cend),
            0x53BA => v.height = read_uint(b, data, cend),
            0x86 => {
                let raw = b.get(data..cend).unwrap_or_default();
                let s = String::from_utf8_lossy(raw).trim_end_matches('\0').to_string();
                if !s.is_empty() {
                    v.codec = Some(s);
                }
            }
            _ => {}
        }
    }
    v
}

fn parse_colour(b: &[u8], start: usize, end: usize, v: &mut VideoMeta) {
    let mut c = Cursor { b: &b[..end], p: start };
    while let Some((id, data, cend)) = next_elem(&mut c, end) {
        match id {
            0x55BA => v.transfer = read_uint(b, data, cend),
            0x55BB => v.primaries = read_uint(b, data, cend),
            0x55BC => v.max_cll = read_uint(b, data, cend),
            0x55BD => v.max_fall = read_uint(b, data, cend),
            _ => {}
        }
    }
}

fn parse_block_addition(b: &[u8], start: usize, end: usize) -> Option<DvInfo> {
    let mut c = Cursor { b: &b[..end], p: start };
    let mut kind = None;
    let mut extra: Option<&[u8]> = None;
    while let Some((id, data, cend)) = next_elem(&mut c, end) {
        match id {
            0x41E7 => kind = read_uint(b, data, cend),
            0x41ED => extra = b.get(data..cend),
            _ => {}
        }
    }
    let kind = kind?;
    if kind != 0x6476_6343 && kind != 0x6476_7643 {
        return None;
    }
    // DOVIDecoderConfigurationRecord: major, minor, then
    // profile(7) level(6) rpu(1) el(1) bl(1), then bl_signal_compatibility_id(4).
    let data = extra?;
    let (b2, b3) = (*data.get(2)?, *data.get(3)?);
    Some(DvInfo {
        profile: b2 >> 1,
        level: ((b2 & 1) << 5) | (b3 >> 3),
        rpu: (b3 >> 2) & 1 == 1,
        enhancement_layer: (b3 >> 1) & 1 == 1,
        bl_signal_compat: *data.get(4)? >> 4,
    })
}

fn build_color(v: VideoMeta) -> Option<SourceColor> {
    let has_colour =
        v.transfer.is_some() || v.primaries.is_some() || v.max_cll.is_some() || v.max_fall.is_some() || v.dv.is_some();
    if !has_colour {
        return None;
    }
    let transfer = match v.transfer {
        Some(16) => Transfer::Pq,
        Some(18) => Transfer::Hlg,
        _ => Transfer::Sdr,
    };
    let primaries = match v.primaries {
        Some(9) => Primaries::Bt2020,
        _ => Primaries::Bt709,
    };
    let light = if v.max_cll.is_some() || v.max_fall.is_some() {
        Some(ContentLight { max_cll: v.max_cll.unwrap_or(0).min(u32::MAX as u64) as u32, max_fall: v.max_fall.unwrap_or(0).min(u32::MAX as u64) as u32 })
    } else {
        None
    };
    let hdr = match v.dv {
        Some(d) => HdrFormat::DolbyVision(d),
        None => match transfer {
            Transfer::Pq => HdrFormat::Hdr10,
            Transfer::Hlg => HdrFormat::Hlg,
            Transfer::Sdr => HdrFormat::Sdr,
        },
    };
    let bit_depth = match v.bit_depth {
        Some(d) => d.min(16) as u8,
        None if matches!(transfer, Transfer::Pq | Transfer::Hlg) => 10,
        None => 8,
    };
    Some(SourceColor {
        transfer,
        primaries,
        bit_depth,
        mastering: None,
        light,
        hdr,
        codec: v.codec.unwrap_or_default(),
        width: v.width.unwrap_or(0).min(u32::MAX as u64) as u32,
        height: v.height.unwrap_or(0).min(u32::MAX as u64) as u32,
    })
}

/// Walk the top of an EBML document looking for what a seek planner needs:
/// the Segment, the SeekHead's pointer to Cues, the timestamp scale, and — if
/// they are in this buffer — the Cues themselves.
pub fn parse_head(buf: &[u8], total: u64) -> HeadPlan {
    parse_head_for_track(buf, total, None)
}

pub(crate) fn parse_head_for_track(buf: &[u8], total: u64, wanted: Option<u64>) -> HeadPlan {
    let mut c = Cursor::new(buf);
    // EBML header, then Segment.
    while let Some((id, idlen)) = c.vint(true) {
        let Some((size, slen)) = c.vint(false) else { break };
        // The EBML "unknown size" sentinel is the all-ones value for the VINT
        // width (0x01FFFFFFFFFFFFFF for 8 bytes), not u64::MAX. A Segment
        // written for streaming carries it; treating it as a number overflows
        // and wraps the cursor, which is an infinite loop rather than a bad
        // parse. Clusters are written the same way mid-file.
        let unknown = slen >= 1 && slen <= 8 && size == (1u64 << (7 * slen)) - 1;
        let data_start = c.p;
        if id == 0x1853_8067 {
            let seg_start = data_start as u64;
            // Descend into the Segment's top-level children.
            let seg_end = if unknown { buf.len() } else { (data_start as u64).saturating_add(size).min(buf.len() as u64) as usize };
            if seg_end <= data_start {
                return HeadPlan::None;
            }
            let mut scale_ns = 1_000_000u64;
            let mut cues_at: Option<u64> = None;
            let mut cues_size = None;
            let mut seek_offsets = Vec::new();
            let mut w = Cursor { b: &buf[..seg_end], p: data_start };
            while let Some((cid, _)) = w.vint(true) {
                let Some((csz, cslen)) = w.vint(false) else { break };
                let cdata = w.p;
                let cunk = cslen >= 1 && cslen <= 8 && csz == (1u64 << (7 * cslen)) - 1;
                let cend = if cunk { seg_end } else { (cdata as u64).saturating_add(csz).min(seg_end as u64) as usize };
                match cid {
                    0x1549_A966 => {
                        // Info: timestamp scale
                        let info_end = cend;
                        let mut q = Cursor { b: &buf[..info_end], p: cdata };
                        while let Some((iid, idata, iend)) = next_elem(&mut q, info_end) {
                            if iid == 0x2AD7_B1 {
                                scale_ns = buf[idata..iend].iter().take(8)
                                    .fold(0u64, |value, byte| value << 8 | *byte as u64).max(1);
                            }
                        }
                    }
                    0x114D_9B74 => {
                        // SeekHead: find Cues' position.
                        let mut q = Cursor { b: &buf[..seg_end], p: cdata };
                        let sh_end = (cdata as u64 + csz.min(1 << 20)).min(seg_end as u64) as usize;
                        while let Some((sid, _)) = q.vint(true) {
                            let Some((ssz, _)) = q.vint(false) else { break };
                            let sdata = q.p;
                            if sid == 0x4DBB {
                                let mut id = 0u64;
                                let mut pos = 0u64;
                                let mut r = Cursor { b: &buf[..sh_end], p: sdata };
                                let send = (sdata as u64 + ssz).min(sh_end as u64) as usize;
                                while let Some((rid, _)) = r.vint(true) {
                                    let Some((rsz, _)) = r.vint(false) else { break };
                                    if rid == 0x53AB {
                                        // Peek, do not consume: the skip at the
                                        // end of this loop advances past the
                                        // data, and consuming it here as well
                                        // would walk straight over the
                                        // SeekPosition that follows.
                                        let mut v = 0u64;
                                        for k in 0..rsz.min(8) {
                                            v = (v << 8) | *r.b.get(r.p + k as usize).unwrap_or(&0) as u64;
                                        }
                                        id = v;
                                    } else if rid == 0x53AC {
                                        pos = r.b[r.p..r.p.saturating_add(rsz as usize).min(send)]
                                            .iter().take(8).fold(0u64, |value, byte| value << 8 | *byte as u64);
                                    }
                                    r.p = r.p.saturating_add(rsz as usize);
                                    if r.p >= send { break; }
                                }
                                if let Some(offset) = seg_start.checked_add(pos).filter(|off| *off < total) {
                                    seek_offsets.push(offset);
                                    if id == 0x1C53_BB6B { cues_at = Some(offset); }
                                }
                            }
                            q.p = sdata.saturating_add(ssz as usize).min(sh_end);
                            if q.p >= sh_end { break; }
                        }
                    }
                    0x1C53_BB6B => {
                        // Cues are right here: parse them from this buffer.
                        let end = (cdata as u64 + csz).min(buf.len() as u64) as usize;
                        let mut idx = parse_cues_for_track(&buf[w.p - cslen - 4..end], seg_start, scale_ns, total, wanted);
                        idx.duration_s = parse_head_duration(buf);
                        if !idx.is_empty() {
                            return HeadPlan::Index(idx);
                        }
                        let offset = (cdata - cslen - 4) as u64;
                        cues_at = Some(offset);
                        if !cunk { cues_size = csz.checked_add(cslen as u64 + 4); }
                    }
                    _ => {}
                }
                if cunk {
                    break;
                }
                w.p = cend;
                if w.p <= cdata {
                    break;
                }
            }
            if let Some(off) = cues_at.filter(|offset| *offset < total) {
                let end = seek_offsets.into_iter().filter(|offset| *offset > off).min().unwrap_or(total);
                let len = cues_size.unwrap_or(end - off).min(total - off);
                return HeadPlan::NeedCues { off, len, scale_ns, seg_start };
            }
            return HeadPlan::None;
        }
        if unknown {
            break;
        }
        c.p = (data_start as u64).saturating_add(size).min(buf.len() as u64) as usize;
        if c.p <= data_start {
            break;
        }
        let _ = idlen;
    }
    HeadPlan::None
}

/// Parse a Cues element (or a buffer starting at one) into parallel arrays.
pub fn parse_cues(buf: &[u8], seg_start: u64, scale_ns: u64, total: u64) -> SeekIndex {
    parse_cues_for_track(buf, seg_start, scale_ns, total, None)
}

// A CuePoint can contain several CueTrackPositions in any order. Keep
// CueTrack and CueClusterPosition together before deduplicating offsets.
pub(crate) fn parse_cues_for_track(buf: &[u8], seg_start: u64, scale_ns: u64,
                                   total: u64, wanted: Option<u64>) -> SeekIndex {
    let mut idx = SeekIndex { total, ..Default::default() };
    let mut c = Cursor::new(buf);
    c.p = buf.windows(4).take(16).position(|bytes| bytes == [0x1C, 0x53, 0xBB, 0x6B])
        .unwrap_or(buf.len());
    let Some((0x1C53_BB6B, _)) = c.vint(true) else { return idx };
    let Some((size, width)) = c.vint(false) else { return idx };
    if size == (1u64 << (7 * width)) - 1 { return idx; }
    let data = c.p;
    let Some(end) = (data as u64).checked_add(size)
        .filter(|end| *end <= buf.len() as u64).map(|end| end as usize) else { return idx };
    let mut cues = Cursor { b: buf, p: data };
    while let Some((id, data, point_end)) = next_elem(&mut cues, end) {
        if id != 0xBB { continue; }
        let mut point = Cursor { b: buf, p: data };
        let mut time = None;
        let mut position = None;
        while let Some((id, data, child_end)) = next_elem(&mut point, point_end) {
            if id == 0xB3 {
                time = Cursor { b: &buf[..child_end], p: data }.uint((child_end - data).min(8));
            } else if id == 0xB7 && position.is_none() {
                let mut track = Cursor { b: buf, p: data };
                let mut number = None;
                let mut offset = None;
                while let Some((id, data, track_end)) = next_elem(&mut track, child_end) {
                    match id {
                        0xF7 => number = read_uint(buf, data, track_end),
                        0xF1 if offset.is_none() => offset = read_uint(buf, data, track_end),
                        _ => {}
                    }
                }
                if wanted.is_none() || number == wanted { position = offset; }
            }
        }
        if let (Some(time), Some(position)) = (time, position) {
            let seconds = time as f64 * scale_ns as f64 / 1e9;
            let offset = seg_start.saturating_add(position);
            if offset < total && idx.times.last().is_none_or(|last| seconds > *last)
                && idx.bytes.last().is_none_or(|last| offset > *last) {
                idx.times.push(seconds);
                idx.bytes.push(offset);
            }
        }
    }
    idx
}

#[cfg(test)]
mod tests {
    use super::*;

    fn id_bytes(id: u64) -> Vec<u8> {
        let b = id.to_be_bytes();
        let start = b.iter().position(|&x| x != 0).unwrap_or(7);
        b[start..].to_vec()
    }

    fn size_vint(mut v: u64) -> Vec<u8> {
        for width in 1..=8usize {
            let max = (1u64 << (7 * width)) - 1;
            if v <= max {
                let mut out = vec![0u8; width];
                for i in (0..width).rev() {
                    out[i] = (v & 0xff) as u8;
                    v >>= 8;
                }
                out[0] |= 1 << (8 - width);
                return out;
            }
        }
        vec![0xff; 8]
    }

    fn ebml(id: u64, payload: &[u8]) -> Vec<u8> {
        let mut out = id_bytes(id);
        out.extend(size_vint(payload.len() as u64));
        out.extend_from_slice(payload);
        out
    }

    fn uint_el(id: u64, v: u64) -> Vec<u8> {
        let b = v.to_be_bytes();
        let start = b.iter().position(|&x| x != 0).unwrap_or(7);
        ebml(id, &b[start..])
    }

    fn cat(parts: &[Vec<u8>]) -> Vec<u8> {
        parts.concat()
    }

    #[test]
    fn scene_sample_contains_one_complete_video_keyframe() {
        let tracks = ebml(0x1654_AE6B, &cat(&[
            ebml(0xAE, &cat(&[uint_el(0xD7, 1), uint_el(0x83, 2)])),
            ebml(0xAE, &cat(&[uint_el(0xD7, 2), uint_el(0x83, 1)])),
        ]));
        let original = cat(&[
            ebml(0x1A45_DFA3, &[]),
            ebml(0x1853_8067, &cat(&[
                ebml(0x114D_9B74, b"original seek positions"),
                ebml(0x1549_A966, &uint_el(0x2AD7_B1, 1_000_000)),
                tracks,
            ])),
        ]);
        let header = PreviewHeader::parse(&original).unwrap();
        let cluster = ebml(0x1F43_B675, &cat(&[
            uint_el(0xE7, 40_000),
            ebml(0xA3, &[0x81, 0, 0, 0x80, 0x99]),
            ebml(0xA3, &[0x82, 0, 0, 0, 0x98]),
            ebml(0xA3, &[0x82, 0, 12, 0x80, 0x11, 0x22, 0x33]),
        ]));
        assert!(header.sample(&cluster[..cluster.len() - 1]).is_none());
        let sample = header.sample(&cluster).unwrap();
        assert!(!sample.windows(4).any(|word| word == [0x11, 0x4D, 0x9B, 0x74]));
        assert!(sample.ends_with(&[0x82, 0, 0, 0x80, 0x11, 0x22, 0x33]));
    }

    #[test]
    fn continuation_only_finishes_a_verified_partial_video_block() {
        let header = PreviewHeader { bytes: Vec::new(), video: 1 };
        for (track, flags, eligible) in [(0x81, 0x80, true), (0x82, 0x80, false),
                                           (0x81, 0x82, false), (0x81, 0, false)] {
            let block = ebml(0xA3, &[track, 0, 0, flags, 5, 6, 7]);
            let cluster = ebml(0x1F43_B675, &cat(&[uint_el(0xE7, 23), block]));
            let n = cluster.len();
            let expected = eligible.then_some(n);
            assert_eq!(header.continuation_end(&cluster[..n-2], n+100), expected);
            assert_eq!(header.continuation_end(&cluster[..n-2], n-1), None);
            assert_eq!(header.continuation_end(&cluster[..n-4], n+100), None);
            assert_eq!(header.continuation_end(&cluster, n+100), None);
            for i in 0..n { let _ = header.continuation_end(&cluster[..i], n); }
        }
    }

    #[test]
    fn segment_duration_reads_both_float_sizes_and_stays_inside_info() {
        for duration in [(9_660_000f64).to_be_bytes().to_vec(),
            (9_660_000f32).to_be_bytes().to_vec()] {
            let info = ebml(0x1549_A966, &cat(&[
                uint_el(0x2AD7_B1, 1_000_000), ebml(0x4489, &duration),
            ]));
            let document = ebml(0x1853_8067, &cat(&[info,
                ebml(0x4489, &1f64.to_be_bytes())]));
            assert_eq!(parse_head_duration(&document), Some(9660.0));
        }
        assert_eq!(parse_head_duration(&[0; 128]), None);
        let info = ebml(0x1549_A966, &ebml(0x4489, &f64::NAN.to_be_bytes()));
        assert_eq!(parse_head_duration(&ebml(0x1853_8067, &info)), None);
    }

    #[test]
    fn preview_ignores_subtitle_clusters_between_video_keyframes() {
        // Regression for the hover displayed as 1:28:37. Only timestamps
        // and track numbers from the report, with synthetic byte offsets.
        let track = |n, pos| ebml(0xB7, &cat(&[uint_el(0xF1, pos), uint_el(0xF7, n)]));
        let point = |ms, positions: Vec<u8>| ebml(0xBB, &cat(&[uint_el(0xB3, ms), positions]));
        let cues = ebml(0x1C53_BB6B, &cat(&[
            point(5_315_310, track(1, 100)),
            point(5_316_670, track(20, 200)),
            point(5_316_859, track(21, 200)),
            point(5_318_313, cat(&[track(20, 240), track(1, 300)])),
        ]));
        let mixed = parse_cues(&cues, 0, 1_000_000, 500);
        assert_eq!(mixed.byte_at(5316.916), 200);
        let video = parse_cues_for_track(&cues, 0, 1_000_000, 500, Some(1));
        assert_eq!(video.snap(5316.916), (5315.31, 100));
        assert_eq!(video.snap(5318.313), (5318.313, 300));
        assert_eq!(video.len(), 2);
        let document = ebml(0x1853_8067, &cues);
        let HeadPlan::Index(inline) = parse_head_for_track(&document, 500, Some(1))
            else { panic!("no inline video cues") };
        assert_eq!(inline.times, video.times);
        let other = parse_cues_for_track(&cues, 0, 1_000_000, 500, Some(20));
        assert_eq!(other.bytes, vec![200, 240]);
    }

    #[test]
    fn cues_parse_all_points_without_skipping_and_reject_past_eof() {
        let points: Vec<_> = (0..10).map(|position| ebml(0xBB, &cat(&[
            uint_el(0xB3, position * 1000),
            ebml(0xB7, &cat(&[uint_el(0xF7, 1), uint_el(0xF1, position * 100)])),
        ]))).collect();
        let cues = ebml(0x1C53_BB6B, &cat(&points));
        let index = parse_cues(&cues, 10, 1_000_000, 810);
        assert_eq!(index.times, (0..8).map(|position| position as f64).collect::<Vec<_>>());
        assert_eq!(index.bytes, (0..8).map(|position| 10 + position * 100).collect::<Vec<_>>());
        assert_eq!(index.implied_bps(), 800);
        let info = ebml(0x1549_A966, &cat(&[uint_el(0x2AD7_B1, 2_000_000),
            ebml(0x4489, &10_000f64.to_be_bytes())]));
        let document = ebml(0x1853_8067, &cat(&[info, cues]));
        let HeadPlan::Index(index) = parse_head(&document, 10000) else { panic!("missing cues") };
        assert_eq!(index.duration_s, Some(20.0));
        assert_eq!(index.times[1], 2.0);
        assert_eq!(index.implied_bps(), 4000);
    }

    #[test]
    fn seekhead_does_not_fetch_at_or_past_eof() {
        for offset in [143569, 143570, 143569 + 261763] {
            let seek = ebml(0x4DBB, &cat(&[uint_el(0x53AB, 0x1C53_BB6B),
                uint_el(0x53AC, offset)]));
            let document = ebml(0x1853_8067, &ebml(0x114D_9B74, &seek));
            assert!(matches!(parse_head(&document, 143569), HeadPlan::None));
        }
    }

    #[test]
    fn partial_cues_never_publish_a_shorter_index() {
        let points: Vec<_> = (0..100).map(|position| ebml(0xBB, &cat(&[
            uint_el(0xB3, position * 1000),
            ebml(0xB7, &uint_el(0xF1, position * 100)),
        ]))).collect();
        let cues = ebml(0x1C53_BB6B, &cat(&points));
        for length in 0..cues.len() {
            assert!(parse_cues(&cues[..length], 10, 1_000_000, 100_000).is_empty());
        }
        assert_eq!(parse_cues(&cues, 10, 1_000_000, 100_000).len(), 100);
        let document = ebml(0x1853_8067, &cues);
        let prefix = &document[..document.len() - 1];
        let HeadPlan::NeedCues { off, len, .. } = parse_head(prefix, document.len() as u64)
            else { panic!("partial inline cues must be fetched again") };
        assert_eq!(off + len, document.len() as u64);
        assert_eq!(len, cues.len() as u64);
    }

    #[test]
    fn cues_tail_span_ends_at_the_next_seekhead_entry_or_eof() {
        let seek = |id, pos| ebml(0x4DBB, &cat(&[uint_el(0x53AB, id), uint_el(0x53AC, pos)]));
        for next in [None, Some(9_900_000)] {
            let mut entries = vec![seek(0x1C53_BB6B, 9_000_000)];
            if let Some(next) = next { entries.push(seek(0x1254_C367, next)); }
            let body = ebml(0x114D_9B74, &cat(&entries));
            let document = ebml(0x1853_8067, &body);
            let seg_start = (document.len() - body.len()) as u64;
            let HeadPlan::NeedCues { off, len, .. } = parse_head(&document, 10_000_000)
                else { panic!("missing cues pointer") };
            assert_eq!(off, seg_start + 9_000_000);
            assert_eq!(off + len, next.map(|next| next + seg_start).unwrap_or(10_000_000));
        }
    }

    fn colour(children: &[Vec<u8>]) -> Vec<u8> {
        ebml(0x55B0, &cat(children))
    }

    fn video_track(video: Vec<u8>) -> Vec<u8> {
        let mut p = uint_el(0x83, 1);
        p.extend(ebml(0xE0, &video));
        p
    }

    fn mkv(track: Vec<u8>) -> Vec<u8> {
        let tracks = ebml(0x1654AE6B, &ebml(0xAE, &track));
        let mut doc = ebml(0x1A45DFA3, &[]);
        doc.extend(ebml(0x18538067, &tracks));
        doc
    }

    fn dv_track(kind: u64, profile: u8, bl_compat: u8) -> Vec<u8> {
        dv_track_full(kind, profile, 6, true, false, bl_compat)
    }

    fn dv_track_full(kind: u64, profile: u8, level: u8, rpu: bool, el: bool, bl_compat: u8) -> Vec<u8> {
        let mut extra = vec![0u8; 24];
        extra[0] = 1;
        extra[2] = (profile << 1) | (level >> 5);
        extra[3] = ((level & 0x1F) << 3) | (u8::from(rpu) << 2) | (u8::from(el) << 1) | 1;
        extra[4] = bl_compat << 4;
        let mapping = cat(&[uint_el(0x41E7, kind), ebml(0x41ED, &extra)]);
        let mut p = uint_el(0x83, 1);
        p.extend(ebml(0x41E4, &mapping));
        p
    }

    #[test]
    fn sdr_is_bt709_8bit() {
        let doc = mkv(video_track(colour(&[uint_el(0x55BA, 2), uint_el(0x55BB, 1)])));
        let c = parse_head_color(&doc).expect("sdr colour");
        assert_eq!(c.transfer, Transfer::Sdr);
        assert_eq!(c.primaries, Primaries::Bt709);
        assert_eq!(c.bit_depth, 8);
        assert_eq!(c.hdr, HdrFormat::Sdr);
        assert_eq!(c.light, None);
    }

    #[test]
    fn hdr10_pq_bt2020_with_light() {
        let doc = mkv(video_track(colour(&[
            uint_el(0x55BA, 16),
            uint_el(0x55BB, 9),
            uint_el(0x55BC, 1000),
            uint_el(0x55BD, 400),
        ])));
        let c = parse_head_color(&doc).expect("hdr10 colour");
        assert_eq!(c.transfer, Transfer::Pq);
        assert_eq!(c.primaries, Primaries::Bt2020);
        assert_eq!(c.bit_depth, 10);
        assert_eq!(c.hdr, HdrFormat::Hdr10);
        assert_eq!(c.light, Some(ContentLight { max_cll: 1000, max_fall: 400 }));
    }

    #[test]
    fn hlg_is_bt2020() {
        let doc = mkv(video_track(colour(&[uint_el(0x55BA, 18), uint_el(0x55BB, 9)])));
        let c = parse_head_color(&doc).expect("hlg colour");
        assert_eq!(c.transfer, Transfer::Hlg);
        assert_eq!(c.primaries, Primaries::Bt2020);
        assert_eq!(c.hdr, HdrFormat::Hlg);
    }

    #[test]
    fn dv_profile5_dvcc() {
        let c = parse_head_color(&mkv(dv_track(0x6476_6343, 5, 0))).expect("dv p5");
        assert_eq!(
            c.hdr,
            HdrFormat::DolbyVision(DvInfo { profile: 5, level: 6, rpu: true, enhancement_layer: false, bl_signal_compat: 0 })
        );
    }

    #[test]
    fn dv_profile7_dual_layer_has_el() {
        let c = parse_head_color(&mkv(dv_track_full(0x6476_6343, 7, 6, true, true, 6))).expect("dv p7");
        assert_eq!(
            c.hdr,
            HdrFormat::DolbyVision(DvInfo { profile: 7, level: 6, rpu: true, enhancement_layer: true, bl_signal_compat: 6 })
        );
    }

    #[test]
    fn dv_profile8_1_dvvc() {
        let c = parse_head_color(&mkv(dv_track(0x6476_7643, 8, 1))).expect("dv p8.1");
        assert_eq!(
            c.hdr,
            HdrFormat::DolbyVision(DvInfo { profile: 8, level: 6, rpu: true, enhancement_layer: false, bl_signal_compat: 1 })
        );
    }

    #[test]
    fn snap_returns_the_cue_at_or_before_the_time() {
        let idx = SeekIndex { times: vec![0.0, 2.0, 4.0], bytes: vec![0, 100, 250], total: 1000,
            duration_s: None };
        assert_eq!(idx.snap(1.0), (0.0, 0));
        assert_eq!(idx.snap(2.0), (2.0, 100));
        assert_eq!(idx.snap(3.9), (2.0, 100));
        assert_eq!(idx.snap(4.0), (4.0, 250));
        assert_eq!(idx.snap(99.0), (4.0, 250));
        assert_eq!(SeekIndex::default().snap(7.0), (7.0, 0));
    }

    #[test]
    fn truncated_input_returns_none_without_panic() {
        let doc = mkv(video_track(colour(&[uint_el(0x55BA, 16), uint_el(0x55BB, 9)])));
        assert!(parse_head_color(&[]).is_none());
        assert!(parse_head_color(&doc[..doc.len() / 2]).is_none());
        for n in 0..doc.len() {
            let _ = parse_head_color(&doc[..n]);
        }
        let _ = parse_head_color(&[0xff; 512]);
        let mut seed = 0x1234_5678u64;
        for _ in 0..2000 {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
            let len = (seed as usize) % 512;
            let mut b = vec![0u8; len];
            for x in &mut b {
                seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
                *x = seed as u8;
            }
            let _ = parse_head_color(&b);
        }
    }
}
