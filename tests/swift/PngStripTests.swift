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

private func makeChunk(type: String, payload: Data, crc: Data = Data([0xDE, 0xAD, 0xBE, 0xEF])) -> Data {
    precondition(type.utf8.count == 4)
    precondition(crc.count == 4)
    var out = Data()
    var lenBE = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
    out.append(contentsOf: type.utf8)
    out.append(payload)
    out.append(crc)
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

        // 6. Malformed / truncated PNG chunk lengths -> rejected safely without OOB slicing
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

        // 7. 1-byte trailing payload [0x47] after IEND -> NOT accepted as valid TS
        let oneByteTrailing = makePNG(trailing: Data([0x47]))
        expect(HLSEngine.stripPNGPrefix(oneByteTrailing) == oneByteTrailing, "1-byte trailing 0x47 payload is rejected")

        // 8. 187-byte trailing payload starting with 0x47 (< 188-byte packet) -> NOT accepted
        var shortPacket = Data([0x47])
        shortPacket.append(Data(repeating: 0x11, count: 186))
        let wrappedShort = makePNG(trailing: shortPacket)
        expect(HLSEngine.stripPNGPrefix(wrappedShort) == wrappedShort, "187-byte truncated packet is rejected")

        // 9. Multi-packet length with bad sync byte at offset 188 -> NOT accepted
        var brokenSync = makeTSPackets(count: 3)
        brokenSync[188] = 0x00 // corrupt second packet sync byte
        let wrappedBrokenSync = makePNG(trailing: brokenSync)
        expect(HLSEngine.stripPNGPrefix(wrappedBrokenSync) == wrappedBrokenSync, "multi-packet payload with bad 188-byte sync spacing is rejected")

        // 10. 188 + 12 trailing bytes where byte 188 is not 0x47 -> NOT accepted
        var misalignedTail = makeTSPackets(count: 1)
        misalignedTail.append(Data(repeating: 0x99, count: 12))
        let wrappedMisaligned = makePNG(trailing: misalignedTail)
        expect(HLSEngine.stripPNGPrefix(wrappedMisaligned) == wrappedMisaligned, "misaligned trailing bytes after 188-byte boundary are rejected")

        // 11. Plain PNG (no trailing payload) & PNG + non-TS payload -> untouched
        let plainPNG = makePNG()
        expect(HLSEngine.stripPNGPrefix(plainPNG) == plainPNG, "plain PNG remains untouched")
        let pngWithJunk = makePNG(trailing: Data(repeating: 0x42, count: 512))
        expect(HLSEngine.stripPNGPrefix(pngWithJunk) == pngWithJunk, "PNG with non-TS trailing payload remains untouched")

        // 12. Empty and tiny buffers -> untouched
        expect(HLSEngine.stripPNGPrefix(Data()).isEmpty, "empty buffer remains empty")
        let tiny = Data([0x89, 0x50])
        expect(HLSEngine.stripPNGPrefix(tiny) == tiny, "tiny buffer remains untouched")

        // 13. Non-zero startIndex Data slice -> strips cleanly without indexing crash
        let prefixed = Data([0xAA, 0xBB, 0xCC]) + wrappedMulti
        let sliced = prefixed.dropFirst(3)
        expect(sliced.startIndex == 3, "test slice has non-zero startIndex")
        expect(HLSEngine.stripPNGPrefix(sliced) == ts3, "non-zero startIndex Data slice strips cleanly")

        if failures > 0 {
            fputs("\(failures) FAILURE(S)\n", stderr)
            exit(1)
        }
        print("ALL PASS")
    }
}
