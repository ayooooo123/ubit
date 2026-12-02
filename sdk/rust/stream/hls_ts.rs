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

/// Parsed HLS media playlist mapped into a linear MPEG-TS byte space.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HlsTsPlaylist {
    pub segments: Vec<HlsTsSegment>,
    /// Total virtual byte length when every segment has a known size, or `0` for unbounded streams.
    pub total_size: u64,
}

impl HlsTsPlaylist {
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

/// Parses an HLS master playlist and returns the resolved URL of the highest-bandwidth variant.
pub fn parse_master_best_variant(playlist_url: &str, body: &str) -> Option<String> {
    let mut best: Option<(u64, String)> = None;
    let mut pending_bw: Option<u64> = None;
    for raw_line in body.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        if let Some(rest) = line.strip_prefix("#EXT-X-STREAM-INF:") {
            let bw = rest
                .split(',')
                .find_map(|part| {
                    let trimmed = part.trim();
                    if trimmed.len() >= 10 && trimmed[..10].eq_ignore_ascii_case("BANDWIDTH=") {
                        trimmed[10..].trim().parse::<u64>().ok()
                    } else {
                        None
                    }
                })
                .unwrap_or(0);
            pending_bw = Some(bw);
            continue;
        }
        if line.starts_with('#') {
            continue;
        }
        if let Some(bw) = pending_bw.take() {
            if let Ok(resolved) = resolve_relative_url(playlist_url, line) {
                if best.as_ref().is_none_or(|(b, _)| bw >= *b) {
                    best = Some((bw, resolved));
                }
            }
        }
    }
    best.map(|(_, u)| u)
}

/// Parses an HLS media playlist into contiguous virtual MPEG-TS segments, supporting both
/// `#EXT-X-BYTERANGE:len[@offset]` and Rumble-style `r_range=start-end` query parameters.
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

    for raw_line in body.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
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
        segments.push(HlsTsSegment {
            url: resolved,
            offset,
            size,
            upstream_offset,
        });
        offset = offset.saturating_add(size);
    }

    if segments.is_empty() {
        return Err(HlsTsError::new(
            502,
            "HLS playlist contains no media segments",
        ));
    }
    let total_size = if all_sized { offset } else { 0 };
    Ok(HlsTsPlaylist {
        segments,
        total_size,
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
