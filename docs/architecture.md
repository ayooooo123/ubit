# uBit Architecture & Engine Internals

This document covers low-level muxer, WebAssembly, and embeddable SDK internals. For the CLI machine contract, see [`docs/agents.md`](agents.md).

## ISO-BMFF & MPEG-TS Muxer (`Sources/Mux/MP4Box.swift`, `TSDemuxer.swift`)

- **Two-pass `co64` fast-start MP4**: `MP4Muxer.buildMoov` always writes 64-bit `co64` chunk offsets so pass 1 (`chunkBaseOffset = 0`) and pass 2 (`chunkBaseOffset = ftyp + moov + mdatHeader`) have identical byte lengths. Switching dynamically between `stco` and `co64` between passes shifts sample offsets and corrupts output.
- **4-byte raw iTunes `ilst` atoms**: QuickTime/iTunes metadata tags (`©nam`, `©ART`, `©day`, `©cmt`) start with single byte `0xA9` (ISO-8859-1 `©`), not two-byte UTF-8 `0xC2 0xA9`. Always write them via `BinaryBuffer.boxRaw([0xA9, ...])`.
- **Segment index (`sidx`) fast cut**: `--section start-end` reads the `init` box and `sidx` table so only overlapping segment byte ranges are fetched, then trims at sync keyframes.
- **MPEG-TS demuxing**: Pure-Swift 188-byte `PAT`/`PMT`/`PES` demuxer converts Annex-B H.264 (`SPS`/`PPS` → `avcC`) and ADTS AAC (`esds`) into `MP4Track`s without FFmpeg.

## WebAssembly Build (`linux/build_wasm.sh`)

`WASI_SDK_PATH=/path/to/wasi-sdk sh linux/build_wasm.sh` compiles the Linux C++ CLI (`linux/src/main.cpp`) for `wasm32-wasip1` into `dist/ubit.wasm` (~1 MB) after verifying `linux/src/softcrypto.hpp` (SHA-1, SHA-256, AES-128-CBC replacing OpenSSL) against `linux/tests/softcrypto_test.cpp`.

- **Host boundary**: No sockets, threads, signals, `system()`, or desktop UI. The host supplies TCP/TLS via `ubit_net` imports (`linux/src/wasi.hpp`), imported linear memory (host-enforced ceiling), and WASI preview 1 files.
- **Execution differences**: Worker pools run serially (one connection per download), and `ffmpeg`-backed conversions return an error.
- **Exception handling**: Compiled with standard `exnref` encoding (`-mllvm -wasm-use-legacy-eh=false`) to match wasi-sdk's `libc++`; V8 rejects modules mixing legacy and `exnref` EH.
- **Reference host**: [`bare-ubit`](https://github.com/ayooooo123/bare-ubit) (Bare ≥ 1.36 for JS Promise Integration).

## Embeddable C & Rust SDK (`sdk/`, `Cargo.toml`, `build.rs`)

`Cargo.toml` and `build.rs` compile `sdk/src/ubit_sdk.cpp` (`-std=c++20 -DUBIT_SDK`, backed by `linux/src/engine.hpp` and `linux/src/softcrypto.hpp` with zero `dlopen` or `system()` calls) into the `ubit` Rust crate (`sdk/rust/lib.rs`, `sdk/rust/net.rs`).

- **Network & SSRF guard**: Every outbound socket routes through `ubit_net_vtable` (`sdk/include/ubit.h`) into `rustls` + `webpki-roots` and `ubit::is_public_address` (IANA special-purpose IPv4/IPv6 SSRF filter).
- **Concurrency & cancellation**: `WorkStealingDownloader` and `HLSEngine` retain native `std::thread` parallelism with per-call `ubit_cancel_t` + socket shutdown cancellation.

## Offline Parser, Muxer & Live E2E Commands

```sh
# Offline Substack & BitChute parser fixture tests (Swift + C++)
swiftc -parse-as-library -target arm64-apple-macos14.0 Sources/Core/Models.swift Sources/Extractors/SubstackParser.swift tests/swift/SubstackParserTests.swift -o /tmp/ubit-substack-swift-test && /tmp/ubit-substack-swift-test tests/fixtures/substack
c++ -std=c++20 -O0 linux/tests/substack_test.cpp -o /tmp/ubit-substack-cpp-test && /tmp/ubit-substack-cpp-test tests/fixtures/substack
swiftc -parse-as-library -target arm64-apple-macos14.0 Sources/Core/Models.swift Sources/Extractors/BitChuteParser.swift tests/swift/BitChuteParserTests.swift -o /tmp/ubit-bitchute-swift-test && /tmp/ubit-bitchute-swift-test tests/fixtures/bitchute
c++ -std=c++20 -O0 linux/tests/bitchute_test.cpp -o /tmp/ubit-bitchute-cpp-test && /tmp/ubit-bitchute-cpp-test tests/fixtures/bitchute

# Offline MPEG-TS demuxer tests (Swift + C++)
swiftc -parse-as-library -target arm64-apple-macos14.0 Sources/Core/Models.swift Sources/Mux/MP4Box.swift Sources/Mux/TSDemuxer.swift tests/swift/TSDemuxerTests.swift -o /tmp/ubit-ts-swift-test && /tmp/ubit-ts-swift-test
c++ -std=c++20 -O0 linux/tests/ts_demux_test.cpp -o /tmp/ubit-ts-cpp-test && /tmp/ubit-ts-cpp-test

# Live E2E: sidx byte-range clip download + native ISO-BMFF MP4 mux + metadata
UBIT_CONFIG_DIR=/tmp/ubit-e2e ./dist/ubit get -q 720 --section 0:05-0:15 --no-library --json -o /tmp/ubit-e2e 'https://www.youtube.com/watch?v=aqz-KE-bpKQ'

# Live E2E: zero-FFmpeg AudioToolbox WAV conversion
UBIT_CONFIG_DIR=/tmp/ubit-e2e ./dist/ubit get -a --section 0:00-0:08 --to wav --no-library --quiet -o /tmp/ubit-e2e 'https://www.youtube.com/watch?v=aqz-KE-bpKQ'

# Live E2E: GUI window render smoke check
UBIT_CONFIG_DIR=/tmp/ubit-e2e UBIT_SMOKE_SCREENSHOT=/tmp/ubit-e2e/window.png ./dist/uBit.app/Contents/MacOS/ubit
```
