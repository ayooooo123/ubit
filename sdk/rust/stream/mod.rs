//! Reusable pure-Rust streaming primitives for external media playback.
//!
//! Provides transport-agnostic building blocks shared by native Rust relays and JS/Bare hosts:
//! - [`audio`]: Default/original audio track scoring & selection (preferring original tracks over
//!   auto-dubbed tracks while preserving muxed MP4 H.264/AAC renditions for Chromecast).
//! - [`virtual_webm`]: Zero-FFmpeg seekable Virtual-WebM layout builder with audio-covering
//!   `CuePoints`, `SimpleBlock`/`BlockGroup` track-number patching, and GoogleVideo `&range=`
//!   query-parameter rewriting.
//! - [`hls_ts`]: Linear HLS-to-MPEG-TS byte-range mapper, 256 KiB LRU block cache (32 blocks /
//!   8 MiB), and 1-block forward prefetch planner.

pub mod audio;
pub mod hls_ts;
pub mod ts_mux;
pub mod virtual_webm;

pub use audio::{
    audio_track_score, audio_track_score_json, pick_preferred_audio, pick_preferred_audio_json,
    select_stream_renditions, AudioTrackInfo, ByteRangeMeta, RenditionKind, StreamFormat,
    StreamRendition,
};
pub use hls_ts::{
    clamp_partial_range, parse_client_range, parse_hls_ts_segments, parse_master_best_variant,
    parse_master_variants, parse_r_range_size, plan_next_prefetch, resolve_relative_url,
    BlockReadPlan, HlsBlockCache, HlsMasterVariant, HlsTsError, HlsTsPlaylist, HlsTsSegment,
    UpstreamSlice, CACHE_BLOCK_SIZE, MAX_CACHE_BLOCKS, MAX_PARTIAL_BYTES,
};
pub use ts_mux::{
    merge_ts_video_and_audio, mpeg2_crc32, parse_id3_transport_timestamp, LiveTsMuxState,
};
pub use virtual_webm::{
    build_range_request_target, build_virtual_webm_layout, encode_id, encode_uint,
    encode_vint_size, parse_cues_points, parse_range_header, parse_webm_init_and_cues,
    patch_audio_cluster_track_number, read_ebml_id, read_ebml_size, Chapter, ParsedRange,
    ParsedWebm, RangeRequestTarget, SegmentKind, VirtualSegment, VirtualWebmError,
    VirtualWebmLayout, WebmCluster, DEFAULT_AUDIO_TRACK_BYTE, MAX_VIDEO_SPAN,
};
