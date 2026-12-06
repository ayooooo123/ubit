# Using `ubit` from AI Agents & Automated Pipelines

`ubit` is designed as a deterministic, zero-paywall media acquisition and clip-extraction tool for autonomous agents, scripts, multimodal VLM workflows, and ASR pipelines.

A single 1.6 MB native macOS `arm64` binary (`ubit`) handles extraction across 35+ sites, multi-connection work-stealing HTTP `Range` downloads, HLS/DASH segment assembly, `sidx` byte-range clip trimming, ISO-BMFF MP4/M4A muxing, and `AudioToolbox`/`AVFoundation` WAV/FLAC/MOV conversion — with **no Python, no `yt-dlp`, and no `ffmpeg` required** for standard containers.

---

## 1. Quick Discovery (`--llms`)

Any agent can query the installed binary directly for its machine-readable contract:

```sh
ubit --llms
```

Install the agent skill directly into Claude Code, Codex, OMP, or `.agents`:

```sh
npx skills add https://github.com/ayooooo123/ubit
```

---

## 2. Non-Interactive Invocation Patterns for Agents

Always pass `--no-library` for temporary/scratch agent tasks so ephemeral downloads do not clutter the user's GUI history, or set `UBIT_CONFIG_DIR` to isolate state completely.

### Pattern A: One-Shot Path Capture (`--quiet`)
Prints **only** the final absolute path(s) on `stdout` (one path per line) and exits `0`:

```sh
VIDEO_PATH="$(ubit get -q 720 --no-library --quiet -o /tmp/work 'https://www.youtube.com/watch?v=aqz-KE-bpKQ')"
```

### Pattern B: Fast Byte-Range Clip Extraction (`--section`) for Multimodal / VLM Inspection
When an agent only needs to inspect or verify a specific timestamp window (e.g., `1:15` to `1:30` of a 2-hour video), `--section` reads the remote MP4 `sidx` Segment Index in the first 64 KB and fetches **only** the `init` box plus the overlapping byte ranges, cutting cleanly on the preceding sync keyframe:

```sh
ubit get -q 720 --section 1:15-1:30 --no-library --quiet -o /tmp/clips "$URL"
```

### Pattern C: Zero-FFmpeg 16-bit PCM WAV Extraction for Whisper / ASR
Extracts audio only and converts directly to `pcm_s16le` 44.1 kHz stereo `.wav` via macOS `AudioToolbox` (zero external dependencies):

```sh
AUDIO_WAV="$(ubit get -a --to wav --section 0:00-5:00 --no-library --quiet -o /tmp/asr "$URL")"
```

### Pattern D: Structured Metadata & Subtitle Probe (`ubit info --json`)
Inspect available qualities, codecs, byte sizes, durations, chapters, playlist items, and subtitle tracks **before** downloading bytes:

```sh
ubit info --json "$URL"
```

Optional request-shaping flags apply to both `info` and `formats`:

```sh
ubit info --json --referer "$EMBED_FRAME_URL" --header "Origin: https://embed.example.net" "$MANIFEST_URL"
ubit formats --user-agent "$UA" "$URL"
```

### Pattern E: Hands-off Manifest Capture from Embed Pages (`ubit capture`)
For pages that hide their stream behind an embedded player, `ubit capture` opens the page in a real (windowed) WebKit browser, starts playback automatically, and prints the manifest with the exact request headers a headless consumer needs:

```sh
ubit capture --json --timeout 240 "https://example-embed.site/movie/tt1234567"
```

The JSON object contains `url` (manifest), `kind` (`HLS`/`DASH`/`MP4`), `title`, `referer`, `headers` (including `Origin`), `cookieSource`, `userAgent`, and `ipFamily`. Fetch the manifest and every segment request with these headers. Windowed capture is macOS only — the capture window must be visible.

**VM capture (`--vm`):** pass `--vm` (or set `UBIT_VM_AGENT=http://127.0.0.1:8931`) to load the page inside an isolated VM capture agent instead of a local window. The host receives only the capture JSON; the untrusted page never touches the host browser. The same `UBIT_VM_AGENT` setting makes the app's auto-recapture for expired browser-captured streams use the VM agent. Sites that gate playback behind an interactive user-verification step may still need windowed macOS capture, where the step re-solves automatically. To keep untrusted fetches off the host, download with `--proxy socks5://127.0.0.1:1080` (the VM's SOCKS5 egress).

**Origin requirement:** these CDNs validate the `Origin` header (the player frame's origin, supplied in the capture JSON), not `Referer` or `User-Agent`; a fetch that omits `Origin` fails with 403 even when everything else matches. **Measured IP binding:** the stream token is minted for the capturing machine's egress address, so other devices (phones, cast receivers) must relay through the capturing host (or its VM SOCKS5) rather than fetch the stream directly; fetch through the same egress and stream the bytes to the consumer.

Top-level JSON fields returned by `ubit info --json`:

| Field | Type | Description |
| --- | --- | --- |
| `id` | `string` | Canonical platform media/playlist ID |
| `title` | `string` | Decoded media or playlist title |
| `site` | `string` | Extractor name (`"YouTube"`, `"SoundCloud"`, `"X"`, etc.) |
| `webpageURL` | `string` | Canonical source page URL |
| `author` | `string?` | Uploader / channel / artist |
| `uploadDate` | `string?` | ISO date `YYYY-MM-DD` when available |
| `duration` | `number?` | Duration in seconds |
| `isLive` | ` boolean` | `true` for active live streams |
| `isDRM` | `boolean` | `true` when streams are Widevine/FairPlay CENC encrypted |
| `formats` | `MediaFormat[]` | Available video/audio streams (`id`, `ext`, `proto`, `vcodec`, `acodec`, `width`, `height`, `fps`, `bitrate`, `filesize`) |
| `subtitles` | `SubtitleTrack[]` | Available caption tracks (`lang`, `name`, `url`, `ext`, `isAutoGenerated`) |
| `chapters` | `Chapter[]` | Timestamped chapters (`title`, `startTime`, `endTime`) |
| `entries` | `PlaylistEntry[]` | Non-empty for playlists, channels, showcases, sets, and search results |

For Substack, a publication URL lists its free video and audio posts as `entries`, and uBit refuses subscriber-only posts. uBit waits about 1 s between Substack requests, so a large publication takes a while to list.

For BitChute, channel URLs (`https://www.bitchute.com/channel/<slug-or-id>/`) list paginated video `entries`, and video URLs (`https://www.bitchute.com/video/<id>/`) resolve the direct MP4 stream.

To download only WebVTT transcripts without downloading media bytes, pass `--subs-only --sub-langs en`. Add `--info-json` to write a `<stem>.info.json` metadata sidecar beside the saved subtitle or media file.

---

## 3. Streaming NDJSON Event Protocol (`ubit get --json`)

When `--json` is passed to `ubit get`, `stdout` emits strictly valid newline-delimited JSON (one event object per line, sorted keys, no ANSI escape codes):

```json
{"event":"start","url":"https://www.youtube.com/watch?v=aqz-KE-bpKQ"}
{"event":"info","ext":"mp4","live":false,"path":"/tmp/Big Buck Bunny.mp4","quality":"720p60","site":"YouTube","title":"Big Buck Bunny 60fps 4K - Official Blender Foundation Short Film"}
{"event":"progress","downloaded":1835008,"eta":1,"fraction":0.494,"speed":3145728,"total":3716952}
{"event":"process","stage":"Merging"}
{"event":"done","path":"/tmp/Big Buck Bunny.mp4","seconds":2.41,"size":3716952}
```

### Event Types

| `event` | Emitted When | Payload Fields |
| --- | --- | --- |
| `start` | Extraction begins for a URL | `url` |
| `info` | Extractor & format selector resolved | `title`, `site`, `quality`, `ext`, `path`, `live` |
| `progress` | Bytes or segments arrive (~8 Hz max) | `fraction` (`0.0–1.0`), `downloaded`, `total`, `speed` (B/s), optional `eta` (s), optional `live` + `seconds` |
| `process` | Post-download stage begins | `stage` (`"Removing sponsors"`, `"Merging"`, `"Converting to WAV"`, etc.) |
| `stopping` | First `SIGINT` received on a live stream | *(none — live recording is finalizing into a playable MP4)* |
| `done` | Output file atomically committed | `path`, `size` (bytes), `seconds` (wall time) |
| `stopped` | Download paused/interrupted (`SIGINT`) | `url` (`.part` + `.part.json` preserved for resume) |
| `error` | Recoverable or terminal failure | `url`, `error` (human-readable message) |

---

## 4. Exit Codes & Resumability

| Exit Code | Meaning | Agent Action |
| ---: | --- | --- |
| `0` | All URLs succeeded | Read output path from `done.path` or `--quiet` stdout |
| `1` | Extraction, auth, DRM, or network error | Inspect `error` field; if auth-gated, pass `--cookies` / `--cookies-from-browser firefox` or ask user to sign in via `ubit browse <url>` |
| `2` | Invalid CLI usage / flag syntax | Fix invocation flags (check `ubit get --help`) |
| `130` | Interrupted (`SIGINT`) | Re-run the exact same command to resume from `.part` + `.part.json` |

---

## 5. Sandbox Isolation & Authentication

- **Isolated Agent State (`UBIT_CONFIG_DIR`)**:
  Set `UBIT_CONFIG_DIR=/tmp/my-agent-ubit` so concurrent agent workers never contend on `library.json` or `settings.json`.
- **Authenticated / Age-Gated Sites**:
  1. Default (`--cookies builtin`): reads `~/Library/Application Support/uBit/cookies.txt`, automatically populated whenever the user signs into a site inside `ubit browse <url>` (`⌘B`).
  2. Firefox SQLite (`--cookies-from-browser firefox`): copies and queries the active Firefox profile's `cookies.sqlite` read-only.
  3. Explicit Netscape Cookie File (`--cookies /path/to/cookies.txt`).
  4. Cookie-free (`--no-cookies`): forces unauthenticated extraction.
- **Unrecognized JS-Heavy Player Pages**:
  If static/API extraction fails on a custom video host, hand the URL to the built-in WebKit media-sniffer browser (`ubit browse <url>`), which hooks `fetch`, `XMLHttpRequest`, and `<video>` across all frames to capture dynamic HLS/DASH/MP4 URLs.
