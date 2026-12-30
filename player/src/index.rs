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
//! MP4 maps sync samples through the video track's timing and chunk tables.
//! Fragmented files can instead advertise random-access segments in sidx.
//! Table slices are borrowed only during parsing. A seek never reads the
//! container again.

use crate::color::{ContentLight, DvInfo, HdrFormat, Primaries, SourceColor, Transfer};

/// Sorted, parallel arrays of presentation times and absolute byte offsets.
/// A point addresses an MKV cluster, MP4 sync sample, or independent fragment.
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
        self.times.partition_point(|&time| time <= t).saturating_sub(1)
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
        let first = self.cluster_at(t);
        self.byte_after_from(t + secs, first).saturating_sub(self.bytes[first])
    }

    pub fn byte_after(&self, time: f64) -> u64 {
        self.byte_after_from(time, 0)
    }

    fn byte_after_from(&self, time: f64, first: usize) -> u64 {
        let index = first + self.times[first..].partition_point(|cue| *cue < time);
        self.bytes.get(index).copied().unwrap_or(self.total).min(self.total)
    }

    pub fn media_time_at_byte(&self, offset: u64) -> f64 {
        if self.is_empty() { return 0.0; }
        self.locate_byte(offset).1
    }

    // Keep the bracket as well as the interpolated media time. Window
    // eviction often asks for zero rewind or zero lead on every insertion.
    fn locate_byte(&self, offset: u64) -> (usize, f64) {
        let i = self.bytes.partition_point(|&byte| byte <= offset).saturating_sub(1);
        let start = self.times[i];
        if offset <= self.bytes[i] { return (i, start); }
        let (end, time) = if i + 1 < self.len() {
            (self.bytes[i + 1], self.times[i + 1])
        } else {
            (self.total, self.duration_s.unwrap_or(start).max(start))
        };
        let fraction = offset.min(end).saturating_sub(self.bytes[i]) as f64
            / end.saturating_sub(self.bytes[i]).max(1) as f64;
        (i, start + fraction * (time - start))
    }

    pub(crate) fn bounds_at_byte(&self, cursor: u64, back_s: f64, ahead_s: f64) -> (u64, u64) {
        if self.is_empty() { return (0, self.total); }
        let (i, time) = self.locate_byte(cursor);
        let before = (time - back_s).max(0.0);
        let first = if before >= self.times[i] { i }
            else { self.times[..i].partition_point(|&cue| cue <= before).saturating_sub(1) };
        let after = time + ahead_s;
        let end = if after <= self.times[i] { self.bytes[i] }
            else if ahead_s == 0.0 { self.bytes.get(i + 1).copied().unwrap_or(self.total) }
            else { self.byte_after_from(after, i + 1) };
        (self.bytes[first].min(self.total.saturating_sub(1)), end.min(self.total))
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

    /// Half-open byte range of the next `duration_s` seconds of media, from
    /// the exact keyframe that a seek to `at_s` reads first. MKV clusters,
    /// MP4 sync samples and sidx segments are all absolute offsets here.
    /// Interpolate only inside the cue interval that holds the end, so a
    /// sparse index cannot turn two seconds into an entire chapter. After
    /// the last cue use the known duration, or else the average bitrate.
    /// Never empty, longer than `max_bytes` or past the end of the file.
    pub fn keyframe_span_bytes(&self, at_s: f64, duration_s: f64, max_bytes: u64) -> Option<(u64, u64)> {
        let until = at_s + duration_s;
        if !at_s.is_finite() || at_s < 0.0 || !until.is_finite() || duration_s <= 0.0 || max_bytes == 0
            || self.is_empty() || self.len() != self.bytes.len()
            || self.duration_s.is_some_and(|end| at_s >= end) { return None; }
        let (keyframe, start) = self.snap(at_s);
        // cluster_at clamps to the first cue. That is not a preceding keyframe.
        if !keyframe.is_finite() || keyframe > at_s || start >= self.total { return None; }
        let last = self.cluster_at(until);
        let (from, base) = (self.times[last], self.bytes[last]);
        let (to, next) = match self.times.get(last + 1) {
            Some(&to) => (Some(to), self.bytes[last + 1]),
            None => (self.duration_s, self.total),
        };
        let whole = next.saturating_sub(base) as f64;
        let length = match to {
            Some(to) if to > until && to > from => whole * ((until - from) / (to - from)),
            None if self.implied_bps() > 0 => (until - from) * self.implied_bps() as f64 / 8.0,
            _ => whole,
        };
        let end = base.saturating_add(length.ceil() as u64)
            .min(self.total).min(start.saturating_add(max_bytes));
        (end > start).then_some((start, end))
    }
}

/// A complete index, a single bounded metadata read, or no usable plan yet.
pub enum HeadPlan {
    /// The caller's buffer contained the full index.
    Index(SeekIndex),
    /// Fetch this range and hand it to `parse_cues`. A zero scale (invalid
    /// for EBML) means ISO BMFF, with seg_start the range's absolute base.
    NeedCues { off: u64, len: u64, scale_ns: u64, seg_start: u64 },
    None,
}

/// A generation-scoped codec setup. Matroska keeps Info/Tracks. ISO BMFF
/// keeps only a one-sample moov template and positions in the resident
/// tables, never the source movie or an expanded table of video frames.
pub(crate) struct PreviewHeader {
    bytes: Vec<u8>,
    pub(crate) video: u64,
    pub(crate) codec: &'static str,
    mp4: Option<mp4::Preview>,
}

impl PreviewHeader {
    pub(crate) fn is_mp4_head(head: &[u8]) -> bool { mp4::recognizes(head) }

    pub(crate) fn parse(head: &[u8]) -> Option<Self> {
        if mp4::recognizes(head) {
            return Self::read_mp4(head.len() as u64, |at, out| {
                let src = head.get(usize::try_from(at).ok()?..)?;
                let n = src.len().min(out.len());
                out[..n].copy_from_slice(&src[..n]);
                Some(n)
            });
        }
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
        let (video, codec) = video_description(&head[start..end])?;
        let segment = [0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF];
        let bytes = [&head[..ebml_end], &segment, info?, track_bytes].concat();
        Some(Self { bytes, video, codec, mp4: None })
    }

    pub(crate) fn read_mp4(total: u64, read: impl FnMut(u64, &mut [u8]) -> Option<usize>) -> Option<Self> {
        mp4::preview(total, read)
    }

    pub(crate) fn is_mp4(&self) -> bool { self.mp4.is_some() }

    pub(crate) fn fragmented(&self) -> bool {
        matches!(self.mp4, Some(mp4::Preview::Fragment { .. }))
    }

    pub(crate) fn sync_size(&self, cue: usize, cues: usize,
        read: impl FnMut(u64, &mut [u8]) -> Option<usize>) -> Option<usize> {
        self.mp4.as_ref()?.sync_size(cue, cues, read)
    }

    // The alternate rendition has no playback cache. Keep one u32 per
    // sync point instead of pinning its entire opening response. Fixed
    // sizes and fragment defaults already need no auxiliary storage.
    pub(crate) fn retain_sync_sizes(&mut self, cues: usize, mut read: impl FnMut(u64, &mut [u8]) -> Option<usize>)
        -> Option<()> {
        if !matches!(self.mp4, Some(mp4::Preview::Samples { fixed: 0, .. })) { return Some(()); }
        if cues == 0 || cues > MAX_POINTS { return None; }
        let mut lengths = Vec::with_capacity(cues);
        for cue in 0..cues {
            lengths.push(u32::try_from(self.sync_size(cue, cues, &mut read)?).ok()?);
        }
        self.mp4 = Some(mp4::Preview::Lengths(lengths.into_boxed_slice()));
        Some(())
    }

    pub(crate) fn fragment_sample(&self, prefix: &[u8], base: u64, limit: usize)
        -> Option<std::ops::Range<usize>> {
        self.mp4.as_ref()?.fragment_sample(self.video, prefix, base, limit)
    }

    /// The last two stsz fields and mdat header vary with sample length.
    /// Scatter-write them between the shared template and the original NALs.
    pub(crate) fn mp4_init(&self, length: usize) -> Option<(&[u8], [u8; 16])> {
        self.mp4.as_ref()?;
        let size = u32::try_from(length).ok().filter(|n| *n > 0)?;
        let mut tail = [0; 16];
        tail[..4].copy_from_slice(&size.to_be_bytes());
        tail[4..8].copy_from_slice(&1u32.to_be_bytes());
        tail[8..12].copy_from_slice(&size.checked_add(8)?.to_be_bytes());
        tail[12..].copy_from_slice(b"mdat");
        Some((&self.bytes, tail))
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
            let mut bytes = Vec::with_capacity(self.bytes.len() + 13 + (stop - start));
            bytes.extend_from_slice(&self.bytes);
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

const DEFAULT_SCALE_NS: u64 = 1_000_000;
// The cache always opens at least this much of a file (or through EOF).
const OPEN_PREFIX: u64 = 1 << 20;
const MAX_POINTS: usize = 1 << 20; // at most 16 MiB across the two seek arrays

fn segment_info(buf: &[u8]) -> (u64, Option<f64>) {
    let mut info = Cursor::new(buf);
    let mut scale = DEFAULT_SCALE_NS;
    let mut duration = None;
    while let Some((id, data, end)) = complete_element(&mut info, buf.len()) {
        let bytes = &buf[data..end];
        match (id, bytes.len()) {
            (0x002A_D7B1, 1..=8) => scale = read_uint(buf, data, end).unwrap_or(scale).max(1),
            (0x4489, 4) => duration = Some(f32::from_be_bytes(bytes.try_into().unwrap()) as f64),
            (0x4489, 8) => duration = Some(f64::from_be_bytes(bytes.try_into().unwrap())),
            _ => {}
        }
    }
    (scale, duration.map(|value| value * scale as f64 / 1e9)
        .filter(|value| value.is_finite() && *value > 0.0))
}

fn segment_bounds(buf: &[u8]) -> Option<(usize, usize)> {
    let mut root = Cursor::new(buf);
    while let Some((id, data, end)) = next_elem(&mut root, buf.len()) {
        if id == 0x1853_8067 { return Some((data, end)); }
    }
    None
}

pub fn parse_head_duration(buf: &[u8]) -> Option<f64> {
    if mp4::recognizes(buf) { return mp4::duration(buf); }
    let (start, end) = segment_bounds(buf)?;
    let mut segment = Cursor { b: &buf[..end], p: start };
    while let Some((id, data, stop)) = next_elem(&mut segment, end) {
        if id == 0x1549_A966 { return segment_info(&buf[data..stop]).1; }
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

    /// EBML IDs retain the marker. Sizes and track numbers strip it.
    fn vint(&mut self, keep: bool) -> Option<(u64, usize)> {
        let first = *self.b.get(self.p)?;
        if first & 0x80 != 0 {
            self.p += 1;
            return Some((u64::from(if keep { first } else { first & 0x7f }), 1));
        }
        let width = first.leading_zeros() as usize + 1;
        if width > 8 { return None; }
        let tail = self.b.get(self.p + 1..self.p + width)?;
        self.p += width;
        let high = if keep { first } else { first ^ (0x80 >> (width - 1)) };
        Some((tail.iter().fold(u64::from(high), |v, &byte| v << 8 | u64::from(byte)), width))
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
    let bytes = b.get(start..end)?;
    match bytes {
        [one] => Some(u64::from(*one)),
        [hi, lo] => Some(u64::from(u16::from_be_bytes([*hi, *lo]))),
        _ if bytes.len() <= 8 => Some(bytes.iter().fold(0, |v, &byte| v << 8 | u64::from(byte))),
        _ => None,
    }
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

fn first_video_track(tracks: &[u8]) -> Option<u64> {
    video_description(tracks).map(|v| v.0)
}

fn video_description(tracks: &[u8]) -> Option<(u64, &'static str)> {
    let mut track = Cursor::new(tracks);
    while let Some((id, start, end)) = complete_element(&mut track, tracks.len()) {
        if id != 0xAE { continue; }
        let mut properties = Cursor { b: tracks, p: start };
        let mut kind = None;
        let mut number = None;
        let mut codec = "unknown";
        while let Some((id, data, stop)) = complete_element(&mut properties, end) {
            match id {
                0x83 => kind = read_uint(tracks, data, stop),
                0xD7 => number = read_uint(tracks, data, stop),
                // Codec IDs are file-controlled. Only emit known constants in HTTP.
                0x86 => codec = match &tracks[data..stop] {
                    b"V_MPEG4/ISO/AVC" => "avc1",
                    b"V_MPEGH/ISO/HEVC" => "hvc1",
                    b"V_VP8" => "vp08",
                    b"V_VP9" => "vp09",
                    b"V_AV1" => "av01",
                    _ => "unknown",
                },
                _ => continue,
            }
            if kind.is_some_and(|kind| kind != 1) || (number.is_some() && kind == Some(1) && codec != "unknown") { break; }
        }
        if kind == Some(1) { return Some((number?, codec)); }
    }
    None
}

#[cfg(test)]
mod declared_end_tests {
    use super::declared_end;

    fn head(size: &[u8]) -> Vec<u8> {
        // EBML header with a four-byte body, then the Segment element.
        let mut bytes = vec![0x1A, 0x45, 0xDF, 0xA3, 0x84, 0, 0, 0, 0, 0x18, 0x53, 0x80, 0x67];
        bytes.extend_from_slice(size);
        bytes
    }

    #[test]
    fn the_segment_header_states_where_the_file_ends() {
        let known = head(&[0x01, 0, 0, 0, 0, 0, 0x10, 0x00]);
        assert_eq!(declared_end(&known), Some(known.len() as u64 + 4096));
        let live = head(&[0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]);
        assert_eq!(declared_end(&live), None);
        assert_eq!(declared_end(&known[..11]), None);
        assert_eq!(declared_end(b"\0\0\0\x18ftypisom not matroska"), None);
        assert_eq!(declared_end(&[]), None);
    }
}

/// Where the file must end according to its own Segment header. `None` for a
/// live-style unknown size or anything that is not Matroska.
pub(crate) fn declared_end(buf: &[u8]) -> Option<u64> {
    let mut c = Cursor::new(buf);
    while let Some((id, _)) = c.vint(true) {
        let (size, slen) = c.vint(false)?;
        if (1..=8).contains(&slen) && size == (1u64 << (7 * slen)) - 1 { return None; }
        let end = (c.p as u64).checked_add(size)?;
        if id == 0x1853_8067 { return Some(end); }
        if end > buf.len() as u64 { return None; }
        c.p = end as usize;
    }
    None
}

pub fn parse_head(buf: &[u8], total: u64) -> HeadPlan {
    parse_head_for_track(buf, total, None)
}

// Seek entries need not be sorted. Keep the usual small SeekHead on the
// stack, including offsets seen before Cues, to bound a tail request exactly.
#[derive(Default)]
struct SeekLocations {
    cues: Option<u64>,
    info: Option<u64>,
    offsets: [u64; 16],
    count: usize,
    extra: Vec<u64>,
}

impl SeekLocations {
    fn read(&mut self, buf: &[u8], base: u64, total: u64) {
        let mut entries = Cursor::new(buf);
        let limit = buf.len().min(1 << 20);
        while let Some((entry, start, end)) = complete_element(&mut entries, limit) {
            if entry != 0x4DBB { continue; }
            let mut fields = Cursor { b: buf, p: start };
            let (mut id, mut position) = (None, None);
            while let Some((field, data, stop)) = complete_element(&mut fields, end) {
                match field {
                    0x53AB => id = read_uint(buf, data, stop),
                    0x53AC => position = read_uint(buf, data, stop),
                    _ => {}
                }
            }
            let Some(off) = position.and_then(|pos| base.checked_add(pos)).filter(|&off| off < total)
                else { continue };
            match id {
                Some(0x1C53_BB6B) => self.cues = Some(off),
                Some(0x1549_A966) => self.info = Some(off),
                None => continue,
                _ => {}
            }
            if let Some(slot) = self.offsets.get_mut(self.count) {
                *slot = off;
                self.count += 1;
            } else {
                self.extra.push(off);
            }
        }
    }

    fn next_offset(&self, off: u64, total: u64) -> u64 {
        self.offsets[..self.count].iter().chain(&self.extra).copied()
            .filter(|&position| position > off).min().unwrap_or(total)
    }
}

pub(crate) fn parse_head_for_track(buf: &[u8], total: u64, wanted: Option<u64>) -> HeadPlan {
    if mp4::recognizes(buf) { return mp4::plan(buf, total, 0, wanted); }
    let Some((start, end)) = segment_bounds(buf) else { return HeadPlan::None };
    let seg_start = start as u64;
    let mut segment = Cursor { b: &buf[..end], p: start };
    let mut locations = SeekLocations::default();
    let mut info = None;
    let mut tracks = None;
    let mut inline = None;
    while segment.p < end {
        let header = segment.p;
        let Some((id, _)) = segment.vint(true) else { break };
        let Some((size, width)) = segment.vint(false) else { break };
        let data = segment.p;
        let stop = elem_end(data, size, width, end);
        match id {
            0x1549_A966 => {
                // Do not commit the default scale because the packet ended
                // halfway through TimestampScale. The opening read already
                // covers this prefix, so no additional request is needed.
                if size > (end - data) as u64 && data as u64 + size <= OPEN_PREFIX {
                    return HeadPlan::None;
                }
                info = Some(segment_info(&buf[data..stop]));
            }
            0x1654_AE6B => tracks = Some(&buf[data..stop]),
            0x114D_9B74 => locations.read(&buf[data..stop], seg_start, total),
            0x1C53_BB6B => {
                if size != (1u64 << (7 * width)) - 1 {
                    inline = Some((header, data, size));
                }
            }
            _ => {}
        }
        segment.p = stop;
        if inline.is_some() && info.is_some() && (wanted.is_some() || tracks.is_some()) { break; }
    }
    if info.is_none() && locations.info.is_some_and(|off| off < OPEN_PREFIX && off + 12 > end as u64) {
        return HeadPlan::None;
    }
    let (scale_ns, duration_s) = info.unwrap_or((DEFAULT_SCALE_NS, None));
    if let Some((header, data, size)) = inline {
        let off = header as u64;
        let len = (data - header) as u64 + size;
        if size <= (end - data) as u64 {
            let video = wanted.or_else(|| tracks.and_then(first_video_track));
            let mut index = parse_cue_body(&buf[data..data + size as usize],
                seg_start, scale_ns, total, video);
            if !index.is_empty() {
                index.duration_s = duration_s;
                return HeadPlan::Index(index);
            }
            // The full element is already here. Re-fetching it cannot turn
            // an empty or non-matching track into a usable index.
            return HeadPlan::None;
        }
        if len <= total.saturating_sub(off) {
            return HeadPlan::NeedCues { off, len, scale_ns, seg_start };
        }
        return HeadPlan::None;
    }
    if let Some(off) = locations.cues {
        let len = locations.next_offset(off, total) - off;
        return HeadPlan::NeedCues { off, len, scale_ns, seg_start };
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
    if scale_ns == 0 {
        return match mp4::plan(buf, total, seg_start, wanted) {
            HeadPlan::Index(index) => index,
            _ => SeekIndex { total, ..Default::default() },
        };
    }
    let empty = || SeekIndex { total, ..Default::default() };
    let marker = [0x1C, 0x53, 0xBB, 0x6B];
    let start = if buf.starts_with(&marker) { 0 }
        else if let Some(i) = buf.windows(4).take(16).position(|bytes| bytes == marker) { i }
        else { return empty() };
    let mut cursor = Cursor { b: buf, p: start + 4 };
    let Some((size, width)) = cursor.vint(false) else { return empty() };
    if size == (1u64 << (7 * width)) - 1 || size > (buf.len() - cursor.p) as u64 {
        return empty();
    }
    parse_cue_body(&buf[cursor.p..cursor.p + size as usize], seg_start, scale_ns, total, wanted)
}

fn parse_cue_body(buf: &[u8], seg_start: u64, scale_ns: u64,
                  total: u64, wanted: Option<u64>) -> SeekIndex {
    // Typical points are 16-24 bytes. Bound the initial reservation in case
    // a large Void or a different track accounts for most of the element.
    let capacity = (buf.len() / 16).min(65_536);
    let mut idx = SeekIndex { total, times: Vec::with_capacity(capacity),
        bytes: Vec::with_capacity(capacity), duration_s: None };
    let mut cues = Cursor::new(buf);
    while let Some((id, data, point_end)) = complete_element(&mut cues, buf.len()) {
        if id != 0xBB { continue; }
        let mut point = Cursor { b: buf, p: data };
        let mut time = None;
        let mut position = None;
        while let Some((id, data, child_end)) = complete_element(&mut point, point_end) {
            if id == 0xB3 {
                time = read_uint(buf, data, child_end);
            } else if id == 0xB7 && position.is_none() {
                let mut track = Cursor { b: buf, p: data };
                let (mut number, mut offset) = (None, None);
                while let Some((id, data, track_end)) = complete_element(&mut track, child_end) {
                    match id {
                        0xF7 if wanted.is_some() => {
                            number = read_uint(buf, data, track_end);
                            if number != wanted { break; }
                        }
                        0xF1 => offset = read_uint(buf, data, track_end),
                        _ => continue,
                    }
                    if offset.is_some() && (wanted.is_none() || number.is_some()) { break; }
                }
                if wanted.is_none() || number == wanted { position = offset; }
            }
            if time.is_some() && position.is_some() { break; }
        }
        if let (Some(time), Some(position)) = (time, position) {
            let seconds = time as f64 * scale_ns as f64 / 1e9;
            let offset = seg_start.saturating_add(position);
            if offset < total && idx.times.last().is_none_or(|last| seconds > *last)
                && idx.bytes.last().is_none_or(|last| offset > *last) {
                if idx.len() == MAX_POINTS { return SeekIndex { total, ..Default::default() }; }
                idx.times.push(seconds);
                idx.bytes.push(offset);
            }
        }
    }
    // A malformed final CuePoint must not turn a prefix into a complete
    // grid whose last entry would then catch every farther seek.
    if cues.p != buf.len() { return SeekIndex { total, ..Default::default() }; }
    idx
}

// ISO BMFF. Only walk declared box boundaries. In particular never scan a
// multi-gigabyte mdat for a byte sequence that happens to spell "moov".
mod mp4 {
    use super::{HeadPlan, PreviewHeader, SeekIndex, MAX_POINTS, OPEN_PREFIX};
    use std::ops::Range;

    const MAX_METADATA: u64 = 32 << 20; // same ceiling as the opening range

    pub(super) fn recognizes(buf: &[u8]) -> bool {
        matches!(buf.get(4..8), Some(b"ftyp" | b"styp" | b"moov" | b"sidx" | b"mdat"
            | b"free" | b"skip" | b"wide" | b"uuid" | b"moof" | b"pdin"))
    }

    fn u32_at(b: &[u8], at: usize) -> Option<u32> {
        Some(u32::from_be_bytes(b.get(at..)?.get(..4)?.try_into().ok()?))
    }

    fn u64_at(b: &[u8], at: usize) -> Option<u64> {
        Some(u64::from_be_bytes(b.get(at..)?.get(..8)?.try_into().ok()?))
    }

    // Zero means "through the parent", one introduces an extended size.
    fn header(b: &[u8], remaining: u64) -> Option<(&[u8], usize, u64)> {
        let kind = b.get(4..8)?;
        let (start, size) = match u32_at(b, 0)? {
            0 => (8, remaining),
            1 => (16, u64_at(b, 8)?),
            n => (8, u64::from(n)),
        };
        (size >= start as u64 && size <= remaining).then_some((kind, start, size))
    }

    fn children(mut b: &[u8]) -> impl Iterator<Item = (&[u8], &[u8])> {
        std::iter::from_fn(move || {
            let (kind, start, size) = header(b, b.len() as u64)?;
            let (atom, rest) = b.split_at(size as usize);
            b = rest;
            Some((kind, &atom[start..]))
        })
    }

    fn child<'a>(b: &'a [u8], name: &[u8; 4]) -> Option<&'a [u8]> {
        children(b).find_map(|(kind, data)| (kind == name).then_some(data))
    }

    // The opening parser keeps the validated sync offsets in SeekIndex.
    // Reuse them. A hover needs at most one stss and one stsz row to learn
    // the exact length, even for an all-intra movie with millions of frames.
    pub(super) enum Preview {
        Samples { count: u32, fixed: u32, sizes: u64, sync: Option<(u64, u32)> },
        Lengths(Box<[u32]>),
        Fragment { size: u32, flags: u32, description: u32 },
    }

    fn read_at(mut read: impl FnMut(u64, &mut [u8]) -> Option<usize>, mut at: u64,
               mut out: &mut [u8]) -> Option<()> {
        while !out.is_empty() {
            let n = read(at, out).filter(|&n| n > 0 && n <= out.len())?;
            at = at.checked_add(n as u64)?;
            out = &mut out[n..];
        }
        Some(())
    }

    impl Preview {
        pub(super) fn sync_size(&self, cue: usize, cues: usize,
            mut read: impl FnMut(u64, &mut [u8]) -> Option<usize>) -> Option<usize> {
            if let Self::Lengths(lengths) = self {
                if lengths.len() != cues { return None; }
                return Some(*lengths.get(cue)? as usize);
            }
            let &Self::Samples { count, fixed, sizes, sync } = self else { return None };
            if cue >= cues { return None; }
            // samples() collapses sync points trimmed to t=0, retaining
            // the last such sample. The suffix stays in one-to-one order.
            let points = sync.map_or(count, |(_, n)| n) as usize;
            let pos = points.checked_sub(cues)?.checked_add(cue)?;
            let mut row = |table: u64, index: usize| {
                let mut word = [0; 4];
                read_at(&mut read, table.checked_add(index as u64 * 4)?, &mut word)?;
                Some(u32::from_be_bytes(word))
            };
            if fixed != 0 { return Some(fixed as usize); }
            let sample = match sync {
                Some((start, _)) => row(start, pos)?.checked_sub(1)? as usize,
                None => pos,
            };
            if sample >= count as usize { return None; }
            let size = row(sizes, sample)?;
            (size != 0).then_some(size as usize)
        }
    }

    // Read box headers by absolute position from resident spans. This also
    // handles a tail moov, extended mdat, and a moov split across cache
    // blocks without copying either the movie or its large sample tables.
    struct Boxes<R> {
        read: R,
        remaining: usize,
    }

    impl<R: FnMut(u64, &mut [u8]) -> Option<usize>> Boxes<R> {
        fn field<const N: usize>(&mut self, parent: &Range<u64>, at: u64) -> Option<[u8; N]> {
            let start = parent.start.checked_add(at)?;
            if start.checked_add(N as u64)? > parent.end { return None; }
            let mut bytes = [0; N];
            read_at(&mut self.read, start, &mut bytes)?;
            Some(bytes)
        }

        fn word(&mut self, parent: &Range<u64>, at: u64) -> Option<u32> {
            Some(u32::from_be_bytes(self.field(parent, at)?))
        }

        fn next(&mut self, parent: &mut Range<u64>) -> Option<([u8; 4], Range<u64>)> {
            self.remaining = self.remaining.checked_sub(1)?;
            let mut head = [0; 16];
            head[..8].copy_from_slice(&self.field::<8>(parent, 0)?);
            if u32_at(&head, 0)? == 1 {
                head[8..].copy_from_slice(&self.field::<8>(parent, 8)?);
            }
            let (kind, width, size) = header(&head, parent.end.checked_sub(parent.start)?)?;
            let start = parent.start + width as u64;
            parent.start += size;
            Some((kind.try_into().ok()?, start..parent.start))
        }

        fn find(&mut self, mut parent: Range<u64>, wanted: &[u8; 4]) -> Option<Range<u64>> {
            while !parent.is_empty() {
                let (kind, data) = self.next(&mut parent)?;
                if &kind == wanted { return Some(data); }
            }
            None
        }
    }

    pub(super) fn preview(total: u64, read: impl FnMut(u64, &mut [u8]) -> Option<usize>)
        -> Option<PreviewHeader> {
        let mut boxes = Boxes { read, remaining: 1024 };
        let moov = boxes.find(0..total, b"moov")?;
        if moov.end - moov.start > MAX_METADATA { return None; }
        let mut tracks = moov.clone();
        let (video, media) = loop {
            let (kind, track) = boxes.next(&mut tracks)?;
            if &kind != b"trak" { continue; }
            let Some(media) = boxes.find(track.clone(), b"mdia") else { continue };
            let Some(handler) = boxes.find(media.clone(), b"hdlr") else { continue };
            if &boxes.field::<4>(&handler, 8)? != b"vide" { continue; }
            let video = if let Some(tkhd) = boxes.find(track, b"tkhd") {
                let at = match boxes.field::<1>(&tkhd, 0)?[0] { 0 => 12, 1 => 20, _ => return None };
                u64::from(boxes.word(&tkhd, at)?)
            } else { 0 };
            break (video, media);
        };
        let minf = boxes.find(media, b"minf")?;
        let mut tables = boxes.find(minf, b"stbl")?;
        let (mut description, mut sizes, mut sync) = (None, None, None);
        while !tables.is_empty() {
            let (kind, data) = boxes.next(&mut tables)?;
            match &kind {
                b"stsd" => description = Some(data),
                b"stsz" => sizes = Some(data),
                b"stss" => sync = Some(data),
                _ => {}
            }
        }
        // Never feed encrypted or changing sample descriptions to a decoder
        // initialized for another stream. The seek index remains usable.
        let mut stsd = description?;
        if boxes.word(&stsd, 4)? != 1 { return None; }
        stsd.start += 8;
        let (entry, mut visual) = boxes.next(&mut stsd)?;
        let (codec, config) = match &entry {
            b"avc1" => ("avc1", b"avcC"), b"avc3" => ("avc3", b"avcC"),
            b"hvc1" => ("hvc1", b"hvcC"), b"hev1" => ("hev1", b"hvcC"),
            b"av01" => ("av01", b"av1C"), b"vp09" => ("vp09", b"vpcC"),
            _ => return None,
        };
        let dimensions = boxes.word(&visual, 24)?;
        if dimensions >> 16 == 0 || dimensions & 0xffff == 0 { return None; }
        visual.start = visual.start.checked_add(78)?;
        let config_data = boxes.find(visual, config)?;
        let config_len = usize::try_from(config_data.end - config_data.start).ok()?;
        if !(1..=64 * 1024).contains(&config_len) { return None; }
        let mut bytes = single_movie(entry, dimensions, config, config_len, |out|
            read_at(&mut boxes.read, config_data.start, out))?;
        let count = match sizes.as_ref() { Some(table) => boxes.word(table, 8)?, None => 0 };
        let layout = if count > 0 {
            let sizes = sizes?;
            let fixed = boxes.word(&sizes, 4)?;
            if fixed == 0 && sizes.end - sizes.start - 12 < u64::from(count) * 4 { return None; }
            let sync = if let Some(table) = sync {
                let points = boxes.word(&table, 4)?;
                if points == 0 || points > count || table.end - table.start - 8 < u64::from(points) * 4 {
                    return None;
                }
                Some((table.start + 8, points))
            } else { None };
            Preview::Samples { count, fixed, sizes: sizes.start + 12, sync }
        } else {
            if video == 0 { return None; }
            let mut defaults = Preview::Fragment { size: 0, flags: 0, description: 1 };
            if let Some(mut mvex) = boxes.find(moov, b"mvex") {
                while !mvex.is_empty() {
                    let (kind, data) = boxes.next(&mut mvex)?;
                    if &kind != b"trex" || u64::from(boxes.word(&data, 4)?) != video { continue; }
                    defaults = Preview::Fragment { description: boxes.word(&data, 8)?,
                        size: boxes.word(&data, 16)?, flags: boxes.word(&data, 20)? };
                    break;
                }
            }
            defaults
        };
        // stsz.sample_size, stsz.sample_count and the mdat header are
        // written independently by mp4_init for each requested frame.
        bytes.truncate(bytes.len() - 16);
        Some(PreviewHeader { bytes, video, codec, mp4: Some(layout) })
    }

    // Construct a self-contained, streaming-friendly one-frame movie. The
    // source's sample tables, URLs, other tracks and tags are never copied.
    // In particular stco is relative to this response, even for co64 input.
    fn single_movie(entry: [u8; 4], dimensions: u32, config: &[u8; 4], len: usize,
                    fill: impl FnOnce(&mut [u8]) -> Option<()>) -> Option<Vec<u8>> {
        fn words(out: &mut Vec<u8>, values: &[u32]) {
            for value in values { out.extend_from_slice(&value.to_be_bytes()); }
        }
        fn begin(out: &mut Vec<u8>, name: &[u8; 4]) -> usize {
            let at = out.len();
            out.extend_from_slice(&[0; 4]);
            out.extend_from_slice(name);
            at
        }
        fn finish(out: &mut [u8], at: usize) {
            let size = (out.len() - at) as u32;
            out[at..at + 4].copy_from_slice(&size.to_be_bytes());
        }
        fn atom(out: &mut Vec<u8>, name: &[u8; 4], values: &[u32]) {
            let at = begin(out, name);
            words(out, values);
            finish(out, at);
        }
        const MATRIX: [u32; 9] = [1 << 16, 0, 0, 0, 1 << 16, 0, 0, 0, 1 << 30];
        let mut out = Vec::with_capacity(len + 640);
        atom(&mut out, b"ftyp", &[u32::from_be_bytes(*b"isom"), 512,
            u32::from_be_bytes(*b"isom"), u32::from_be_bytes(*b"iso2"), u32::from_be_bytes(*b"mp41")]);
        let moov = begin(&mut out, b"moov");
        let mvhd = begin(&mut out, b"mvhd");
        words(&mut out, &[0, 0, 0, 1000, 1000, 1 << 16, 1 << 24, 0, 0]);
        words(&mut out, &MATRIX);
        words(&mut out, &[0, 0, 0, 0, 0, 0, 2]);
        finish(&mut out, mvhd);
        let trak = begin(&mut out, b"trak");
        let tkhd = begin(&mut out, b"tkhd");
        words(&mut out, &[3, 0, 0, 1, 0, 1000, 0, 0, 0, 0]);
        words(&mut out, &MATRIX);
        words(&mut out, &[dimensions & 0xffff_0000, dimensions << 16]);
        finish(&mut out, tkhd);
        let mdia = begin(&mut out, b"mdia");
        atom(&mut out, b"mdhd", &[0, 0, 0, 1000, 1000, 0x55c4_0000]);
        atom(&mut out, b"hdlr", &[0, 0, u32::from_be_bytes(*b"vide"), 0, 0, 0, 0]);
        let minf = begin(&mut out, b"minf");
        atom(&mut out, b"vmhd", &[1, 0, 0]);
        let dinf = begin(&mut out, b"dinf");
        atom(&mut out, b"dref", &[0, 1, 12, u32::from_be_bytes(*b"url "), 1]);
        finish(&mut out, dinf);
        let stbl = begin(&mut out, b"stbl");
        let stsd = begin(&mut out, b"stsd");
        words(&mut out, &[0, 1]);
        let visual = begin(&mut out, &entry);
        words(&mut out, &[0, 1, 0, 0, 0, 0, dimensions, 72 << 16, 72 << 16, 0]);
        out.extend_from_slice(&1u16.to_be_bytes());
        out.extend_from_slice(&[0; 32]);
        words(&mut out, &[0x0018_ffff]);
        let private = begin(&mut out, config);
        out.resize(private + 8 + len, 0);
        fill(&mut out[private + 8..])?;
        finish(&mut out, private);
        finish(&mut out, visual);
        finish(&mut out, stsd);
        atom(&mut out, b"stts", &[0, 1, 1, 1000]);
        atom(&mut out, b"stsc", &[0, 1, 1, 1, 1]);
        atom(&mut out, b"stco", &[0, 1, 0]);
        let chunk = out.len() - 4;
        atom(&mut out, b"stsz", &[0, 0, 1]);
        for at in [stbl, minf, mdia, trak, moov] { finish(&mut out, at); }
        atom(&mut out, b"mdat", &[]);
        let start = out.len() as u32;
        out[chunk..chunk + 4].copy_from_slice(&start.to_be_bytes());
        Some(out)
    }

    impl Preview {
        // A sidx points at a segment, not a packet. Resolve only the first
        // independent video sample, honoring tfhd/trex defaults and signed
        // trun offsets. A second track's bytes must never be treated as NALs.
        pub(super) fn fragment_sample(&self, video: u64, prefix: &[u8], base: u64, limit: usize)
            -> Option<Range<usize>> {
            let &Self::Fragment { size, flags, description } = self else { return None };
            let mut cursor = 0usize;
            let mut sample = None;
            for _ in 0..64 {
                let tail = prefix.get(cursor..)?;
                let (kind, width, length) = header(tail, u64::MAX)?;
                let start = cursor.checked_add(width)?;
                if kind == b"mdat" {
                    let range: Range<usize> = sample?;
                    return (range.start >= start && range.end <= limit
                        && (range.end - cursor) as u64 <= length).then_some(range);
                }
                let end = cursor.checked_add(usize::try_from(length).ok()?)?;
                let data = prefix.get(start..end)?;
                if kind == b"moof" {
                    if sample.is_some() { return None; }
                    for (n, (_, traf)) in children(data).filter(|(k, _)| *k == b"traf").enumerate() {
                        let tfhd = child(traf, b"tfhd")?;
                        if u64::from(u32_at(tfhd, 4)?) != video { continue; }
                        if child(traf, b"senc").is_some() { return None; }
                        let control = u32_at(tfhd, 0)?;
                        if control & 0x010000 != 0 { return None; } // duration-is-empty
                        let mut p = 8;
                        let anchor = if control & 1 != 0 {
                            p += 8;
                            u64_at(tfhd, 8)?
                        } else {
                            if n != 0 && control & 0x020000 == 0 { return None; }
                            base.checked_add(cursor as u64)?
                        };
                        let description = if control & 2 != 0 {
                            p += 4;
                            u32_at(tfhd, p - 4)?
                        } else { description };
                        if description != 1 { return None; }
                        if control & 8 != 0 { p += 4; }
                        let size = if control & 0x10 != 0 {
                            p += 4;
                            u32_at(tfhd, p - 4)?
                        } else { size };
                        let flags = if control & 0x20 != 0 { u32_at(tfhd, p)? } else { flags };
                        let run = child(traf, b"trun")?;
                        let fields = u32_at(run, 0)?;
                        let count = u32_at(run, 4)? as usize;
                        if count == 0 || fields & 0x404 == 0x404 { return None; }
                        let mut p = 8;
                        let at = if fields & 1 != 0 {
                            p += 4;
                            anchor.checked_add_signed(i64::from(u32_at(run, 8)? as i32))?
                        } else { anchor };
                        let flags = if fields & 4 != 0 {
                            p += 4;
                            u32_at(run, p - 4)?
                        } else { flags };
                        let stride = (fields & 0xf00).count_ones() as usize * 4;
                        if count.checked_mul(stride)? > run.len().checked_sub(p)? { return None; }
                        if fields & 0x100 != 0 { p += 4; }
                        let size = if fields & 0x200 != 0 {
                            p += 4;
                            u32_at(run, p - 4)?
                        } else { size };
                        let flags = if fields & 0x400 != 0 { u32_at(run, p)? } else { flags };
                        if size == 0 || flags & 0x10000 != 0 || flags & 0x0300_0000 == 0x0100_0000 {
                            return None;
                        }
                        let from = usize::try_from(at.checked_sub(base)?).ok()?;
                        sample = Some(from..from.checked_add(size as usize)?);
                        break;
                    }
                    if sample.is_none() { return None; }
                }
                cursor = end;
            }
            None
        }
    }

    fn range(off: u64, len: u64) -> HeadPlan {
        if !(8..=MAX_METADATA).contains(&len) { return HeadPlan::None; }
        HeadPlan::NeedCues { off, len, seg_start: off, scale_ns: 0 }
    }

    pub(super) fn plan(mut buf: &[u8], total: u64, mut off: u64, wanted: Option<u64>) -> HeadPlan {
        let mut video_id = wanted;
        let mut seen_movie = false;
        while let Some((kind, start, size)) = header(buf, total.saturating_sub(off)) {
            let end = off + size; // header bounded size to the remaining file
            if size > buf.len() as u64 {
                return match kind {
                    // This prefix is already on the opening connection. Let
                    // the caller extend it, especially for fragmented files
                    // whose empty moov is followed by the actual sidx.
                    b"moov" if end <= OPEN_PREFIX => HeadPlan::None,
                    b"sidx" if seen_movie && end <= OPEN_PREFIX => HeadPlan::None,
                    b"moov" | b"sidx" => range(off, size),
                    b"mdat" | b"free" | b"skip" | b"wide" if !seen_movie => range(end, total - end),
                    _ => HeadPlan::None,
                };
            }
            let data = &buf[start..size as usize];
            let index = match kind {
                b"moov" => {
                    seen_movie = true;
                    video_track(data, wanted).and_then(|video| {
                        // Fragmented files may put an audio sidx first. Keep
                        // the video track id even if its stbl is empty.
                        video_id = video.id.or(wanted);
                        movie(data, video, total)
                    })
                }
                b"sidx" => segment_index(data, end, total, video_id),
                _ => None,
            };
            if let Some(index) = index { return HeadPlan::Index(index); }
            buf = &buf[size as usize..];
            off = end;
        }
        HeadPlan::None
    }

    // Creation + modification time each occupy four or eight bytes.
    fn after_dates(b: &[u8]) -> Option<usize> {
        match b.first()? { 0 => Some(12), 1 => Some(20), _ => None }
    }

    fn clock(b: &[u8]) -> Option<(u32, Option<f64>)> {
        let pos = after_dates(b)?;
        let scale = u32_at(b, pos)?;
        if scale == 0 { return None; }
        let ticks = if pos == 12 {
            let n = u32_at(b, pos + 4)?;
            (n != u32::MAX).then_some(u64::from(n))
        } else {
            let n = u64_at(b, pos + 4)?;
            (n != u64::MAX).then_some(n)
        };
        Some((scale, ticks.filter(|&n| n > 0).map(|n| n as f64 / f64::from(scale))))
    }

    pub(super) fn duration(mut buf: &[u8]) -> Option<f64> {
        // mvhd usually fits in the first packet, long before stbl does.
        let mut video_id = None;
        while let Some((kind, start, size)) = header(buf, u64::MAX) {
            let end = size.min(buf.len() as u64) as usize;
            let data = &buf[start..end];
            if kind == b"moov" {
                if let Some((_, Some(seconds))) = child(data, b"mvhd").and_then(clock) {
                    return Some(seconds);
                }
                if let Some(video) = video_track(data, None) {
                    video_id = video.id;
                    if let Some((_, Some(seconds))) = child(video.media, b"mdhd").and_then(clock) {
                        return Some(seconds);
                    }
                }
            } else if kind == b"sidx" && size == end as u64 &&
                video_id.is_none_or(|id| u32_at(data, 4).map(u64::from) == Some(id)) {
                let (_, scale, earliest, _, references) = sidx_fields(data)?;
                let ticks = references.chunks_exact(12).try_fold(earliest, |sum, row|
                    sum.checked_add(u64::from(u32_at(row, 4)?)))?;
                return (ticks > 0).then_some(ticks as f64 / f64::from(scale));
            }
            buf = &buf[end..];
        }
        None
    }

    struct VideoTrack<'a> {
        track: &'a [u8],
        media: &'a [u8],
        id: Option<u64>,
    }

    fn video_track(moov: &[u8], wanted: Option<u64>) -> Option<VideoTrack<'_>> {
        for (_, track) in children(moov).filter(|(id, _)| *id == b"trak") {
            let Some(media) = child(track, b"mdia") else { continue };
            if child(media, b"hdlr").and_then(|b| b.get(8..12)) != Some(b"vide") { continue; }
            let id = child(track, b"tkhd").and_then(|b| u32_at(b, after_dates(b)?)).map(u64::from);
            if wanted.is_none() || wanted == id { return Some(VideoTrack { track, media, id }); }
        }
        None
    }

    fn movie(moov: &[u8], video: VideoTrack<'_>, total: u64) -> Option<SeekIndex> {
        let movie = child(moov, b"mvhd").and_then(clock);
        let (scale, duration) = clock(child(video.media, b"mdhd")?)?;
        let stbl = child(child(video.media, b"minf")?, b"stbl")?;
        let (delay, trim) = edit(video.track, movie.map(|m| m.0))?;
        let mut index = samples(stbl, total, scale, delay, trim)?;
        index.duration_s = movie.and_then(|m| m.1).or(duration);
        Some(index)
    }

    // A common B-frame edit removes the initial decoding delay. Empty
    // edits use the movie clock, media_time uses the video track clock.
    // Repeated or rate-changing edits cannot form a monotone byte index.
    fn edit(track: &[u8], movie_scale: Option<u32>) -> Option<(f64, i64)> {
        let Some(list) = child(track, b"edts").and_then(|b| child(b, b"elst"))
            else { return Some((0.0, 0)) };
        let width = match list.first()? { 0 => 12, 1 => 20, _ => return None };
        let entries = table(list, width)?;
        let mut delay = 0.0;
        let mut trim = None;
        for row in entries.chunks_exact(width) {
            if trim.is_some() || u32_at(row, width - 4)? != 1 << 16 { return None; }
            let (duration, start) = if width == 12 {
                (u64::from(u32_at(row, 0)?), i64::from(u32_at(row, 4)? as i32))
            } else {
                (u64_at(row, 0)?, u64_at(row, 8)? as i64)
            };
            match start {
                -1 => delay += duration as f64 / f64::from(movie_scale?),
                0.. => trim = Some(start),
                _ => return None,
            }
        }
        Some((delay, trim.unwrap_or(0)))
    }

    fn table(b: &[u8], width: usize) -> Option<&[u8]> {
        let bytes = (u32_at(b, 4)? as usize).checked_mul(width)?;
        b.get(8..)?.get(..bytes)
    }

    // stts and ctts are run-length encoded. A sparse stss can jump over
    // thousands of frames without expanding either table into per-frame data.
    #[derive(Default)]
    struct Runs<'a> {
        rows: &'a [u8],
        end: usize,
        value: u32,
        ticks: u64,
    }

    impl Runs<'_> {
        fn advance(&mut self, sample: usize, count: usize) -> Option<()> {
            while sample >= self.end {
                let n = u32_at(self.rows, 0)? as usize;
                self.value = u32_at(self.rows, 4)?;
                self.end = self.end.checked_add(n)?;
                if n == 0 || self.end > count { return None; }
                // Sample count and delta are both bounded by u32::MAX.
                self.ticks += n as u64 * u64::from(self.value);
                self.rows = &self.rows[8..];
            }
            Some(())
        }
    }

    fn samples(stbl: &[u8], total: u64, scale: u32, delay: f64, trim: i64) -> Option<SeekIndex> {
        let (mut decoding, mut composition) = (Runs::default(), Runs::default());
        let mut composition_version = None;
        let (mut chunks, mut mapping, mut sizes) = (None, None, None);
        let mut sync = None;
        let mut descriptions = None;
        for (kind, data) in children(stbl) {
            match kind {
                b"stts" => decoding.rows = table(data, 8)?,
                b"ctts" => {
                    let version = *data.first()?;
                    if version > 1 { return None; }
                    composition_version = Some(version);
                    composition.rows = table(data, 8)?;
                }
                b"stss" => sync = Some(table(data, 4)?),
                b"stsd" => descriptions = Some(u32_at(data, 4)?),
                b"stsc" => mapping = Some(table(data, 12)?),
                b"stco" => chunks = Some((table(data, 4)?, 4)),
                b"co64" => chunks = Some((table(data, 8)?, 8)),
                b"stsz" => sizes = Some(data),
                _ => {}
            }
        }
        let sizes = sizes?;
        let fixed = u64::from(u32_at(sizes, 4)?);
        let count = u32_at(sizes, 8)? as usize;
        let sizes = sizes.get(12..)?;
        if count == 0 || count as u64 > total || (fixed == 0 && count > sizes.len() / 4) {
            return None;
        }
        // Without stss every sample is a sync sample. An explicitly empty
        // table on a fragmented track must fall through to a top-level sidx.
        let points = sync.map_or(count, |s| s.len() / 4);
        if points == 0 || points > count || points > MAX_POINTS { return None; }
        let (offsets, width) = chunks?;
        let chunk_count = offsets.len() / width;
        let mut mapping = mapping?;
        if u32_at(mapping, 0)? != 1 { return None; }
        let mut index = SeekIndex { total, duration_s: None,
            times: Vec::with_capacity(points), bytes: Vec::with_capacity(points) };

        let mut key = 0;
        let mut sample_base = 0usize;
        let mut previous = None;
        while !mapping.is_empty() {
            // stsc and stss number chunks and samples from one. All indices
            // below are zero-based, and all calculated ends are exclusive.
            let first = (u32_at(mapping, 0)? as usize).checked_sub(1)?;
            let per_chunk = u32_at(mapping, 4)? as usize;
            let description = u32_at(mapping, 8)?;
            if per_chunk == 0 || description == 0 || descriptions.is_some_and(|count| description > count) {
                return None;
            }
            mapping = &mapping[12..];
            let end = if mapping.is_empty() { chunk_count }
                else { (u32_at(mapping, 0)? as usize).checked_sub(1)? };
            if end <= first || end > chunk_count { return None; }
            let sample_end = sample_base.checked_add((end - first).checked_mul(per_chunk)?)?;
            if sample_end > count { return None; }

            let mut in_chunk = None;
            let (mut cursor, mut byte) = (0, 0u64);
            while key < points {
                let sample = match sync {
                    Some(rows) => (u32_at(rows, key * 4)? as usize).checked_sub(1)?,
                    None => key,
                };
                if sample >= sample_end { break; }
                if sample < sample_base || previous.is_some_and(|last| sample <= last) { return None; }
                previous = Some(sample);
                let chunk = first + (sample - sample_base) / per_chunk;
                if in_chunk != Some(chunk) {
                    let at = chunk * width;
                    byte = if width == 4 { u64::from(u32_at(offsets, at)?) }
                        else { u64_at(offsets, at)? };
                    cursor = sample_base + (chunk - first) * per_chunk;
                    in_chunk = Some(chunk);
                }
                // Only sizes preceding a sync sample *in the same chunk*
                // matter. Multiple keys in one chunk reuse the prefix sum.
                let size = if fixed == 0 {
                    for row in sizes[cursor * 4..sample * 4].chunks_exact(4) {
                        byte = byte.checked_add(u64::from(u32_at(row, 0)?))?;
                    }
                    u64::from(u32_at(sizes, sample * 4)?)
                } else {
                    byte = byte.checked_add((sample - cursor) as u64 * fixed)?;
                    fixed
                };
                cursor = sample;
                if size == 0 || byte.checked_add(size)? > total
                    || index.bytes.last().is_some_and(|&last| last >= byte) { return None; }

                decoding.advance(sample, count)?;
                let dts = decoding.ticks - (decoding.end - sample) as u64 * u64::from(decoding.value);
                let offset = if let Some(version) = composition_version {
                    composition.advance(sample, count)?;
                    if version == 1 { i64::from(composition.value as i32) }
                    else { i64::from(composition.value) }
                } else { 0 };
                let ticks = i128::from(dts) + i128::from(offset) - i128::from(trim);
                let seconds = (delay + ticks as f64 / f64::from(scale)).max(0.0);
                if seconds == 0.0 && index.times.last() == Some(&0.0) {
                    // Keep the last sync sample preceding a trimmed start.
                    *index.bytes.last_mut()? = byte;
                } else {
                    if index.times.last().is_some_and(|&last| last >= seconds) { return None; }
                    index.times.push(seconds);
                    index.bytes.push(byte);
                }
                key += 1;
            }
            sample_base = sample_end;
        }
        if sample_base != count || key != points { return None; }
        decoding.advance(count - 1, count)?;
        if !decoding.rows.is_empty() { return None; }
        if composition_version.is_some() {
            composition.advance(count - 1, count)?;
            if !composition.rows.is_empty() { return None; }
        }
        Some(index)
    }

    fn sidx_fields(b: &[u8]) -> Option<(u32, u32, u64, u64, &[u8])> {
        let id = u32_at(b, 4)?;
        let scale = u32_at(b, 8)?;
        if scale == 0 { return None; }
        let (time, offset, at) = match b.first()? {
            0 => (u64::from(u32_at(b, 12)?), u64::from(u32_at(b, 16)?), 20),
            1 => (u64_at(b, 12)?, u64_at(b, 20)?, 28),
            _ => return None,
        };
        let count = (u32_at(b, at)? & 0xffff) as usize;
        let rows = b.get(at + 4..)?.get(..count * 12)?;
        Some((id, scale, time, offset, rows))
    }

    fn segment_index(data: &[u8], end: u64, total: u64, wanted: Option<u64>) -> Option<SeekIndex> {
        let (id, scale, mut time, offset, rows) = sidx_fields(data)?;
        if wanted.is_some_and(|track| track != u64::from(id)) { return None; }
        let mut byte = end.checked_add(offset)?;
        let count = rows.len() / 12;
        let mut index = SeekIndex { total, duration_s: None,
            times: Vec::with_capacity(count), bytes: Vec::with_capacity(count) };
        for row in rows.chunks_exact(12) {
            let size = u32_at(row, 0)?;
            let duration = u32_at(row, 4)?;
            let sap = u32_at(row, 8)?;
            // A nested index isn't media. Only a declared random-access
            // point can start decoding, never an arbitrary fragment.
            if size == 0 || size >> 31 != 0 || duration == 0 { return None; }
            if sap >> 31 != 0 {
                let delta = sap & 0x0fff_ffff;
                if delta >= duration { return None; }
                let ticks = time.checked_add(u64::from(delta))?;
                let seconds = ticks as f64 / f64::from(scale);
                if index.times.last().is_some_and(|&last| last >= seconds) { return None; }
                index.times.push(seconds);
                index.bytes.push(byte);
            }
            byte = byte.checked_add(u64::from(size))?;
            if byte > total { return None; }
            time = time.checked_add(u64::from(duration))?;
        }
        index.duration_s = Some(time as f64 / f64::from(scale));
        (!index.is_empty()).then_some(index)
    }
}

#[cfg(test)]
pub(crate) use tests::{fragment_fixture, video_movie as preview_movie_fixture};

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
                ebml(0x1549_A966, &uint_el(0x002A_D7B1, 1_000_000)),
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
    fn preview_codec_metadata_is_whitelisted_and_belongs_to_the_selected_video() {
        for (id, expected) in [(b"V_MPEGH/ISO/HEVC".as_slice(), "hvc1"),
            (b"V_MPEG4/ISO/AVC", "avc1"), (b"V_AV1", "av01"), (b"V_VP9", "vp09"),
            (b"V_unknown\r\nX-Fastio-Preview: network", "unknown")] {
            let tracks = ebml(0x1654_AE6B, &cat(&[
                ebml(0xAE, &cat(&[uint_el(0xD7, 1), ebml(0x86, b"V_VP8"), uint_el(0x83, 2)])),
                ebml(0xAE, &cat(&[uint_el(0xD7, 3), uint_el(0x83, 1), ebml(0x86, id)])),
            ]));
            let doc = cat(&[ebml(0x1A45_DFA3, &[]), ebml(0x1853_8067,
                &cat(&[ebml(0x1549_A966, &[]), tracks]))]);
            let header = PreviewHeader::parse(&doc).unwrap();
            assert_eq!((header.video, header.codec), (3, expected));
            assert!(!header.is_mp4());
        }
    }

    #[test]
    fn continuation_only_finishes_a_verified_partial_video_block() {
        let header = PreviewHeader { bytes: Vec::new(), video: 1, codec: "unknown", mp4: None };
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
                uint_el(0x002A_D7B1, 1_000_000), ebml(0x4489, &duration),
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
        let info = ebml(0x1549_A966, &cat(&[uint_el(0x002A_D7B1, 2_000_000),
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

    #[test]
    fn inline_cues_follow_video_even_when_info_and_tracks_come_later() {
        let track = |number, pos| ebml(0xB7, &cat(&[uint_el(0xF1, pos), uint_el(0xF7, number)]));
        let cues = ebml(0x1C53_BB6B, &cat(&[
            ebml(0xBB, &cat(&[track(3, 100), uint_el(0xB3, 0), track(7, 200)])),
            ebml(0xBB, &cat(&[uint_el(0xB3, 500), track(3, 300)])),
            ebml(0xBB, &cat(&[uint_el(0xB3, 1000), track(7, 400)])),
        ]));
        let tracks = ebml(0x1654_AE6B, &ebml(0xAE, &cat(&[uint_el(0x83, 1), uint_el(0xD7, 7)])));
        let info = ebml(0x1549_A966, &cat(&[ebml(0x4489, &3000f64.to_be_bytes()),
            uint_el(0x002A_D7B1, 2_000_000)]));
        let segment = cat(&[cues, ebml(0xEC, &[]), info, tracks]);
        let head = cat(&[ebml(0x1A45_DFA3, &[]), ebml(0x1853_8067, &segment)]);
        let base = (head.len() - segment.len()) as u64;
        let HeadPlan::Index(i) = parse_head(&head, 1000) else { panic!("no inline index") };
        assert_eq!(i.times, [0.0, 2.0]);
        assert_eq!(i.bytes, [base + 200, base + 400]);
        assert_eq!(i.duration_s, Some(6.0));
    }

    #[test]
    fn a_split_seekhead_and_info_preserve_the_clock_for_remote_cues() {
        let seek = |id, position| ebml(0x4DBB, &cat(&[
            uint_el(0x53AB, id), ebml(0x53AC, &u32::to_be_bytes(position)),
        ]));
        let directory = |info| ebml(0x114D_9B74,
            &cat(&[seek(0x1C53_BB6B, 50_000), seek(0x1549_A966, info)]));
        let dir = directory(directory(0).len() as u32);
        let info = ebml(0x1549_A966, &uint_el(0x002A_D7B1, 2_500_000));
        let doc = ebml(0x1853_8067, &cat(&[dir, info.clone()]));
        for n in doc.len() - info.len()..doc.len() {
            assert!(matches!(parse_head(&doc[..n], 100_000), HeadPlan::None), "{n}");
        }
        let HeadPlan::NeedCues { scale_ns, off, seg_start, .. } = parse_head(&doc, 100_000)
            else { panic!("no remote cues") };
        assert_eq!(scale_ns, 2_500_000);
        assert_eq!(off, seg_start + 50_000);
    }

    #[test]
    fn seekhead_bounds_unsorted_positions_and_ignores_incomplete_fields() {
        let seek = |id, pos| ebml(0x4DBB, &cat(&[uint_el(0x53AC, pos), uint_el(0x53AB, id)]));
        let mut entries: Vec<_> = (0..20).map(|p| seek(0x1254_C367, 9000 - p)).collect();
        entries.extend([ebml(0xEC, &[]), seek(0x1C53_BB6B, 8000), seek(0x1654_AE6B, 200)]);
        let body = ebml(0x114D_9B74, &cat(&entries));
        let doc = ebml(0x1853_8067, &body);
        let HeadPlan::NeedCues { len, off, seg_start, .. } = parse_head(&doc, 10_000)
            else { panic!("no range") };
        assert_eq!((off, len), (seg_start + 8000, 981));
        let bad = ebml(0x4DBB, &cat(&[uint_el(0x53AB, 0x1C53_BB6B), vec![0x53, 0xAC, 0x88, 7]]));
        let doc = ebml(0x1853_8067, &ebml(0x114D_9B74, &bad));
        assert!(matches!(parse_head(&doc, 10000), HeadPlan::None));
    }

    #[test]
    fn far_seeks_use_the_preceding_sync_point_in_both_directions() {
        let n = 65_537u64;
        let idx = SeekIndex { times: (0..n).map(|i| i as f64 * 0.125).collect(),
            bytes: (0..n).map(|i| 73 + i * 1_000_003).collect(),
            total: 70_000_000_000, duration_s: Some(8200.) };
        for i in [65_536, 3, 55_555, 31, 32_768, 61_112, 0, 65_535, 1] {
            let at = i as f64 * 0.125;
            let byte = 73 + i * 1_000_003;
            assert_eq!(idx.snap(at), (at, byte));
            assert_eq!(idx.snap(at + 0.124), (at, byte));
            assert_eq!(idx.byte_after(at), byte);
            assert_eq!(idx.media_time_at_byte(byte), at);
            if i > 0 { assert_eq!(idx.byte_at(at - 0.000001), byte - 1_000_003); }
        }
        assert_eq!(idx.cluster_at(f64::NAN), 0);
        assert_eq!(idx.byte_at(f64::NEG_INFINITY), 73);
        assert_eq!(idx.byte_at(f64::INFINITY), *idx.bytes.last().unwrap());
        assert_eq!(idx.byte_after(f64::INFINITY), idx.total);
        assert_eq!(idx.media_time_at_byte(u64::MAX), 8200.);
    }

    fn atom(kind: &[u8; 4], bytes: &[u8]) -> Vec<u8> {
        let mut out = ((8 + bytes.len()) as u32).to_be_bytes().to_vec();
        out.extend_from_slice(kind);
        out.extend_from_slice(bytes);
        out
    }

    fn words(values: &[u32]) -> Vec<u8> {
        values.iter().flat_map(|n| n.to_be_bytes()).collect()
    }

    fn description(entry: &[u8; 4], config: &[u8; 4], private: &[u8]) -> Vec<u8> {
        let mut visual = vec![0; 78];
        visual[7] = 1;
        visual[24..28].copy_from_slice(&[0x07, 0x80, 0x04, 0x38]);
        visual.extend(atom(config, private));
        atom(b"stsd", &cat(&[words(&[0, 1]), atom(entry, &visual)]))
    }

    pub(crate) fn video_movie(base: u64, all_sync: bool) -> Vec<u8> {
        movie_with_description(base, all_sync, description(b"avc1", b"avcC", &[1, 100, 0, 31, 255, 225, 0, 1, 103, 1, 0, 1, 104]))
    }

    fn movie_with_description(base: u64, all_sync: bool, stsd: Vec<u8>) -> Vec<u8> {
        let mut tables = vec![
            stsd,
            atom(b"stsc", &words(&[0, 2, 1, 3, 1, 3, 2, 1])),
            atom(b"stts", &words(&[0, 2, 4, 1000, 4, 500])),
            atom(b"ctts", &words(&[0, 2, 4, 500, 4, 0])),
        ];
        if all_sync {
            tables.push(atom(b"stsz", &words(&[0, 5, 8])));
            tables.push(atom(b"stco", &words(&[0, 3, 1000, 4000, 8000])));
        } else {
            tables.push(atom(b"stsz", &words(&[0, 0, 8, 10, 11, 12, 13, 14, 15, 16, 17])));
            tables.push(atom(b"stss", &words(&[0, 5, 1, 3, 5, 6, 8])));
            let mut offsets = words(&[0, 3]);
            for byte in [1000, 4000, 8000] { offsets.extend((base + byte).to_be_bytes()); }
            tables.push(atom(b"co64", &offsets));
        }
        let clock = words(&[0, 0, 0, 1_000, 6_000]);
        let media = atom(b"mdia", &cat(&[
            atom(b"hdlr", b"\0\0\0\0\0\0\0\0vide"),
            atom(b"mdhd", &clock),
            atom(b"minf", &atom(b"stbl", &cat(&tables))),
        ]));
        let track = atom(b"trak", &cat(&[
            atom(b"tkhd", &words(&[0, 0, 0, 42])),
            atom(b"edts", &atom(b"elst", &words(&[0, 1, 6000, 500, 1 << 16]))),
            media,
        ]));
        let audio = atom(b"trak", &atom(b"mdia", &atom(b"hdlr", b"\0\0\0\0\0\0\0\0soun")));
        atom(b"moov", &cat(&[atom(b"mvhd", &clock), audio, track]))
    }

    #[test]
    fn mp4_sync_samples_include_intra_chunk_sizes_vbr_timing_and_edits() {
        let base = 5u64 << 30;
        let doc = cat(&[atom(b"ftyp", b"isom"), video_movie(base, false)]);
        let total = base + 10_000;
        let HeadPlan::Index(i) = parse_head_for_track(&doc, total, Some(42))
            else { panic!("no MP4 index") };
        assert_eq!(i.times, [0., 2., 3.5, 4., 5.]);
        assert_eq!(i.bytes, [1000, 1021, 4013, 4027, 8016].map(|off| base + off));
        assert_eq!(i.snap(3.499), (2., base + 1021));
        assert_eq!(i.snap(3.5), (3.5, base + 4013));
        assert_eq!(i.duration_s, Some(6.));
        assert_eq!(parse_head_duration(&doc[..48]), Some(6.));
        assert!(matches!(parse_head_for_track(&doc, total, Some(41)), HeadPlan::None));
        let HeadPlan::Index(all) = parse_head(&video_movie(0, true), 10_000)
            else { panic!("missing implicit stss") };
        assert_eq!(all.bytes, [1000, 1005, 1010, 4000, 4005, 4010, 8000, 8005]);
        assert_eq!(all.times, [0., 1., 2., 3., 3.5, 4., 4.5, 5.]);
    }

    #[test]
    fn mp4_preview_resolves_exact_sync_lengths_and_rebuilds_one_indexed_track() {
        let base = 5u64 << 30;
        for (entry, config, private) in [
            (b"avc1", b"avcC", &[1, 100, 0, 40, 255, 225, 0, 1, 103, 1, 0, 1, 104][..]),
            (b"hvc1", b"hvcC", &[1, 1, 96, 0, 0, 0, 144, 0, 0, 0, 0, 0, 90, 240, 0, 252, 253, 248, 248, 0, 0, 15, 0][..]),
        ] {
            let movie = movie_with_description(base, false, description(entry, config, private));
            let doc = cat(&[atom(b"ftyp", b"qt  "), movie]);
            let HeadPlan::Index(index) = parse_head(&doc, base + 10_000) else { panic!("no grid") };
            let header = PreviewHeader::parse(&doc).unwrap();
            assert!(header.is_mp4() && !header.fragmented());
            assert_eq!(header.codec.as_bytes(), entry);
            assert_eq!(header.video, 42);
            for (cue, (off, length)) in [(1000, 10), (1021, 12), (4013, 14), (4027, 15), (8016, 17)]
                .into_iter().enumerate() {
                let mut read = 0;
                let size = header.sync_size(cue, index.len(), |at, out| {
                    let at = at as usize;
                    out.copy_from_slice(doc.get(at..at + out.len())?);
                    read += out.len();
                    Some(out.len())
                });
                assert_eq!((index.bytes[cue], size, read), (base + off, Some(length), 8));
                let (prefix, tail) = header.mp4_init(length).unwrap();
                let mut packet = [prefix, &tail].concat();
                let sample_start = packet.len();
                assert_eq!(&packet[4..8], b"ftyp");
                assert_eq!(&packet[sample_start - 4..], b"mdat");
                let private_box = atom(config, private);
                assert!(packet.windows(private_box.len()).any(|data| data == private_box));
                assert!(!packet.windows(4).any(|word| word == b"co64" || word == b"soun"));
                packet.resize(sample_start + length, 0xa5);
                let HeadPlan::Index(single) = parse_head(&packet, packet.len() as u64)
                    else { panic!("rebuilt movie does not round-trip") };
                assert_eq!(single.times, [0.0]);
                assert_eq!(single.bytes, [sample_start as u64]);
                assert_eq!(single.duration_s, Some(1.0));
                let one = PreviewHeader::parse(&packet).unwrap();
                assert_eq!(one.sync_size(0, 1, |_, _| panic!("constant size needs no reads")), Some(length));
                assert_eq!(one.codec, header.codec);
            }
        }
    }

    #[test]
    fn mp4_preview_finds_a_tail_moov_without_reading_mdat_or_copying_tables() {
        let mut head = atom(b"ftyp", b"isom");
        let mdat = 7u64 << 30;
        let tail = head.len() as u64 + mdat;
        head.extend_from_slice(b"\0\0\0\x01mdat");
        head.extend(mdat.to_be_bytes());
        let moov = video_movie(5u64 << 30, false);
        let mut read_bytes = 0;
        let mut read = |at: u64, out: &mut [u8]| {
            let data = if at >= tail { moov.get((at - tail) as usize..)? } else {
                assert!(at < head.len() as u64, "read inside mdat");
                head.get(at as usize..)?
            };
            let n = 3.min(out.len()).min(data.len());
            out[..n].copy_from_slice(&data[..n]);
            read_bytes += n;
            Some(n)
        };
        let mut header = PreviewHeader::read_mp4(tail + moov.len() as u64, &mut read).unwrap();
        assert_eq!(header.sync_size(4, 5, &mut read), Some(17));
        assert!(header.sync_size(5, 5, |_, _| panic!("invalid cue")).is_none());
        assert!(header.sync_size(0, 6, |_, _| panic!("wrong grid")).is_none());
        assert!(header.sync_size(0, 5, |_, _| None).is_none());
        header.retain_sync_sizes(5, &mut read).unwrap();
        assert!(read_bytes < moov.len());
        for (i, length) in [10, 12, 14, 15, 17].into_iter().enumerate() {
            assert_eq!(header.sync_size(i, 5, |_, _| panic!("lite metadata already dropped")), Some(length));
        }
    }

    #[test]
    fn mp4_preview_respects_trimmed_zero_and_fixed_sizes_without_stss() {
        let mut movie = video_movie(0, false);
        let edit = movie.windows(4).position(|s| s == b"elst").unwrap() + 16;
        movie[edit..edit + 4].copy_from_slice(&2500u32.to_be_bytes());
        let HeadPlan::Index(index) = parse_head(&movie, 10_000) else { panic!("missing edited grid") };
        assert_eq!(index.bytes, [1021, 4013, 4027, 8016]);
        let header = PreviewHeader::parse(&movie).unwrap();
        let size = header.sync_size(0, index.len(), |at, out| {
            let at = at as usize;
            out.copy_from_slice(movie.get(at..at + out.len())?);
            Some(out.len())
        });
        assert_eq!(size, Some(12));
        let fixed = PreviewHeader::parse(&video_movie(0, true)).unwrap();
        for i in [0, 3, 7] {
            assert_eq!(fixed.sync_size(i, 8, |_, _| panic!("fixed stsz lookup")), Some(5));
        }
    }

    #[test]
    fn mp4_preview_rejects_unknown_encrypted_oversize_or_incomplete_configuration() {
        for stsd in [
            description(b"encv", b"avcC", &[1, 2, 3]),
            description(b"avc1", b"hvcC", &[1, 2, 3]),
            description(b"hvc1", b"hvcC", &[]),
            description(b"avc3", b"avcC", &vec![1; 65537]),
        ] {
            let movie = movie_with_description(0, false, stsd);
            assert!(matches!(parse_head(&movie, 100_000), HeadPlan::Index(_)));
            assert!(PreviewHeader::parse(&movie).is_none());
        }
        let mut movie = video_movie(0, false);
        for n in 0..movie.len() { assert!(PreviewHeader::parse(&movie[..n]).is_none()); }
        let at = movie.windows(4).position(|s| s == b"stsc").unwrap() + 20;
        movie[at..at + 4].copy_from_slice(&2u32.to_be_bytes());
        assert!(matches!(parse_head(&movie, 10_000), HeadPlan::None));
    }

    fn fragment_moof(offset: u32, flags: u32) -> Vec<u8> {
        atom(b"moof", &cat(&[
            atom(b"traf", &atom(b"tfhd", &words(&[0x020000, 3]))),
            atom(b"traf", &cat(&[
                atom(b"tfhd", &words(&[0x020000, 42])),
                atom(b"trun", &words(&[5, 1, offset, flags])),
            ])),
        ]))
    }

    pub(crate) fn fragment_fixture() -> (Vec<u8>, Vec<u8>, usize) {
        let track = atom(b"trak", &cat(&[
            atom(b"tkhd", &words(&[0, 0, 0, 42])),
            atom(b"mdia", &cat(&[
                atom(b"hdlr", b"\0\0\0\0\0\0\0\0vide"),
                atom(b"minf", &atom(b"stbl", &description(b"hev1", b"hvcC", &[1, 2, 3, 4]))),
            ])),
        ]));
        let movie = atom(b"moov", &cat(&[track, atom(b"mvex",
            &atom(b"trex", &words(&[0, 42, 1, 1000, 6, 0x0200_0000])))]));
        let start = fragment_moof(0, 0).len() + 8 + 4;
        let payload = atom(b"mdat", b"audivideo!unrelated");
        let segment = cat(&[fragment_moof(start as u32, 0x0200_0000), payload]);
        let sidx = atom(b"sidx", &words(&[0, 42, 1000, 0, 0, 1, segment.len() as u32, 1000, 0x9000_0000]));
        (cat(&[movie, sidx]), segment, start)
    }

    #[test]
    fn sidx_preview_selects_the_video_trun_and_rejects_partial_or_dependent_samples() {
        let (init, segment, start) = fragment_fixture();
        let base = init.len() as u64;
        let HeadPlan::Index(index) = parse_head(&init, base + segment.len() as u64) else { panic!("no sidx") };
        assert_eq!(index.bytes, [base]);
        let header = PreviewHeader::parse(&init).unwrap();
        assert!(header.fragmented());
        let range = header.fragment_sample(&segment[..start - 4], base, segment.len()).unwrap();
        assert_eq!(&segment[range], b"video!");
        assert!(header.fragment_sample(&segment[..start - 5], base, segment.len()).is_none());
        assert!(header.fragment_sample(&segment, base, start + 5).is_none());
        for (offset, flags) in [(0, 0), (u32::MAX, 0), (start as u32, 0x10000),
                                (start as u32, 0x0100_0000), (segment.len() as u32 - 1, 0)] {
            let bad = cat(&[fragment_moof(offset, flags), atom(b"mdat", b"audivideo!unrelated")]);
            assert!(header.fragment_sample(&bad, base, bad.len()).is_none());
        }
    }

    #[test]
    fn sparse_sync_table_jumps_over_a_large_constant_size_run() {
        let count = 50_000_000;
        // No per-sample array in the file. The index should likewise have
        // just three entries, even though all samples share a single chunk.
        let tables = cat(&[
            atom(b"stts", &words(&[0, 1, count, 1])),
            atom(b"stsc", &words(&[0, 1, 1, count, 1])),
            atom(b"stco", &words(&[0, 1, 1024])),
            atom(b"stsz", &words(&[0, 100, count])),
            atom(b"stss", &words(&[0, 3, 1, count / 2 + 1, count])),
        ]);
        let media = atom(b"mdia", &cat(&[
            atom(b"hdlr", b"\0\0\0\0\0\0\0\0vide"),
            atom(b"mdhd", &words(&[0, 0, 0, 25_000, count])),
            atom(b"minf", &atom(b"stbl", &tables)),
        ]));
        let head = atom(b"moov", &atom(b"trak", &media));
        let HeadPlan::Index(i) = parse_head(&head, 5_000_001_024) else { panic!("no sync table") };
        assert_eq!(i.len(), 3);
        assert_eq!(i.snap(999.99), (0., 1024));
        assert_eq!(i.snap(1000.), (1000., 2_500_001_024));
        assert_eq!(i.byte_at(2000.), 5_000_000_924);
    }

    #[test]
    fn signed_composition_offsets_and_large_front_movies_keep_absolute_coordinates() {
        let mut movie = video_movie(0, false);
        let ctts = movie.windows(4).position(|s| s == b"ctts").unwrap() + 4;
        movie[ctts] = 1;
        movie[ctts + 12..ctts + 16].copy_from_slice(&(-500i32).to_be_bytes());
        let HeadPlan::Index(i) = parse_head(&movie, 10_000) else { panic!("no signed ctts grid") };
        assert_eq!(i.times, [0., 1., 3.5, 4., 5.]);

        let mut front = atom(b"ftyp", b"isom");
        let off = front.len() as u64;
        front.extend_from_slice(b"\0\0\0\x01moov");
        front.extend((4u64 << 20).to_be_bytes());
        let HeadPlan::NeedCues { off: start, len, scale_ns, seg_start } = parse_head(&front, 1 << 33)
            else { panic!("large moov range") };
        assert_eq!((start, len, scale_ns, seg_start), (off, 4 << 20, 0, off));
        assert!(matches!(parse_head(&front, 1 << 20), HeadPlan::None));
    }

    #[test]
    fn mp4_extended_mdat_skips_straight_to_a_bounded_tail_moov() {
        let mdat_size = 6u64 << 30;
        let mut head = atom(b"ftyp", b"isom");
        let tail = head.len() as u64 + mdat_size;
        head.extend_from_slice(b"\0\0\0\x01mdat");
        head.extend(mdat_size.to_be_bytes());
        head.extend(atom(b"moov", b"not an atom inside mdat"));
        let movie = video_movie(5 << 30, false);
        let total = tail + movie.len() as u64;
        let HeadPlan::NeedCues { off, len, scale_ns, seg_start } = parse_head(&head, total)
            else { panic!("missing tail range") };
        assert_eq!((off, len, seg_start, scale_ns), (tail, movie.len() as u64, tail, 0));
        let index = parse_cues(&movie, seg_start, scale_ns, total);
        assert_eq!(index.snap(5.2), (5., (5 << 30) + 8016));
        assert!(matches!(parse_head(&head, tail + (33 << 20)), HeadPlan::None));
        for n in 0..movie.len() {
            assert!(parse_cues(&movie[..n], seg_start, scale_ns, total).is_empty());
        }
    }

    #[test]
    fn sidx_uses_absolute_box_end_and_skips_non_random_access_segments() {
        for version in [0u32, 1] {
            let mut body = words(&[version << 24, 42, 1000]);
            let (time, gap) = if version == 0 { (1250u64, 32u64) }
                else { (5_000_000_000, 1 << 33) };
            for v in [time, gap] { body.extend(&v.to_be_bytes()[if version == 0 { 4 } else { 0 }..]); }
            body.extend(words(&[3, 200, 1250, 0x9000_0000, 400, 250, 0, 300, 1000, 0x9000_0000]));
            let head = atom(b"styp", b"iso6");
            let sidx = atom(b"sidx", &body);
            let doc = cat(&[head.clone(), sidx.clone()]);
            let first = doc.len() as u64 + gap;
            let total = first + 900;
            let HeadPlan::Index(idx) = parse_head(&doc, total) else { panic!("missing sidx") };
            assert_eq!(idx.bytes, [first, first + 600]);
            assert_eq!(idx.times, [time as f64 / 1000., (time + 1500) as f64 / 1000.]);
            assert_eq!(idx.duration_s, parse_head_duration(&doc));
            let HeadPlan::NeedCues { off, len, seg_start, scale_ns } = parse_head(&doc[..doc.len() - 1], total)
                else { panic!("short sidx") };
            assert_eq!((off, len), (head.len() as u64, sidx.len() as u64));
            assert_eq!(parse_cues(&sidx, seg_start, scale_ns, total).bytes, idx.bytes);
            assert!(matches!(parse_head(&doc, total - 1), HeadPlan::None));
            body[if version == 0 { 24 } else { 32 }] |= 0x80;
            assert!(matches!(parse_head(&atom(b"sidx", &body), total), HeadPlan::None));
        }
    }

    #[test]
    fn fragmented_video_uses_its_own_sidx_after_an_empty_movie_and_audio_index() {
        let track = atom(b"trak", &cat(&[
            atom(b"tkhd", &words(&[0, 0, 0, 42])),
            atom(b"mdia", &atom(b"hdlr", b"\0\0\0\0\0\0\0\0vide")),
        ]));
        let moov = atom(b"moov", &track);
        let audio = atom(b"sidx", &words(&[0, 3, 1000, 0, 40, 1, 200, 500, 0x9000_0000]));
        let video = atom(b"sidx", &words(&[0, 42, 1000, 0, 16, 1, 300, 1500, 0x9000_0000]));
        let doc = cat(&[moov, audio, video]);
        for n in 0..doc.len() {
            assert!(matches!(parse_head(&doc[..n], 10_000), HeadPlan::None));
        }
        let HeadPlan::Index(i) = parse_head(&doc, 10_000) else { panic!("no video sidx") };
        assert_eq!(i.bytes, [doc.len() as u64 + 16]);
        assert_eq!(i.duration_s, Some(1.5));
        assert_eq!(parse_head_duration(&doc), Some(1.5));
    }

    #[test]
    fn mp4_rejects_bad_counts_offsets_and_incomplete_tables_without_a_partial_grid() {
        let good = video_movie(0, false);
        for len in 0..good.len() {
            assert!(!matches!(parse_head(&good[..len], 10_000), HeadPlan::Index(_)));
            let _ = parse_head_duration(&good[..len]);
            let mut mutated = good.clone();
            mutated[len] ^= 0xff;
            if let HeadPlan::Index(index) = parse_head(&mutated, 10_000) {
                assert!(index.times.windows(2).all(|pair| pair[0] < pair[1]));
                assert!(index.bytes.windows(2).all(|pair| pair[0] < pair[1]));
                assert!(index.bytes.iter().all(|&offset| offset < 10_000));
            }
        }
        for kind in [b"stts", b"stsc", b"stss", b"co64", b"ctts"] {
            let mut broken = good.clone();
            let at = broken.windows(4).position(|s| s == kind).unwrap() + 8;
            broken[at..at + 4].copy_from_slice(&u32::MAX.to_be_bytes());
            assert!(matches!(parse_head(&broken, 10_000), HeadPlan::None));
        }
        assert!(matches!(parse_head(&good, 8025), HeadPlan::None));
        for bytes in [b"\0\0\0\x01moov".as_slice(), b"\0\0\0\x03sidx", b"\0\0\0\0mdat"] {
            assert!(matches!(parse_head(bytes, u64::MAX), HeadPlan::None));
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
    fn keyframe_span_starts_at_the_exact_mkv_cluster_and_ends_inside_its_cue_interval() {
        const MIB: u64 = 1 << 20;
        let grid = SeekIndex {
            times: vec![0., 10., 12., 20.],
            bytes: vec![17, 10 * MIB + 17, 11 * MIB + 17, 27 * MIB + 17],
            total: 28 * MIB + 17, duration_s: Some(21.0),
        };
        let start = 10 * MIB + 17;
        for at in [10.0, 10.5, 11.999] {
            assert_eq!(grid.keyframe_span_bytes(at, 500.0, u64::MAX), Some((start, grid.total)), "{at}");
        }
        assert_eq!(grid.keyframe_span_bytes(12.0, 500.0, u64::MAX), Some((11 * MIB + 17, grid.total)));
        // One second of the first interval, then exactly to the next cue.
        assert_eq!(grid.keyframe_span_bytes(10.0, 1.0, u64::MAX), Some((start, start + MIB / 2)));
        assert_eq!(grid.keyframe_span_bytes(10.5, 1.5, u64::MAX), Some((start, start + MIB)));
        // The next interval has four times the bitrate: 2 MiB for its second.
        assert_eq!(grid.keyframe_span_bytes(10.5, 2.5, u64::MAX), Some((start, start + 3 * MIB)));
        // An hour between two cues still costs two seconds, not an hour.
        let sparse = SeekIndex { times: vec![0., 3600.], bytes: vec![0, 3600 * MIB],
            total: 7200 * MIB, duration_s: Some(7200.) };
        assert_eq!(sparse.keyframe_span_bytes(0.0, 2.0, u64::MAX), Some((0, 2 * MIB)));
    }

    #[test]
    fn keyframe_span_never_exceeds_the_byte_cap_or_the_end_of_the_file() {
        const MIB: u64 = 1 << 20;
        let grid = SeekIndex {
            times: vec![0., 10., 12., 20.],
            bytes: vec![17, 10 * MIB + 17, 11 * MIB + 17, 27 * MIB + 17],
            total: 28 * MIB + 17, duration_s: Some(21.0),
        };
        let start = 10 * MIB + 17;
        assert_eq!(grid.keyframe_span_bytes(10.5, 500.0, 4 * MIB), Some((start, start + 4 * MIB)));
        assert_eq!(grid.keyframe_span_bytes(10.5, 1.5, 4 * MIB), Some((start, start + MIB)));
        assert_eq!(grid.keyframe_span_bytes(10.5, 1.5, 1), Some((start, start + 1)));
        assert_eq!(grid.keyframe_span_bytes(20.9, 2.5, 4 * MIB), Some((27 * MIB + 17, grid.total)));
        for tenth in 0..210 {
            for seconds in [0.001, 1.5, 2.0, 30.0] {
                for cap in [1, 4096, 4 * MIB] {
                    let at = f64::from(tenth) / 10.0;
                    let Some((from, end)) = grid.keyframe_span_bytes(at, seconds, cap) else { continue; };
                    assert_eq!(from, grid.snap(at).1);
                    assert!(from < end && end <= grid.total && end - from <= cap, "{at} {seconds} {cap}");
                }
            }
        }
        // A cue beyond a shorter measured length addresses no bytes at all.
        let short = SeekIndex { total: 27 * MIB, ..grid };
        assert_eq!(short.keyframe_span_bytes(20.5, 2.0, 4 * MIB), None);
        assert_eq!(short.keyframe_span_bytes(12.0, 60.0, u64::MAX), Some((11 * MIB + 17, 27 * MIB)));
    }

    #[test]
    fn keyframe_span_addresses_mp4_sync_samples_and_whole_fragments() {
        let base = 5u64 << 30;
        let HeadPlan::Index(movie) = parse_head(&video_movie(base, false), base + 10_000)
            else { panic!("no sync samples") };
        assert_eq!(movie.keyframe_span_bytes(3.25, 0.75, u64::MAX), Some((base + 1021, base + 4027)));
        assert_eq!(movie.keyframe_span_bytes(2.0, 1.0, u64::MAX), Some((base + 1021, base + 3016)));
        assert_eq!(movie.keyframe_span_bytes(2.0, 1.0, 100), Some((base + 1021, base + 1121)));
        assert_eq!(movie.keyframe_span_bytes(5.2, 2.5, u64::MAX), Some((base + 8016, base + 10_000)));
        assert_eq!(movie.keyframe_span_bytes(6.0, 2.0, u64::MAX), None);
        let (init, segment, _) = fragment_fixture();
        let (at, length) = (init.len() as u64, segment.len() as u64);
        let HeadPlan::Index(sidx) = parse_head(&init, at + length) else { panic!("no sidx") };
        assert_eq!(sidx.keyframe_span_bytes(0.0, 0.5, u64::MAX), Some((at, at + length.div_ceil(2))));
        assert_eq!(sidx.keyframe_span_bytes(0.4, 5.0, u64::MAX), Some((at, at + length)));
    }

    #[test]
    fn keyframe_span_uses_the_average_bitrate_only_after_the_last_cue_of_an_unknown_length() {
        let mut grid = SeekIndex { times: vec![0., 2., 4.], bytes: vec![0, 2000, 4000],
            total: 100_000, duration_s: None };
        assert_eq!(grid.keyframe_span_bytes(4.0, 2.0, u64::MAX), Some((4000, 6000)));
        assert_eq!(grid.keyframe_span_bytes(3.0, 3.0, u64::MAX), Some((2000, 6000)));
        assert_eq!(grid.keyframe_span_bytes(1.0, 2.0, u64::MAX), Some((0, 3000)));
        assert_eq!(grid.keyframe_span_bytes(4.0, 2.0, 1500), Some((4000, 5500)));
        assert_eq!(grid.keyframe_span_bytes(4.0, 9999.0, u64::MAX), Some((4000, 100_000)));
        // With a duration, the last interval is a known range again.
        grid.duration_s = Some(8.0);
        assert_eq!(grid.keyframe_span_bytes(4.0, 1.0, u64::MAX), Some((4000, 28_000)));
        // A single cue without a duration has no bitrate. Only the cap is left.
        let single = SeekIndex { times: vec![0.], bytes: vec![64], total: 100_000, duration_s: None };
        assert_eq!(single.keyframe_span_bytes(1.0, 2.0, 5000), Some((64, 5064)));
        assert_eq!(single.keyframe_span_bytes(1.0, 2.0, u64::MAX), Some((64, 100_000)));
    }

    #[test]
    fn keyframe_span_rejects_invalid_times_empty_grids_and_missing_keyframes() {
        let grid = SeekIndex { times: vec![1., 3., 5.], bytes: vec![100, 300, 500], total: 1000,
            duration_s: Some(9.0) };
        assert_eq!(grid.keyframe_span_bytes(1.0, 2.0, 4096), Some((100, 300)));
        for (at, seconds, cap) in [
            (-1.0, 2.0, 4096), (f64::NAN, 2.0, 4096), (f64::INFINITY, 2.0, 4096),
            (3.0, 0.0, 4096), (3.0, -2.0, 4096), (3.0, f64::NAN, 4096), (3.0, f64::INFINITY, 4096),
            (f64::MAX, f64::MAX, 4096), (3.0, 2.0, 0), (9.0, 2.0, 4096), (99.0, 2.0, 4096),
            (0.999, 2.0, 4096),
        ] {
            assert_eq!(grid.keyframe_span_bytes(at, seconds, cap), None, "{at} {seconds} {cap}");
        }
        assert_eq!(SeekIndex::default().keyframe_span_bytes(0.0, 2.0, 4096), None);
        let torn = SeekIndex { bytes: vec![100, 300], ..grid.clone() };
        assert_eq!(torn.keyframe_span_bytes(3.0, 2.0, 4096), None);
        // Interleaving can place a later sync sample at a lower offset.
        let backwards = SeekIndex { bytes: vec![100, 700, 200], ..grid };
        assert_eq!(backwards.keyframe_span_bytes(3.0, 2.0, 4096), None);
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
            let _ = parse_head(&b, 100_000);
            let _ = parse_head_duration(&b);
            let _ = parse_cues(&b, 0, DEFAULT_SCALE_NS, 100_000);
        }
    }
}
