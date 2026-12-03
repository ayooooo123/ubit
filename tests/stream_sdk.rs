use std::collections::HashSet;

use serde_json::json;
use ubit::stream::audio::{
    audio_track_score, audio_track_score_json, pick_preferred_audio, pick_preferred_audio_json,
    select_stream_renditions, AudioTrackInfo, RenditionKind, StreamFormat,
};
use ubit::stream::hls_ts::{
    clamp_partial_range, parse_client_range, parse_hls_ts_segments, parse_master_best_variant,
    parse_r_range_size, plan_next_prefetch, resolve_relative_url, HlsBlockCache, CACHE_BLOCK_SIZE,
    MAX_CACHE_BLOCKS, MAX_PARTIAL_BYTES,
};
use ubit::stream::virtual_webm::{
    build_range_request_target, build_virtual_webm_layout, encode_id, encode_uint,
    encode_vint_size, parse_cues_points, parse_range_header, parse_webm_init_and_cues,
    patch_audio_cluster_track_number, read_ebml_id, read_ebml_size, Chapter, SegmentKind,
    DEFAULT_AUDIO_TRACK_BYTE, MAX_VIDEO_SPAN,
};

// ---------------------------------------------------------------------------
// EBML test fixture helpers
// ---------------------------------------------------------------------------

fn ebml_elem(id: u32, payload: &[u8]) -> Vec<u8> {
    let mut out = encode_id(id);
    out.extend_from_slice(&encode_vint_size(payload.len() as u64, None));
    out.extend_from_slice(payload);
    out
}

fn build_synthetic_webm(
    track_uid: u64,
    codec_id: &str,
    cluster_specs: &[(u64, u64)], // (time_ms, cluster_size_bytes)
) -> (Vec<u8>, u64) {
    // EBML header
    let mut ebml_body = Vec::new();
    ebml_body.extend_from_slice(&ebml_elem(0x4286, &encode_uint(1)));
    ebml_body.extend_from_slice(&ebml_elem(0x4282, b"webm"));
    let ebml = ebml_elem(0x1a45_dfa3, &ebml_body);

    // Info: TimestampScale = 1_000_000 (1 ms)
    let info = ebml_elem(0x1549_a966, &ebml_elem(0x2ad7b1, &encode_uint(1_000_000)));

    // Tracks: single TrackEntry (TrackNumber=1, TrackUID, CodecID)
    let mut te_body = Vec::new();
    te_body.extend_from_slice(&ebml_elem(0xd7, &encode_uint(1)));
    te_body.extend_from_slice(&ebml_elem(0x73c5, &encode_uint(track_uid)));
    te_body.extend_from_slice(&ebml_elem(0x86, codec_id.as_bytes()));
    let tracks = ebml_elem(0x1654_ae6b, &ebml_elem(0xae, &te_body));

    // Converge Cues size so CueClusterPosition offsets match post-Cues cluster layout.
    let mut cues_len = 64u64;
    let mut cues_el = Vec::new();
    let mut total_cluster_bytes = 0u64;
    for _ in 0..5 {
        let clusters_rel = info.len() as u64 + tracks.len() as u64 + cues_len;
        let mut cursor = clusters_rel;
        let mut cues_body = Vec::new();
        total_cluster_bytes = 0;
        for &(time, size) in cluster_specs {
            let mut tp = Vec::new();
            tp.extend_from_slice(&ebml_elem(0xf7, &encode_uint(1)));
            tp.extend_from_slice(&ebml_elem(0xf1, &encode_uint(cursor)));
            let mut cp = Vec::new();
            cp.extend_from_slice(&ebml_elem(0xb3, &encode_uint(time)));
            cp.extend_from_slice(&ebml_elem(0xb7, &tp));
            cues_body.extend_from_slice(&ebml_elem(0xbb, &cp));
            cursor += size;
            total_cluster_bytes += size;
        }
        cues_el = ebml_elem(0x1c53_bb6b, &cues_body);
        if cues_el.len() as u64 == cues_len {
            break;
        }
        cues_len = cues_el.len() as u64;
    }

    let seg_payload_total =
        info.len() as u64 + tracks.len() as u64 + cues_el.len() as u64 + total_cluster_bytes;
    let mut init_buf = Vec::new();
    init_buf.extend_from_slice(&ebml);
    init_buf.extend_from_slice(&encode_id(0x1853_8067));
    init_buf.extend_from_slice(&encode_vint_size(seg_payload_total, Some(8)));
    let seg_data_start = init_buf.len() as u64;
    init_buf.extend_from_slice(&info);
    init_buf.extend_from_slice(&tracks);
    init_buf.extend_from_slice(&cues_el);

    let total_file_bytes = seg_data_start + seg_payload_total;
    (init_buf, total_file_bytes)
}

fn extract_header_cues(header_buf: &[u8]) -> (u64, Vec<(u64, u64)>) {
    let mut pos = 0usize;
    while pos < header_buf.len() {
        let (id, id_len) = read_ebml_id(header_buf, pos).expect("ebml id");
        let (sz_opt, sz_len) = read_ebml_size(header_buf, pos + id_len).expect("ebml size");
        let data_start = pos + id_len + sz_len;
        if id == 0x1853_8067 {
            let mut child_pos = data_start;
            while child_pos < header_buf.len() {
                let (cid, cid_len) = read_ebml_id(header_buf, child_pos).expect("child id");
                let (Some(csz), csz_len) =
                    read_ebml_size(header_buf, child_pos + cid_len).expect("child size")
                else {
                    break;
                };
                let cdata = child_pos + cid_len + csz_len;
                let cend = cdata + csz as usize;
                if cid == 0x1c53_bb6b {
                    return (
                        data_start as u64,
                        parse_cues_points(&header_buf[cdata..cend], data_start as u64),
                    );
                }
                child_pos = cend;
            }
            panic!("Cues element not found in Virtual-WebM header");
        }
        pos = data_start + sz_opt.expect("finite ebml header") as usize;
    }
    panic!("Segment element not found in Virtual-WebM header");
}

// ---------------------------------------------------------------------------
// 1. Default/original audio track selection & Chromecast MP4 preservation
// ---------------------------------------------------------------------------

#[test]
fn prefers_default_and_original_audio_over_higher_bitrate_auto_dubbed() {
    let dubbed_es = StreamFormat {
        id: "251".to_owned(),
        url: "https://cdn.example/es-dub.webm".to_owned(),
        ext: "webm".to_owned(),
        acodec: Some("opus".to_owned()),
        vcodec: Some("none".to_owned()),
        bitrate: Some(160_000),
        language: Some("es".to_owned()),
        audio_track: Some(AudioTrackInfo {
            id: Some("es.3".to_owned()),
            display_name: Some("Spanish (auto-dubbed)".to_owned()),
            audio_is_default: Some(false),
        }),
        ..Default::default()
    };
    let descriptive_en = StreamFormat {
        id: "251".to_owned(),
        url: "https://cdn.example/en-desc.webm".to_owned(),
        ext: "webm".to_owned(),
        acodec: Some("opus".to_owned()),
        vcodec: Some("none".to_owned()),
        bitrate: Some(150_000),
        language: Some("en".to_owned()),
        audio_track: Some(AudioTrackInfo {
            id: Some("en.2".to_owned()),
            display_name: Some("English descriptive".to_owned()),
            audio_is_default: Some(false),
        }),
        ..Default::default()
    };
    let original_ja = StreamFormat {
        id: "251".to_owned(),
        url: "https://cdn.example/ja-orig.webm".to_owned(),
        ext: "webm".to_owned(),
        acodec: Some("opus".to_owned()),
        vcodec: Some("none".to_owned()),
        bitrate: Some(128_000),
        language: Some("ja".to_owned()),
        audio_track: Some(AudioTrackInfo {
            id: Some("ja.4".to_owned()),
            display_name: Some("Japanese original".to_owned()),
            audio_is_default: Some(true),
        }),
        ..Default::default()
    };

    assert!(original_ja.effective_audio_is_default() == Some(true));
    assert!(original_ja.effective_is_original());
    assert!(!dubbed_es.effective_is_original());
    assert!(!descriptive_en.effective_is_original());

    assert!(audio_track_score(&original_ja) > audio_track_score(&dubbed_es));
    assert!(audio_track_score(&original_ja) > audio_track_score(&descriptive_en));

    let candidates = [dubbed_es, descriptive_en, original_ja];
    let picked = pick_preferred_audio(&candidates).expect("must select a track");
    assert_eq!(picked.url, "https://cdn.example/ja-orig.webm");
}

#[test]
fn audio_metadata_parses_camel_case_snake_case_and_json_helpers() {
    let raw_list = vec![
        json!({
            "itag": 140,
            "url": "https://cdn.example/fr-dub.m4a",
            "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"",
            "averageBitrate": 135000,
            "audio_is_default": false,
            "is_original": false,
            "formatNote": "French (auto-dubbed)",
            "language": "fr"
        }),
        json!({
            "id": "140",
            "url": "https://cdn.example/en-orig.m4a",
            "ext": "m4a",
            "bitrate": 128000,
            "audioIsDefault": true,
            "isOriginal": true,
            "audioTrack": {
                "id": "en.4",
                "displayName": "English original",
                "audioIsDefault": true
            }
        }),
    ];

    assert!(audio_track_score_json(&raw_list[1]) > audio_track_score_json(&raw_list[0]));
    let picked = pick_preferred_audio_json(&raw_list).expect("json pick");
    assert_eq!(picked["url"], "https://cdn.example/en-orig.m4a");

    let snake: StreamFormat = serde_json::from_value(json!({
        "id": "251",
        "url": "https://cdn.example/orig.webm",
        "audio_is_default": true,
        "is_original": true
    }))
    .expect("snake_case deserialization");
    assert_eq!(snake.effective_audio_is_default(), Some(true));
    assert!(snake.effective_is_original());
}

#[test]
fn select_stream_renditions_prefers_original_audio_and_preserves_chromecast_mp4() {
    let formats: Vec<StreamFormat> = serde_json::from_value(json!([
        {
            "id": "timeline-0",
            "url": "https://cdn.example/storyboard.jpg",
            "ext": "jpg",
            "vcodec": "none",
            "acodec": "none"
        },
        {
            "id": "248",
            "url": "https://rr1.googlevideo.com/videoplayback?itag=248",
            "ext": "webm",
            "vcodec": "vp9",
            "acodec": "none",
            "height": 1080,
            "fps": 30,
            "filesize": 20000000,
            "indexRange": { "start": "600", "end": "1800" }
        },
        {
            "id": "243",
            "url": "https://rr1.googlevideo.com/videoplayback?itag=243",
            "ext": "webm",
            "vcodec": "vp9",
            "acodec": "none",
            "height": 360,
            "fps": 30,
            "filesize": 5000000,
            "indexRange": { "start": "500", "end": "1400" }
        },
        {
            "id": "18",
            "url": "https://rr1.googlevideo.com/videoplayback?itag=18",
            "ext": "mp4",
            "vcodec": "avc1.42001E",
            "acodec": "mp4a.40.2",
            "height": 360,
            "fps": 30,
            "filesize": 7000000
        },
        {
            "id": "251",
            "url": "https://rr1.googlevideo.com/videoplayback?itag=251&lang=es",
            "ext": "webm",
            "vcodec": "none",
            "acodec": "opus",
            "bitrate": 160000,
            "filesize": 3200000,
            "audioTrack": { "id": "es.3", "displayName": "Spanish (auto-dubbed)", "audioIsDefault": false }
        },
        {
            "id": "251",
            "url": "https://rr1.googlevideo.com/videoplayback?itag=251&lang=en",
            "ext": "webm",
            "vcodec": "none",
            "acodec": "opus",
            "bitrate": 128000,
            "filesize": 3000000,
            "indexRange": { "start": "200", "end": "900" },
            "audioTrack": { "id": "en.4", "displayName": "English original", "audioIsDefault": true }
        },
        {
            "id": "140",
            "url": "https://rr1.googlevideo.com/videoplayback?itag=140&lang=de",
            "ext": "m4a",
            "vcodec": "none",
            "acodec": "mp4a.40.2",
            "bitrate": 140000,
            "filesize": 3100000,
            "audioTrack": { "id": "de.3", "displayName": "German (auto-dubbed)", "audioIsDefault": false }
        },
        {
            "id": "140",
            "url": "https://rr1.googlevideo.com/videoplayback?itag=140&lang=en",
            "ext": "m4a",
            "vcodec": "none",
            "acodec": "mp4a.40.2",
            "bitrate": 128000,
            "filesize": 2900000,
            "audioTrack": { "id": "en.4", "displayName": "English original", "audioIsDefault": true }
        },
        {
            "id": "hls-720",
            "url": "https://cdn.example/720p/chunklist.m3u8",
            "ext": "mp4",
            "proto": "hls",
            "vcodec": "avc1",
            "acodec": "mp4a",
            "height": 720,
            "fps": 30
        }
    ]))
    .expect("parse formats");

    let renditions = select_stream_renditions(&formats);

    // 1080p VirtualWebm must pair with the original English Opus audio, NOT Spanish auto-dub.
    let r1080 = renditions
        .iter()
        .find(|r| r.id == "1080p")
        .expect("1080p rendition");
    match &r1080.kind {
        RenditionKind::VirtualWebm {
            audio_url,
            video_index_end,
            audio_index_end,
            ..
        } => {
            assert!(
                audio_url.contains("lang=en"),
                "expected original audio, got {audio_url}"
            );
            assert_eq!(*video_index_end, 1800);
            assert_eq!(*audio_index_end, 900);
        }
        other => panic!("expected VirtualWebm, got {other:?}"),
    }

    // 360p has BOTH VirtualWebm (`360p`) AND muxed MP4 (`360p-mp4`) preserved for Chromecast!
    let r360_webm = renditions
        .iter()
        .find(|r| r.id == "360p")
        .expect("360p webm");
    assert!(matches!(r360_webm.kind, RenditionKind::VirtualWebm { .. }));

    let r360_mp4 = renditions
        .iter()
        .find(|r| r.id == "360p-mp4")
        .expect("360p-mp4 must be preserved alongside 360p VirtualWebm for Chromecast");
    assert_eq!(r360_mp4.codec, "h264+aac");
    assert_eq!(
        r360_mp4.direct_url.as_deref(),
        Some("https://rr1.googlevideo.com/videoplayback?itag=18")
    );
    assert!(matches!(
        &r360_mp4.kind,
        RenditionKind::DirectHttp {
            content_type,
            ext,
            ..
        } if content_type == "video/mp4" && ext == "mp4"
    ));

    // HLS rendition is preserved.
    let r720_hls = renditions
        .iter()
        .find(|r| r.id == "720p")
        .expect("720p hls");
    assert!(matches!(r720_hls.kind, RenditionKind::HlsTs { .. }));

    // Audio-only rendition must pick original English M4A over higher-bitrate German dub.
    let audio = renditions
        .iter()
        .find(|r| r.id == "audio")
        .expect("audio rendition");
    match &audio.kind {
        RenditionKind::AudioOnly { url, .. } => {
            assert!(url.contains("lang=en"), "expected original M4A, got {url}");
        }
        other => panic!("expected AudioOnly, got {other:?}"),
    }
}

// ---------------------------------------------------------------------------
// 2. Virtual-WebM layout, audio-covering CuePoints, patching, & GoogleVideo range
// ---------------------------------------------------------------------------

#[test]
fn virtual_webm_layout_cues_cover_preceding_audio_clusters() {
    let (v_buf, v_total) = build_synthetic_webm(1001, "V_VP9", &[(0, 500), (5000, 700), (10000, 600)]);
    let (a_buf, a_total) = build_synthetic_webm(1001, "A_OPUS", &[(0, 200), (4000, 250), (9000, 300)]);

    let v_parsed = parse_webm_init_and_cues(&v_buf, v_total).expect("parse video webm");
    let a_parsed = parse_webm_init_and_cues(&a_buf, a_total).expect("parse audio webm");
    assert_eq!(v_parsed.clusters.len(), 3);
    assert_eq!(a_parsed.clusters.len(), 3);

    let layout = build_virtual_webm_layout(&v_parsed, &a_parsed, &[]).expect("build layout");
    assert_eq!(layout.content_type, "video/webm");
    assert_eq!(layout.segments.len(), 6);

    // Interleaved order: A(0), V(0), A(4000), V(5000), A(9000), V(10000).
    let order: Vec<(SegmentKind, u64)> = layout.segments.iter().map(|s| (s.kind, s.time)).collect();
    assert_eq!(
        order,
        vec![
            (SegmentKind::Audio, 0),
            (SegmentKind::Video, 0),
            (SegmentKind::Audio, 4000),
            (SegmentKind::Video, 5000),
            (SegmentKind::Audio, 9000),
            (SegmentKind::Video, 10000),
        ]
    );

    // Verify contiguous virtual byte layout and binary search.
    let mut expected_cursor = layout.header_buf.len() as u64;
    for (idx, seg) in layout.segments.iter().enumerate() {
        assert_eq!(seg.virt_start, expected_cursor);
        assert_eq!(seg.virt_end, expected_cursor + seg.size - 1);
        assert_eq!(layout.find_segment_index(seg.virt_start), Some(idx));
        assert_eq!(layout.find_segment_index(seg.virt_end), Some(idx));
        expected_cursor += seg.size;
    }
    assert_eq!(layout.total_bytes, expected_cursor);
    assert_eq!(layout.find_segment_index(0), None);
    assert_eq!(layout.find_segment_index(layout.total_bytes), None);

    // Verify every video CuePoint points to the preceding audio cluster's offset!
    let (_seg_data_start, cues) = extract_header_cues(&layout.header_buf);
    assert_eq!(cues.len(), 3);
    assert_eq!(cues[0], (0, layout.segments[0].virt_start)); // A(0) covers V(0)
    assert_eq!(cues[1], (5000, layout.segments[2].virt_start)); // A(4000) covers V(5000)
    assert_eq!(cues[2], (10000, layout.segments[4].virt_start)); // A(9000) covers V(10000)

    // With chapters present, container switches to Matroska (`video/x-matroska`).
    let mkv_layout = build_virtual_webm_layout(
        &v_parsed,
        &a_parsed,
        &[Chapter {
            title: "Intro".to_owned(),
            start_sec: 0.0,
            end_sec: Some(5.0),
        }],
    )
    .expect("build mkv layout with chapters");
    assert_eq!(mkv_layout.content_type, "video/x-matroska");
    assert!(mkv_layout.header_buf.len() > layout.header_buf.len());
}

#[test]
fn virtual_webm_cue_falls_back_to_video_cluster_when_no_preceding_audio() {
    let (v_buf, v_total) = build_synthetic_webm(10, "V_VP9", &[(0, 400), (3000, 400)]);
    let (a_buf, a_total) = build_synthetic_webm(20, "A_OPUS", &[(1000, 150)]);

    let v_parsed = parse_webm_init_and_cues(&v_buf, v_total).unwrap();
    let a_parsed = parse_webm_init_and_cues(&a_buf, a_total).unwrap();
    let layout = build_virtual_webm_layout(&v_parsed, &a_parsed, &[]).unwrap();

    // Order: V(0), A(1000), V(3000).
    let (_seg_start, cues) = extract_header_cues(&layout.header_buf);
    assert_eq!(cues.len(), 2);
    assert_eq!(cues[0], (0, layout.segments[0].virt_start)); // No preceding audio -> V(0)
    assert_eq!(cues[1], (3000, layout.segments[1].virt_start)); // Preceded by A(1000)
}

#[test]
fn patch_audio_cluster_rewrites_simple_block_and_block_group_track_number() {
    let ts_el = ebml_elem(0xe7, &encode_uint(4000));
    let sb_track1 = ebml_elem(0xa3, &[0x81, 0x00, 0x10, 0x80, 0xaa, 0xbb]);
    let sb_track3 = ebml_elem(0xa3, &[0x83, 0x00, 0x20, 0x80, 0xcc, 0xdd]);
    let blk_track1 = ebml_elem(0xa1, &[0x81, 0x00, 0x30, 0x00, 0xee]);
    let blk_group = ebml_elem(0xa0, &blk_track1);

    let mut cluster_body = Vec::new();
    cluster_body.extend_from_slice(&ts_el);
    cluster_body.extend_from_slice(&sb_track1);
    cluster_body.extend_from_slice(&sb_track3);
    cluster_body.extend_from_slice(&blk_group);
    let cluster = ebml_elem(0x1f43_b675, &cluster_body);

    let patched = patch_audio_cluster_track_number(&cluster, DEFAULT_AUDIO_TRACK_BYTE);
    assert_eq!(patched.len(), cluster.len());

    // Walk patched cluster children and verify exact track bytes.
    let (_, cid_len) = read_ebml_id(&patched, 0).unwrap();
    let (Some(csz), csz_len) = read_ebml_size(&patched, cid_len).unwrap() else {
        panic!("expected finite cluster size");
    };
    let mut pos = cid_len + csz_len;
    let end = pos + csz as usize;
    let mut seen_sb_tracks = Vec::new();
    let mut seen_bg_tracks = Vec::new();
    while pos < end {
        let (id, id_len) = read_ebml_id(&patched, pos).unwrap();
        let (Some(sz), sz_len) = read_ebml_size(&patched, pos + id_len).unwrap() else {
            break;
        };
        let dstart = pos + id_len + sz_len;
        let dend = dstart + sz as usize;
        if id == 0xa3 {
            seen_sb_tracks.push(patched[dstart]);
        } else if id == 0xa0 {
            let (bid, bid_len) = read_ebml_id(&patched, dstart).unwrap();
            let (Some(_bsz), bsz_len) = read_ebml_size(&patched, dstart + bid_len).unwrap() else {
                panic!("block size");
            };
            assert_eq!(bid, 0xa1);
            seen_bg_tracks.push(patched[dstart + bid_len + bsz_len]);
        }
        pos = dend;
    }
    assert_eq!(seen_sb_tracks, vec![0x82, 0x83]);
    assert_eq!(seen_bg_tracks, vec![0x82]);
}

#[test]
fn build_range_request_target_rewrites_googlevideo_and_preserves_other_urls() {
    let gv = "https://rr3---sn-ab5l6nzy.googlevideo.com/videoplayback?expire=1700000000&itag=248&mime=video%2Fwebm";
    let t = build_range_request_target(gv, 1_048_576, 2_097_151);
    assert!(t.use_query_range);
    assert_eq!(
        t.url,
        "https://rr3---sn-ab5l6nzy.googlevideo.com/videoplayback?expire=1700000000&itag=248&mime=video%2Fwebm&range=1048576-2097151"
    );

    // Replacing an existing `range=` parameter must not duplicate it.
    let gv_existing = "https://rr3.googlevideo.com/videoplayback?expire=1&range=0-999&itag=251#frag";
    let t2 = build_range_request_target(gv_existing, 4096, 8191);
    assert!(t2.use_query_range);
    assert_eq!(
        t2.url,
        "https://rr3.googlevideo.com/videoplayback?expire=1&range=4096-8191&itag=251#frag"
    );

    // Uppercase host with explicit port and no initial query string.
    let gv_upper = "HTTPS://RR1.GOOGLEVIDEO.COM:443/videoplayback";
    let t3 = build_range_request_target(gv_upper, 0, 511);
    assert!(t3.use_query_range);
    assert_eq!(t3.url, "HTTPS://RR1.GOOGLEVIDEO.COM:443/videoplayback?range=0-511");

    // Non-GoogleVideo hosts, spoofed suffixes, bare apex, and non-/videoplayback paths stay untouched.
    for untouched in [
        "https://cdn.rumble.com/videoplayback?a=1",
        "https://evilgooglevideo.com/videoplayback?a=1",
        "https://googlevideo.com/videoplayback?a=1",
        "https://rr1.googlevideo.com/generate_204?a=1",
        "not-a-url",
    ] {
        let res = build_range_request_target(untouched, 10, 20);
        assert!(!res.use_query_range, "should not rewrite {untouched}");
        assert_eq!(res.url, untouched);
    }
}

#[test]
fn parse_range_header_caps_partial_span_to_max_video_span() {
    let total = 20 * 1024 * 1024;
    let full = parse_range_header(None, total).unwrap();
    assert!(!full.partial);
    assert_eq!((full.start, full.end), (0, total - 1));

    let open = parse_range_header(Some("bytes=1000-"), total).unwrap();
    assert!(open.partial);
    assert_eq!(open.start, 1000);
    assert_eq!(open.end, 1000 + MAX_VIDEO_SPAN - 1);

    let suffix = parse_range_header(Some("bytes=-512"), total).unwrap();
    assert!(suffix.partial);
    assert_eq!((suffix.start, suffix.end), (total - 512, total - 1));

    assert!(parse_range_header(Some("bytes=99999999-"), total).is_none());
    assert!(parse_range_header(Some("bytes=500-100"), total).is_none());
}

// ---------------------------------------------------------------------------
// 3. HLS-TS linear byte-range mapping, 256 KiB LRU block cache, & 1-block prefetch
// ---------------------------------------------------------------------------

#[test]
fn hls_ts_parses_r_range_and_byterange_playlists_and_maps_linear_ranges() {
    // Master playlist variant selection.
    let master = "\
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360
360p/chunklist.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=4500000,RESOLUTION=1920x1080
../1080p/chunklist.m3u8?tok=abc
#EXT-X-STREAM-INF:BANDWIDTH=2100000,RESOLUTION=1280x720
/live/720p/chunklist.m3u8
";
    let best = parse_master_best_variant("https://cdn.example/hls/720/master.m3u8", master)
        .expect("best variant");
    assert_eq!(best, "https://cdn.example/hls/1080p/chunklist.m3u8?tok=abc");

    // Rumble-style `r_range=start-end` media playlist.
    let r_range_m3u8 = "\
#EXTM3U
#EXT-X-TARGETDURATION:4
#EXTINF:4.0,
seg0.ts?r_range=0-999
#EXTINF:4.0,
/abs/seg1.ts?foo=1&r_range=1000-2499
#EXTINF:4.0,
https://other.cdn.example/seg2.ts?r_range=0-499
#EXT-X-ENDLIST
";
    let pl = parse_hls_ts_segments("https://cdn.example/v/chunklist.m3u8", r_range_m3u8)
        .expect("parse r_range playlist");
    assert_eq!(pl.segments.len(), 3);
    assert_eq!(pl.total_size, 1000 + 1500 + 500);
    assert_eq!(pl.segments[0].url, "https://cdn.example/v/seg0.ts?r_range=0-999");
    assert_eq!(pl.segments[0].offset, 0);
    assert_eq!(pl.segments[0].size, 1000);
    assert_eq!(pl.segments[1].url, "https://cdn.example/abs/seg1.ts?foo=1&r_range=1000-2499");
    assert_eq!(pl.segments[1].offset, 1000);
    assert_eq!(pl.segments[1].size, 1500);
    assert_eq!(pl.segments[2].offset, 2500);
    assert_eq!(pl.segments[2].size, 500);

    // Cross-segment range spanning all 3 segments: [800, 2699].
    let slices = pl.map_virtual_range(800, 2699);
    assert_eq!(slices.len(), 3);
    assert_eq!((slices[0].segment_index, slices[0].upstream_start, slices[0].upstream_end), (0, 800, 999));
    assert_eq!((slices[1].segment_index, slices[1].upstream_start, slices[1].upstream_end), (1, 0, 1499));
    assert_eq!((slices[2].segment_index, slices[2].upstream_start, slices[2].upstream_end), (2, 0, 199));

    // Standard `#EXT-X-BYTERANGE` playlist with explicit and implicit offsets.
    let br_m3u8 = "\
#EXTM3U
#EXT-X-VERSION:4
#EXTINF:4.0,
#EXT-X-BYTERANGE:1000@128
media.ts
#EXTINF:4.0,
#EXT-X-BYTERANGE:2000
media.ts
#EXT-X-ENDLIST
";
    let br_pl = parse_hls_ts_segments("https://cdn.example/hls/index.m3u8", br_m3u8)
        .expect("parse byterange playlist");
    assert_eq!(br_pl.total_size, 3000);
    assert_eq!(br_pl.segments[0].upstream_offset, 128);
    assert_eq!(br_pl.segments[1].upstream_offset, 1128);

    let br_slices = br_pl.map_virtual_range(950, 1049);
    assert_eq!(br_slices.len(), 2);
    assert_eq!((br_slices[0].upstream_start, br_slices[0].upstream_end), (1078, 1127));
    assert_eq!((br_slices[1].upstream_start, br_slices[1].upstream_end), (1128, 1177));

    // Helpers check.
    assert_eq!(parse_r_range_size("https://x.test/a.ts?r_range=10-19"), Some(10));
    assert_eq!(parse_r_range_size("https://x.test/a.ts?r_range=20-10"), None);
    assert_eq!(
        resolve_relative_url("https://a.test/x/y/m.m3u8", "//b.test/z.ts").unwrap(),
        "https://b.test/z.ts"
    );
    assert_eq!(parse_client_range("bytes=100-500", 1000), Some((100, 500)));
    assert_eq!(parse_client_range("bytes=-200", 1000), Some((800, 999)));
    assert_eq!(
        clamp_partial_range(0, 10_000_000, 10_000_000, MAX_PARTIAL_BYTES),
        (0, MAX_PARTIAL_BYTES - 1)
    );
}

#[test]
fn hls_block_cache_256k_lru_hits_promotion_and_eviction() {
    assert_eq!(CACHE_BLOCK_SIZE, 256 * 1024);
    assert_eq!(MAX_CACHE_BLOCKS, 32);

    let mut cache = HlsBlockCache::default();
    assert_eq!(cache.capacity(), 32);
    assert!(cache.is_empty());

    // Fill all 32 blocks (32 * 256 KiB = 8 MiB).
    for idx in 0..32u64 {
        let evicted = cache.insert(idx, vec![idx as u8; CACHE_BLOCK_SIZE]);
        assert_eq!(evicted, None);
    }
    assert_eq!(cache.len(), 32);
    assert_eq!(cache.total_bytes(), 8 * 1024 * 1024);

    // Peek block 0 must NOT promote it, whereas `get(0)` MUST promote block 0 to MRU.
    assert_eq!(cache.peek(0).unwrap()[0], 0);
    assert_eq!(cache.get(0).unwrap()[0], 0);

    // Inserting block 32 must now evict block 1 (LRU), keeping block 0 resident!
    let evicted = cache.insert(32, vec![32u8; CACHE_BLOCK_SIZE]);
    assert_eq!(evicted, Some(1));
    assert_eq!(cache.len(), 32);
    assert_eq!(cache.total_bytes(), 8 * 1024 * 1024);
    assert!(cache.contains(0));
    assert!(!cache.contains(1));
    assert!(cache.contains(32));

    // Next insertion evicts block 2.
    let evicted2 = cache.insert(33, vec![33u8; CACHE_BLOCK_SIZE]);
    assert_eq!(evicted2, Some(2));
    assert!(!cache.contains(2));
    assert!(cache.contains(33));

    cache.clear();
    assert!(cache.is_empty());
    assert_eq!(cache.total_bytes(), 0);
}

#[test]
fn hls_prefetch_planner_schedules_one_block_ahead_when_eligible() {
    // 4 blocks total = 1 MiB.
    let bs = CACHE_BLOCK_SIZE as u64;
    let total = 4 * bs;
    let m3u8 = format!(
        "#EXTM3U\n#EXTINF:4.0,\nseg0.ts?r_range=0-{}\n#EXTINF:4.0,\nseg1.ts?r_range=0-{}\n",
        2 * bs - 1,
        2 * bs - 1
    );
    let pl = parse_hls_ts_segments("https://cdn.example/live/chunklist.m3u8", &m3u8).unwrap();
    assert_eq!(pl.total_size, total);

    // Reading blocks 0..=1 (512 KiB >= 256 KiB) with nothing cached:
    // - step 0 (blk 0) prefetches blk 1
    // - step 1 (blk 1) prefetches blk 2 (1 block ahead of the active read window!)
    let cached: HashSet<u64> = HashSet::new();
    let plans = pl.plan_reads(0, 2 * bs - 1, CACHE_BLOCK_SIZE, |idx| cached.contains(&idx));
    assert_eq!(plans.len(), 2);
    assert_eq!(plans[0].block_idx, 0);
    assert_eq!(plans[0].prefetch_block, Some(1));
    assert_eq!(plans[1].block_idx, 1);
    assert_eq!(plans[1].prefetch_block, Some(2));

    // Small probing read (< 256 KiB) must NOT trigger speculative prefetch.
    let probe_plans = pl.plan_reads(0, 4095, CACHE_BLOCK_SIZE, |_| false);
    assert_eq!(probe_plans.len(), 1);
    assert_eq!(probe_plans[0].prefetch_block, None);

    // When next block is already cached or in flight, prefetch returns None.
    let mut in_flight = HashSet::new();
    in_flight.insert(2u64);
    assert_eq!(
        plan_next_prefetch(1, 0, 2 * bs - 1, total, CACHE_BLOCK_SIZE, |idx| in_flight
            .contains(&idx)),
        None
    );

    // At the final block (blk 3), no block 4 exists -> prefetch returns None.
    assert_eq!(
        plan_next_prefetch(3, 2 * bs, total - 1, total, CACHE_BLOCK_SIZE, |_| false),
        None
    );
}

#[test]
fn hls_live_playlist_tracks_media_sequence_and_starts_at_live_edge() {
    let m3u8 = "\
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:5
#EXT-X-MEDIA-SEQUENCE:2045
#EXTINF:5.0,
seg_2045.ts
#EXTINF:5.0,
seg_2046.ts
#EXTINF:5.0,
seg_2047.ts
#EXTINF:5.0,
seg_2048.ts
#EXTINF:5.0,
seg_2049.ts
#EXTINF:5.0,
seg_2050.ts
";
    let pl = parse_hls_ts_segments("https://cdn.example/live/index.m3u8", m3u8).unwrap();
    assert!(pl.is_live);
    assert_eq!(pl.total_size, 0);
    assert_eq!(pl.media_sequence, 2045);
    assert!((pl.target_duration_secs - 5.0).abs() < 1e-6);
    assert_eq!(pl.live_poll_interval_ms(), 2500);

    let initial = pl.next_live_segments(None, 3);
    assert_eq!(initial.len(), 3);
    assert_eq!(initial[0].media_sequence, 2048);
    assert_eq!(initial[2].media_sequence, 2050);

    let after_2049 = pl.next_live_segments(Some(2049), 3);
    assert_eq!(after_2049.len(), 1);
    assert_eq!(after_2049[0].media_sequence, 2050);

    assert!(pl.next_live_segments(Some(2050), 3).is_empty());
}

#[test]
fn hls_master_variants_resolve_separate_audio_groups() {
    let master = "\
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"234\",NAME=\"Default\",DEFAULT=YES,URI=\"audio/234/index.m3u8\"
#EXT-X-STREAM-INF:BANDWIDTH=4370178,RESOLUTION=1280x720,FRAME-RATE=60,AUDIO=\"234\"
video/720/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=7171631,RESOLUTION=1920x1080,FRAME-RATE=60,AUDIO=\"234\"
video/1080/index.m3u8
";
    let variants = ubit::stream::parse_master_variants(
        "https://manifest.example/live/master.m3u8",
        master,
    );
    assert_eq!(variants.len(), 2);
    assert_eq!(variants[0].height, 720);
    assert_eq!(variants[0].fps, 60);
    assert_eq!(
        variants[0].audio_url.as_deref(),
        Some("https://manifest.example/live/audio/234/index.m3u8")
    );
    assert_eq!(variants[1].height, 1080);
    assert_eq!(
        variants[1].url,
        "https://manifest.example/live/video/1080/index.m3u8"
    );
}
