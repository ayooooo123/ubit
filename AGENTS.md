# AGENTS.md — uBit

Thin router for coding agents. Deep muxer, WASM, and SDK internals live in [`docs/architecture.md`](docs/architecture.md); CLI contract lives in [`docs/agents.md`](docs/agents.md).

## Build, Test & Verify

```sh
./build.sh                                    # macOS dist/uBit.app, dist/ubit, .tar.gz
./dist/ubit version && ./dist/ubit --llms     # verify CLI & agent contract
./dist/ubit sites --json                      # verify extractor registry
./linux/build_linux.sh                        # Linux amd64/arm64 + Android arm64 (on Linux/CI)
cargo test                                    # Rust SDK (sdk/, Cargo.toml, tests/*_sdk*.rs)
WASI_SDK_PATH=/path/to/wasi-sdk sh linux/build_wasm.sh
```

Unit & E2E tests:
- **CI unit tests** (exact `swiftc`/`g++` invocations in [`.github/workflows/ci.yml`](.github/workflows/ci.yml)): Swift `DashTail404Tests`, `PngStripTests`, `YouTubeSessionTests`; C++ `youtube_session_test.cpp`, `subs_and_youtube_test.cpp`.
- **Offline parser, TS demuxer & live E2E** (exact commands, fixture args, and `UBIT_SMOKE_SCREENSHOT` hook in [`docs/architecture.md#offline-parser-muxer--live-e2e-commands`](docs/architecture.md#offline-parser-muxer--live-e2e-commands)): `SubstackParserTests`/`substack_test.cpp`, `BitChuteParserTests`/`bitchute_test.cpp`, `TSDemuxerTests`/`ts_demux_test.cpp`, plus isolated `UBIT_CONFIG_DIR=/tmp/ubit-e2e` live checks (`--no-library`). `linux/build_wasm.sh` runs `linux/tests/softcrypto_test.cpp`.

## Invariants & Boundaries (Do Not Break)

- **Zero third-party macOS dependencies**: Link only Apple system frameworks + `libsqlite3` (`build.sh`). Keep the stripped `arm64` binary `< 2 MB` and `.tar.gz` `< 1 MB`.
- **Two-pass `co64` MP4 muxer**: `MP4Muxer.buildMoov` must always emit `co64` in both passes; never switch dynamically between `stco` and `co64`.
- **Raw 4-byte iTunes `ilst` atoms**: Prefix `©nam`/`©ART`/`©day`/`©cmt` with single byte `0xA9` via `BinaryBuffer.boxRaw([0xA9, ...])`, never UTF-8 `0xC2 0xA9`.
- **Pure Swift CLI formatting**: Never pass Swift `String` values to C `%s` in `String(format:)`.
- **Privacy & SSRF**: Keep SponsorBlock lookups k-anonymous (4-hex SHA-256 prefix only). Keep Rust SDK outbound sockets gated by `ubit::is_public_address` (no `dlopen`/`system()` in `sdk/`); WASM has no direct sockets and delegates TCP/TLS to host `ubit_net` imports (`linux/src/wasi.hpp`).
- **CLI contract sync**: Keep NDJSON events (`start`, `info`, `progress`, `process`, `stopping`, `done`, `stopped`, `error`) and exit codes (`0`, `1`, `2`, `130`) stable. Update `ubit --llms`, [`docs/agents.md`](docs/agents.md), [`llms.txt`](llms.txt), and [`skills/ubit/SKILL.md`](skills/ubit/SKILL.md) together on any CLI flag/JSON change.

## Pointers

- [`docs/agents.md`](docs/agents.md) — NDJSON schema, exit codes, `UBIT_CONFIG_DIR`, auth
- [`docs/architecture.md`](docs/architecture.md) — MP4/TS muxer, WASM boundary, C/Rust SDK
- [`skills/ubit/SKILL.md`](skills/ubit/SKILL.md) — Installable agent skill
- [`.github/workflows/ci.yml`](.github/workflows/ci.yml) — Exact Swift/C++ CI test commands & release matrix
