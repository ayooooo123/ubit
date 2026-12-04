import Foundation

@main
struct TSDemuxerTests {
    static let spsBytes = hexBytes("6764000aacd9447b0110000003001000000303c0f1225960")
    static let ppsBytes = hexBytes("68ebe3cb22c0")
    static let audBytes: [UInt8] = [0x09, 0xf0]

    static var failures = 0

    static func hexBytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        let chars = Array(hex)
        var i = 0
        while i + 1 < chars.count {
            let byteStr = String(chars[i...(i + 1)])
            out.append(UInt8(byteStr, radix: 16)!)
            i += 2
        }
        return out
    }

    static func makeSlice(isIDR: Bool, firstMBZero: Bool, tag: UInt8, bodyLen: Int) -> [UInt8] {
        var out: [UInt8] = [isIDR ? 0x65 : 0x41, firstMBZero ? 0x88 : 0x48]
        out.reserveCapacity(2 + bodyLen)
        for i in 0..<bodyLen {
            let v = UInt8(0x11 + ((Int(tag) * 17 + i * 7) % 0xe0))
            out.append(v)
        }
        return out
    }

    static func annexB4(_ nalu: [UInt8]) -> [UInt8] {
        [0x00, 0x00, 0x00, 0x01] + nalu
    }

    static func annexB3(_ nalu: [UInt8]) -> [UInt8] {
        [0x00, 0x00, 0x01] + nalu
    }

    static func avcc(_ nalus: [[UInt8]]) -> Data {
        var buf = BinaryBuffer()
        for n in nalus {
            buf.u32(UInt32(n.count))
            buf.bytes(Data(n))
        }
        return buf.data
    }

    static func encodePTS(_ t: Int64, prefix: UInt8) -> [UInt8] {
        [
            prefix | UInt8(((t >> 30) & 0x07) << 1) | 0x01,
            UInt8((t >> 22) & 0xff),
            UInt8(((t >> 15) & 0x7f) << 1) | 0x01,
            UInt8((t >> 7) & 0xff),
            UInt8((t & 0x7f) << 1) | 0x01,
        ]
    }

    static func makePES(es: [UInt8], pts: Int64?, dts: Int64?) -> [UInt8] {
        var out: [UInt8] = [0x00, 0x00, 0x01, 0xe0, 0x00, 0x00, 0x80]
        if let pts {
            if let dts, dts != pts {
                out.append(0xc0)
                out.append(0x0a)
                out.append(contentsOf: encodePTS(pts, prefix: 0x30))
                out.append(contentsOf: encodePTS(dts, prefix: 0x10))
            } else {
                out.append(0x80)
                out.append(0x05)
                out.append(contentsOf: encodePTS(pts, prefix: 0x20))
            }
        } else {
            out.append(0x00)
            out.append(0x00)
        }
        out.append(contentsOf: es)
        return out
    }

    static func makePATPacket() -> [UInt8] {
        var pkt: [UInt8] = [
            0x47, 0x40, 0x00, 0x10,
            0x00,                   // pointer field
            0x00, 0xb0, 0x0d,       // table_id=0, section_length=13
            0x00, 0x01, 0xc1, 0x00, 0x00,
            0x00, 0x01, 0xf0, 0x00, // program 1 -> PMT PID 0x1000
            0x00, 0x00, 0x00, 0x00, // CRC32 placeholder
        ]
        pkt.append(contentsOf: repeatElement(UInt8(0xff), count: 188 - pkt.count))
        return pkt
    }

    static func makePMTPacket() -> [UInt8] {
        var pkt: [UInt8] = [
            0x47, 0x50, 0x00, 0x10, // PUSI=1, PID=0x1000
            0x00,                   // pointer field
            0x02, 0xb0, 0x12,       // table_id=2, section_length=18
            0x00, 0x01, 0xc1, 0x00, 0x00,
            0xe1, 0x00,             // PCR PID 0x100
            0xf0, 0x00,             // program_info_length=0
            0x1b, 0xe1, 0x00, 0xf0, 0x00, // H.264 on PID 0x100
            0x00, 0x00, 0x00, 0x00, // CRC32 placeholder
        ]
        pkt.append(contentsOf: repeatElement(UInt8(0xff), count: 188 - pkt.count))
        return pkt
    }

    static func buildTS(pesList: [[UInt8]]) -> Data {
        var ts = Data()
        ts.append(contentsOf: makePATPacket())
        ts.append(contentsOf: makePMTPacket())
        var cc: UInt8 = 0
        for pes in pesList {
            var off = 0
            var first = true
            while off < pes.count {
                let rem = pes.count - off
                var pkt: [UInt8] = []
                pkt.reserveCapacity(188)
                let b1: UInt8 = (first ? 0x40 : 0x00) | 0x01 // PID 0x100 high
                let b2: UInt8 = 0x00                         // PID 0x100 low
                if rem >= 184 {
                    pkt.append(contentsOf: [0x47, b1, b2, 0x10 | (cc & 0x0f)])
                    pkt.append(contentsOf: pes[off..<(off + 184)])
                    off += 184
                } else {
                    let pad = 184 - rem
                    let afLen = pad - 1
                    pkt.append(contentsOf: [0x47, b1, b2, 0x30 | (cc & 0x0f)])
                    pkt.append(UInt8(afLen))
                    if afLen >= 1 {
                        pkt.append(0x00)
                        if afLen > 1 {
                            pkt.append(contentsOf: repeatElement(UInt8(0xff), count: afLen - 1))
                        }
                    }
                    pkt.append(contentsOf: pes[off..<pes.count])
                    off = pes.count
                }
                assert(pkt.count == 188)
                ts.append(contentsOf: pkt)
                cc = (cc + 1) & 0x0f
                first = false
            }
        }
        return ts
    }

    static func demuxTempTS(_ ts: Data, name: String) -> [MP4Track] {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ubit-ts-test-\(name)-\(ProcessInfo.processInfo.processIdentifier).ts")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try ts.write(to: url)
            return try TSDemuxer.demuxToTracks(tsFileURL: url)
        } catch {
            return []
        }
    }

    static func runCase(_ name: String, _ body: () -> String?) {
        if let err = body() {
            fputs("FAIL [\(name)]: \(err)\n", stderr)
            failures += 1
        } else {
            print("PASS [\(name)]")
        }
    }

    static func checkDimensions(_ tr: MP4Track) -> String? {
        if tr.width != 64 || tr.height != 48 {
            return "expected dimensions 64x48, got \(tr.width)x\(tr.height)"
        }
        return nil
    }

    static func testCaseA() -> String? {
        let s1 = makeSlice(isIDR: true, firstMBZero: true, tag: 1, bodyLen: 220)
        let s2 = makeSlice(isIDR: false, firstMBZero: true, tag: 2, bodyLen: 120)
        let s3 = makeSlice(isIDR: false, firstMBZero: true, tag: 3, bodyLen: 130)
        let s4 = makeSlice(isIDR: false, firstMBZero: true, tag: 4, bodyLen: 140)
        let s5 = makeSlice(isIDR: false, firstMBZero: true, tag: 5, bodyLen: 150)

        let au1 = annexB4(audBytes) + annexB4(spsBytes) + annexB4(ppsBytes) + annexB3(s1)
        let au2 = annexB4(audBytes) + annexB3(s2)
        let au3 = annexB4(audBytes) + annexB3(s3)
        let au4 = annexB4(audBytes) + annexB3(s4)
        let au5 = annexB4(audBytes) + annexB3(s5)

        let cut1a = au1.count - 170
        let cut1b = au1.count - 80
        let cut2 = au2.count - 60
        let cut3 = au3.count - 65
        let cut4 = au4.count - 70

        let pes1 = makePES(es: Array(au1[0..<cut1a]), pts: 96000, dts: 90000)
        let pes2 = makePES(es: Array(au1[cut1a..<cut1b]), pts: nil, dts: nil) // middle bytes, no PTS
        let pes3 = makePES(es: Array(au1[cut1b...]) + Array(au2[0..<cut2]), pts: 105000, dts: 93000)
        let pes4 = makePES(es: Array(au2[cut2...]) + Array(au3[0..<cut3]), pts: 99000, dts: 96000)
        let pes5 = makePES(es: Array(au3[cut3...]) + Array(au4[0..<cut4]), pts: 102000, dts: 99000)
        let pes6 = makePES(es: Array(au4[cut4...]) + au5, pts: 108000, dts: 102000)

        let tracks = demuxTempTS(buildTS(pesList: [pes1, pes2, pes3, pes4, pes5, pes6]), name: "caseA")
        guard let vt = tracks.first(where: { $0.kind == .video }) else { return "no video track" }
        if vt.samples.count != 5 { return "expected 5 samples, got \(vt.samples.count)" }

        let expectedSlices = [s1, s2, s3, s4, s5]
        let expectedCTS: [Int32] = [6000, 12000, 3000, 3000, 6000]
        let expectedDur: [UInt32] = [3000, 3000, 3000, 3000, 3000]
        let expectedSync = [true, false, false, false, false]

        for i in 0..<5 {
            let expData = avcc([expectedSlices[i]])
            let got = vt.samples[i]
            if got.inlineData != expData {
                return "sample \(i) payload mismatch: expected \(expData.count)B, got \(got.inlineData?.count ?? -1)B"
            }
            if got.size != UInt32(expData.count) {
                return "sample \(i) size mismatch: expected \(expData.count), got \(got.size)"
            }
            if got.isSync != expectedSync[i] {
                return "sample \(i) sync mismatch: expected \(expectedSync[i]), got \(got.isSync)"
            }
            if got.duration != expectedDur[i] {
                return "sample \(i) duration mismatch: expected \(expectedDur[i]), got \(got.duration)"
            }
            if got.ctsOffset != expectedCTS[i] {
                return "sample \(i) cts mismatch: expected \(expectedCTS[i]), got \(got.ctsOffset)"
            }
        }
        if let err = checkDimensions(vt) { return err }
        return nil
    }

    static func testCaseB() -> String? {
        let s1 = makeSlice(isIDR: true, firstMBZero: true, tag: 11, bodyLen: 90)
        let s2 = makeSlice(isIDR: false, firstMBZero: true, tag: 12, bodyLen: 80)
        let s3 = makeSlice(isIDR: false, firstMBZero: true, tag: 13, bodyLen: 70)

        let pes1 = makePES(es: annexB4(spsBytes) + annexB4(ppsBytes) + annexB4(s1), pts: 90000, dts: 90000)
        let pes2 = makePES(es: annexB4(s2), pts: 93000, dts: 93000)
        let pes3 = makePES(es: annexB4(s3), pts: 96000, dts: 96000)

        let tracks = demuxTempTS(buildTS(pesList: [pes1, pes2, pes3]), name: "caseB")
        guard let vt = tracks.first(where: { $0.kind == .video }) else { return "no video track" }
        if vt.samples.count != 3 { return "expected 3 samples, got \(vt.samples.count)" }

        let expectedSlices = [s1, s2, s3]
        for i in 0..<3 {
            let expData = avcc([expectedSlices[i]])
            let got = vt.samples[i]
            if got.inlineData != expData { return "sample \(i) payload mismatch" }
            if got.isSync != (i == 0) { return "sample \(i) sync mismatch" }
            if got.duration != 3000 { return "sample \(i) duration mismatch: \(got.duration)" }
            if got.ctsOffset != 0 { return "sample \(i) cts mismatch: \(got.ctsOffset)" }
        }
        if let err = checkDimensions(vt) { return err }
        return nil
    }

    static func testCaseC() -> String? {
        let s1a = makeSlice(isIDR: true, firstMBZero: true, tag: 21, bodyLen: 60)
        let s1b = makeSlice(isIDR: true, firstMBZero: false, tag: 22, bodyLen: 55)
        let s2a = makeSlice(isIDR: false, firstMBZero: true, tag: 23, bodyLen: 50)
        let s2b = makeSlice(isIDR: false, firstMBZero: false, tag: 24, bodyLen: 45)

        let pes1 = makePES(
            es: annexB4(spsBytes) + annexB4(ppsBytes) + annexB4(s1a) + annexB3(s1b),
            pts: 90000, dts: 90000
        )
        let pes2 = makePES(
            es: annexB4(s2a) + annexB3(s2b),
            pts: 93000, dts: 93000
        )

        let tracks = demuxTempTS(buildTS(pesList: [pes1, pes2]), name: "caseC")
        guard let vt = tracks.first(where: { $0.kind == .video }) else { return "no video track" }
        if vt.samples.count != 2 { return "expected 2 samples, got \(vt.samples.count)" }

        if vt.samples[0].inlineData != avcc([s1a, s1b]) { return "sample 0 payload mismatch" }
        if !vt.samples[0].isSync { return "sample 0 should be sync" }
        if vt.samples[0].duration != 3000 { return "sample 0 duration mismatch: \(vt.samples[0].duration)" }
        if vt.samples[1].inlineData != avcc([s2a, s2b]) { return "sample 1 payload mismatch" }
        if vt.samples[1].isSync { return "sample 1 should not be sync" }
        if vt.samples[1].duration != 3000 { return "sample 1 duration mismatch: \(vt.samples[1].duration)" }
        if let err = checkDimensions(vt) { return err }
        return nil
    }

    static func testCaseD() -> String? {
        // Subcase 1: single PES holding two whole AUs (no prior step -> +3003)
        let s1 = makeSlice(isIDR: true, firstMBZero: true, tag: 31, bodyLen: 70)
        let s2 = makeSlice(isIDR: false, firstMBZero: true, tag: 32, bodyLen: 65)
        let pes = makePES(
            es: annexB4(audBytes) + annexB4(spsBytes) + annexB4(ppsBytes) + annexB3(s1) +
                annexB4(audBytes) + annexB3(s2),
            pts: 96000, dts: 90000
        )
        let tracks1 = demuxTempTS(buildTS(pesList: [pes]), name: "caseD1")
        guard let vt1 = tracks1.first(where: { $0.kind == .video }) else { return "D1: no video track" }
        if vt1.samples.count != 2 { return "D1: expected 2 samples, got \(vt1.samples.count)" }
        if vt1.samples[0].inlineData != avcc([s1]) { return "D1: sample 0 payload mismatch" }
        if vt1.samples[1].inlineData != avcc([s2]) { return "D1: sample 1 payload mismatch" }
        if !vt1.samples[0].isSync || vt1.samples[1].isSync { return "D1: sync flags mismatch" }
        if vt1.samples[0].duration != 3003 { return "D1: sample 0 duration expected 3003, got \(vt1.samples[0].duration)" }
        if vt1.samples[1].duration != 3000 { return "D1: sample 1 duration expected 3000, got \(vt1.samples[1].duration)" }
        if vt1.samples[0].ctsOffset != 6000 || vt1.samples[1].ctsOffset != 6000 {
            return "D1: cts mismatch: \(vt1.samples[0].ctsOffset), \(vt1.samples[1].ctsOffset)"
        }
        if let err = checkDimensions(vt1) { return "D1: \(err)" }

        // Subcase 2: prior timestamped step of 3000 followed by PES holding two whole AUs
        let s3 = makeSlice(isIDR: false, firstMBZero: true, tag: 33, bodyLen: 60)
        let pesA = makePES(es: annexB4(spsBytes) + annexB4(ppsBytes) + annexB4(s1), pts: 90000, dts: 90000)
        let pesB = makePES(es: annexB4(s2) + annexB4(s3), pts: 96000, dts: 93000)
        let tracks2 = demuxTempTS(buildTS(pesList: [pesA, pesB]), name: "caseD2")
        guard let vt2 = tracks2.first(where: { $0.kind == .video }) else { return "D2: no video track" }
        if vt2.samples.count != 3 { return "D2: expected 3 samples, got \(vt2.samples.count)" }
        if vt2.samples[0].inlineData != avcc([s1]) { return "D2: sample 0 payload mismatch" }
        if vt2.samples[1].inlineData != avcc([s2]) { return "D2: sample 1 payload mismatch" }
        if vt2.samples[2].inlineData != avcc([s3]) { return "D2: sample 2 payload mismatch" }
        if vt2.samples[0].duration != 3000 || vt2.samples[1].duration != 3000 || vt2.samples[2].duration != 3000 {
            return "D2: durations expected 3000/3000/3000, got \(vt2.samples.map(\.duration))"
        }
        if vt2.samples[0].ctsOffset != 0 || vt2.samples[1].ctsOffset != 3000 || vt2.samples[2].ctsOffset != 3000 {
            return "D2: cts expected 0/3000/3000, got \(vt2.samples.map(\.ctsOffset))"
        }
        if let err = checkDimensions(vt2) { return "D2: \(err)" }
        return nil
    }

    static func main() {
        runCase("Case A (misaligned like Mux)", testCaseA)
        runCase("Case B (aligned without AUD)", testCaseB)
        runCase("Case C (two slices in one picture)", testCaseC)
        runCase("Case D (two AUs in one PES)", testCaseD)
        if failures > 0 {
            fputs("ts demux swift tests: \(failures) FAILED\n", stderr)
            exit(1)
        }
        print("ts demux swift tests: PASS")
    }
}
