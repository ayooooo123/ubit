//! Default/original audio track scoring, selection, and stream rendition planning.
//!
//! Prefers default and original audio tracks over auto-dubbed or audio-description tracks,
//! and preserves muxed MP4 (H.264/AAC) renditions alongside adaptive Virtual-WebM renditions
//! so Chromecast and legacy MP4 receivers always have a directly playable stream.

use std::collections::HashSet;

use serde::de::{self, Deserializer};
use serde::{Deserialize, Serialize};
use serde_json::Value;

fn de_string_or_number<'de, D>(deserializer: D) -> Result<String, D::Error>
where
    D: Deserializer<'de>,
{
    let val = Value::deserialize(deserializer)?;
    match val {
        Value::String(s) => Ok(s),
        Value::Number(n) => Ok(n.to_string()),
        Value::Null => Ok(String::new()),
        other => Err(de::Error::custom(format!(
            "expected string or number, got {other}"
        ))),
    }
}

fn de_opt_u64_lenient<'de, D>(deserializer: D) -> Result<Option<u64>, D::Error>
where
    D: Deserializer<'de>,
{
    let val = Option::<Value>::deserialize(deserializer)?;
    match val {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Number(n)) => Ok(n
            .as_u64()
            .or_else(|| n.as_f64().filter(|f| *f >= 0.0).map(|f| f as u64))),
        Some(Value::String(s)) => Ok(s.trim().parse::<u64>().ok()),
        _ => Ok(None),
    }
}

fn de_opt_u32_lenient<'de, D>(deserializer: D) -> Result<Option<u32>, D::Error>
where
    D: Deserializer<'de>,
{
    Ok(de_opt_u64_lenient(deserializer)?.and_then(|v| u32::try_from(v).ok()))
}

fn de_opt_f64_lenient<'de, D>(deserializer: D) -> Result<Option<f64>, D::Error>
where
    D: Deserializer<'de>,
{
    let val = Option::<Value>::deserialize(deserializer)?;
    match val {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Number(n)) => Ok(n.as_f64()),
        Some(Value::String(s)) => Ok(s.trim().parse::<f64>().ok()),
        _ => Ok(None),
    }
}

/// Nested `audioTrack` metadata emitted by YouTube InnerTube and `ubit info --json`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AudioTrackInfo {
    #[serde(default)]
    pub id: Option<String>,
    #[serde(default, alias = "displayName")]
    pub display_name: Option<String>,
    #[serde(default, alias = "audioIsDefault")]
    pub audio_is_default: Option<bool>,
}

/// Inclusive byte range metadata (`initRange` / `indexRange`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ByteRangeMeta {
    #[serde(default, deserialize_with = "de_opt_u64_lenient")]
    pub start: Option<u64>,
    #[serde(default, deserialize_with = "de_opt_u64_lenient")]
    pub end: Option<u64>,
}

impl ByteRangeMeta {
    pub fn end_or_zero(&self) -> u64 {
        self.end.unwrap_or(0)
    }
}

/// Media format descriptor compatible with both `ubit info --json` and YouTube InnerTube JSON.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct StreamFormat {
    #[serde(default, alias = "itag", deserialize_with = "de_string_or_number")]
    pub id: String,
    #[serde(default)]
    pub url: String,
    #[serde(default)]
    pub ext: String,
    #[serde(default)]
    pub proto: String,
    #[serde(default)]
    pub vcodec: Option<String>,
    #[serde(default)]
    pub acodec: Option<String>,
    #[serde(default, alias = "mimeType")]
    pub mime_type: Option<String>,
    #[serde(default, deserialize_with = "de_opt_u32_lenient")]
    pub width: Option<u32>,
    #[serde(default, deserialize_with = "de_opt_u32_lenient")]
    pub height: Option<u32>,
    #[serde(default, deserialize_with = "de_opt_f64_lenient")]
    pub fps: Option<f64>,
    #[serde(
        default,
        alias = "averageBitrate",
        alias = "tbr",
        deserialize_with = "de_opt_u64_lenient"
    )]
    pub bitrate: Option<u64>,
    #[serde(
        default,
        alias = "contentLength",
        deserialize_with = "de_opt_u64_lenient"
    )]
    pub filesize: Option<u64>,
    #[serde(default, alias = "qualityLabel")]
    pub quality_label: Option<String>,
    #[serde(default, alias = "lang")]
    pub language: Option<String>,
    #[serde(default, alias = "formatNote", alias = "note")]
    pub format_note: Option<String>,
    #[serde(default, alias = "audioTrackId")]
    pub audio_track_id: Option<String>,
    #[serde(default, alias = "audioTrackName")]
    pub audio_track_name: Option<String>,
    #[serde(default, alias = "audioIsDefault", alias = "isDefault")]
    pub audio_is_default: Option<bool>,
    #[serde(default, alias = "isOriginal")]
    pub is_original: Option<bool>,
    #[serde(default, alias = "audioTrack")]
    pub audio_track: Option<AudioTrackInfo>,
    #[serde(default, alias = "indexRange")]
    pub index_range: Option<ByteRangeMeta>,
    #[serde(default, alias = "isLive")]
    pub is_live: bool,
}

fn contains_word(haystack: &str, word: &str) -> bool {
    if word.is_empty() || haystack.len() < word.len() {
        return false;
    }
    let bytes = haystack.as_bytes();
    let mut start = 0;
    while let Some(rel) = haystack[start..].find(word) {
        let pos = start + rel;
        let end = pos + word.len();
        let left_ok = pos == 0 || !bytes[pos - 1].is_ascii_alphanumeric();
        let right_ok = end == bytes.len() || !bytes[end].is_ascii_alphanumeric();
        if left_ok && right_ok {
            return true;
        }
        start = pos + word.len();
    }
    false
}

fn starts_with_word(haystack: &str, prefix: &str) -> bool {
    if !haystack.starts_with(prefix) {
        return false;
    }
    haystack
        .as_bytes()
        .get(prefix.len())
        .is_none_or(|b| !b.is_ascii_alphanumeric())
}

impl StreamFormat {
    /// Returns whether this track is explicitly marked as the default audio track.
    pub fn effective_audio_is_default(&self) -> Option<bool> {
        self.audio_is_default
            .or_else(|| self.audio_track.as_ref().and_then(|t| t.audio_is_default))
    }

    /// Returns the effective track ID (e.g. `"en.4"`).
    pub fn effective_track_id(&self) -> &str {
        self.audio_track
            .as_ref()
            .and_then(|t| t.id.as_deref())
            .or(self.audio_track_id.as_deref())
            .unwrap_or("")
    }

    /// Returns the effective track display name / format note.
    pub fn effective_display_name(&self) -> &str {
        self.audio_track
            .as_ref()
            .and_then(|t| t.display_name.as_deref())
            .or(self.audio_track_name.as_deref())
            .or(self.format_note.as_deref())
            .unwrap_or("")
    }

    /// Returns whether this track represents the original audio track (and not a dubbed or
    /// audio-description track).
    pub fn effective_is_original(&self) -> bool {
        let display = self.effective_display_name().to_ascii_lowercase();
        if contains_word(&display, "dubbed") || contains_word(&display, "descriptive") {
            return false;
        }
        if self.is_original == Some(true) {
            return true;
        }
        let track_id = self.effective_track_id().to_ascii_lowercase();
        let lang = self.language.as_deref().unwrap_or("").to_ascii_lowercase();
        track_id.ends_with(".4")
            || contains_word(&display, "original")
            || contains_word(&display, "orig")
            || lang.contains("orig")
    }

    /// Normalized container extension (`"webm"`, `"mp4"`, `"m4a"`, etc.).
    pub fn effective_ext(&self) -> String {
        if !self.ext.is_empty() {
            return self.ext.to_ascii_lowercase();
        }
        if let Some(mime) = &self.mime_type {
            let low = mime.to_ascii_lowercase();
            if low.contains("webm") {
                return "webm".to_owned();
            }
            if low.starts_with("audio/mp4") {
                return "m4a".to_owned();
            }
            if low.contains("mp4") {
                return "mp4".to_owned();
            }
        }
        String::new()
    }

    pub fn is_timeline(&self) -> bool {
        self.id.to_ascii_lowercase().starts_with("timeline-")
    }

    pub fn is_hls(&self) -> bool {
        if self.proto.eq_ignore_ascii_case("hls") {
            return true;
        }
        let lower_url = self.url.to_ascii_lowercase();
        let path_part = lower_url.split(['?', '#']).next().unwrap_or("");
        path_part.ends_with(".m3u8")
    }

    pub fn has_video(&self) -> bool {
        if let Some(v) = self.vcodec.as_deref() {
            if !v.is_empty() {
                return !v.eq_ignore_ascii_case("none");
            }
        }
        if let Some(mime) = self.mime_type.as_deref() {
            if mime.to_ascii_lowercase().starts_with("video/") {
                return true;
            }
            if mime.to_ascii_lowercase().starts_with("audio/") {
                return false;
            }
        }
        self.height.unwrap_or(0) > 0
    }

    pub fn has_audio(&self) -> bool {
        if let Some(a) = self.acodec.as_deref() {
            if !a.is_empty() {
                return !a.eq_ignore_ascii_case("none");
            }
        }
        if let Some(mime) = self.mime_type.as_deref() {
            let low = mime.to_ascii_lowercase();
            if low.starts_with("audio/") {
                return true;
            }
            if let Some(idx) = low.find("codecs=\"") {
                let codecs = &low[idx + 8..];
                if let Some(end) = codecs.find('"') {
                    return codecs[..end].contains(',');
                }
            }
        }
        !self.has_video()
    }

    pub fn is_audio_only(&self) -> bool {
        self.has_audio() && !self.has_video()
    }

    pub fn is_video_only(&self) -> bool {
        self.has_video() && !self.has_audio()
    }

    pub fn is_muxed(&self) -> bool {
        self.has_video() && self.has_audio()
    }
}

/// Scores an audio format so default and original tracks strongly beat auto-dubbed or descriptive
/// tracks while untagged single-language tracks remain preferred over explicitly secondary tracks.
pub fn audio_track_score(format: &StreamFormat) -> i32 {
    let mut score = 0i32;
    let track_id = format.effective_track_id().to_ascii_lowercase();
    let display = format.effective_display_name().to_ascii_lowercase();
    let lang = format
        .language
        .as_deref()
        .unwrap_or("")
        .to_ascii_lowercase();
    let audio_is_default = format.effective_audio_is_default();

    if audio_is_default == Some(true) {
        score += 1000;
    }

    let is_orig = format.is_original == Some(true)
        || contains_word(&display, "original")
        || contains_word(&display, "orig")
        || lang.contains("orig")
        || track_id.ends_with(".4");
    if is_orig {
        score += 500;
    }

    if contains_word(&display, "dubbed") || contains_word(&display, "descriptive") {
        score -= 400;
    } else if audio_is_default == Some(false) && !is_orig {
        score -= 250;
    }

    let has_track = format.audio_track.is_some()
        || !track_id.is_empty()
        || !display.is_empty()
        || audio_is_default.is_some();
    if !has_track && lang.is_empty() {
        score += 200;
    }

    if starts_with_word(&lang, "en")
        || starts_with_word(&track_id, "en")
        || contains_word(&display, "english")
    {
        score += 100;
    }

    score
}

/// Scores a raw JSON format object (from `Client::info_json` or YouTube InnerTube) using the same
/// rules as [`audio_track_score`].
pub fn audio_track_score_json(value: &Value) -> i32 {
    serde_json::from_value::<StreamFormat>(value.clone())
        .map(|f| audio_track_score(&f))
        .unwrap_or(0)
}

/// Picks the preferred audio format from `formats`, maximizing [`audio_track_score`] and breaking
/// ties by bitrate (falling back to filesize).
pub fn pick_preferred_audio<'a>(formats: &'a [StreamFormat]) -> Option<&'a StreamFormat> {
    let mut best = formats.first()?;
    let mut best_score = audio_track_score(best);
    let mut best_br = best.bitrate.or(best.filesize).unwrap_or(0);
    for cur in &formats[1..] {
        let sc = audio_track_score(cur);
        let br = cur.bitrate.or(cur.filesize).unwrap_or(0);
        if sc > best_score || (sc == best_score && br > best_br) {
            best = cur;
            best_score = sc;
            best_br = br;
        }
    }
    Some(best)
}

/// Picks the preferred audio format from a slice of raw JSON format objects.
pub fn pick_preferred_audio_json<'a>(formats: &'a [Value]) -> Option<&'a Value> {
    let mut best = formats.first()?;
    let mut best_score = audio_track_score_json(best);
    let json_br = |v: &Value| -> u64 {
        for key in ["averageBitrate", "bitrate", "tbr", "filesize", "contentLength"] {
            if let Some(n) = v.get(key) {
                if let Some(u) = n.as_u64() {
                    if u > 0 {
                        return u;
                    }
                } else if let Some(s) = n.as_str() {
                    if let Ok(u) = s.trim().parse::<u64>() {
                        if u > 0 {
                            return u;
                        }
                    }
                }
            }
        }
        0
    };
    let mut best_br = json_br(best);
    for cur in &formats[1..] {
        let sc = audio_track_score_json(cur);
        let br = json_br(cur);
        if sc > best_score || (sc == best_score && br > best_br) {
            best = cur;
            best_score = sc;
            best_br = br;
        }
    }
    Some(best)
}

/// Transport/remux strategy selected for a playable stream rendition.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum RenditionKind {
    /// Adaptive VP9/WebM video + Opus/WebM audio paired for Virtual-WebM streaming.
    VirtualWebm {
        video_id: String,
        video_url: String,
        video_size: u64,
        video_index_end: u64,
        audio_id: String,
        audio_url: String,
        audio_size: u64,
        audio_index_end: u64,
    },
    /// Directly playable progressive HTTP video (e.g. muxed H.264/AAC MP4 for Chromecast).
    DirectHttp {
        url: String,
        ext: String,
        content_type: String,
        size_bytes: u64,
    },
    /// HLS playlist streamable as linear MPEG-TS via `hls_ts`.
    HlsTs { playlist_url: String },
    /// Standalone audio-only stream.
    AudioOnly {
        url: String,
        ext: String,
        content_type: String,
        size_bytes: u64,
    },
}

/// A planned stream quality entry ready to be exposed to players and cast receivers.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct StreamRendition {
    pub id: String,
    pub height: u32,
    pub fps: f64,
    pub codec: String,
    pub direct_url: Option<String>,
    pub kind: RenditionKind,
}

fn sort_video_desc(a: &&StreamFormat, b: &&StreamFormat) -> std::cmp::Ordering {
    b.height
        .unwrap_or(0)
        .cmp(&a.height.unwrap_or(0))
        .then_with(|| {
            let bf = b.fps.unwrap_or(0.0);
            let af = a.fps.unwrap_or(0.0);
            bf.total_cmp(&af)
        })
        .then_with(|| b.bitrate.unwrap_or(0).cmp(&a.bitrate.unwrap_or(0)))
}

/// Plans playable renditions from extracted `ubit` formats:
/// - Picks the default/original audio track over auto-dubbed tracks for Virtual-WebM and audio-only.
/// - Pairs WebM video-only tracks with the preferred WebM audio track into `VirtualWebm` entries.
/// - Preserves one muxed MP4 (H.264/AAC) rendition per height (suffixed `-mp4` if a Virtual-WebM
///   entry already occupies that height) so Chromecast receivers keep a directly playable stream.
/// - Preserves one HLS rendition per height (suffixed `-hls` if that height is already occupied).
pub fn select_stream_renditions(formats: &[StreamFormat]) -> Vec<StreamRendition> {
    let valid: Vec<&StreamFormat> = formats
        .iter()
        .filter(|f| !f.url.is_empty() && !f.is_timeline())
        .collect();

    let mut direct_muxed: Vec<&StreamFormat> = valid
        .iter()
        .copied()
        .filter(|f| !f.is_hls() && f.is_muxed())
        .collect();
    direct_muxed.sort_by(sort_video_desc);

    let mut hls_muxed: Vec<&StreamFormat> = valid
        .iter()
        .copied()
        .filter(|f| f.is_hls() && f.is_muxed())
        .collect();
    hls_muxed.sort_by(sort_video_desc);

    let mut audio_only: Vec<StreamFormat> = valid
        .iter()
        .copied()
        .filter(|f| !f.is_hls() && f.is_audio_only())
        .cloned()
        .collect();
    audio_only.sort_by(|a, b| {
        audio_track_score(b)
            .cmp(&audio_track_score(a))
            .then_with(|| b.bitrate.unwrap_or(0).cmp(&a.bitrate.unwrap_or(0)))
    });

    let webm_audios: Vec<StreamFormat> = audio_only
        .iter()
        .filter(|f| f.effective_ext() == "webm" && f.filesize.unwrap_or(0) > 0)
        .cloned()
        .collect();
    let best_webm_audio = pick_preferred_audio(&webm_audios);

    let mut webm_videos: Vec<&StreamFormat> = if best_webm_audio.is_some() {
        valid
            .iter()
            .copied()
            .filter(|f| {
                !f.is_hls()
                    && f.effective_ext() == "webm"
                    && f.is_video_only()
                    && f.filesize.unwrap_or(0) > 0
                    && f.height.unwrap_or(0) > 0
            })
            .collect()
    } else {
        Vec::new()
    };
    webm_videos.sort_by(sort_video_desc);

    let mut seen_heights = HashSet::new();
    let mut seen_mp4 = HashSet::new();
    let mut seen_hls = HashSet::new();
    let mut renditions = Vec::new();

    if let Some(wa) = best_webm_audio {
        for vf in webm_videos {
            let h = vf.height.unwrap_or(0);
            if h == 0 || !seen_heights.insert(h) {
                continue;
            }
            renditions.push(StreamRendition {
                id: format!("{h}p"),
                height: h,
                fps: vf.fps.unwrap_or(0.0),
                codec: "vp9+opus".to_owned(),
                direct_url: None,
                kind: RenditionKind::VirtualWebm {
                    video_id: vf.id.clone(),
                    video_url: vf.url.clone(),
                    video_size: vf.filesize.unwrap_or(0),
                    video_index_end: vf.index_range.map_or(0, |r| r.end_or_zero()),
                    audio_id: wa.id.clone(),
                    audio_url: wa.url.clone(),
                    audio_size: wa.filesize.unwrap_or(0),
                    audio_index_end: wa.index_range.map_or(0, |r| r.end_or_zero()),
                },
            });
        }
    }

    for mf in direct_muxed {
        let h = mf.height.filter(|&v| v > 0).unwrap_or(720);
        let ext = if mf.effective_ext() == "webm" {
            "webm"
        } else {
            "mp4"
        };
        if ext == "webm" && seen_heights.contains(&h) {
            continue;
        }
        if ext == "mp4" && !seen_mp4.insert(h) {
            continue;
        }
        let first_at_height = seen_heights.insert(h);
        let id = if first_at_height {
            format!("{h}p")
        } else {
            format!("{h}p-mp4")
        };
        let codec = if ext == "mp4" { "h264+aac" } else { "vp9+opus" };
        let content_type = if ext == "webm" {
            "video/webm"
        } else {
            "video/mp4"
        };
        renditions.push(StreamRendition {
            id,
            height: h,
            fps: mf.fps.unwrap_or(0.0),
            codec: codec.to_owned(),
            direct_url: Some(mf.url.clone()),
            kind: RenditionKind::DirectHttp {
                url: mf.url.clone(),
                ext: ext.to_owned(),
                content_type: content_type.to_owned(),
                size_bytes: mf.filesize.unwrap_or(0),
            },
        });
    }

    for hf in hls_muxed {
        let h = hf.height.filter(|&v| v > 0).unwrap_or(720);
        if !seen_hls.insert(h) {
            continue;
        }
        let first_at_height = seen_heights.insert(h);
        let id = if first_at_height {
            format!("{h}p")
        } else {
            format!("{h}p-hls")
        };
        renditions.push(StreamRendition {
            id,
            height: h,
            fps: hf.fps.unwrap_or(0.0),
            codec: "mpegts".to_owned(),
            direct_url: Some(hf.url.clone()),
            kind: RenditionKind::HlsTs {
                playlist_url: hf.url.clone(),
            },
        });
    }

    renditions.sort_by(|a, b| b.height.cmp(&a.height));

    if !audio_only.is_empty() {
        let m4a_hi_pool: Vec<StreamFormat> = audio_only
            .iter()
            .filter(|f| {
                let ext = f.effective_ext();
                (ext == "m4a" || ext == "mp4") && f.bitrate.unwrap_or(0) >= 96_000
            })
            .cloned()
            .collect();
        let chosen = pick_preferred_audio(&m4a_hi_pool).or_else(|| audio_only.first());
        if let Some(af) = chosen {
            let ext = {
                let e = af.effective_ext();
                if e.is_empty() {
                    "m4a".to_owned()
                } else {
                    e
                }
            };
            let content_type = if ext == "webm" {
                "audio/webm"
            } else {
                "audio/mp4"
            };
            renditions.push(StreamRendition {
                id: "audio".to_owned(),
                height: 0,
                fps: 0.0,
                codec: if ext == "webm" {
                    "opus".to_owned()
                } else {
                    "aac".to_owned()
                },
                direct_url: Some(af.url.clone()),
                kind: RenditionKind::AudioOnly {
                    url: af.url.clone(),
                    ext,
                    content_type: content_type.to_owned(),
                    size_bytes: af.filesize.unwrap_or(0),
                },
            });
        }
    }

    renditions
}
