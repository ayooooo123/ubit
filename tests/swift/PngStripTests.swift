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

private let pngSignature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

private func crc32(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in data {
        crc ^= UInt32(byte)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1)
        }
    }
    return crc ^ 0xFFFF_FFFF
}

private func makeChunk(type: String, payload: Data, crcOverride: Data? = nil) -> Data {
    precondition(type.utf8.count == 4)
    var out = Data()
    var lenBE = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
    let typeAndPayload = Data(type.utf8) + payload
    out.append(typeAndPayload)
    if let crcOverride {
        precondition(crcOverride.count == 4)
        out.append(crcOverride)
    } else {
        var crcBE = crc32(typeAndPayload).bigEndian
        withUnsafeBytes(of: &crcBE) { out.append(contentsOf: $0) }
    }
    return out
}

private func makePNG(extraChunks: [(String, Data)] = [], trailing: Data = Data()) -> Data {
    var out = Data()
    out.append(pngSignature)
    out.append(makeChunk(type: "IHDR", payload: Data(repeating: 0x01, count: 13)))
    for (type, data) in extraChunks {
        out.append(makeChunk(type: type, payload: data))
    }
    out.append(makeChunk(type: "IEND", payload: Data()))
    out.append(trailing)
    return out
}

private func makeTSPackets(count: Int, fillByte: UInt8 = 0x11) -> Data {
    var out = Data(capacity: count * 188)
    for i in 0..<count {
        out.append(0x47)
        out.append(UInt8(i & 0xFF))
        out.append(Data(repeating: fillByte, count: 186))
    }
    return out
}

@main
struct PngStripTests {
    static func main() {
        let ts3 = makeTSPackets(count: 3)
        let ts1 = makeTSPackets(count: 1, fillByte: 0x22)

        // 0. Sanity-check golden PNG spec IEND CRC-32 (0xAE426082)
        let iendChunk = makeChunk(type: "IEND", payload: Data())
        expect(
            Array(iendChunk.suffix(4)) == [0xAE, 0x42, 0x60, 0x82],
            "test fixture computes standard PNG IEND CRC-32"
        )

        // 1. Valid PNG-wrapped multi-packet TS -> stripped cleanly
        let wrappedMulti = makePNG(extraChunks: [("IDAT", Data(repeating: 0x5A, count: 24))], trailing: ts3)
        let strippedMulti = HLSEngine.stripPNGPrefix(wrappedMulti)
        expect(strippedMulti == ts3, "valid PNG-wrapped multi-packet TS strips cleanly")
        expect(strippedMulti.first == 0x47, "stripped multi-packet TS starts with 0x47 sync byte")

        // 2. Valid PNG-wrapped single 188-byte TS packet -> stripped cleanly
        let wrappedSingle = makePNG(trailing: ts1)
        expect(HLSEngine.stripPNGPrefix(wrappedSingle) == ts1, "valid PNG-wrapped single-packet TS strips cleanly")

        // 3. Raw valid TS (no PNG) -> untouched
        expect(HLSEngine.stripPNGPrefix(ts3) == ts3, "raw valid TS remains untouched")

        // 4. Partial 4-byte PNG prefix (wrong bytes 4..7) -> untouched
        var badSig = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x00, 0x00, 0x00])
        badSig.append(makeChunk(type: "IHDR", payload: Data(repeating: 0x01, count: 13)))
        badSig.append(makeChunk(type: "IEND", payload: Data()))
        badSig.append(ts3)
        expect(HLSEngine.stripPNGPrefix(badSig) == badSig, "partial 4-byte PNG signature is not stripped")

        // 5. Fake "IEND" bytes inside PNG data payload -> NOT split early
        var fakeIENDPayload = Data("prefix".utf8)
        fakeIENDPayload.append(Data([0x00, 0x00, 0x00, 0x00]))
        fakeIENDPayload.append(Data("IEND".utf8))
        fakeIENDPayload.append(Data([0xAE, 0x42, 0x60, 0x82]))
        fakeIENDPayload.append(ts1) // Even valid TS bytes after the fake IEND inside tEXt!
        let wrappedWithFakeIEND = makePNG(extraChunks: [("tEXt", fakeIENDPayload)], trailing: ts3)
        expect(
            HLSEngine.stripPNGPrefix(wrappedWithFakeIEND) == ts3,
            "fake IEND bytes inside PNG chunk payload are skipped to real IEND"
        )

        // 6. Malformed / truncated PNG chunk lengths & CRCs -> rejected safely without OOB slicing
        // 6a. Oversized chunk length (0x7FFF_FFFF)
        var hugeLen = Data()
        hugeLen.append(pngSignature)
        hugeLen.append(makeChunk(type: "IHDR", payload: Data(repeating: 0x01, count: 13)))
        hugeLen.append(Data([0x7F, 0xFF, 0xFF, 0xFF]))
        hugeLen.append(Data("IDAT".utf8))
        hugeLen.append(ts3)
        expect(HLSEngine.stripPNGPrefix(hugeLen) == hugeLen, "oversized 0x7FFFFFFF chunk length rejected safely")

        // 6b. UInt32.max chunk length (overflow guard)
        var maxLen = Data()
        maxLen.append(pngSignature)
        maxLen.append(makeChunk(type: "IHDR", payload: Data(repeating: 0x01, count: 13)))
        maxLen.append(Data([0xFF, 0xFF, 0xFF, 0xFF]))
        maxLen.append(Data("IDAT".utf8))
        maxLen.append(ts3)
        expect(HLSEngine.stripPNGPrefix(maxLen) == maxLen, "0xFFFFFFFF chunk length rejected safely")

        // 6c. Chunk length overshoots buffer by 1 byte
        var overshoot = Data()
        overshoot.append(pngSignature)
        overshoot.append(makeChunk(type: "IHDR", payload: Data(repeating: 0x01, count: 13)))
        let claimedLen = UInt32(ts3.count + 1).bigEndian
        withUnsafeBytes(of: claimedLen) { overshoot.append(contentsOf: $0) }
        overshoot.append(Data("IDAT".utf8))
        overshoot.append(ts3)
        expect(HLSEngine.stripPNGPrefix(overshoot) == overshoot, "truncated chunk length overshooting buffer rejected safely")

        // 6d. Truncated PNG missing IEND chunk
        var missingIEND = Data()
        missingIEND.append(pngSignature)
        missingIEND.append(makeChunk(type: "IHDR", payload: Data(repeating: 0x01, count: 13)))
        missingIEND.append(makeChunk(type: "IDAT", payload: Data(repeating: 0x33, count: 10)))
        missingIEND.append(ts3)
        expect(HLSEngine.stripPNGPrefix(missingIEND) == missingIEND, "PNG without IEND chunk rejected safely")

        // 6e. Malformed non-zero-length IEND chunk
        var nonZeroIEND = Data()
        nonZeroIEND.append(pngSignature)
        nonZeroIEND.append(makeChunk(type: "IHDR", payload: Data(repeating: 0x01, count: 13)))
        nonZeroIEND.append(makeChunk(type: "IEND", payload: Data([0x01, 0x02])))
        nonZeroIEND.append(ts3)
        expect(HLSEngine.stripPNGPrefix(nonZeroIEND) == nonZeroIEND, "non-zero-length IEND chunk rejected safely")

        // 6f. Missing IHDR as first chunk
        var missingIHDR = Data()
        missingIHDR.append(pngSignature)
        missingIHDR.append(makeChunk(type: "IEND", payload: Data()))
        missingIHDR.append(ts3)
        expect(HLSEngine.stripPNGPrefix(missingIHDR) == missingIHDR, "PNG missing IHDR first chunk rejected safely")

        // 6g. Corrupted PNG chunk CRC-32 -> rejected safely
        var badCRC = Data()
        badCRC.append(pngSignature)
        badCRC.append(makeChunk(type: "IHDR", payload: Data(repeating: 0x01, count: 13), crcOverride: Data([0x00, 0x00, 0x00, 0x00])))
        badCRC.append(makeChunk(type: "IEND", payload: Data()))
        badCRC.append(ts3)
        expect(HLSEngine.stripPNGPrefix(badCRC) == badCRC, "PNG with invalid chunk CRC-32 is rejected")

        // 7. 1-byte trailing payload [0x47] after IEND -> NOT accepted as valid TS
        let oneByteTrailing = makePNG(trailing: Data([0x47]))
        expect(HLSEngine.stripPNGPrefix(oneByteTrailing) == oneByteTrailing, "1-byte trailing 0x47 payload is rejected")

        // 8. 187-byte trailing payload starting with 0x47 (< 188-byte packet) -> NOT accepted
        var shortPacket = Data([0x47])
        shortPacket.append(Data(repeating: 0x11, count: 186))
        let wrappedShort = makePNG(trailing: shortPacket)
        expect(HLSEngine.stripPNGPrefix(wrappedShort) == wrappedShort, "187-byte truncated packet is rejected")

        // 9. Complete 188-byte packet followed by a lone 0x47 byte (189 bytes) -> MUST NOT strip
        var packetPlusLoneSync = makeTSPackets(count: 1)
        packetPlusLoneSync.append(0x47)
        let wrappedPacketPlusLoneSync = makePNG(trailing: packetPlusLoneSync)
        expect(
            HLSEngine.stripPNGPrefix(wrappedPacketPlusLoneSync) == wrappedPacketPlusLoneSync,
            "complete 188-byte packet followed by lone 0x47 byte is rejected"
        )

        // 10. Multi-packet TS followed by partial packet starting with 0x47 (376 + 10 bytes) -> MUST NOT strip
        var multiPlusPartial = makeTSPackets(count: 2)
        multiPlusPartial.append(0x47)
        multiPlusPartial.append(Data(repeating: 0x33, count: 9))
        let wrappedMultiPlusPartial = makePNG(trailing: multiPlusPartial)
        expect(
            HLSEngine.stripPNGPrefix(wrappedMultiPlusPartial) == wrappedMultiPlusPartial,
            "multi-packet TS followed by partial trailing packet is rejected"
        )

        // 11. Multi-packet length with bad sync byte at offset 188 -> NOT accepted
        var brokenSync = makeTSPackets(count: 3)
        brokenSync[188] = 0x00 // corrupt second packet sync byte
        let wrappedBrokenSync = makePNG(trailing: brokenSync)
        expect(HLSEngine.stripPNGPrefix(wrappedBrokenSync) == wrappedBrokenSync, "multi-packet payload with bad 188-byte sync spacing is rejected")

        // 12. 188 + 12 trailing bytes where byte 188 is not 0x47 -> NOT accepted
        var misalignedTail = makeTSPackets(count: 1)
        misalignedTail.append(Data(repeating: 0x99, count: 12))
        let wrappedMisaligned = makePNG(trailing: misalignedTail)
        expect(HLSEngine.stripPNGPrefix(wrappedMisaligned) == wrappedMisaligned, "misaligned trailing bytes after 188-byte boundary are rejected")

        // 13. Plain PNG (no trailing payload) & PNG + non-TS payload -> untouched
        let plainPNG = makePNG()
        expect(HLSEngine.stripPNGPrefix(plainPNG) == plainPNG, "plain PNG remains untouched")
        let pngWithJunk = makePNG(trailing: Data(repeating: 0x42, count: 512))
        expect(HLSEngine.stripPNGPrefix(pngWithJunk) == pngWithJunk, "PNG with non-TS trailing payload remains untouched")

        // 14. Empty and tiny buffers -> untouched
        expect(HLSEngine.stripPNGPrefix(Data()).isEmpty, "empty buffer remains empty")
        let tiny = Data([0x89, 0x50])
        expect(HLSEngine.stripPNGPrefix(tiny) == tiny, "tiny buffer remains untouched")

        // 15. Non-zero startIndex Data slice -> strips cleanly without indexing crash
        let prefixed = Data([0xAA, 0xBB, 0xCC]) + wrappedMulti
        let sliced = prefixed.dropFirst(3)
        expect(sliced.startIndex == 3, "test slice has non-zero startIndex")
        expect(HLSEngine.stripPNGPrefix(sliced) == ts3, "non-zero startIndex Data slice strips cleanly")

        // 16. Cached pre-upgrade PNG-wrapped VOD segments are stripped before classification & assembly
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ubit-hls-cache-strip-\(UUID().uuidString)", isDirectory: true)
        do {
            let segWorkDir = tempRoot.appendingPathComponent(".out.ts.segs", isDirectory: true)
            let dest = tempRoot.appendingPathComponent("out.ts")
            try FileManager.default.createDirectory(at: segWorkDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let tsA = makeTSPackets(count: 2, fillByte: 0x1A)
            let tsB = makeTSPackets(count: 3, fillByte: 0x2B)
            try makePNG(extraChunks: [("IDAT", Data(repeating: 0x77, count: 16))], trailing: tsA)
                .write(to: segWorkDir.appendingPathComponent("000000.seg"))
            try makePNG(extraChunks: [("IDAT", Data(repeating: 0x88, count: 16))], trailing: tsB)
                .write(to: segWorkDir.appendingPathComponent("000001.seg"))

            let segs = [
                HLSVals.Segment(index: 0, url: "https://cdn.example.com/seg0.png", duration: 4.0, byteRange: nil, keyURL: nil, iv: nil, mediaSequence: 0),
                HLSVals.Segment(index: 1, url: "https://cdn.example.com/seg1.png", duration: 4.0, byteRange: nil, keyURL: nil, iv: nil, mediaSequence: 1),
            ]
            let (isFMP4, dur) = try HLSEngine.assembleSegments(
                initData: nil,
                segments: segs,
                segWorkDir: segWorkDir,
                destination: dest
            )
            let assembled = try Data(contentsOf: dest)
            expect(!isFMP4, "cached PNG-wrapped TS segments are classified as TS, not fMP4")
            expect(dur == 8.0, "assembled duration sums cached segment durations")
            expect(assembled == tsA + tsB, "assembled cached segments have PNG wrappers stripped")
            expect(!FileManager.default.fileExists(atPath: segWorkDir.path), "segment cache directory cleaned up after assembly")
        } catch {
            expect(false, "cached PNG-wrapped assembly threw unexpected error: \(error)")
        }

        // 17. Positive control: fMP4 init + moof segment still classifies as fMP4
        let fmp4Root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ubit-hls-fmp4-\(UUID().uuidString)", isDirectory: true)
        do {
            let segWorkDir = fmp4Root.appendingPathComponent(".out.mp4.segs", isDirectory: true)
            let dest = fmp4Root.appendingPathComponent("out.mp4")
            try FileManager.default.createDirectory(at: segWorkDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: fmp4Root) }

            let initBox = Data([0x00, 0x00, 0x00, 0x10]) + Data("ftypisom".utf8) + Data(repeating: 0x00, count: 4)
            let moofBox = Data([0x00, 0x00, 0x00, 0x10]) + Data("moofDATA".utf8) + Data(repeating: 0x01, count: 4)
            try moofBox.write(to: segWorkDir.appendingPathComponent("000000.seg"))

            let segs = [
                HLSVals.Segment(index: 0, url: "https://cdn.example.com/seg0.m4s", duration: 6.0, byteRange: nil, keyURL: nil, iv: nil, mediaSequence: 0),
            ]
            let (isFMP4, _) = try HLSEngine.assembleSegments(
                initData: initBox,
                segments: segs,
                segWorkDir: segWorkDir,
                destination: dest
            )
            expect(isFMP4, "fMP4 init + moof still classifies as fMP4")
            expect(try Data(contentsOf: dest) == initBox + moofBox, "fMP4 output bytes preserved intact")
        } catch {
            expect(false, "fMP4 assembly control threw unexpected error: \(error)")
        }

        if failures > 0 {
            fputs("\(failures) FAILURE(S)\n", stderr)
            exit(1)
        }
        print("ALL PASS")
    }
}
