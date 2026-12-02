//! Pure-Rust seekable Virtual-WebM/Matroska layout builder and range-request utilities.
//!
//! Interleaves separate video-only WebM (VP9/AV1) and audio-only WebM (Opus) tracks into one
//! seekable Matroska/WebM virtual byte layout with:
//! - Up-front `SeekHead`, `Info`, `Tracks` (video track 1, audio track 2), optional native
//!   Matroska `Chapters`, and `Cues`
//! - Audio-covering `CuePoints`: each video CuePoint targets the preceding audio cluster's
//!   segment-relative offset so far seeks always land on or before the covering audio cluster
//! - In-place `SimpleBlock` and `BlockGroup/Block` track-number patching (`0x81` -> `0x82`)
//! - GoogleVideo `&range=start-end` query-parameter rewriting for `*.googlevideo.com/videoplayback`

use std::fmt;

use serde::{Deserialize, Serialize};

const ID_EBML: u32 = 0x1a45_dfa3;
const ID_SEGMENT: u32 = 0x1853_8067;
const ID_SEEK_HEAD: u32 = 0x114d_9b74;
const ID_SEEK: u32 = 0x4dbb;
const ID_SEEK_ID: u32 = 0x53ab;
const ID_SEEK_POS: u32 = 0x53ac;
const ID_INFO: u32 = 0x1549_a966;
const ID_TRACKS: u32 = 0x1654_ae6b;
const ID_TRACK_ENTRY: u32 = 0xae;
const ID_TRACK_NUMBER: u32 = 0xd7;
const ID_TRACK_UID: u32 = 0x73c5;
const ID_CUES: u32 = 0x1c53_bb6b;
const ID_CUE_POINT: u32 = 0xbb;
const ID_CUE_TIME: u32 = 0xb3;
const ID_CUE_TRACK_POS: u32 = 0xb7;
const ID_CUE_TRACK: u32 = 0xf7;
const ID_CUE_CLUSTER_POS: u32 = 0xf1;
const ID_CHAPTERS: u32 = 0x1043_a770;
const ID_EDITION_ENTRY: u32 = 0x45b9;
const ID_CHAPTER_ATOM: u32 = 0xb6;
const ID_CHAPTER_UID: u32 = 0x73c4;
const ID_CHAPTER_TIME_START: u32 = 0x91;
const ID_CHAPTER_TIME_END: u32 = 0x92;
const ID_CHAPTER_DISPLAY: u32 = 0x80;
const ID_CHAP_STRING: u32 = 0x85;
const ID_CHAP_LANG: u32 = 0x437c;
const ID_CLUSTER: u32 = 0x1f43_b675;
const ID_BLOCK_GROUP: u32 = 0xa0;
const ID_BLOCK: u32 = 0xa1;
const ID_SIMPLE_BLOCK: u32 = 0xa3;

/// Maximum byte span returned for a single partial HTTP `Range` request (4 MiB).
pub const MAX_VIDEO_SPAN: u64 = 4 * 1024 * 1024;
/// Default VINT-encoded track number byte written into patched audio blocks (track 2).
pub const DEFAULT_AUDIO_TRACK_BYTE: u8 = 0x82;

/// A chapter marker embedded into the virtual Matroska container.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Chapter {
    pub title: String,
    pub start_sec: f64,
    #[serde(default)]
    pub end_sec: Option<f64>,
}

/// Error returned while parsing WebM headers or building a [`VirtualWebmLayout`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VirtualWebmError {
    pub status: u16,
    pub message: String,
}

impl VirtualWebmError {
    pub fn new(status: u16, message: impl Into<String>) -> Self {
        Self {
            status,
            message: message.into(),
        }
    }
}

impl fmt::Display for VirtualWebmError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for VirtualWebmError {}

/// Read an EBML element ID (1..=4 bytes) at `pos`, returning `(id, byte_len)`.
pub fn read_ebml_id(buf: &[u8], pos: usize) -> Option<(u32, usize)> {
    let first = *buf.get(pos)?;
    if first == 0 {
        return None;
    }
    let mut len = 1usize;
    let mut mask = 0x80u8;
    while len <= 4 && (first & mask) == 0 {
        len += 1;
        mask >>= 1;
    }
    if len > 4 || pos + len > buf.len() {
        return None;
    }
    let mut id = 0u32;
    for &b in &buf[pos..pos + len] {
        id = (id << 8) | u32::from(b);
    }
    Some((id, len))
}

/// Read an EBML VINT data size (1..=8 bytes) at `pos`, returning `(size, byte_len)`.
/// `None` size represents EBML's unknown/all-ones size.
pub fn read_ebml_size(buf: &[u8], pos: usize) -> Option<(Option<u64>, usize)> {
    let first = *buf.get(pos)?;
    if first == 0 {
        return None;
    }
    let mut len = 1usize;
    let mut mask = 0x80u8;
    while len <= 8 && (first & mask) == 0 {
        len += 1;
        mask >>= 1;
    }
    if len > 8 || pos + len > buf.len() {
        return None;
    }
    let lead = first & (mask - 1);
    let mut value = u64::from(lead);
    let mut all_ones = lead == (mask - 1);
    for &b in &buf[pos + 1..pos + len] {
        if b != 0xff {
            all_ones = false;
        }
        value = (value << 8) | u64::from(b);
    }
    Some((if all_ones { None } else { Some(value) }, len))
}

/// Encode an EBML element ID as big-endian bytes (1..=4 bytes).
pub fn encode_id(id: u32) -> Vec<u8> {
    if id <= 0xff {
        vec![id as u8]
    } else if id <= 0xffff {
        vec![((id >> 8) & 0xff) as u8, (id & 0xff) as u8]
    } else if id <= 0xff_ffff {
        vec![
            ((id >> 16) & 0xff) as u8,
            ((id >> 8) & 0xff) as u8,
            (id & 0xff) as u8,
        ]
    } else {
        vec![
            ((id >> 24) & 0xff) as u8,
            ((id >> 16) & 0xff) as u8,
            ((id >> 8) & 0xff) as u8,
            (id & 0xff) as u8,
        ]
    }
}

/// Encode an EBML VINT size, optionally padded to `fixed_len` (1..=8 bytes).
pub fn encode_vint_size(value: u64, fixed_len: Option<usize>) -> Vec<u8> {
    let mut len = fixed_len.unwrap_or(1).clamp(1, 8);
    if fixed_len.is_none() {
        while len < 8 && value >= (1u64 << (7 * len)) - 1 {
            len += 1;
        }
    }
    let mut out = vec![0u8; len];
    let mut v = value;
    for b in out.iter_mut().rev() {
        *b = (v & 0xff) as u8;
        v >>= 8;
    }
    out[0] |= 0x80u8 >> (len - 1);
    out
}

/// Encode an EBML unsigned integer in minimal big-endian bytes (at least 1 byte).
pub fn encode_uint(value: u64) -> Vec<u8> {
    if value == 0 {
        return vec![0];
    }
    let mut bytes = Vec::with_capacity(8);
    let mut v = value;
    while v > 0 {
        bytes.push((v & 0xff) as u8);
        v >>= 8;
    }
    bytes.reverse();
    bytes
}

fn read_uint(buf: &[u8], start: usize, end: usize) -> u64 {
    let mut v = 0u64;
    for &b in &buf[start..end] {
        v = v.wrapping_shl(8) | u64::from(b);
    }
    v
}

fn make_elem(id: u32, payload: &[u8], fixed_size_len: Option<usize>) -> Vec<u8> {
    let id_bytes = encode_id(id);
    let sz_bytes = encode_vint_size(payload.len() as u64, fixed_size_len);
    let mut out = Vec::with_capacity(id_bytes.len() + sz_bytes.len() + payload.len());
    out.extend_from_slice(&id_bytes);
    out.extend_from_slice(&sz_bytes);
    out.extend_from_slice(payload);
    out
}

struct ChildElem {
    id: u32,
    start: usize,
    data_start: usize,
    data_end: usize,
    total_end: usize,
}

fn iter_children(buf: &[u8], start: usize, end: usize) -> Vec<ChildElem> {
    let mut out = Vec::new();
    let mut pos = start;
    while pos < end {
        let Some((id, id_len)) = read_ebml_id(buf, pos) else {
            break;
        };
        let Some((Some(sz), sz_len)) = read_ebml_size(buf, pos + id_len) else {
            break;
        };
        let data_start = pos + id_len + sz_len;
        let data_end = end.min(data_start.saturating_add(sz as usize));
        out.push(ChildElem {
            id,
            start: pos,
            data_start,
            data_end,
            total_end: data_end,
        });
        pos = data_end;
    }
    out
}

fn extract_cue_pos(cues_payload: &[u8], start: usize, end: usize) -> Option<u64> {
    for tp in iter_children(cues_payload, start, end) {
        if tp.id == ID_CUE_CLUSTER_POS {
            return Some(read_uint(cues_payload, tp.data_start, tp.data_end));
        }
    }
    None
}

/// Parse `(cue_time, absolute_cluster_offset)` pairs from a `Cues` element payload.
pub fn parse_cues_points(cues_payload: &[u8], segment_data_start: u64) -> Vec<(u64, u64)> {
    let mut cues = Vec::new();
    for cp in iter_children(cues_payload, 0, cues_payload.len()) {
        if cp.id != ID_CUE_POINT {
            continue;
        }
        let mut time = 0u64;
        let mut rel_pos = None;
        for child in iter_children(cues_payload, cp.data_start, cp.data_end) {
            if child.id == ID_CUE_TIME {
                time = read_uint(cues_payload, child.data_start, child.data_end);
            } else if child.id == ID_CUE_TRACK_POS {
                rel_pos = extract_cue_pos(cues_payload, child.data_start, child.data_end);
            }
        }
        if let Some(rel) = rel_pos {
            cues.push((time, segment_data_start.saturating_add(rel)));
        }
    }
    cues
}

/// A cluster span parsed from a single-track WebM `Cues` table.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WebmCluster {
    pub time: u64,
    pub start: u64,
    pub size: u64,
}

/// Parsed initialization elements and cluster table from a WebM stream header.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedWebm {
    pub segment_data_start: u64,
    pub info_payload: Vec<u8>,
    pub track_entry: Vec<u8>,
    pub clusters: Vec<WebmCluster>,
}

/// Parse `Segment`, `Info`, `Tracks`, and `Cues` from a WebM initialization + index buffer.
pub fn parse_webm_init_and_cues(
    buf: &[u8],
    total_bytes: u64,
) -> Result<ParsedWebm, VirtualWebmError> {
    let mut pos = 0usize;
    let mut segment_data_start: Option<u64> = None;
    let mut info_payload: Option<Vec<u8>> = None;
    let mut track_entries: Vec<Vec<u8>> = Vec::new();
    let mut cues_payload: Option<Vec<u8>> = None;

    while pos < buf.len() {
        let Some((id, id_len)) = read_ebml_id(buf, pos) else {
            break;
        };
        let Some((sz_opt, sz_len)) = read_ebml_size(buf, pos + id_len) else {
            break;
        };
        let data_start = pos + id_len + sz_len;
        if id == ID_SEGMENT {
            segment_data_start = Some(data_start as u64);
            let seg_end = match sz_opt {
                Some(sz) => buf.len().min(data_start.saturating_add(sz as usize)),
                None => buf.len(),
            };
            for ch in iter_children(buf, data_start, seg_end) {
                if ch.id == ID_INFO {
                    info_payload = Some(buf[ch.data_start..ch.data_end].to_vec());
                } else if ch.id == ID_TRACKS {
                    track_entries = iter_children(buf, ch.data_start, ch.data_end)
                        .into_iter()
                        .filter(|t| t.id == ID_TRACK_ENTRY)
                        .map(|t| buf[t.data_start..t.data_end].to_vec())
                        .collect();
                } else if ch.id == ID_CUES {
                    cues_payload = Some(buf[ch.data_start..ch.data_end].to_vec());
                }
            }
            break;
        }
        let Some(sz) = sz_opt else {
            break;
        };
        pos = data_start.saturating_add(sz as usize);
    }

    let (Some(seg_start), Some(info), Some(track_entry), Some(cues_raw)) = (
        segment_data_start,
        info_payload,
        track_entries.into_iter().next(),
        cues_payload,
    ) else {
        return Err(VirtualWebmError::new(
            502,
            "Missing EBML Segment, Info, Tracks, or Cues in WebM header",
        ));
    };

    let cues = parse_cues_points(&cues_raw, seg_start);
    if cues.is_empty() {
        return Err(VirtualWebmError::new(
            502,
            "No CuePoints found in WebM Cues",
        ));
    }

    let mut clusters = Vec::with_capacity(cues.len());
    for i in 0..cues.len() {
        let (time, start) = cues[i];
        let end = if i + 1 < cues.len() {
            cues[i + 1].1
        } else {
            total_bytes
        };
        if end > start {
            clusters.push(WebmCluster {
                time,
                start,
                size: end - start,
            });
        }
    }

    Ok(ParsedWebm {
        segment_data_start: seg_start,
        info_payload: info,
        track_entry,
        clusters,
    })
}

fn patch_track_entry_number(entry_payload: &[u8], track_num: u64, uid_bump: u64) -> Vec<u8> {
    let mut rebuilt: Vec<Vec<u8>> = Vec::new();
    let mut saw_num = false;
    for ch in iter_children(entry_payload, 0, entry_payload.len()) {
        if ch.id == ID_TRACK_NUMBER {
            rebuilt.push(make_elem(ID_TRACK_NUMBER, &encode_uint(track_num), None));
            saw_num = true;
        } else if ch.id == ID_TRACK_UID && uid_bump > 0 {
            let uid = read_uint(entry_payload, ch.data_start, ch.data_end).wrapping_add(uid_bump);
            rebuilt.push(make_elem(ID_TRACK_UID, &encode_uint(uid), None));
        } else {
            rebuilt.push(entry_payload[ch.start..ch.total_end].to_vec());
        }
    }
    if !saw_num {
        rebuilt.insert(0, make_elem(ID_TRACK_NUMBER, &encode_uint(track_num), None));
    }
    let flat: Vec<u8> = rebuilt.into_iter().flatten().collect();
    make_elem(ID_TRACK_ENTRY, &flat, None)
}

fn build_ebml_header(doc_type: &str) -> Vec<u8> {
    let mut body = Vec::new();
    body.extend_from_slice(&make_elem(0x4286, &encode_uint(1), None));
    body.extend_from_slice(&make_elem(0x42f7, &encode_uint(1), None));
    body.extend_from_slice(&make_elem(0x42f2, &encode_uint(4), None));
    body.extend_from_slice(&make_elem(0x42f3, &encode_uint(8), None));
    body.extend_from_slice(&make_elem(0x4282, doc_type.as_bytes(), None));
    body.extend_from_slice(&make_elem(0x4287, &encode_uint(4), None));
    body.extend_from_slice(&make_elem(0x4285, &encode_uint(2), None));
    make_elem(ID_EBML, &body, None)
}

fn build_chapters_element(chapters: &[Chapter]) -> Option<Vec<u8>> {
    if chapters.is_empty() {
        return None;
    }
    let mut atoms = Vec::new();
    for (i, ch) in chapters.iter().enumerate() {
        let title = ch.title.trim();
        if title.is_empty() || !ch.start_sec.is_finite() || ch.start_sec < 0.0 {
            continue;
        }
        let mut parts = Vec::new();
        parts.extend_from_slice(&make_elem(
            ID_CHAPTER_UID,
            &encode_uint((i + 1) as u64),
            None,
        ));
        let start_ns = (ch.start_sec * 1_000_000_000.0).round() as u64;
        parts.extend_from_slice(&make_elem(
            ID_CHAPTER_TIME_START,
            &encode_uint(start_ns),
            None,
        ));
        if let Some(end_sec) = ch.end_sec {
            if end_sec.is_finite() && end_sec > ch.start_sec {
                let end_ns = (end_sec * 1_000_000_000.0).round() as u64;
                parts.extend_from_slice(&make_elem(
                    ID_CHAPTER_TIME_END,
                    &encode_uint(end_ns),
                    None,
                ));
            }
        }
        let mut display = Vec::new();
        display.extend_from_slice(&make_elem(ID_CHAP_STRING, title.as_bytes(), None));
        display.extend_from_slice(&make_elem(ID_CHAP_LANG, b"und", None));
        parts.extend_from_slice(&make_elem(ID_CHAPTER_DISPLAY, &display, None));
        atoms.extend_from_slice(&make_elem(ID_CHAPTER_ATOM, &parts, None));
    }
    if atoms.is_empty() {
        None
    } else {
        let edition = make_elem(ID_EDITION_ENTRY, &atoms, None);
        Some(make_elem(ID_CHAPTERS, &edition, None))
    }
}

fn build_cues_element(video_cues: &[(u64, u64)]) -> Vec<u8> {
    let mut body = Vec::new();
    for &(time, rel_pos) in video_cues {
        let mut tp = Vec::new();
        tp.extend_from_slice(&make_elem(ID_CUE_TRACK, &encode_uint(1), None));
        tp.extend_from_slice(&make_elem(ID_CUE_CLUSTER_POS, &encode_uint(rel_pos), None));
        let mut cp = Vec::new();
        cp.extend_from_slice(&make_elem(ID_CUE_TIME, &encode_uint(time), None));
        cp.extend_from_slice(&make_elem(ID_CUE_TRACK_POS, &tp, None));
        body.extend_from_slice(&make_elem(ID_CUE_POINT, &cp, None));
    }
    make_elem(ID_CUES, &body, None)
}

fn build_seek_head(entries: &[(u32, u64)]) -> Vec<u8> {
    let mut body = Vec::new();
    for &(id, pos) in entries {
        let mut seek = Vec::new();
        seek.extend_from_slice(&make_elem(ID_SEEK_ID, &encode_id(id), None));
        seek.extend_from_slice(&make_elem(ID_SEEK_POS, &encode_uint(pos), None));
        body.extend_from_slice(&make_elem(ID_SEEK, &seek, None));
    }
    make_elem(ID_SEEK_HEAD, &body, None)
}

/// Rewrites every track-1 (`0x81`) `SimpleBlock` and `BlockGroup/Block` inside a WebM `Cluster`
/// to `target_track_byte` (default track 2 = [`DEFAULT_AUDIO_TRACK_BYTE`]).
pub fn patch_audio_cluster_track_number(cluster_buf: &[u8], target_track_byte: u8) -> Vec<u8> {
    let mut out = cluster_buf.to_vec();
    let Some((top_id, top_id_len)) = read_ebml_id(&out, 0) else {
        return out;
    };
    if top_id != ID_CLUSTER {
        return out;
    }
    let Some((top_sz_opt, top_sz_len)) = read_ebml_size(&out, top_id_len) else {
        return out;
    };
    let mut pos = top_id_len + top_sz_len;
    let end = match top_sz_opt {
        Some(sz) => out.len().min(pos.saturating_add(sz as usize)),
        None => out.len(),
    };
    while pos < end {
        let Some((id, id_len)) = read_ebml_id(&out, pos) else {
            break;
        };
        let Some((Some(sz), sz_len)) = read_ebml_size(&out, pos + id_len) else {
            break;
        };
        let data_start = pos + id_len + sz_len;
        let data_end = end.min(data_start.saturating_add(sz as usize));
        if id == ID_SIMPLE_BLOCK && data_start < data_end && out[data_start] == 0x81 {
            out[data_start] = target_track_byte;
        } else if id == ID_BLOCK_GROUP {
            for ch in iter_children(&out, data_start, data_end) {
                if ch.id == ID_BLOCK && ch.data_start < ch.data_end && out[ch.data_start] == 0x81 {
                    out[ch.data_start] = target_track_byte;
                }
            }
        }
        pos = data_end;
    }
    out
}

/// Whether a [`VirtualSegment`] originates from the upstream audio or video stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SegmentKind {
    Audio,
    Video,
}

/// One cluster mapped from an upstream byte offset into the interleaved virtual stream.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VirtualSegment {
    pub kind: SegmentKind,
    pub time: u64,
    pub upstream_start: u64,
    pub size: u64,
    pub virt_start: u64,
    pub virt_end: u64,
}

/// Precomputed virtual Matroska/WebM container header and interleaved cluster map.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VirtualWebmLayout {
    pub content_type: &'static str,
    pub header_buf: Vec<u8>,
    pub segments: Vec<VirtualSegment>,
    pub total_bytes: u64,
}

impl VirtualWebmLayout {
    /// Binary-searches for the segment containing `offset` in the virtual byte stream.
    pub fn find_segment_index(&self, offset: u64) -> Option<usize> {
        let mut lo = 0usize;
        let mut hi = self.segments.len();
        while lo < hi {
            let mid = lo + (hi - lo) / 2;
            let seg = &self.segments[mid];
            if offset < seg.virt_start {
                hi = mid;
            } else if offset > seg.virt_end {
                lo = mid + 1;
            } else {
                return Some(mid);
            }
        }
        None
    }
}

/// Build an interleaved seekable Virtual-WebM/Matroska layout from separate video and audio
/// WebM headers.
///
/// Audio and video clusters are interleaved in timestamp order (audio first on equal timestamps).
/// Each video `CuePoint` points to the immediately preceding audio cluster's segment-relative
/// offset (falling back to the video cluster's own offset if no audio precedes it), ensuring far
/// seeks always decode audio covering the sought video keyframe without stalling.
pub fn build_virtual_webm_layout(
    video_parsed: &ParsedWebm,
    audio_parsed: &ParsedWebm,
    chapters: &[Chapter],
) -> Result<VirtualWebmLayout, VirtualWebmError> {
    struct RawChunk {
        kind: SegmentKind,
        time: u64,
        upstream_start: u64,
        size: u64,
    }

    let mut chunks = Vec::with_capacity(video_parsed.clusters.len() + audio_parsed.clusters.len());
    for c in &video_parsed.clusters {
        chunks.push(RawChunk {
            kind: SegmentKind::Video,
            time: c.time,
            upstream_start: c.start,
            size: c.size,
        });
    }
    for c in &audio_parsed.clusters {
        chunks.push(RawChunk {
            kind: SegmentKind::Audio,
            time: c.time,
            upstream_start: c.start,
            size: c.size,
        });
    }
    // Sort by timestamp ascending; audio comes before video on equal timestamps.
    chunks.sort_by(|a, b| {
        a.time.cmp(&b.time).then_with(|| match (a.kind, b.kind) {
            (SegmentKind::Audio, SegmentKind::Video) => std::cmp::Ordering::Less,
            (SegmentKind::Video, SegmentKind::Audio) => std::cmp::Ordering::Greater,
            _ => std::cmp::Ordering::Equal,
        })
    });

    let chapters_el = build_chapters_element(chapters);
    let ebml_el = build_ebml_header(if chapters_el.is_some() {
        "matroska"
    } else {
        "webm"
    });
    let info_el = make_elem(ID_INFO, &video_parsed.info_payload, None);
    let mut tracks_payload = patch_track_entry_number(&video_parsed.track_entry, 1, 0);
    tracks_payload.extend_from_slice(&patch_track_entry_number(&audio_parsed.track_entry, 2, 17));
    let tracks_el = make_elem(ID_TRACKS, &tracks_payload, None);
    let clusters_total_bytes: u64 = chunks.iter().map(|c| c.size).sum();
    let seg_id_buf = encode_id(ID_SEGMENT);

    let mut seek_head_len: u64 = 96;
    let mut cues_len: u64 = (video_parsed.clusters.len() as u64 * 16).max(64);
    let mut header_buf: Option<Vec<u8>> = None;
    let mut segments: Vec<VirtualSegment> = Vec::new();

    for _ in 0..5 {
        let info_rel = seek_head_len;
        let tracks_rel = info_rel + info_el.len() as u64;
        let chapters_rel = tracks_rel + tracks_el.len() as u64;
        let cues_rel = chapters_rel + chapters_el.as_ref().map_or(0, |c| c.len() as u64);
        let clusters_rel = cues_rel + cues_len;

        let mut seek_entries = vec![
            (ID_INFO, info_rel),
            (ID_TRACKS, tracks_rel),
            (ID_CUES, cues_rel),
        ];
        if chapters_el.is_some() {
            seek_entries.push((ID_CHAPTERS, chapters_rel));
        }
        let seek_head_el = build_seek_head(&seek_entries);

        let mut rel_cursor = clusters_rel;
        let mut video_cues = Vec::with_capacity(video_parsed.clusters.len());
        let mut next_segments = Vec::with_capacity(chunks.len());
        let seg_data_offset = ebml_el.len() as u64 + seg_id_buf.len() as u64 + 8;
        let mut last_audio_rel_pos: Option<u64> = None;

        for c in &chunks {
            if c.kind == SegmentKind::Audio {
                last_audio_rel_pos = Some(rel_cursor);
            } else {
                video_cues.push((c.time, last_audio_rel_pos.unwrap_or(rel_cursor)));
            }
            let virt_start = seg_data_offset + rel_cursor;
            next_segments.push(VirtualSegment {
                kind: c.kind,
                time: c.time,
                upstream_start: c.upstream_start,
                size: c.size,
                virt_start,
                virt_end: virt_start + c.size - 1,
            });
            rel_cursor += c.size;
        }

        let cues_el = build_cues_element(&video_cues);
        if seek_head_el.len() as u64 == seek_head_len && cues_el.len() as u64 == cues_len {
            let seg_size_buf = encode_vint_size(clusters_rel + clusters_total_bytes, Some(8));
            let mut parts = Vec::with_capacity(
                ebml_el.len()
                    + seg_id_buf.len()
                    + seg_size_buf.len()
                    + seek_head_el.len()
                    + info_el.len()
                    + tracks_el.len()
                    + chapters_el.as_ref().map_or(0, Vec::len)
                    + cues_el.len(),
            );
            parts.extend_from_slice(&ebml_el);
            parts.extend_from_slice(&seg_id_buf);
            parts.extend_from_slice(&seg_size_buf);
            parts.extend_from_slice(&seek_head_el);
            parts.extend_from_slice(&info_el);
            parts.extend_from_slice(&tracks_el);
            if let Some(ch) = &chapters_el {
                parts.extend_from_slice(ch);
            }
            parts.extend_from_slice(&cues_el);
            header_buf = Some(parts);
            segments = next_segments;
            break;
        }
        seek_head_len = seek_head_el.len() as u64;
        cues_len = cues_el.len() as u64;
    }

    let Some(hdr) = header_buf else {
        return Err(VirtualWebmError::new(
            502,
            "Virtual WebM layout did not converge",
        ));
    };
    let total_bytes = hdr.len() as u64 + clusters_total_bytes;
    Ok(VirtualWebmLayout {
        content_type: if chapters_el.is_some() {
            "video/x-matroska"
        } else {
            "video/webm"
        },
        header_buf: hdr,
        segments,
        total_bytes,
    })
}

/// Parsed HTTP `Range: bytes=...` window for a Virtual-WebM response.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ParsedRange {
    pub start: u64,
    pub end: u64,
    pub partial: bool,
}

/// Parse an optional HTTP `Range` header against `total`, clamping partial responses to
/// [`MAX_VIDEO_SPAN`].
pub fn parse_range_header(raw_header: Option<&str>, total: u64) -> Option<ParsedRange> {
    if total == 0 {
        return None;
    }
    let Some(raw) = raw_header else {
        return Some(ParsedRange {
            start: 0,
            end: total - 1,
            partial: false,
        });
    };
    let trimmed = raw.trim();
    if trimmed.len() < 6 || !trimmed[..6].eq_ignore_ascii_case("bytes=") {
        return None;
    }
    let spec = &trimmed[6..];
    let (start_str, end_str) = spec.split_once('-')?;
    if !start_str.bytes().all(|b| b.is_ascii_digit())
        || !end_str.bytes().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    if start_str.is_empty() && end_str.is_empty() {
        return None;
    }
    if start_str.is_empty() {
        let suffix: u64 = end_str.parse().ok()?;
        if suffix == 0 {
            return None;
        }
        return Some(ParsedRange {
            start: total.saturating_sub(suffix),
            end: total - 1,
            partial: true,
        });
    }
    let start: u64 = start_str.parse().ok()?;
    if start >= total {
        return None;
    }
    let cap_end = (total - 1).min(start.saturating_add(MAX_VIDEO_SPAN - 1));
    let end = if end_str.is_empty() {
        cap_end
    } else {
        let req_end: u64 = end_str.parse().ok()?;
        if req_end < start {
            return None;
        }
        req_end.min(cap_end)
    };
    Some(ParsedRange {
        start,
        end,
        partial: true,
    })
}

/// Target URL and range transport mode computed by [`build_range_request_target`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RangeRequestTarget {
    pub url: String,
    pub use_query_range: bool,
}

/// Rewrites `*.googlevideo.com` `/videoplayback` URLs to slice bytes via `&range=start-end`
/// query parameters instead of an HTTP `Range` header (avoiding GVS 200/throttle behaviour on
/// far seeks). All other URLs are returned unchanged with `use_query_range: false`.
pub fn build_range_request_target(raw_url: &str, start: u64, end: u64) -> RangeRequestTarget {
    let Some((scheme_end, rest)) = split_http_scheme(raw_url) else {
        return RangeRequestTarget {
            url: raw_url.to_owned(),
            use_query_range: false,
        };
    };

    let (without_frag, frag) = match rest.find('#') {
        Some(idx) => (&rest[..idx], Some(&rest[idx..])),
        None => (rest, None),
    };
    let (auth_and_path, query) = match without_frag.find('?') {
        Some(idx) => (&without_frag[..idx], Some(&without_frag[idx + 1..])),
        None => (without_frag, None),
    };
    let (authority, path) = match auth_and_path.find('/') {
        Some(idx) => (&auth_and_path[..idx], &auth_and_path[idx..]),
        None => (auth_and_path, ""),
    };

    let host = extract_hostname(authority);
    let host_lower = host.to_ascii_lowercase();
    if !host_lower.ends_with(".googlevideo.com")
        || host_lower.len() <= ".googlevideo.com".len()
        || !path.contains("/videoplayback")
    {
        return RangeRequestTarget {
            url: raw_url.to_owned(),
            use_query_range: false,
        };
    }

    let range_val = format!("range={start}-{end}");
    let mut new_query = String::new();
    let mut replaced = false;
    if let Some(q) = query {
        for part in q.split('&') {
            if part.is_empty() {
                continue;
            }
            let key = part.split('=').next().unwrap_or("");
            if !new_query.is_empty() {
                new_query.push('&');
            }
            if key == "range" {
                if !replaced {
                    new_query.push_str(&range_val);
                    replaced = true;
                } else {
                    // Drop duplicate trailing `range=` parameter if present.
                    if new_query.ends_with('&') {
                        new_query.pop();
                    }
                }
            } else {
                new_query.push_str(part);
            }
        }
    }
    if !replaced {
        if !new_query.is_empty() {
            new_query.push('&');
        }
        new_query.push_str(&range_val);
    }

    let mut out = String::with_capacity(raw_url.len() + 32);
    out.push_str(&raw_url[..scheme_end]);
    out.push_str(authority);
    out.push_str(path);
    out.push('?');
    out.push_str(&new_query);
    if let Some(f) = frag {
        out.push_str(f);
    }

    RangeRequestTarget {
        url: out,
        use_query_range: true,
    }
}

fn split_http_scheme(url: &str) -> Option<(usize, &str)> {
    if url.len() >= 8 && url[..8].eq_ignore_ascii_case("https://") {
        Some((8, &url[8..]))
    } else if url.len() >= 7 && url[..7].eq_ignore_ascii_case("http://") {
        Some((7, &url[7..]))
    } else {
        None
    }
}

fn extract_hostname(authority: &str) -> &str {
    let host_port = authority
        .rsplit_once('@')
        .map_or(authority, |(_, hp)| hp);
    if let Some(bracketed) = host_port.strip_prefix('[') {
        bracketed.split(']').next().unwrap_or("")
    } else {
        host_port.split(':').next().unwrap_or("")
    }
}
