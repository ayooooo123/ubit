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

private func makeLastSegmentNumberMPD() -> Data {
    let xml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT20S">
      <Period>
        <AdaptationSet mimeType="audio/mp4" codecs="mp4a.40.2">
          <SupplementalProperty schemeIdUri="http://dashif.org/guidelines/last-segment-number" value="3"/>
          <SegmentTemplate timescale="1" duration="4" startNumber="1" initialization="init.mp4" media="a-seg-$Number$.m4s"/>
          <Representation id="audio-sup" bandwidth="128000"/>
          <Representation id="audio-ess-override" bandwidth="192000">
            <EssentialProperty schemeIdUri="http://dashif.org/guidelines/last-segment-number" value="2"/>
          </Representation>
        </AdaptationSet>
        <AdaptationSet mimeType="video/mp4" codecs="avc1.4d401f">
          <SegmentTemplate timescale="1" duration="4" startNumber="1" initialization="init.mp4" media="v-seg-$Number$.m4s"/>
          <Representation id="video-est" bandwidth="1500000" width="1280" height="720"/>
        </AdaptationSet>
      </Period>
    </MPD>
    """
    return Data(xml.utf8)
}

private func makeLastSegmentDeclMPD(
    propTag: String = "SupplementalProperty",
    startNumber: String = "1",
    duration: String = "4",
    valueAttr: String?
) -> Data {
    let valPart = valueAttr.map { " value=\"\($0)\"" } ?? ""
    let xml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT20S">
      <Period>
        <AdaptationSet mimeType="audio/mp4" codecs="mp4a.40.2">
          <\(propTag) schemeIdUri="http://dashif.org/guidelines/last-segment-number"\(valPart)/>
          <SegmentTemplate timescale="1" duration="\(duration)" startNumber="\(startNumber)" initialization="init.mp4" media="seg-$Number$.m4s"/>
          <Representation id="audio-decl" bandwidth="128000"/>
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

        // 1b. MPD parsing honors DASH-IF last-segment-number (SupplementalProperty & EssentialProperty)
        let lastSegReps = DASHEngine.parseMPD(data: makeLastSegmentNumberMPD(), baseURL: baseURL)
        expect(lastSegReps.count == 3, "last-segment-number MPD parsed 3 representations")
        let supRep = lastSegReps.first { $0.id == "audio-sup" }
        let essRep = lastSegReps.first { $0.id == "audio-ess-override" }
        let siblingEstRep = lastSegReps.first { $0.id == "video-est" }
        expect(supRep?.segmentURLs.count == 3, "SupplementalProperty last-segment-number=3 yields exact 3 segments")
        expect(supRep?.hasEstimatedSegmentCount == false, "SupplementalProperty last-segment-number sets hasEstimatedSegmentCount=false")
        expect(essRep?.segmentURLs.count == 2, "Representation EssentialProperty last-segment-number=2 overrides AdaptationSet to 2 segments")
        expect(essRep?.hasEstimatedSegmentCount == false, "EssentialProperty last-segment-number sets hasEstimatedSegmentCount=false")
        expect(siblingEstRep?.segmentURLs.count == 5, "sibling AdaptationSet without last-segment-number estimates 5 segments")
        expect(siblingEstRep?.hasEstimatedSegmentCount == true, "sibling AdaptationSet keeps hasEstimatedSegmentCount=true (no state leak)")

        // 1c. Overflow-safe explicitSegmentCount bounds checks
        expect(DASHEngine.explicitSegmentCount(startNumber: 1, lastSegmentNumber: 3) == 3, "explicitSegmentCount 1..3 == 3")
        expect(DASHEngine.explicitSegmentCount(startNumber: 0, lastSegmentNumber: 0) == 1, "explicitSegmentCount 0..0 == 1")
        expect(DASHEngine.explicitSegmentCount(startNumber: 1, lastSegmentNumber: 0) == nil, "explicitSegmentCount rejects last < start")
        expect(DASHEngine.explicitSegmentCount(startNumber: -1, lastSegmentNumber: 3) == nil, "explicitSegmentCount rejects negative startNumber")
        expect(DASHEngine.explicitSegmentCount(startNumber: 0, lastSegmentNumber: Int.max) == nil, "explicitSegmentCount rejects Int.max overflow without trapping")
        expect(DASHEngine.explicitSegmentCount(startNumber: 1, lastSegmentNumber: 1_000_000_000) == nil, "explicitSegmentCount rejects 1B above cap without OOM")
        expect(DASHEngine.explicitSegmentCount(startNumber: 1, lastSegmentNumber: DASHEngine.maxExplicitSegments) == DASHEngine.maxExplicitSegments, "explicitSegmentCount allows exact maxExplicitSegments cap")
        expect(DASHEngine.explicitSegmentCount(startNumber: 1, lastSegmentNumber: DASHEngine.maxExplicitSegments + 1) == nil, "explicitSegmentCount rejects maxExplicitSegments + 1")

        // 1d. Invalid/out-of-bounds/overflowing last-segment-number declarations MUST be rejected cleanly
        //     and NEVER fall back to duration estimation (hasEstimatedSegmentCount = true)
        let ltStartReps = DASHEngine.parseMPD(data: makeLastSegmentDeclMPD(startNumber: "5", valueAttr: "3"), baseURL: baseURL)
        expect(ltStartReps.isEmpty, "last-segment-number < startNumber (3 < 5) rejected without estimated fallback")

        let zeroLtOneReps = DASHEngine.parseMPD(data: makeLastSegmentDeclMPD(startNumber: "1", valueAttr: "0"), baseURL: baseURL)
        expect(zeroLtOneReps.isEmpty, "last-segment-number=0 with startNumber=1 rejected without estimated fallback")

        let int64MaxReps = DASHEngine.parseMPD(data: makeLastSegmentDeclMPD(startNumber: "0", valueAttr: "9223372036854775807"), baseURL: baseURL)
        expect(int64MaxReps.isEmpty, "Int64.max last-segment-number rejected cleanly without trapping or OOM")

        let superHugeReps = DASHEngine.parseMPD(data: makeLastSegmentDeclMPD(valueAttr: "99999999999999999999999999"), baseURL: baseURL)
        expect(superHugeReps.isEmpty, "beyond-Int64.max last-segment-number rejected cleanly without estimated fallback")

        let overCapReps = DASHEngine.parseMPD(data: makeLastSegmentDeclMPD(valueAttr: "1000000000"), baseURL: baseURL)
        expect(overCapReps.isEmpty, "1_000_000_000 last-segment-number above cap rejected cleanly without OOM")

        let nonNumericReps = DASHEngine.parseMPD(data: makeLastSegmentDeclMPD(valueAttr: "not-a-number"), baseURL: baseURL)
        expect(nonNumericReps.isEmpty, "non-numeric SupplementalProperty last-segment-number rejected without estimated fallback")

        let negativeReps = DASHEngine.parseMPD(data: makeLastSegmentDeclMPD(propTag: "EssentialProperty", valueAttr: "-5"), baseURL: baseURL)
        expect(negativeReps.isEmpty, "negative EssentialProperty last-segment-number rejected without estimated fallback")

        let emptyValReps = DASHEngine.parseMPD(data: makeLastSegmentDeclMPD(valueAttr: ""), baseURL: baseURL)
        expect(emptyValReps.isEmpty, "empty last-segment-number value rejected without estimated fallback")

        let missingValReps = DASHEngine.parseMPD(data: makeLastSegmentDeclMPD(valueAttr: nil), baseURL: baseURL)
        expect(missingValReps.isEmpty, "missing last-segment-number value attribute rejected without estimated fallback")

        let overflowTimeReps = DASHEngine.parseMPD(data: makeLastSegmentDeclMPD(startNumber: "1", duration: "9223372036854775807", valueAttr: "3"), baseURL: baseURL)
        expect(overflowTimeReps.isEmpty, "overflowing segment timestamp arithmetic rejected cleanly without trapping")

        guard let estRep = estReps.first,
              let timelineRep = timelineReps.first,
              let declaredSupRep = supRep,
              let declaredEssRep = essRep
        else {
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

        // 4. Interior / mid-track 404 (seg 3 fails, others succeed) -> MUST fail loudly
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

        // 7. All empty 2xx media segments (zero 404s) -> MUST fail and NEVER publish init-only output
        await withTempDir { dir in
            let dest = dir.appendingPathComponent("audio-all-empty-2xx.m4a")
            do {
                try await DASHEngine.downloadSegments(
                    representation: estRep,
                    destination: dest,
                    connections: 4,
                    fetchData: { url in
                        if url.hasSuffix("init.mp4") { return initBytes }
                        return Data()
                    }
                )
                expect(false, "all-empty 2xx stream must fail")
            } catch let err as NSError {
                expect(err.domain == "DASHEngine" && err.code == 204, "all-empty 2xx stream throws DASHEngine 204 error")
            }
            expect(!FileManager.default.fileExists(atPath: dest.path), "all-empty 2xx stream never publishes init-only output")
        }

        // 8. Mid-track empty 2xx segment (zero 404s) -> MUST fail loudly
        await withTempDir { dir in
            let dest = dir.appendingPathComponent("audio-mid-empty-2xx.m4a")
            do {
                try await DASHEngine.downloadSegments(
                    representation: estRep,
                    destination: dest,
                    connections: 4,
                    fetchData: { url in
                        if url.hasSuffix("init.mp4") { return initBytes }
                        if url.hasSuffix("seg-2.m4s") { return Data() }
                        return segPayload(1)
                    }
                )
                expect(false, "mid-track empty 2xx segment must fail")
            } catch let err as NSError {
                expect(err.domain == "DASHEngine" && err.code == 204, "mid-track empty 2xx segment throws DASHEngine 204 error")
            }
            expect(!FileManager.default.fileExists(atPath: dest.path), "mid-track empty 2xx segment publishes no output")
        }

        // 9. Zero-byte preceding 2xx segment + tail-404 -> MUST fail (empty 2xx is not valid media)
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
            } catch let err as NSError {
                expect(err.domain == "DASHEngine" && err.code == 204, "zero-byte prefix + tail-404 rejects empty 2xx prefix")
            }
            expect(!FileManager.default.fileExists(atPath: dest.path), "zero-byte prefix + tail-404 never publishes output")
        }

        // 10. Explicit fixed segment count (SegmentTimeline) with trailing 404 -> MUST fail loudly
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

        // 11. Explicit DASH-IF last-segment-number (SupplementalProperty): missing declared last segment MUST fail
        await withTempDir { dir in
            let dest = dir.appendingPathComponent("audio-lastseg-missing.m4a")
            do {
                try await DASHEngine.downloadSegments(
                    representation: declaredSupRep,
                    destination: dest,
                    connections: 4,
                    fetchData: { url in
                        if url.hasSuffix("init.mp4") { return initBytes }
                        if url.hasSuffix("a-seg-3.m4s") { throw HTTPError.status(404, url) }
                        return segPayload(1)
                    }
                )
                expect(false, "missing DASH-IF declared last segment must fail")
            } catch let HTTPError.status(code, badURL) {
                expect(code == 404 && badURL.hasSuffix("a-seg-3.m4s"), "missing DASH-IF SupplementalProperty last segment throws 404")
            } catch {
                expect(false, "missing DASH-IF SupplementalProperty last segment threw unexpected error: \(error)")
            }
            expect(!FileManager.default.fileExists(atPath: dest.path), "missing DASH-IF last segment publishes no output")
        }

        // 12. Explicit DASH-IF last-segment-number (EssentialProperty override): missing declared last segment MUST fail, complete succeeds
        await withTempDir { dir in
            let failDest = dir.appendingPathComponent("audio-ess-missing.m4a")
            do {
                try await DASHEngine.downloadSegments(
                    representation: declaredEssRep,
                    destination: failDest,
                    connections: 2,
                    fetchData: { url in
                        if url.hasSuffix("init.mp4") { return initBytes }
                        if url.hasSuffix("a-seg-2.m4s") { throw HTTPError.status(404, url) }
                        return segPayload(1)
                    }
                )
                expect(false, "missing EssentialProperty last segment must fail")
            } catch let HTTPError.status(code, badURL) {
                expect(code == 404 && badURL.hasSuffix("a-seg-2.m4s"), "missing DASH-IF EssentialProperty last segment throws 404")
            } catch {
                expect(false, "missing DASH-IF EssentialProperty last segment threw unexpected error: \(error)")
            }
            expect(!FileManager.default.fileExists(atPath: failDest.path), "missing EssentialProperty last segment publishes no output")

            let okDest = dir.appendingPathComponent("audio-ess-ok.m4a")
            do {
                try await DASHEngine.downloadSegments(
                    representation: declaredEssRep,
                    destination: okDest,
                    connections: 2,
                    fetchData: { url in
                        if url.hasSuffix("init.mp4") { return initBytes }
                        if url.hasSuffix("a-seg-1.m4s") { return segPayload(1) }
                        if url.hasSuffix("a-seg-2.m4s") { return segPayload(2) }
                        throw HTTPError.status(404, url)
                    }
                )
                let written = try Data(contentsOf: okDest)
                expect(written == initBytes + segPayload(1) + segPayload(2), "complete DASH-IF EssentialProperty download succeeds with exact output")
            } catch {
                expect(false, "complete DASH-IF EssentialProperty download should succeed, got error: \(error)")
            }
        }

        // 13. Non-404 error (HTTP 500) on trailing segment -> MUST fail loudly even on duration-estimated MPD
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

        // 14. Normal complete download (explicit SegmentTimeline, zero 404s) -> succeeds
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
