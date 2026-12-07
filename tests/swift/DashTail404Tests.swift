import Foundation

private var failures = 0

private func expect(_ cond: Bool, _ msg: String, file: String = #file, line: Int = #line) {
    if !cond {
        fputs("FAIL \(file):\(line): \(msg)\n", stderr)
        failures += 1
    } else {
        print("PASS \(msg)")
    }
}

private func makeDurationMPD(totalSeconds: Int, segSeconds: Int) -> Data {
    let xml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT\(totalSeconds)S">
      <Period>
        <AdaptationSet mimeType="audio/mp4" codecs="mp4a.40.2">
          <SegmentTemplate timescale="1" duration="\(segSeconds)" startNumber="1" initialization="init.mp4" media="seg-$Number$.m4s"/>
          <Representation id="audio-1" bandwidth="128000"/>
        </AdaptationSet>
      </Period>
    </MPD>
    """
    return Data(xml.utf8)
}

private func makeTimelineMPD(segmentCount: Int) -> Data {
    let repeatAttr = max(0, segmentCount - 1)
    let xml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT\(segmentCount * 4)S">
      <Period>
        <AdaptationSet mimeType="video/mp4" codecs="avc1.4d401f">
          <SegmentTemplate timescale="1" startNumber="1" initialization="init.mp4" media="seg-$Number$.m4s">
            <SegmentTimeline>
              <S t="0" d="4" r="\(repeatAttr)"/>
            </SegmentTimeline>
          </SegmentTemplate>
          <Representation id="video-1" bandwidth="1500000" width="1280" height="720"/>
        </AdaptationSet>
      </Period>
    </MPD>
    """
    return Data(xml.utf8)
}

private func withTempDir(_ body: (URL) async throws -> Void) async {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ubit-dash-tail404-\(UUID().uuidString)", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await body(dir)
    } catch {
        expect(false, "unexpected harness error: \(error)")
    }
}

@main
struct DashTail404Tests {
    static func main() async {
        let baseURL = URL(string: "https://cdn.example.com/stream/manifest.mpd")!

        // 1. MPD parsing distinguishes duration-estimated vs explicit SegmentTimeline counts
        let estReps = DASHEngine.parseMPD(data: makeDurationMPD(totalSeconds: 20, segSeconds: 4), baseURL: baseURL)
        expect(estReps.count == 1, "duration MPD parsed 1 representation")
        expect(estReps.first?.segmentURLs.count == 5, "duration MPD estimated 5 segments")
        expect(estReps.first?.hasEstimatedSegmentCount == true, "duration MPD marks hasEstimatedSegmentCount=true")

        let timelineReps = DASHEngine.parseMPD(data: makeTimelineMPD(segmentCount: 4), baseURL: baseURL)
        expect(timelineReps.count == 1, "timeline MPD parsed 1 representation")
        expect(timelineReps.first?.segmentURLs.count == 4, "timeline MPD enumerated 4 segments")
        expect(timelineReps.first?.hasEstimatedSegmentCount == false, "timeline MPD marks hasEstimatedSegmentCount=false")

        guard let estRep = estReps.first, let timelineRep = timelineReps.first else {
            fputs("FAIL: missing parsed representations\n", stderr)
            exit(1)
        }

        let initBytes = Data("FTYP_INIT".utf8)
        let segPayload: @Sendable (Int) -> Data = { idx in Data("MEDIA_SEG_\(idx)_DATA".utf8) }

        // 2. Valid contiguous tail-404 after media segments (duration-estimated) -> succeeds
        await withTempDir { dir in
            let dest = dir.appendingPathComponent("audio-tail404.m4a")
            do {
                try await DASHEngine.downloadSegments(
                    representation: estRep,
                    destination: dest,
                    connections: 4,
                    fetchData: { url in
                        if url.hasSuffix("init.mp4") { return initBytes }
                        if url.hasSuffix("seg-1.m4s") { return segPayload(0) }
                        if url.hasSuffix("seg-2.m4s") { return segPayload(1) }
                        if url.hasSuffix("seg-3.m4s") { return segPayload(2) }
                        throw HTTPError.status(404, url)
                    }
                )
                let written = try Data(contentsOf: dest)
                let expected = initBytes + segPayload(0) + segPayload(1) + segPayload(2)
                expect(written == expected, "contiguous tail-404 after media segments succeeds with exact output")
            } catch {
                expect(false, "contiguous tail-404 should succeed, got error: \(error)")
            }
        }

        // 3. Single valid media segment followed by contiguous tail-404 -> succeeds
        await withTempDir { dir in
            let dest = dir.appendingPathComponent("audio-one-seg.m4a")
            do {
                try await DASHEngine.downloadSegments(
                    representation: estRep,
                    destination: dest,
                    connections: 4,
                    fetchData: { url in
                        if url.hasSuffix("init.mp4") { return initBytes }
                        if url.hasSuffix("seg-1.m4s") { return segPayload(0) }
                        throw HTTPError.status(404, url)
                    }
                )
                let written = try Data(contentsOf: dest)
                expect(written == initBytes + segPayload(0), "single media segment + contiguous tail-404 succeeds")
            } catch {
                expect(false, "single media segment + tail-404 should succeed, got error: \(error)")
            }
        }

        // 4. Interior / mid-track 404 (seg 2 fails, seg 3..5 succeed) -> MUST fail loudly
        await withTempDir { dir in
            let dest = dir.appendingPathComponent("audio-mid404.m4a")
            do {
                try await DASHEngine.downloadSegments(
                    representation: estRep,
                    destination: dest,
                    connections: 4,
                    fetchData: { url in
                        if url.hasSuffix("init.mp4") { return initBytes }
                        if url.hasSuffix("seg-3.m4s") { throw HTTPError.status(404, url) }
                        return segPayload(9)
                    }
                )
                expect(false, "interior mid-track 404 must fail")
            } catch let HTTPError.status(code, badURL) {
                expect(code == 404 && badURL.hasSuffix("seg-3.m4s"), "interior mid-track 404 throws 404 for missing segment")
            } catch {
                expect(false, "interior mid-track 404 threw unexpected error: \(error)")
            }
            expect(!FileManager.default.fileExists(atPath: dest.path), "interior 404 publishes no output file")
            expect(!FileManager.default.fileExists(atPath: dest.appendingPathExtension("part").path), "interior 404 leaves no .part file")
        }

        // 5. Non-contiguous gap + tail 404 (seg 2 is 404, seg 3 valid, seg 4..5 are 404) -> MUST fail loudly
        await withTempDir { dir in
            let dest = dir.appendingPathComponent("audio-gap404.m4a")
            do {
                try await DASHEngine.downloadSegments(
                    representation: estRep,
                    destination: dest,
                    connections: 4,
                    fetchData: { url in
                        if url.hasSuffix("init.mp4") { return initBytes }
                        if url.hasSuffix("seg-1.m4s") { return segPayload(0) }
                        if url.hasSuffix("seg-3.m4s") { return segPayload(2) }
                        throw HTTPError.status(404, url)
                    }
                )
                expect(false, "non-contiguous gap+tail 404 must fail")
            } catch let HTTPError.status(code, badURL) {
                expect(code == 404 && badURL.hasSuffix("seg-2.m4s"), "non-contiguous gap+tail 404 throws 404 at first gap")
            } catch {
                expect(false, "non-contiguous gap+tail 404 threw unexpected error: \(error)")
            }
            expect(!FileManager.default.fileExists(atPath: dest.path), "non-contiguous gap 404 publishes no output file")
        }

        // 6. All-404 / init-only stream -> MUST fail loudly and NEVER publish init-only output
        await withTempDir { dir in
            let dest = dir.appendingPathComponent("audio-all404.m4a")
            do {
                try await DASHEngine.downloadSegments(
                    representation: estRep,
                    destination: dest,
                    connections: 4,
                    fetchData: { url in
                        if url.hasSuffix("init.mp4") { return initBytes }
                        throw HTTPError.status(404, url)
                    }
                )
                expect(false, "all-404 stream must fail")
            } catch let HTTPError.status(code, badURL) {
                expect(code == 404 && badURL.hasSuffix("seg-1.m4s"), "all-404 stream throws 404 on segment 0")
            } catch {
                expect(false, "all-404 stream threw unexpected error: \(error)")
            }
            expect(!FileManager.default.fileExists(atPath: dest.path), "all-404 stream never publishes init-only output")
        }

        // 7. Zero-byte preceding segment + tail-404 -> MUST fail (no valid media preceded tail)
        await withTempDir { dir in
            let dest = dir.appendingPathComponent("audio-empty-prefix.m4a")
            do {
                try await DASHEngine.downloadSegments(
                    representation: estRep,
                    destination: dest,
                    connections: 2,
                    fetchData: { url in
                        if url.hasSuffix("init.mp4") { return initBytes }
                        if url.hasSuffix("seg-1.m4s") { return Data() }
                        throw HTTPError.status(404, url)
                    }
                )
                expect(false, "zero-byte prefix + tail-404 must fail")
            } catch let HTTPError.status(code, _) {
                expect(code == 404, "zero-byte prefix + tail-404 throws 404")
            } catch {
                expect(false, "zero-byte prefix + tail-404 threw unexpected error: \(error)")
            }
            expect(!FileManager.default.fileExists(atPath: dest.path), "zero-byte prefix + tail-404 never publishes output")
        }

        // 8. Explicit fixed segment count (SegmentTimeline) with trailing 404 -> MUST fail loudly
        await withTempDir { dir in
            let dest = dir.appendingPathComponent("video-timeline-tail404.mp4")
            do {
                try await DASHEngine.downloadSegments(
                    representation: timelineRep,
                    destination: dest,
                    connections: 4,
                    fetchData: { url in
                        if url.hasSuffix("init.mp4") { return initBytes }
                        if url.hasSuffix("seg-4.m4s") { throw HTTPError.status(404, url) }
                        return segPayload(1)
                    }
                )
                expect(false, "explicit SegmentTimeline trailing 404 must fail")
            } catch let HTTPError.status(code, badURL) {
                expect(code == 404 && badURL.hasSuffix("seg-4.m4s"), "explicit SegmentTimeline trailing 404 throws 404")
            } catch {
                expect(false, "explicit SegmentTimeline trailing 404 threw unexpected error: \(error)")
            }
            expect(!FileManager.default.fileExists(atPath: dest.path), "explicit SegmentTimeline trailing 404 publishes no output")
        }

        // 9. Non-404 error (HTTP 500) on trailing segment -> MUST fail loudly even on duration-estimated MPD
        await withTempDir { dir in
            let dest = dir.appendingPathComponent("audio-tail500.m4a")
            do {
                try await DASHEngine.downloadSegments(
                    representation: estRep,
                    destination: dest,
                    connections: 4,
                    fetchData: { url in
                        if url.hasSuffix("init.mp4") { return initBytes }
                        if url.hasSuffix("seg-5.m4s") { throw HTTPError.status(500, url) }
                        return segPayload(1)
                    }
                )
                expect(false, "trailing HTTP 500 must fail")
            } catch let HTTPError.status(code, _) {
                expect(code == 500, "trailing HTTP 500 surfaces status 500")
            } catch {
                expect(false, "trailing HTTP 500 threw unexpected error: \(error)")
            }
            expect(!FileManager.default.fileExists(atPath: dest.path), "trailing HTTP 500 publishes no output")
        }

        // 10. Normal complete download (explicit SegmentTimeline, zero 404s) -> succeeds
        await withTempDir { dir in
            let dest = dir.appendingPathComponent("video-complete.mp4")
            do {
                try await DASHEngine.downloadSegments(
                    representation: timelineRep,
                    destination: dest,
                    connections: 4,
                    fetchData: { url in
                        if url.hasSuffix("init.mp4") { return initBytes }
                        for i in 1...4 where url.hasSuffix("seg-\(i).m4s") {
                            return segPayload(i)
                        }
                        throw HTTPError.status(404, url)
                    }
                )
                let written = try Data(contentsOf: dest)
                let expected = initBytes + segPayload(1) + segPayload(2) + segPayload(3) + segPayload(4)
                expect(written == expected, "complete SegmentTimeline download succeeds with exact output")
            } catch {
                expect(false, "complete SegmentTimeline download should succeed, got error: \(error)")
            }
        }

        if failures > 0 {
            fputs("\(failures) FAILURE(S)\n", stderr)
            exit(1)
        }
        print("ALL PASS")
    }
}
