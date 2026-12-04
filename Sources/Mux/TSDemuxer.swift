import Foundation

/// Pure-Swift 188-byte MPEG-TS (PAT / PMT / PES) demuxer for H.264 Annex-B + ADTS AAC -> MP4Track!
/// Enables zero-FFmpeg remuxing of `.ts` HLS streams directly into fast-start `.mp4` / `.m4a`.
public enum TSDemuxer {

    private struct VideoPESMark {
        var esOffset: Int
        var pts90k: Int64
        var dts90k: Int64
        var hasPTS: Bool
    }

    private struct NALURange {
        var start: Int
        var end: Int
    }

    private struct AccessUnitRange {
        var nalStartIdx: Int
        var nalEndIdx: Int
        var pts90k: Int64
        var dts90k: Int64
    }

    public static func demuxToTracks(tsFileURL: URL) throws -> [MP4Track] {
        let data = try Data(contentsOf: tsFileURL, options: .mappedIfSafe)
        guard data.count >= 188 else { return [] }

        // Locate initial 0x47 sync byte
        var startOff = 0
        while startOff + 376 < data.count {
            if data[data.startIndex + startOff] == 0x47 && data[data.startIndex + startOff + 188] == 0x47 {
                break
            }
            startOff += 1
        }

        var pmtPID: UInt16 = 0xffff
        var videoPID: UInt16 = 0xffff
        var audioPID: UInt16 = 0xffff

        var vPES = Data()
        var aPES = Data()
        var vES = Data()
        var vMarks: [VideoPESMark] = []
        var aFrames: [(pts90k: Int64, frame: Data)] = []

        func flushVideoPES() {
            guard !vPES.isEmpty else { return }
            if let (pts, dts, hasPTS, esStart) = parsePES(vPES), esStart < vPES.count {
                let markOffset = vES.count
                vES.append(vPES[(vPES.startIndex + esStart)..<vPES.endIndex])
                vMarks.append(VideoPESMark(esOffset: markOffset, pts90k: pts, dts90k: dts, hasPTS: hasPTS))
            }
            vPES.removeAll(keepingCapacity: true)
        }

        func flushAudioPES() {
            guard !aPES.isEmpty else { return }
            if let (pts, _, _, esStart) = parsePES(aPES) {
                extractADTSFrames(Data(aPES[(aPES.startIndex + esStart)...]), basePTS: pts, into: &aFrames)
            }
            aPES.removeAll(keepingCapacity: true)
        }

        var pos = startOff
        while pos + 188 <= data.count {
            if data[data.startIndex + pos] != 0x47 {
                pos += 1
                continue
            }
            let b1 = data[data.startIndex + pos + 1]
            let b2 = data[data.startIndex + pos + 2]
            let b3 = data[data.startIndex + pos + 3]
            let pusi = (b1 & 0x40) != 0
            let pid = (UInt16(b1 & 0x1f) << 8) | UInt16(b2)
            let afc = (b3 >> 4) & 0x03

            var payloadOff = pos + 4
            if afc == 2 { pos += 188; continue } // adaptation only
            if afc == 3 {
                let afLen = Int(data[data.startIndex + payloadOff])
                payloadOff += 1 + afLen
            }
            let pktEnd = pos + 188
            if payloadOff >= pktEnd { pos += 188; continue }
            let slice = data[(data.startIndex + payloadOff)..<(data.startIndex + pktEnd)]

            if pid == 0 {
                // PAT
                var p = slice.startIndex
                if pusi && p < slice.endIndex { p += 1 + Int(slice[p]) }
                if p + 12 <= slice.endIndex {
                    let secLen = Int(((UInt16(slice[p + 1]) & 0x0f) << 8) | UInt16(slice[p + 2]))
                    let entriesEnd = min(slice.endIndex, p + 3 + secLen - 4)
                    var ep = p + 8
                    while ep + 4 <= entriesEnd {
                        let progNum = (UInt16(slice[ep]) << 8) | UInt16(slice[ep + 1])
                        let pPid = (UInt16(slice[ep + 2] & 0x1f) << 8) | UInt16(slice[ep + 3])
                        if progNum != 0 { pmtPID = pPid; break }
                        ep += 4
                    }
                }
            } else if pid == pmtPID {
                // PMT
                var p = slice.startIndex
                if pusi && p < slice.endIndex { p += 1 + Int(slice[p]) }
                if p + 12 <= slice.endIndex {
                    let secLen = Int(((UInt16(slice[p + 1]) & 0x0f) << 8) | UInt16(slice[p + 2]))
                    let progInfoLen = Int(((UInt16(slice[p + 10]) & 0x0f) << 8) | UInt16(slice[p + 11]))
                    let entriesEnd = min(slice.endIndex, p + 3 + secLen - 4)
                    var ep = p + 12 + progInfoLen
                    while ep + 5 <= entriesEnd {
                        let stype = slice[ep]
                        let ePid = (UInt16(slice[ep + 1] & 0x1f) << 8) | UInt16(slice[ep + 2])
                        let esInfoLen = Int(((UInt16(slice[ep + 3]) & 0x0f) << 8) | UInt16(slice[ep + 4]))
                        if stype == 0x1b && videoPID == 0xffff { videoPID = ePid } // H.264
                        else if stype == 0x0f && audioPID == 0xffff { audioPID = ePid } // ADTS AAC
                        ep += 5 + esInfoLen
                    }
                }
            } else if pid == videoPID {
                if pusi { flushVideoPES() }
                vPES.append(contentsOf: slice)
            } else if pid == audioPID {
                if pusi { flushAudioPES() }
                aPES.append(contentsOf: slice)
            }

            pos += 188
        }
        flushVideoPES()
        flushAudioPES()

        var outTracks: [MP4Track] = []
        if let vTrack = buildH264Track(es: vES, marks: vMarks) {
            outTracks.append(vTrack)
        }
        vES.removeAll(keepingCapacity: false)
        if let aTrack = buildAACTrack(from: aFrames) {
            outTracks.append(aTrack)
        }
        return outTracks
    }

    private static func parsePES(_ pes: Data) -> (pts: Int64, dts: Int64, hasPTS: Bool, esStart: Int)? {
        guard pes.count >= 9,
              pes[pes.startIndex] == 0x00, pes[pes.startIndex + 1] == 0x00, pes[pes.startIndex + 2] == 0x01 else { return nil }
        let flags2 = pes[pes.startIndex + 7]
        let hdrDataLen = Int(pes[pes.startIndex + 8])
        let esStart = 9 + hdrDataLen
        guard esStart <= pes.count else { return nil }

        var pts: Int64 = 0
        var dts: Int64 = 0
        var hasPTS = false
        if (flags2 & 0x80) != 0, pes.count >= 14 {
            pts = readPTS(pes, at: pes.startIndex + 9)
            dts = pts
            hasPTS = true
            if (flags2 & 0x40) != 0, pes.count >= 19 {
                dts = readPTS(pes, at: pes.startIndex + 14)
            }
        }
        return (pts, dts, hasPTS, esStart)
    }

    private static func readPTS(_ d: Data, at off: Int) -> Int64 {
        let p0 = Int64((d[off] >> 1) & 0x07) << 30
        let p1 = Int64(d[off + 1]) << 22
        let p2 = Int64((d[off + 2] >> 1) & 0x7f) << 15
        let p3 = Int64(d[off + 3]) << 7
        let p4 = Int64((d[off + 4] >> 1) & 0x7f)
        return p0 | p1 | p2 | p3 | p4
    }

    // MARK: - H.264 Annex-B -> Length-Prefixed AVCC MP4Track

    private static func splitAnnexBNALURanges(_ es: Data) -> [NALURange] {
        var nalus: [NALURange] = []
        es.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let n = raw.count
            var i = 0
            var naluStart = -1

            while i + 3 <= n {
                var scLen = 0
                if bytes[i] == 0 && bytes[i + 1] == 0 {
                    if bytes[i + 2] == 1 { scLen = 3 }
                    else if i + 4 <= n && bytes[i + 2] == 0 && bytes[i + 3] == 1 { scLen = 4 }
                }
                if scLen > 0 {
                    if naluStart >= 0 && i > naluStart {
                        nalus.append(NALURange(start: naluStart, end: i))
                    }
                    naluStart = i + scLen
                    i += scLen
                } else {
                    i += 1
                }
            }
            if naluStart >= 0 && naluStart < n {
                nalus.append(NALURange(start: naluStart, end: n))
            }
        }
        return nalus
    }

    private static func buildH264Track(es: Data, marks: [VideoPESMark]) -> MP4Track? {
        guard !es.isEmpty, !marks.isEmpty else { return nil }
        let nalus = splitAnnexBNALURanges(es)
        guard !nalus.isEmpty else { return nil }

        // Group NAL units into H.264 Access Units (H.264 7.4.1.2.3)
        var aus: [AccessUnitRange] = []
        es.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var curStart = 0
            var curHasVCL = false
            var inAU = false

            for idx in 0..<nalus.count {
                let r = nalus[idx]
                let nalType = bytes[r.start] & 0x1f
                let isVCL = (nalType >= 1 && nalType <= 5)
                let startsNewAU: Bool
                if nalType == 9 {
                    startsNewAU = true
                } else if curHasVCL && (nalType == 6 || nalType == 7 || nalType == 8 || (nalType >= 14 && nalType <= 18)) {
                    startsNewAU = true
                } else if curHasVCL && (nalType == 1 || nalType == 5) && (r.end - r.start >= 2) && ((bytes[r.start + 1] & 0x80) != 0) {
                    startsNewAU = true
                } else {
                    startsNewAU = false
                }

                if startsNewAU && inAU {
                    aus.append(AccessUnitRange(nalStartIdx: curStart, nalEndIdx: idx, pts90k: 0, dts90k: 0))
                    curStart = idx
                    curHasVCL = false
                }
                if !inAU {
                    curStart = idx
                    inAU = true
                }
                if isVCL {
                    curHasVCL = true
                }
            }
            if inAU && curStart < nalus.count {
                aus.append(AccessUnitRange(nalStartIdx: curStart, nalEndIdx: nalus.count, pts90k: 0, dts90k: 0))
            }
        }
        guard !aus.isEmpty else { return nil }

        // Assign PTS/DTS per H.222.0 2.4.3.7 from the PES holding each AU's first NAL header byte
        var pesUsed = [Bool](repeating: false, count: marks.count)
        var pesIdx = 0
        var hasPrevAU = false
        var prevPTS: Int64 = 0
        var prevDTS: Int64 = 0
        var prevWasTimestamped = false
        var lastDTSStep: Int64 = 3003

        for i in 0..<aus.count {
            let firstNalStart = nalus[aus[i].nalStartIdx].start
            while pesIdx + 1 < marks.count && marks[pesIdx + 1].esOffset <= firstNalStart {
                pesIdx += 1
            }
            let pts: Int64
            let dts: Int64
            if marks[pesIdx].hasPTS && !pesUsed[pesIdx] {
                pesUsed[pesIdx] = true
                pts = marks[pesIdx].pts90k
                dts = marks[pesIdx].dts90k
                if prevWasTimestamped && dts > prevDTS {
                    lastDTSStep = dts - prevDTS
                }
                prevWasTimestamped = true
            } else {
                if !hasPrevAU {
                    pts = 0
                    dts = 0
                } else {
                    dts = prevDTS + lastDTSStep
                    pts = dts + (prevPTS - prevDTS)
                }
                prevWasTimestamped = false
            }
            aus[i].pts90k = pts
            aus[i].dts90k = dts
            hasPrevAU = true
            prevPTS = pts
            prevDTS = dts
        }

        // Build one length-prefixed AVCC sample per AU
        var spsRange: NALURange?
        var ppsRange: NALURange?
        var mp4Samples: [MP4Sample] = []
        var sampleDTS: [Int64] = []
        mp4Samples.reserveCapacity(aus.count)
        sampleDTS.reserveCapacity(aus.count)

        let esBase = es.startIndex
        for au in aus {
            var sampleCap = 0
            for ni in au.nalStartIdx..<au.nalEndIdx {
                let r = nalus[ni]
                let nalType = es[esBase + r.start] & 0x1f
                if nalType == 7 || nalType == 8 || nalType == 9 { continue }
                sampleCap += 4 + (r.end - r.start)
            }

            var avccSample = BinaryBuffer(capacity: sampleCap)
            var isIDR = false
            var hasVCL = false

            for ni in au.nalStartIdx..<au.nalEndIdx {
                let r = nalus[ni]
                let nalType = es[esBase + r.start] & 0x1f
                if nalType == 7 { spsRange = r; continue }
                if nalType == 8 { ppsRange = r; continue }
                if nalType == 9 { continue } // AUD
                if nalType == 5 { isIDR = true; hasVCL = true }
                else if (1...4).contains(nalType) { hasVCL = true }

                avccSample.u32(UInt32(r.end - r.start))
                avccSample.bytes(es[(esBase + r.start)..<(esBase + r.end)])
            }
            guard hasVCL, avccSample.count > 0 else { continue }

            let cts = Int32(clamping: au.pts90k - au.dts90k)
            mp4Samples.append(MP4Sample(
                size: UInt32(avccSample.count),
                duration: 3000,
                ctsOffset: cts,
                isSync: isIDR,
                inlineData: avccSample.data
            ))
            sampleDTS.append(au.dts90k)
        }
        for i in 0..<mp4Samples.count {
            let nextDTS = (i + 1 < sampleDTS.count) ? sampleDTS[i + 1] : (sampleDTS[i] + 3000)
            mp4Samples[i].duration = UInt32(clamping: max(1, nextDTS - sampleDTS[i]))
        }

        guard let spsR = spsRange, (spsR.end - spsR.start) >= 4,
              let ppsR = ppsRange, !mp4Samples.isEmpty else { return nil }
        let sps = Data(es[(esBase + spsR.start)..<(esBase + spsR.end)])
        let pps = Data(es[(esBase + ppsR.start)..<(esBase + ppsR.end)])
        let (width, height) = parseH264SPSDimensions(sps)

        var stsd = BinaryBuffer()
        stsd.u8(0); stsd.u24(0)
        stsd.u32(1)
        stsd.box("avc1") { b in
            b.zeros(6)
            b.u16(1)
            b.zeros(16)
            b.u16(width > 0 ? width : 1920)
            b.u16(height > 0 ? height : 1080)
            b.u32(0x00480000) // horiz 72 dpi
            b.u32(0x00480000) // vert 72 dpi
            b.u32(0)
            b.u16(1)          // frame_count
            b.zeros(32)       // compressorname
            b.u16(0x0018)     // depth 24
            b.u16(0xffff)
            b.box("avcC") { c in
                c.u8(1)
                c.u8(sps[sps.startIndex + 1])
                c.u8(sps[sps.startIndex + 2])
                c.u8(sps[sps.startIndex + 3])
                c.u8(0xff) // 4-byte NALU lengths
                c.u8(0xe1) // 1 SPS
                c.u16(UInt16(sps.count))
                c.bytes(sps)
                c.u8(1)    // 1 PPS
                c.u16(UInt16(pps.count))
                c.bytes(pps)
            }
        }

        return MP4Track(
            trackID: 1,
            kind: .video,
            timescale: 90_000,
            width: width > 0 ? width : 1920,
            height: height > 0 ? height : 1080,
            stsdPayload: stsd.data,
            samples: mp4Samples
        )
    }

    private static func parseH264SPSDimensions(_ sps: Data) -> (UInt16, UInt16) {
        // Remove emulation prevention bytes 0x00 0x00 0x03
        var rbsp: [UInt8] = []
        let src = [UInt8](sps.dropFirst())
        var i = 0
        while i < src.count {
            if i + 2 < src.count && src[i] == 0 && src[i + 1] == 0 && src[i + 2] == 3 {
                rbsp.append(0); rbsp.append(0)
                i += 3
            } else {
                rbsp.append(src[i])
                i += 1
            }
        }
        guard rbsp.count >= 4 else { return (1920, 1080) }
        var bitPos = 24 // skip profile_idc(8), constraint_flags(8), level_idc(8)

        func readBit() -> UInt32 {
            guard bitPos / 8 < rbsp.count else { return 0 }
            let v = (rbsp[bitPos / 8] >> (7 - (bitPos % 8))) & 1
            bitPos += 1
            return UInt32(v)
        }
        func readBits(_ n: Int) -> UInt32 {
            var v: UInt32 = 0
            for _ in 0..<n { v = (v << 1) | readBit() }
            return v
        }
        func readUE() -> UInt32 {
            var zeros = 0
            while readBit() == 0 && zeros < 31 { zeros += 1 }
            return ((1 << zeros) - 1) + readBits(zeros)
        }
        func readSE() -> Int32 {
            let v = readUE()
            let mag = Int32((v + 1) / 2)
            return (v % 2 == 0) ? -mag : mag
        }

        _ = readUE() // seq_parameter_set_id
        let profile = rbsp[0]
        var chromaFormat: UInt32 = 1
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
            chromaFormat = readUE()
            if chromaFormat == 3 { _ = readBit() }
            _ = readUE() // bit_depth_luma_minus8
            _ = readUE() // bit_depth_chroma_minus8
            _ = readBit() // qpprime_y_zero_transform_bypass_flag
            if readBit() == 1 {
                let cnt = chromaFormat != 3 ? 8 : 12
                for idx in 0..<cnt {
                    if readBit() == 1 {
                        let sz = idx < 6 ? 16 : 64
                        var lastScale = 8, nextScale = 8
                        for _ in 0..<sz {
                            if nextScale != 0 {
                                nextScale = (lastScale + Int(readSE()) + 256) % 256
                            }
                            lastScale = nextScale == 0 ? lastScale : nextScale
                        }
                    }
                }
            }
        }
        _ = readUE() // log2_max_frame_num_minus4
        let pocType = readUE()
        if pocType == 0 { _ = readUE() }
        else if pocType == 1 {
            _ = readBit(); _ = readSE(); _ = readSE()
            let n = readUE()
            for _ in 0..<min(255, n) { _ = readSE() }
        }
        _ = readUE() // max_num_ref_frames
        _ = readBit() // gaps_in_frame_num_value_allowed_flag

        let picWidthMbs = readUE() + 1
        let picHeightMapUnits = readUE() + 1
        let frameMbsOnly = readBit()
        if frameMbsOnly == 0 { _ = readBit() }
        _ = readBit() // direct_8x8_inference_flag

        var cropLeft: UInt32 = 0, cropRight: UInt32 = 0, cropTop: UInt32 = 0, cropBottom: UInt32 = 0
        if readBit() == 1 {
            cropLeft = readUE()
            cropRight = readUE()
            cropTop = readUE()
            cropBottom = readUE()
        }
        let cropUnitX: UInt32 = (chromaFormat == 0) ? 1 : (chromaFormat == 3 ? 1 : 2)
        let cropUnitY: UInt32 = ((chromaFormat == 1 ? 2 : 1)) * (2 - frameMbsOnly)
        let w = picWidthMbs * 16 - cropUnitX * (cropLeft + cropRight)
        let h = (2 - frameMbsOnly) * picHeightMapUnits * 16 - cropUnitY * (cropTop + cropBottom)
        return (UInt16(clamping: w), UInt16(clamping: h))
    }

    // MARK: - ADTS AAC -> MP4a Track

    private static let aacSampleRates: [UInt32] = [
        96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350
    ]

    private static func extractADTSFrames(_ es: Data, basePTS: Int64, into out: inout [(pts90k: Int64, frame: Data)]) {
        let bytes = [UInt8](es)
        var pos = 0
        while pos + 7 <= bytes.count {
            if bytes[pos] == 0xff && (bytes[pos + 1] & 0xf0) == 0xf0 {
                let noCRC = (bytes[pos + 1] & 0x01) != 0
                let hdrLen = noCRC ? 7 : 9
                let frameLen = (Int(bytes[pos + 3] & 0x03) << 11) | (Int(bytes[pos + 4]) << 3) | Int(bytes[pos + 5] >> 5)
                if frameLen > hdrLen && pos + frameLen <= bytes.count {
                    out.append((basePTS, Data(bytes[pos..<(pos + frameLen)])))
                    pos += frameLen
                    continue
                }
            }
            pos += 1
        }
    }

    private static func buildAACTrack(from adtsFrames: [(pts90k: Int64, frame: Data)]) -> MP4Track? {
        guard let first = adtsFrames.first?.frame, first.count >= 7 else { return nil }
        let b2 = first[first.startIndex + 2]
        let b3 = first[first.startIndex + 3]
        let profileObjectType = ((b2 >> 6) & 0x03) + 1 // AAC LC = 2
        let srIdx = Int((b2 >> 2) & 0x0f)
        let chanCfg = ((b2 & 0x01) << 2) | ((b3 >> 6) & 0x03)
        let sampleRate = srIdx < aacSampleRates.count ? aacSampleRates[srIdx] : 44100

        var samples: [MP4Sample] = []
        samples.reserveCapacity(adtsFrames.count)
        for (_, f) in adtsFrames {
            let noCRC = (f[f.startIndex + 1] & 0x01) != 0
            let hdrLen = noCRC ? 7 : 9
            guard f.count > hdrLen else { continue }
            let rawAAC = Data(f.dropFirst(hdrLen))
            samples.append(MP4Sample(size: UInt32(rawAAC.count), duration: 1024, inlineData: rawAAC))
        }
        guard !samples.isEmpty else { return nil }

        // AudioSpecificConfig (2 bytes)
        let asc0 = (profileObjectType << 3) | UInt8((srIdx >> 1) & 0x07)
        let asc1 = (UInt8(srIdx & 0x01) << 7) | (chanCfg << 3)

        var stsd = BinaryBuffer()
        stsd.u8(0); stsd.u24(0)
        stsd.u32(1)
        stsd.box("mp4a") { b in
            b.zeros(6)
            b.u16(1)
            b.zeros(8)
            b.u16(UInt16(chanCfg == 0 ? 2 : chanCfg))
            b.u16(16)
            b.u32(0)
            b.u32(sampleRate << 16)
            b.fullBox("esds", version: 0, flags: 0) { e in
                // ES_Descriptor (tag 0x03)
                e.u8(0x03); e.u8(25)
                e.u16(1); e.u8(0)
                // DecoderConfigDescriptor (tag 0x04)
                e.u8(0x04); e.u8(17)
                e.u8(0x40) // Audio ISO/IEC 14496-3
                e.u8(0x15) // audioStream
                e.u24(0)
                e.u32(128_000)
                e.u32(128_000)
                // DecoderSpecificInfo (tag 0x05)
                e.u8(0x05); e.u8(2)
                e.u8(asc0); e.u8(asc1)
                // SLConfigDescriptor (tag 0x06)
                e.u8(0x06); e.u8(1); e.u8(0x02)
            }
        }

        return MP4Track(
            trackID: 2,
            kind: .audio,
            timescale: sampleRate,
            stsdPayload: stsd.data,
            samples: samples
        )
    }
}
