//! Pure-Rust 188-byte MPEG-TS live audio+video segment merger.
//!
//! Merges a video-only MPEG-TS segment (such as YouTube Live HLS H.264 `.ts` segments) with a
//! separate audio rendition — supporting both:
//! - RFC 8216 §3.4 Packed Audio (ID3 `com.apple.streaming.transportStreamTimestamp` + raw ADTS
//!   AAC frames, used by YouTube Live `#EXT-X-MEDIA:TYPE=AUDIO`), and
//! - Audio-only 188-byte MPEG-TS segments.
//!
//! Emits a single standards-compliant MPEG-TS stream with a combined PAT/PMT (with exact MPEG-2
//! PSI CRC32), PTS-ordered A/V packet interleaving, and continuous 4-bit continuity counters across
//! consecutive live segments.

use std::collections::HashMap;

const TS_PACKET_SIZE: usize = 188;
const TS_SYNC_BYTE: u8 = 0x47;
const PAT_PID: u16 = 0x0000;
const DEFAULT_PMT_PID: u16 = 0x1000;
const DEFAULT_AUDIO_PID: u16 = 0x0101;
const STREAM_TYPE_ADTS_AAC: u8 = 0x0F;
const PES_AUDIO_STREAM_ID: u8 = 0xC0;
const ADTS_FRAMES_PER_PES: usize = 4;

const MPEG4_SAMPLE_RATES: [u32; 16] = [
    96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000,
    7_350, 0, 0, 0,
];

/// Persistent continuity-counter and PID state across consecutive merged live MPEG-TS segments.
#[derive(Debug, Clone, Default)]
pub struct LiveTsMuxState {
    pat_cc: u8,
    pmt_cc: u8,
    audio_cc: u8,
    pid_cc: HashMap<u16, u8>,
    pmt_pid: Option<u16>,
    audio_pid: Option<u16>,
}

impl LiveTsMuxState {
    pub fn new() -> Self {
        Self::default()
    }

    fn next_pat_cc(&mut self) -> u8 {
        let cc = self.pat_cc & 0x0F;
        self.pat_cc = (cc + 1) & 0x0F;
        cc
    }

    fn next_pmt_cc(&mut self) -> u8 {
        let cc = self.pmt_cc & 0x0F;
        self.pmt_cc = (cc + 1) & 0x0F;
        cc
    }

    fn next_audio_cc(&mut self) -> u8 {
        let cc = self.audio_cc & 0x0F;
        self.audio_cc = (cc + 1) & 0x0F;
        cc
    }

    fn next_pid_cc(&mut self, pid: u16) -> u8 {
        let entry = self.pid_cc.entry(pid).or_insert(0);
        let cc = *entry & 0x0F;
        *entry = (cc + 1) & 0x0F;
        cc
    }
}

#[derive(Debug, Clone)]
struct EsEntry {
    stream_type: u8,
    pid: u16,
    descriptors: Vec<u8>,
}

#[derive(Debug, Clone)]
struct ParsedPmt {
    program_number: u16,
    pmt_pid: u16,
    pcr_pid: u16,
    program_info: Vec<u8>,
    streams: Vec<EsEntry>,
}

struct TimedAudioUnit {
    pts: u64,
    packets: Vec<[u8; TS_PACKET_SIZE]>,
}

/// Computes the standard MPEG-2 PSI CRC-32/MPEG-2 (polynomial `0x04C11DB7`, init `0xFFFF_FFFF`).
pub fn mpeg2_crc32(data: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &byte in data {
        crc ^= (byte as u32) << 24;
        for _ in 0..8 {
            if (crc & 0x8000_0000) != 0 {
                crc = (crc << 1) ^ 0x04C1_1DB7;
            } else {
                crc <<= 1;
            }
        }
    }
    crc
}

/// Parses an RFC 8216 §3.4 ID3 `PRIV` `com.apple.streaming.transportStreamTimestamp` 33-bit 90 kHz
/// timestamp and returns `(pts_90k, payload_offset)` where `payload_offset` points past all leading
/// ID3v2 tags.
pub fn parse_id3_transport_timestamp(data: &[u8]) -> (Option<u64>, usize) {
    let mut off = 0usize;
    let mut found_pts = None;
    while off + 10 <= data.len() && &data[off..off + 3] == b"ID3" {
        let version_major = data[off + 3];
        let tag_size = (((data[off + 6] & 0x7F) as usize) << 21)
            | (((data[off + 7] & 0x7F) as usize) << 14)
            | (((data[off + 8] & 0x7F) as usize) << 7)
            | ((data[off + 9] & 0x7F) as usize);
        let tag_end = (off + 10 + tag_size).min(data.len());
        let mut cur = off + 10;
        while cur + 10 <= tag_end {
            let frame_id = &data[cur..cur + 4];
            if frame_id == [0, 0, 0, 0] {
                break;
            }
            let frame_size = if version_major >= 4 {
                (((data[cur + 4] & 0x7F) as usize) << 21)
                    | (((data[cur + 5] & 0x7F) as usize) << 14)
                    | (((data[cur + 6] & 0x7F) as usize) << 7)
                    | ((data[cur + 7] & 0x7F) as usize)
            } else {
                u32::from_be_bytes([data[cur + 4], data[cur + 5], data[cur + 6], data[cur + 7]])
                    as usize
            };
            let body_start = cur + 10;
            let body_end = body_start.saturating_add(frame_size).min(tag_end);
            if frame_id == b"PRIV" {
                let body = &data[body_start..body_end];
                const OWNER: &[u8] = b"com.apple.streaming.transportStreamTimestamp\0";
                if body.starts_with(OWNER) && body.len() >= OWNER.len() + 8 {
                    let ts_bytes = &body[OWNER.len()..OWNER.len() + 8];
                    let raw = u64::from_be_bytes([
                        ts_bytes[0],
                        ts_bytes[1],
                        ts_bytes[2],
                        ts_bytes[3],
                        ts_bytes[4],
                        ts_bytes[5],
                        ts_bytes[6],
                        ts_bytes[7],
                    ]);
                    found_pts = Some(raw & 0x1_FFFF_FFFF);
                }
            }
            if frame_size == 0 || body_end <= cur {
                break;
            }
            cur = body_end;
        }
        off = tag_end;
    }
    (found_pts, off)
}

/// Merges a video-only MPEG-TS segment with a separate audio segment (either Packed ADTS AAC with
/// ID3 timestamp or audio-only MPEG-TS) into a single muxed 188-byte MPEG-TS segment.
///
/// If `audio_raw` is empty, or `video_ts` already contains an audio elementary stream, returns
/// `video_ts` with normalized continuity counters.
pub fn merge_ts_video_and_audio(
    video_ts: &[u8],
    audio_raw: &[u8],
    state: &mut LiveTsMuxState,
) -> Vec<u8> {
    let Some(vid_start) = find_ts_sync(video_ts) else {
        return video_ts.to_vec();
    };
    let vid_aligned = &video_ts[vid_start..];
    if audio_raw.is_empty() {
        return vid_aligned.to_vec();
    }

    let Some(pmt) = parse_pat_and_pmt(vid_aligned) else {
        return vid_aligned.to_vec();
    };

    // Already muxed with audio — pass through untouched.
    if pmt.streams.iter().any(|es| is_audio_stream_type(es.stream_type)) {
        return vid_aligned.to_vec();
    }

    let pmt_pid = state.pmt_pid.unwrap_or(pmt.pmt_pid);
    state.pmt_pid = Some(pmt_pid);

    let audio_pid = state.audio_pid.unwrap_or_else(|| pick_free_audio_pid(&pmt, pmt_pid));
    state.audio_pid = Some(audio_pid);

    let first_vid_pts = find_first_video_pts(vid_aligned, &pmt);

    let (audio_stream_type, audio_units) = if find_ts_sync(audio_raw).is_some()
        && audio_raw.first() == Some(&TS_SYNC_BYTE)
    {
        extract_ts_audio_units(audio_raw, audio_pid, first_vid_pts, state)
    } else {
        extract_adts_audio_units(audio_raw, audio_pid, first_vid_pts, state)
    };

    if audio_units.is_empty() {
        return vid_aligned.to_vec();
    }

    let mut combined_streams = pmt.streams.clone();
    combined_streams.push(EsEntry {
        stream_type: audio_stream_type,
        pid: audio_pid,
        descriptors: Vec::new(),
    });

    let mut out = Vec::with_capacity(
        vid_aligned.len()
            + audio_units
                .iter()
                .map(|u| u.packets.len() * TS_PACKET_SIZE)
                .sum::<usize>()
            + 4 * TS_PACKET_SIZE,
    );

    // Emit a fresh combined PAT + PMT at the start of every segment so decoders lock immediately.
    out.extend_from_slice(&build_pat_packet(pmt.program_number, pmt_pid, state.next_pat_cc()));
    out.extend_from_slice(&build_pmt_packet(
        pmt.program_number,
        pmt_pid,
        pmt.pcr_pid,
        &pmt.program_info,
        &combined_streams,
        state.next_pmt_cc(),
    ));

    let mut audio_idx = 0usize;
    let mut emitted_initial_psi = true;
    let mut off = 0usize;
    while off + TS_PACKET_SIZE <= vid_aligned.len() {
        let pkt = &vid_aligned[off..off + TS_PACKET_SIZE];
        off += TS_PACKET_SIZE;
        if pkt[0] != TS_SYNC_BYTE {
            continue;
        }
        let pid = (((pkt[1] & 0x1F) as u16) << 8) | (pkt[2] as u16);

        if pid == PAT_PID {
            if emitted_initial_psi {
                continue;
            }
            out.extend_from_slice(&build_pat_packet(
                pmt.program_number,
                pmt_pid,
                state.next_pat_cc(),
            ));
            continue;
        }
        if pid == pmt.pmt_pid {
            if emitted_initial_psi {
                continue;
            }
            out.extend_from_slice(&build_pmt_packet(
                pmt.program_number,
                pmt_pid,
                pmt.pcr_pid,
                &pmt.program_info,
                &combined_streams,
                state.next_pmt_cc(),
            ));
            continue;
        }
        emitted_initial_psi = false;

        // Interleave any audio units whose PTS is at or before this video packet's PTS.
        if let Some(v_pts) = extract_pes_pts_from_packet(pkt) {
            while audio_idx < audio_units.len() && pts_lte(audio_units[audio_idx].pts, v_pts) {
                for ap in &audio_units[audio_idx].packets {
                    out.extend_from_slice(ap);
                }
                audio_idx += 1;
            }
        }

        // Preserve video packet bytes verbatim while maintaining continuous 4-bit CC across
        // live segment boundaries when the packet carries a payload.
        let mut copy = [0u8; TS_PACKET_SIZE];
        copy.copy_from_slice(pkt);
        let has_payload = (copy[3] & 0x10) != 0;
        if has_payload && pid != 0x1FFF {
            let cc = state.next_pid_cc(pid);
            copy[3] = (copy[3] & 0xF0) | cc;
        }
        out.extend_from_slice(&copy);
    }

    // Flush any remaining audio units at the end of the segment.
    while audio_idx < audio_units.len() {
        for ap in &audio_units[audio_idx].packets {
            out.extend_from_slice(ap);
        }
        audio_idx += 1;
    }

    out
}

fn find_ts_sync(data: &[u8]) -> Option<usize> {
    if data.len() < TS_PACKET_SIZE {
        return None;
    }
    let limit = data.len().min(TS_PACKET_SIZE * 4);
    for i in 0..limit {
        if data[i] == TS_SYNC_BYTE {
            if i + TS_PACKET_SIZE >= data.len() || data[i + TS_PACKET_SIZE] == TS_SYNC_BYTE {
                return Some(i);
            }
        }
    }
    None
}

fn is_audio_stream_type(st: u8) -> bool {
    matches!(st, 0x03 | 0x04 | 0x0F | 0x11 | 0x81 | 0x87)
}

fn pick_free_audio_pid(pmt: &ParsedPmt, pmt_pid: u16) -> u16 {
    let mut cand = DEFAULT_AUDIO_PID;
    while cand == pmt_pid
        || cand == pmt.pcr_pid
        || pmt.streams.iter().any(|es| es.pid == cand)
    {
        cand = cand.wrapping_add(1);
        if cand < 0x0020 || cand >= 0x1FFF {
            cand = 0x0102;
        }
    }
    cand
}

fn ts_payload(pkt: &[u8]) -> Option<&[u8]> {
    if pkt.len() < TS_PACKET_SIZE || pkt[0] != TS_SYNC_BYTE {
        return None;
    }
    let afc = (pkt[3] >> 4) & 0x03;
    match afc {
        1 => Some(&pkt[4..]),
        3 => {
            let afl = pkt[4] as usize;
            let start = 5 + afl;
            (start < TS_PACKET_SIZE).then(|| &pkt[start..])
        }
        _ => None,
    }
}

fn parse_pat_and_pmt(ts: &[u8]) -> Option<ParsedPmt> {
    let mut program_number = 1u16;
    let mut pmt_pid: Option<u16> = None;

    let mut off = 0usize;
    while off + TS_PACKET_SIZE <= ts.len() {
        let pkt = &ts[off..off + TS_PACKET_SIZE];
        off += TS_PACKET_SIZE;
        if pkt[0] != TS_SYNC_BYTE {
            continue;
        }
        let pid = (((pkt[1] & 0x1F) as u16) << 8) | (pkt[2] as u16);
        let pusi = (pkt[1] & 0x40) != 0;
        if pid == PAT_PID && pusi && pmt_pid.is_none() {
            if let Some(payload) = ts_payload(pkt) {
                if !payload.is_empty() {
                    let sec_start = 1 + payload[0] as usize;
                    if sec_start + 8 <= payload.len() && payload[sec_start] == 0x00 {
                        let sec_len = (((payload[sec_start + 1] & 0x0F) as usize) << 8)
                            | (payload[sec_start + 2] as usize);
                        let sec_end = (sec_start + 3 + sec_len).min(payload.len());
                        if sec_end >= sec_start + 12 {
                            let mut cur = sec_start + 8;
                            let entries_end = sec_end - 4;
                            while cur + 4 <= entries_end {
                                let pn = u16::from_be_bytes([payload[cur], payload[cur + 1]]);
                                let p = (((payload[cur + 2] & 0x1F) as u16) << 8)
                                    | (payload[cur + 3] as u16);
                                if pn != 0 {
                                    program_number = pn;
                                    pmt_pid = Some(p);
                                    break;
                                }
                                cur += 4;
                            }
                        }
                    }
                }
            }
        }
        if let Some(want_pmt_pid) = pmt_pid {
            if pid == want_pmt_pid && pusi {
                if let Some(payload) = ts_payload(pkt) {
                    if !payload.is_empty() {
                        let sec_start = 1 + payload[0] as usize;
                        if sec_start + 12 <= payload.len() && payload[sec_start] == 0x02 {
                            let sec_len = (((payload[sec_start + 1] & 0x0F) as usize) << 8)
                                | (payload[sec_start + 2] as usize);
                            let sec_end = (sec_start + 3 + sec_len).min(payload.len());
                            if sec_end >= sec_start + 16 {
                                let pcr_pid = (((payload[sec_start + 8] & 0x1F) as u16) << 8)
                                    | (payload[sec_start + 9] as u16);
                                let pi_len = (((payload[sec_start + 10] & 0x0F) as usize) << 8)
                                    | (payload[sec_start + 11] as usize);
                                let pi_start = sec_start + 12;
                                let pi_end = (pi_start + pi_len).min(sec_end - 4);
                                let program_info = payload[pi_start..pi_end].to_vec();
                                let mut streams = Vec::new();
                                let mut cur = pi_end;
                                let entries_end = sec_end - 4;
                                while cur + 5 <= entries_end {
                                    let stream_type = payload[cur];
                                    let es_pid = (((payload[cur + 1] & 0x1F) as u16) << 8)
                                        | (payload[cur + 2] as u16);
                                    let es_info_len = (((payload[cur + 3] & 0x0F) as usize) << 8)
                                        | (payload[cur + 4] as usize);
                                    let d_start = cur + 5;
                                    let d_end = (d_start + es_info_len).min(entries_end);
                                    streams.push(EsEntry {
                                        stream_type,
                                        pid: es_pid,
                                        descriptors: payload[d_start..d_end].to_vec(),
                                    });
                                    cur = d_end;
                                }
                                if !streams.is_empty() {
                                    return Some(ParsedPmt {
                                        program_number,
                                        pmt_pid: want_pmt_pid,
                                        pcr_pid,
                                        program_info,
                                        streams,
                                    });
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    let _ = DEFAULT_PMT_PID;
    None
}

fn find_first_video_pts(ts: &[u8], pmt: &ParsedPmt) -> u64 {
    let mut off = 0usize;
    while off + TS_PACKET_SIZE <= ts.len() {
        let pkt = &ts[off..off + TS_PACKET_SIZE];
        off += TS_PACKET_SIZE;
        if pkt[0] != TS_SYNC_BYTE {
            continue;
        }
        let pid = (((pkt[1] & 0x1F) as u16) << 8) | (pkt[2] as u16);
        if pmt.streams.iter().any(|es| es.pid == pid) {
            if let Some(pts) = extract_pes_pts_from_packet(pkt) {
                return pts;
            }
        }
    }
    0
}

fn extract_pes_pts_from_packet(pkt: &[u8]) -> Option<u64> {
    if (pkt[1] & 0x40) == 0 {
        return None;
    }
    let payload = ts_payload(pkt)?;
    if payload.len() < 14 {
        return None;
    }
    if payload[0] != 0x00 || payload[1] != 0x00 || payload[2] != 0x01 {
        return None;
    }
    let stream_id = payload[3];
    if stream_id < 0xC0 || stream_id > 0xEF {
        return None;
    }
    let pts_dts_flags = (payload[7] >> 6) & 0x03;
    if pts_dts_flags < 2 {
        return None;
    }
    Some(decode_pts(&payload[9..14]))
}

fn decode_pts(b: &[u8]) -> u64 {
    let p32_30 = ((b[0] >> 1) & 0x07) as u64;
    let p29_22 = b[1] as u64;
    let p21_15 = ((b[2] >> 1) & 0x7F) as u64;
    let p14_7 = b[3] as u64;
    let p6_0 = ((b[4] >> 1) & 0x7F) as u64;
    (p32_30 << 30) | (p29_22 << 22) | (p21_15 << 15) | (p14_7 << 7) | p6_0
}

fn encode_pts(pts: u64, prefix_bits: u8) -> [u8; 5] {
    let p = pts & 0x1_FFFF_FFFF;
    [
        ((prefix_bits & 0x0F) << 4) | ((((p >> 30) & 0x07) as u8) << 1) | 0x01,
        ((p >> 22) & 0xFF) as u8,
        ((((p >> 15) & 0x7F) as u8) << 1) | 0x01,
        ((p >> 7) & 0xFF) as u8,
        (((p & 0x7F) as u8) << 1) | 0x01,
    ]
}

/// Signed 33-bit wrap-aware PTS ordering (`a <= b`).
fn pts_lte(a: u64, b: u64) -> bool {
    let diff = b.wrapping_sub(a) & 0x1_FFFF_FFFF;
    diff < (1u64 << 32)
}

fn extract_adts_audio_units(
    audio_raw: &[u8],
    audio_pid: u16,
    fallback_pts: u64,
    state: &mut LiveTsMuxState,
) -> (u8, Vec<TimedAudioUnit>) {
    let (id3_pts, mut cur) = parse_id3_transport_timestamp(audio_raw);
    let base_pts = id3_pts.unwrap_or(fallback_pts);

    // Parse all ADTS frames in order.
    let mut frames: Vec<(&[u8], u32)> = Vec::new();
    while cur + 7 <= audio_raw.len() {
        // Sync to 12-bit ADTS syncword 0xFFF (with layer == 00).
        if audio_raw[cur] != 0xFF || (audio_raw[cur + 1] & 0xF6) != 0xF0 {
            cur += 1;
            continue;
        }
        let sr_idx = ((audio_raw[cur + 2] >> 2) & 0x0F) as usize;
        let sample_rate = MPEG4_SAMPLE_RATES[sr_idx];
        let frame_len = (((audio_raw[cur + 3] & 0x03) as usize) << 11)
            | ((audio_raw[cur + 4] as usize) << 3)
            | ((audio_raw[cur + 5] >> 5) as usize);
        if sample_rate == 0 || frame_len < 7 || cur + frame_len > audio_raw.len() {
            break;
        }
        frames.push((&audio_raw[cur..cur + frame_len], sample_rate));
        cur += frame_len;
    }

    if frames.is_empty() {
        return (STREAM_TYPE_ADTS_AAC, Vec::new());
    }

    let sample_rate = frames[0].1 as u64;
    let mut units = Vec::with_capacity(frames.len().div_ceil(ADTS_FRAMES_PER_PES));
    let mut idx = 0usize;
    while idx < frames.len() {
        let group_end = (idx + ADTS_FRAMES_PER_PES).min(frames.len());
        let pts = (base_pts + (idx as u64 * 1024 * 90_000) / sample_rate) & 0x1_FFFF_FFFF;
        let payload_len: usize = frames[idx..group_end].iter().map(|(f, _)| f.len()).sum();
        let mut pes = Vec::with_capacity(14 + payload_len);
        // PES header: start code + audio stream_id + length + flags + PTS.
        pes.extend_from_slice(&[0x00, 0x00, 0x01, PES_AUDIO_STREAM_ID]);
        let pes_packet_len = 8usize + payload_len;
        if pes_packet_len <= 0xFFFF {
            pes.extend_from_slice(&(pes_packet_len as u16).to_be_bytes());
        } else {
            pes.extend_from_slice(&0u16.to_be_bytes());
        }
        pes.push(0x80); // '10' marker
        pes.push(0x80); // PTS only
        pes.push(0x05); // PTS header data length
        pes.extend_from_slice(&encode_pts(pts, 0x02));
        for &(frame, _) in &frames[idx..group_end] {
            pes.extend_from_slice(frame);
        }
        let packets = packetize_pes(audio_pid, &pes, state);
        units.push(TimedAudioUnit { pts, packets });
        idx = group_end;
    }

    (STREAM_TYPE_ADTS_AAC, units)
}

fn extract_ts_audio_units(
    audio_ts: &[u8],
    target_audio_pid: u16,
    fallback_pts: u64,
    state: &mut LiveTsMuxState,
) -> (u8, Vec<TimedAudioUnit>) {
    let Some(start) = find_ts_sync(audio_ts) else {
        return (STREAM_TYPE_ADTS_AAC, Vec::new());
    };
    let aligned = &audio_ts[start..];
    let Some(pmt) = parse_pat_and_pmt(aligned) else {
        return (STREAM_TYPE_ADTS_AAC, Vec::new());
    };
    let Some(audio_es) = pmt
        .streams
        .iter()
        .find(|es| is_audio_stream_type(es.stream_type))
        .or_else(|| pmt.streams.first())
    else {
        return (STREAM_TYPE_ADTS_AAC, Vec::new());
    };
    let src_pid = audio_es.pid;
    let stream_type = audio_es.stream_type;

    let mut units: Vec<TimedAudioUnit> = Vec::new();
    let mut off = 0usize;
    while off + TS_PACKET_SIZE <= aligned.len() {
        let pkt = &aligned[off..off + TS_PACKET_SIZE];
        off += TS_PACKET_SIZE;
        if pkt[0] != TS_SYNC_BYTE {
            continue;
        }
        let pid = (((pkt[1] & 0x1F) as u16) << 8) | (pkt[2] as u16);
        if pid != src_pid {
            continue;
        }
        let mut copy = [0u8; TS_PACKET_SIZE];
        copy.copy_from_slice(pkt);
        // Remap PID to target_audio_pid and re-stamp continuous CC.
        copy[1] = (copy[1] & 0xE0) | (((target_audio_pid >> 8) as u8) & 0x1F);
        copy[2] = (target_audio_pid & 0xFF) as u8;
        if (copy[3] & 0x10) != 0 {
            let cc = state.next_audio_cc();
            copy[3] = (copy[3] & 0xF0) | cc;
        }
        let pusi = (copy[1] & 0x40) != 0;
        if pusi || units.is_empty() {
            let pts = extract_pes_pts_from_packet(&copy)
                .or_else(|| units.last().map(|u| u.pts))
                .unwrap_or(fallback_pts);
            units.push(TimedAudioUnit {
                pts,
                packets: vec![copy],
            });
        } else if let Some(last) = units.last_mut() {
            last.packets.push(copy);
        }
    }
    (stream_type, units)
}

fn packetize_pes(pid: u16, pes: &[u8], state: &mut LiveTsMuxState) -> Vec<[u8; TS_PACKET_SIZE]> {
    let mut packets = Vec::with_capacity(pes.len().div_ceil(184));
    let mut off = 0usize;
    let mut first = true;
    while off < pes.len() {
        let mut pkt = [0xFFu8; TS_PACKET_SIZE];
        let remaining = pes.len() - off;
        let cc = state.next_audio_cc();
        pkt[0] = TS_SYNC_BYTE;
        pkt[1] = (if first { 0x40 } else { 0x00 }) | (((pid >> 8) as u8) & 0x1F);
        pkt[2] = (pid & 0xFF) as u8;
        if remaining >= 184 {
            pkt[3] = 0x10 | cc; // payload only
            pkt[4..TS_PACKET_SIZE].copy_from_slice(&pes[off..off + 184]);
            off += 184;
        } else {
            let pad_needed = 184 - remaining;
            pkt[3] = 0x30 | cc; // adaptation + payload
            if pad_needed == 1 {
                pkt[4] = 0; // adaptation_field_length = 0 (1 byte total)
                pkt[5..5 + remaining].copy_from_slice(&pes[off..]);
            } else {
                pkt[4] = (pad_needed - 1) as u8;
                pkt[5] = 0x00; // flags = 0; pkt[6..4+pad_needed] already 0xFF stuffing
                let payload_start = 4 + pad_needed;
                pkt[payload_start..payload_start + remaining].copy_from_slice(&pes[off..]);
            }
            off = pes.len();
        }
        packets.push(pkt);
        first = false;
    }
    packets
}

fn build_pat_packet(program_number: u16, pmt_pid: u16, cc: u8) -> [u8; TS_PACKET_SIZE] {
    let mut section = Vec::with_capacity(16);
    section.push(0x00); // table_id = PAT
    let section_length: u16 = 5 + 4 + 4; // header tail + 1 program + CRC
    section.push(0xB0 | ((section_length >> 8) as u8 & 0x0F));
    section.push((section_length & 0xFF) as u8);
    section.extend_from_slice(&0x0001u16.to_be_bytes()); // transport_stream_id
    section.push(0xC1); // version 0, current_next = 1
    section.push(0x00); // section_number
    section.push(0x00); // last_section_number
    section.extend_from_slice(&program_number.to_be_bytes());
    section.push(0xE0 | ((pmt_pid >> 8) as u8 & 0x1F));
    section.push((pmt_pid & 0xFF) as u8);
    let crc = mpeg2_crc32(&section);
    section.extend_from_slice(&crc.to_be_bytes());
    wrap_psi_packet(PAT_PID, &section, cc)
}

fn build_pmt_packet(
    program_number: u16,
    pmt_pid: u16,
    pcr_pid: u16,
    program_info: &[u8],
    streams: &[EsEntry],
    cc: u8,
) -> [u8; TS_PACKET_SIZE] {
    let mut body = Vec::new();
    body.extend_from_slice(&program_number.to_be_bytes());
    body.push(0xC1); // version 0, current_next = 1
    body.push(0x00); // section_number
    body.push(0x00); // last_section_number
    body.push(0xE0 | ((pcr_pid >> 8) as u8 & 0x1F));
    body.push((pcr_pid & 0xFF) as u8);
    let pi_len = program_info.len().min(64);
    body.push(0xF0 | ((pi_len >> 8) as u8 & 0x0F));
    body.push((pi_len & 0xFF) as u8);
    body.extend_from_slice(&program_info[..pi_len]);
    for es in streams {
        body.push(es.stream_type);
        body.push(0xE0 | ((es.pid >> 8) as u8 & 0x1F));
        body.push((es.pid & 0xFF) as u8);
        let dlen = es.descriptors.len().min(64);
        body.push(0xF0 | ((dlen >> 8) as u8 & 0x0F));
        body.push((dlen & 0xFF) as u8);
        body.extend_from_slice(&es.descriptors[..dlen]);
    }
    let section_length = (body.len() + 4) as u16;
    let mut section = Vec::with_capacity(3 + body.len() + 4);
    section.push(0x02); // table_id = PMT
    section.push(0xB0 | ((section_length >> 8) as u8 & 0x0F));
    section.push((section_length & 0xFF) as u8);
    section.extend_from_slice(&body);
    let crc = mpeg2_crc32(&section);
    section.extend_from_slice(&crc.to_be_bytes());
    wrap_psi_packet(pmt_pid, &section, cc)
}

fn wrap_psi_packet(pid: u16, section: &[u8], cc: u8) -> [u8; TS_PACKET_SIZE] {
    let mut pkt = [0xFFu8; TS_PACKET_SIZE];
    pkt[0] = TS_SYNC_BYTE;
    pkt[1] = 0x40 | (((pid >> 8) as u8) & 0x1F); // PUSI = 1
    pkt[2] = (pid & 0xFF) as u8;
    pkt[3] = 0x10 | (cc & 0x0F); // payload only
    pkt[4] = 0x00; // pointer_field = 0
    let copy_len = section.len().min(TS_PACKET_SIZE - 5);
    pkt[5..5 + copy_len].copy_from_slice(&section[..copy_len]);
    pkt
}

#[cfg(test)]
mod tests {
    use super::*;

    fn synthetic_adts_frame(payload_len: usize) -> Vec<u8> {
        let total = 7 + payload_len;
        let mut f = vec![0xAAu8; total];
        f[0] = 0xFF;
        f[1] = 0xF1; // MPEG-4, Layer 0, no CRC
        f[2] = 0x50; // AAC-LC, 44100 Hz (idx 4), stereo
        f[3] = 0x80 | (((total >> 11) & 0x03) as u8);
        f[4] = ((total >> 3) & 0xFF) as u8;
        f[5] = (((total & 0x07) as u8) << 5) | 0x1F;
        f[6] = 0xFC;
        f
    }

    fn synthetic_id3_with_pts(pts: u64) -> Vec<u8> {
        const OWNER: &[u8] = b"com.apple.streaming.transportStreamTimestamp\0";
        let frame_body_len = OWNER.len() + 8;
        let tag_len = 10 + frame_body_len;
        let mut out = Vec::with_capacity(10 + tag_len);
        out.extend_from_slice(b"ID3");
        out.push(3); // v2.3
        out.push(0);
        out.push(0);
        out.push(((tag_len >> 21) & 0x7F) as u8);
        out.push(((tag_len >> 14) & 0x7F) as u8);
        out.push(((tag_len >> 7) & 0x7F) as u8);
        out.push((tag_len & 0x7F) as u8);
        out.extend_from_slice(b"PRIV");
        out.extend_from_slice(&(frame_body_len as u32).to_be_bytes());
        out.extend_from_slice(&[0, 0]);
        out.extend_from_slice(OWNER);
        out.extend_from_slice(&pts.to_be_bytes());
        out
    }

    #[test]
    fn parses_id3_apple_transport_stream_timestamp() {
        let mut buf = synthetic_id3_with_pts(930_149_355);
        buf.extend_from_slice(&synthetic_adts_frame(16));
        let (pts, off) = parse_id3_transport_timestamp(&buf);
        assert_eq!(pts, Some(930_149_355));
        assert_eq!(&buf[off..off + 2], &[0xFF, 0xF1]);
    }

    #[test]
    fn merges_video_ts_with_packed_adts_audio() {
        let mut video_ts = Vec::new();
        video_ts.extend_from_slice(&build_pat_packet(1, 0x1000, 0));
        video_ts.extend_from_slice(&build_pmt_packet(
            1,
            0x1000,
            0x0100,
            &[],
            &[EsEntry {
                stream_type: 0x1B, // H.264
                pid: 0x0100,
                descriptors: Vec::new(),
            }],
            0,
        ));
        let mut vstate = LiveTsMuxState::new();
        let mut vpes = vec![0x00, 0x00, 0x01, 0xE0, 0x00, 0x00, 0x80, 0x80, 0x05];
        vpes.extend_from_slice(&encode_pts(90_000, 0x02));
        vpes.extend_from_slice(&[0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84]);
        for p in packetize_pes(0x0100, &vpes, &mut vstate) {
            video_ts.extend_from_slice(&p);
        }

        let mut audio_raw = synthetic_id3_with_pts(90_000);
        for _ in 0..6 {
            audio_raw.extend_from_slice(&synthetic_adts_frame(20));
        }

        let mut mux_state = LiveTsMuxState::new();
        let merged = merge_ts_video_and_audio(&video_ts, &audio_raw, &mut mux_state);
        assert_eq!(merged.len() % TS_PACKET_SIZE, 0);
        let pmt = parse_pat_and_pmt(&merged).expect("combined PMT");
        assert_eq!(pmt.streams.len(), 2);
        assert_eq!(pmt.streams[0].stream_type, 0x1B);
        assert_eq!(pmt.streams[0].pid, 0x0100);
        assert_eq!(pmt.streams[1].stream_type, STREAM_TYPE_ADTS_AAC);
        assert_eq!(pmt.streams[1].pid, 0x0101);
        let audio_pkts = merged
            .chunks_exact(TS_PACKET_SIZE)
            .filter(|p| ((((p[1] & 0x1F) as u16) << 8) | p[2] as u16) == 0x0101)
            .count();
        assert!(audio_pkts >= 2);
    }
}
