//! Pure-Rust HLS playlist-to-linear MPEG-TS byte-range mapper, 256 KiB LRU block cache, and
//! 1-block forward prefetch planner.
//!
//! Designed for VOD HLS `.ts` playlists (such as Rumble `chunklist.m3u8` using `r_range=` query
//! parameters or standard `#EXT-X-BYTERANGE` playlists) so players can seek cleanly across a
//! contiguous virtual byte stream with bounded memory (32 × 256 KiB = 8 MiB).

use std::collections::{HashMap, VecDeque};
use std::fmt;

/// Maximum byte span returned for a single partial HTTP `Range` request (4 MiB).
pub const MAX_PARTIAL_BYTES: u64 = 4 * 1024 * 1024;
/// Fixed cache block size (256 KiB).
pub const CACHE_BLOCK_SIZE: usize = 256 * 1024;
/// Default maximum cached blocks (32 blocks = 8 MiB).
pub const MAX_CACHE_BLOCKS: usize = 32;

/// Error returned while parsing an HLS playlist or resolving segment URLs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HlsTsError {
    pub status: u16,
    pub message: String,
}

impl HlsTsError {
    pub fn new(status: u16, message: impl Into<String>) -> Self {
        Self {
            status,
            message: message.into(),
        }
    }
}

impl fmt::Display for HlsTsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for HlsTsError {}

/// A single HLS media segment mapped into the contiguous linear MPEG-TS byte space.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HlsTsSegment {
    pub url: String,
    /// Virtual byte offset where this segment starts in the linear MPEG-TS stream.
    pub offset: u64,
    /// Byte length of this segment (`0` if unsized/unbounded).
    pub size: u64,
    /// Starting byte offset inside the upstream resource (for `#EXT-X-BYTERANGE`).
    pub upstream_offset: u64,
    /// HLS `#EXT-X-MEDIA-SEQUENCE` number for this segment.
    pub media_sequence: u64,
}

/// Upstream fetch slice needed to satisfy part or all of a virtual byte range.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UpstreamSlice {
    pub segment_index: usize,
    pub url: String,
    pub virtual_start: u64,
    pub virtual_end: u64,
    pub upstream_start: u64,
    pub upstream_end: u64,
}

/// One block-aligned read step (plus optional 1-block forward prefetch hint) for serving a
/// client byte range `[start, end]`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BlockReadPlan {
    pub block_idx: u64,
    pub block_start: u64,
    pub block_end: u64,
    pub slice_start: usize,
    pub slice_end: usize,
    pub prefetch_block: Option<u64>,
}

/// A parsed variant from an HLS master playlist (`#EXT-X-STREAM-INF`), including any linked
/// `#EXT-X-MEDIA:TYPE=AUDIO` rendition playlist URL.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HlsMasterVariant {
    pub url: String,
    pub audio_url: Option<String>,
    pub bandwidth: u64,
    pub width: u32,
    pub height: u32,
    pub fps: u32,
}

/// Parsed HLS media playlist mapped into a linear MPEG-TS byte space.
#[derive(Debug, Clone, PartialEq)]
pub struct HlsTsPlaylist {
    pub segments: Vec<HlsTsSegment>,
    /// Total virtual byte length when every segment has a known size and the playlist is VOD, or
    /// `0` for unbounded / live streams.
    pub total_size: u64,
    /// `true` when `#EXT-X-ENDLIST` is absent (live / sliding-window playlist).
    pub is_live: bool,
    /// Playlist `#EXT-X-MEDIA-SEQUENCE` starting sequence number.
    pub media_sequence: u64,
    /// Target segment duration in seconds (`#EXT-X-TARGETDURATION`, default `4.0`).
    pub target_duration_secs: f64,
}

impl HlsTsPlaylist {
    /// Returns the slice of live segments to emit next:
    /// - On initial open (`last_emitted_seq == None`), starts near the live edge (`edge_segments`
    ///   from the end of the playlist) so DVR playlists (e.g. Rumble 2-hour live DVR) start live
    ///   instead of hours behind.
    /// - On subsequent polls, returns only segments whose `media_sequence > last`.
    pub fn next_live_segments(
        &self,
        last_emitted_seq: Option<u64>,
        edge_segments: usize,
    ) -> &[HlsTsSegment] {
        if self.segments.is_empty() {
            return &[];
        }
        match last_emitted_seq {
            None => {
                let keep = edge_segments.max(1);
                let start = self.segments.len().saturating_sub(keep);
                &self.segments[start..]
            }
            Some(last) => {
                let pos = self.segments.partition_point(|s| s.media_sequence <= last);
                &self.segments[pos..]
            }
        }
    }

    /// Recommended poll interval in milliseconds for live playlist refreshes.
    pub fn live_poll_interval_ms(&self) -> u64 {
        let half_ms = (self.target_duration_secs * 500.0).round() as u64;
        half_ms.clamp(1_000, 3_000)
    }
    /// Binary-searches for the segment containing virtual byte `offset`.
    pub fn find_segment_index(&self, offset: u64) -> Option<usize> {
        let mut lo = 0usize;
        let mut hi = self.segments.len();
        while lo < hi {
            let mid = lo + (hi - lo) / 2;
            let seg = &self.segments[mid];
            let seg_end = seg.offset.saturating_add(seg.size);
            if offset < seg.offset {
                hi = mid;
            } else if offset >= seg_end {
                lo = mid + 1;
            } else {
                return Some(mid);
            }
        }
        None
    }

    /// Maps an inclusive virtual byte range `[v_start, v_end]` onto one or more upstream
    /// segment byte ranges.
    pub fn map_virtual_range(&self, v_start: u64, v_end: u64) -> Vec<UpstreamSlice> {
        if self.total_size == 0 || v_start > v_end || v_start >= self.total_size {
            return Vec::new();
        }
        let clamped_end = v_end.min(self.total_size - 1);
        let Some(mut idx) = self.find_segment_index(v_start) else {
            return Vec::new();
        };
        let mut out = Vec::new();
        while idx < self.segments.len() {
            let seg = &self.segments[idx];
            if seg.offset > clamped_end {
                break;
            }
            if seg.size == 0 {
                idx += 1;
                continue;
            }
            let seg_start = v_start.saturating_sub(seg.offset);
            let seg_end = (seg.size - 1).min(clamped_end - seg.offset);
            out.push(UpstreamSlice {
                segment_index: idx,
                url: seg.url.clone(),
                virtual_start: seg.offset + seg_start,
                virtual_end: seg.offset + seg_end,
                upstream_start: seg.upstream_offset.saturating_add(seg_start),
                upstream_end: seg.upstream_offset.saturating_add(seg_end),
            });
            idx += 1;
        }
        out
    }

    /// Computes the inclusive virtual byte span `[b_start, b_end]` for cache block `block_idx`.
    pub fn block_range(&self, block_idx: u64, block_size: usize) -> Option<(u64, u64)> {
        if self.total_size == 0 || block_size == 0 {
            return None;
        }
        let bs = block_size as u64;
        let b_start = block_idx.checked_mul(bs)?;
        if b_start >= self.total_size {
            return None;
        }
        let b_end = (self.total_size - 1).min(b_start.saturating_add(bs - 1));
        Some((b_start, b_end))
    }

    /// Plans the sequence of block reads (with 1-block forward prefetch hints) required to serve
    /// the inclusive virtual byte range `[start, end]`.
    pub fn plan_reads(
        &self,
        start: u64,
        end: u64,
        block_size: usize,
        is_cached_or_in_flight: impl Fn(u64) -> bool,
    ) -> Vec<BlockReadPlan> {
        if self.total_size == 0 || block_size == 0 || start > end || start >= self.total_size {
            return Vec::new();
        }
        let clamped_end = end.min(self.total_size - 1);
        let bs = block_size as u64;
        let mut cursor = start;
        let mut plans = Vec::new();
        while cursor <= clamped_end {
            let block_idx = cursor / bs;
            let block_start = block_idx * bs;
            let block_end = (self.total_size - 1).min(block_start + bs - 1);
            let slice_start = (cursor - block_start) as usize;
            let slice_end = (clamped_end.min(block_end) - block_start) as usize;
            let prefetch_block = plan_next_prefetch(
                block_idx,
                start,
                clamped_end,
                self.total_size,
                block_size,
                &is_cached_or_in_flight,
            );
            plans.push(BlockReadPlan {
                block_idx,
                block_start,
                block_end,
                slice_start,
                slice_end,
                prefetch_block,
            });
            cursor = block_end.saturating_add(1);
        }
        plans
    }
}

/// Computes the 1-block forward prefetch target (`block_idx + 1`) when reading `block_idx` for a
/// client range `[req_start, req_end]`.
///
/// Prefetches only when:
/// - the next block starts before `total_size`,
/// - the client requested at least one full `block_size` window (avoids prefetch churn on tiny
///   probing reads), and
/// - `block_idx + 1` is neither cached nor already in flight.
pub fn plan_next_prefetch(
    block_idx: u64,
    req_start: u64,
    req_end: u64,
    total_size: u64,
    block_size: usize,
    is_cached_or_in_flight: impl Fn(u64) -> bool,
) -> Option<u64> {
    if block_size == 0 || req_end < req_start {
        return None;
    }
    let bs = block_size as u64;
    let req_len = req_end - req_start + 1;
    if req_len < bs {
        return None;
    }
    let next_idx = block_idx.checked_add(1)?;
    let next_start = next_idx.checked_mul(bs)?;
    if next_start >= total_size {
        return None;
    }
    if is_cached_or_in_flight(next_idx) {
        return None;
    }
    Some(next_idx)
}

/// Bounded LRU block cache for linear HLS-TS virtual blocks (default: 32 × 256 KiB = 8 MiB).
#[derive(Debug, Clone)]
pub struct HlsBlockCache {
    max_blocks: usize,
    order: VecDeque<u64>,
    entries: HashMap<u64, Vec<u8>>,
    total_bytes: usize,
}

impl Default for HlsBlockCache {
    fn default() -> Self {
        Self::new(MAX_CACHE_BLOCKS)
    }
}

impl HlsBlockCache {
    /// Creates an LRU block cache holding at most `max_blocks` blocks.
    pub fn new(max_blocks: usize) -> Self {
        Self {
            max_blocks,
            order: VecDeque::with_capacity(max_blocks),
            entries: HashMap::with_capacity(max_blocks),
            total_bytes: 0,
        }
    }

    pub fn capacity(&self) -> usize {
        self.max_blocks
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn total_bytes(&self) -> usize {
        self.total_bytes
    }

    pub fn contains(&self, block_idx: u64) -> bool {
        self.entries.contains_key(&block_idx)
    }

    /// Reads a cached block without updating LRU recency.
    pub fn peek(&self, block_idx: u64) -> Option<&[u8]> {
        self.entries.get(&block_idx).map(Vec::as_slice)
    }

    /// Reads a cached block and promotes it to most-recently-used.
    pub fn get(&mut self, block_idx: u64) -> Option<&[u8]> {
        if !self.entries.contains_key(&block_idx) {
            return None;
        }
        self.touch(block_idx);
        self.entries.get(&block_idx).map(Vec::as_slice)
    }

    /// Inserts or replaces a block at most-recently-used position, evicting the least-recently-used
    /// block when over capacity. Returns the evicted block index, if any.
    pub fn insert(&mut self, block_idx: u64, data: Vec<u8>) -> Option<u64> {
        if self.max_blocks == 0 {
            return None;
        }
        let new_len = data.len();
        if let Some(prev) = self.entries.insert(block_idx, data) {
            self.total_bytes = self.total_bytes.saturating_sub(prev.len()) + new_len;
            self.touch(block_idx);
            return None;
        }
        self.total_bytes += new_len;
        self.order.push_back(block_idx);
        if self.entries.len() > self.max_blocks {
            if let Some(evicted) = self.order.pop_front() {
                if let Some(old) = self.entries.remove(&evicted) {
                    self.total_bytes = self.total_bytes.saturating_sub(old.len());
                }
                return Some(evicted);
            }
        }
        None
    }

    pub fn clear(&mut self) {
        self.order.clear();
        self.entries.clear();
        self.total_bytes = 0;
    }

    fn touch(&mut self, block_idx: u64) {
        if let Some(pos) = self.order.iter().position(|&k| k == block_idx) {
            self.order.remove(pos);
        }
        self.order.push_back(block_idx);
    }
}

/// Extracts the inclusive byte length from a segment URL's `r_range=start-end` query parameter
/// (used by Rumble HLS VOD playlists).
pub fn parse_r_range_size(seg_url: &str) -> Option<u64> {
    let without_frag = seg_url.split('#').next()?;
    let query = without_frag.split_once('?')?.1;
    for pair in query.split('&') {
        let (k, v) = pair.split_once('=')?;
        if k == "r_range" {
            let (s, e) = v.split_once('-')?;
            let start = s.trim().parse::<u64>().ok()?;
            let end = e.trim().parse::<u64>().ok()?;
            if end >= start {
                return Some(end - start + 1);
            }
        }
    }
    None
}

/// Resolves an HLS playlist reference (absolute, scheme-relative, root-relative, query-only, or
/// path-relative) against `base_url`.
pub fn resolve_relative_url(base_url: &str, reference: &str) -> Result<String, HlsTsError> {
    let reference = reference.trim();
    if reference.is_empty() {
        return Err(HlsTsError::new(502, "Empty HLS URL reference"));
    }
    if has_http_scheme(reference) {
        return Ok(reference.to_owned());
    }
    let (scheme, rest) = split_scheme(base_url)
        .ok_or_else(|| HlsTsError::new(502, "Invalid HLS playlist URL"))?;
    if reference.starts_with("//") {
        return Ok(format!("{scheme}:{reference}"));
    }
    let without_frag = rest.split('#').next().unwrap_or(rest);
    let (auth_and_path, _) = without_frag
        .split_once('?')
        .unwrap_or((without_frag, ""));
    let (authority, base_path) = match auth_and_path.find('/') {
        Some(idx) => (&auth_and_path[..idx], &auth_and_path[idx..]),
        None => (auth_and_path, "/"),
    };
    if authority.is_empty() {
        return Err(HlsTsError::new(502, "Invalid HLS playlist URL"));
    }
    if reference.starts_with('/') {
        let (ref_path, ref_tail) = split_path_and_tail(reference);
        let norm = normalize_dot_segments(ref_path);
        return Ok(format!("{scheme}://{authority}{norm}{ref_tail}"));
    }
    if reference.starts_with('?') {
        return Ok(format!("{scheme}://{authority}{base_path}{reference}"));
    }
    if reference.starts_with('#') {
        return Ok(format!("{scheme}://{authority}{base_path}{reference}"));
    }
    let dir = match base_path.rfind('/') {
        Some(idx) => &base_path[..=idx],
        None => "/",
    };
    let (ref_path, ref_tail) = split_path_and_tail(reference);
    let joined = format!("{dir}{ref_path}");
    let norm = normalize_dot_segments(&joined);
    Ok(format!("{scheme}://{authority}{norm}{ref_tail}"))
}

/// Parses an HLS master playlist into variant renditions, resolving any `#EXT-X-MEDIA:TYPE=AUDIO`
/// group URIs onto matching `#EXT-X-STREAM-INF` entries.
pub fn parse_master_variants(playlist_url: &str, body: &str) -> Vec<HlsMasterVariant> {
    let mut audio_groups: HashMap<String, String> = HashMap::new();
    for raw_line in body.lines() {
        let line = raw_line.trim();
        if let Some(rest) = line.strip_prefix("#EXT-X-MEDIA:") {
            let attrs = parse_hls_attributes(rest);
            if attrs.get("TYPE").map(String::as_str) == Some("AUDIO") {
                if let (Some(gid), Some(uri)) = (attrs.get("GROUP-ID"), attrs.get("URI")) {
                    if let Ok(resolved) = resolve_relative_url(playlist_url, uri) {
                        if !audio_groups.contains_key(gid)
                            || attrs.get("DEFAULT").map(String::as_str) == Some("YES")
                        {
                            audio_groups.insert(gid.clone(), resolved);
                        }
                    }
                }
            }
        }
    }

    let mut variants = Vec::new();
    let mut pending: Option<(u64, u32, u32, u32, Option<String>)> = None;
    for raw_line in body.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        if let Some(rest) = line.strip_prefix("#EXT-X-STREAM-INF:") {
            let attrs = parse_hls_attributes(rest);
            let bw = attrs
                .get("AVERAGE-BANDWIDTH")
                .or_else(|| attrs.get("BANDWIDTH"))
                .and_then(|v| v.parse::<u64>().ok())
                .unwrap_or(0);
            let (width, height) = attrs
                .get("RESOLUTION")
                .and_then(|r| r.split_once(['x', 'X']))
                .map(|(w, h)| (w.parse::<u32>().unwrap_or(0), h.parse::<u32>().unwrap_or(0)))
                .unwrap_or((0, 0));
            let fps = attrs
                .get("FRAME-RATE")
                .and_then(|v| v.parse::<f64>().ok())
                .map(|f| f.round().max(0.0) as u32)
                .unwrap_or(0);
            let audio_url = attrs
                .get("AUDIO")
                .and_then(|gid| audio_groups.get(gid))
                .cloned();
            pending = Some((bw, width, height, fps, audio_url));
            continue;
        }
        if line.starts_with('#') {
            continue;
        }
        if let Some((bandwidth, width, height, fps, audio_url)) = pending.take() {
            if let Ok(url) = resolve_relative_url(playlist_url, line) {
                variants.push(HlsMasterVariant {
                    url,
                    audio_url,
                    bandwidth,
                    width,
                    height,
                    fps,
                });
            }
        }
    }
    variants
}

fn parse_hls_attributes(raw: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    let bytes = raw.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        while i < bytes.len() && (bytes[i] == b',' || bytes[i].is_ascii_whitespace()) {
            i += 1;
        }
        let k_start = i;
        while i < bytes.len() && bytes[i] != b'=' {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        let key = raw[k_start..i].trim().to_ascii_uppercase();
        i += 1; // skip '='
        let val = if i < bytes.len() && bytes[i] == b'"' {
            i += 1;
            let v_start = i;
            while i < bytes.len() && bytes[i] != b'"' {
                i += 1;
            }
            let s = raw[v_start..i].to_owned();
            if i < bytes.len() && bytes[i] == b'"' {
                i += 1;
            }
            s
        } else {
            let v_start = i;
            while i < bytes.len() && bytes[i] != b',' {
                i += 1;
            }
            raw[v_start..i].trim().to_owned()
        };
        if !key.is_empty() {
            out.insert(key, val);
        }
    }
    out
}

/// Parses an HLS master playlist and returns the resolved URL of the highest-bandwidth variant.
pub fn parse_master_best_variant(playlist_url: &str, body: &str) -> Option<String> {
    let mut best: Option<(u64, String)> = None;
    for v in parse_master_variants(playlist_url, body) {
        if best.as_ref().is_none_or(|(b, _)| v.bandwidth >= *b) {
            best = Some((v.bandwidth, v.url));
        }
    }
    best.map(|(_, u)| u)
}

/// Parses an HLS media playlist into contiguous virtual MPEG-TS segments, supporting both
/// `#EXT-X-BYTERANGE:len[@offset]` and Rumble-style `r_range=start-end` query parameters, as well
/// as live sliding-window metadata (`#EXT-X-ENDLIST`, `#EXT-X-MEDIA-SEQUENCE`,
/// `#EXT-X-TARGETDURATION`).
pub fn parse_hls_ts_segments(
    playlist_url: &str,
    body: &str,
) -> Result<HlsTsPlaylist, HlsTsError> {
    // Validate base URL upfront.
    if split_scheme(playlist_url).is_none() {
        return Err(HlsTsError::new(502, "Invalid HLS playlist URL"));
    }
    let mut segments = Vec::new();
    let mut offset = 0u64;
    let mut all_sized = true;
    let mut pending_byterange: Option<(u64, Option<u64>)> = None;
    let mut next_br_offset = 0u64;
    let mut has_endlist = false;
    let mut media_sequence = 0u64;
    let mut target_duration_secs = 4.0f64;

    for raw_line in body.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        if line == "#EXT-X-ENDLIST" || line.starts_with("#EXT-X-ENDLIST:") {
            has_endlist = true;
            continue;
        }
        if let Some(rest) = line.strip_prefix("#EXT-X-MEDIA-SEQUENCE:") {
            if let Ok(seq) = rest.trim().parse::<u64>() {
                media_sequence = seq;
            }
            continue;
        }
        if let Some(rest) = line.strip_prefix("#EXT-X-TARGETDURATION:") {
            if let Ok(td) = rest.trim().parse::<f64>() {
                if td.is_finite() && td > 0.0 {
                    target_duration_secs = td;
                }
            }
            continue;
        }
        if let Some(rest) = line.strip_prefix("#EXT-X-BYTERANGE:") {
            let mut parts = rest.trim().split('@');
            if let Some(len) = parts
                .next()
                .and_then(|s| s.parse::<u64>().ok())
                .filter(|&v| v > 0)
            {
                let explicit_off = parts.next().and_then(|s| s.parse::<u64>().ok());
                pending_byterange = Some((len, explicit_off));
            }
            continue;
        }
        if line.starts_with('#') {
            continue;
        }
        let resolved = resolve_relative_url(playlist_url, line)?;
        let (size, upstream_offset) = if let Some((len, explicit_off)) = pending_byterange.take() {
            let up_off = explicit_off.unwrap_or(next_br_offset);
            next_br_offset = up_off.saturating_add(len);
            (len, up_off)
        } else if let Some(len) = parse_r_range_size(&resolved) {
            (len, 0)
        } else {
            all_sized = false;
            (0, 0)
        };
        let seg_seq = media_sequence.saturating_add(segments.len() as u64);
        segments.push(HlsTsSegment {
            url: resolved,
            offset,
            size,
            upstream_offset,
            media_sequence: seg_seq,
        });
        offset = offset.saturating_add(size);
    }

    if segments.is_empty() {
        return Err(HlsTsError::new(
            502,
            "HLS playlist contains no media segments",
        ));
    }
    let is_live = !has_endlist && !all_sized;
    let total_size = if all_sized { offset } else { 0 };
    Ok(HlsTsPlaylist {
        segments,
        total_size,
        is_live,
        media_sequence,
        target_duration_secs,
    })
}

/// Parses an HTTP `Range: bytes=...` header into an inclusive `(start, end)` pair against `total`.
pub fn parse_client_range(header: &str, total: u64) -> Option<(u64, u64)> {
    if total == 0 {
        return None;
    }
    let trimmed = header.trim();
    if trimmed.len() < 6 || !trimmed[..6].eq_ignore_ascii_case("bytes=") {
        return None;
    }
    let spec = trimmed[6..].split(',').next()?.trim();
    let (s_str, e_str) = spec.split_once('-')?;
    let s_str = s_str.trim();
    let e_str = e_str.trim();
    if s_str.is_empty() && e_str.is_empty() {
        return None;
    }
    if s_str.is_empty() {
        let suffix = e_str.parse::<u64>().ok()?;
        if suffix == 0 {
            return None;
        }
        return Some((total.saturating_sub(suffix), total - 1));
    }
    let start = s_str.parse::<u64>().ok()?;
    if start >= total {
        return None;
    }
    let end = if e_str.is_empty() {
        total - 1
    } else {
        e_str.parse::<u64>().ok()?.min(total - 1)
    };
    (end >= start).then_some((start, end))
}

/// Clamps an inclusive partial byte range `[start, end]` to at most `max_span` bytes (typically
/// [`MAX_PARTIAL_BYTES`]) and within `total - 1`.
pub fn clamp_partial_range(start: u64, end: u64, total: u64, max_span: u64) -> (u64, u64) {
    if total == 0 || max_span == 0 {
        return (start, end);
    }
    let capped = end
        .min(start.saturating_add(max_span - 1))
        .min(total - 1);
    (start, capped)
}

fn has_http_scheme(url: &str) -> bool {
    (url.len() >= 8 && url[..8].eq_ignore_ascii_case("https://"))
        || (url.len() >= 7 && url[..7].eq_ignore_ascii_case("http://"))
}

fn split_scheme(url: &str) -> Option<(&str, &str)> {
    if url.len() >= 8 && url[..8].eq_ignore_ascii_case("https://") {
        Some((&url[..5], &url[8..]))
    } else if url.len() >= 7 && url[..7].eq_ignore_ascii_case("http://") {
        Some((&url[..4], &url[7..]))
    } else {
        None
    }
}

fn split_path_and_tail(reference: &str) -> (&str, &str) {
    match reference.find(['?', '#']) {
        Some(idx) => (&reference[..idx], &reference[idx..]),
        None => (reference, ""),
    }
}

fn normalize_dot_segments(path: &str) -> String {
    let trailing_slash = path.ends_with('/') || path.ends_with("/.") || path.ends_with("/..");
    let mut stack: Vec<&str> = Vec::new();
    for seg in path.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                stack.pop();
            }
            other => stack.push(other),
        }
    }
    let mut out = String::from("/");
    out.push_str(&stack.join("/"));
    if trailing_slash && !out.ends_with('/') {
        out.push('/');
    }
    out
}
