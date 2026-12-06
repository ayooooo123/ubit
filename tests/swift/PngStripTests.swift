// Offline evidence for two engine fixes:
// 1. HLSEngine.stripPNGPrefix: PNG+TS in -> TS out; plain TS and plain PNG unchanged.
// 2. DASH tail-404 rule: exercised indirectly through the count math here is
//    not possible offline (network), so this file pins the PNG strip only.
import Foundation

@main
struct PngStripTests {
    static func main() {
        var failures = 0
        func check(_ name: String, _ cond: Bool) {
            if cond { print("PASS \(name)") } else { print("FAIL \(name)"); failures += 1 }
        }

        // A tiny valid-ish PNG: signature + IHDR + IEND + CRC (4 bytes of 0x00).
        func pngWrapper(payload: Data) -> Data {
            var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            png.append(Data([0x00, 0x00, 0x00, 0x0D]))
            png.append(Data("IHDR".utf8))
            png.append(Data(repeating: 0x01, count: 13))
            png.append(Data(repeating: 0xAB, count: 4)) // fake CRC
            png.append(Data([0x00, 0x00, 0x00, 0x00]))
            png.append(Data("IEND".utf8))
            png.append(Data(repeating: 0xCD, count: 4)) // fake CRC
            png.append(payload)
            return png
        }
        // MPEG-TS payload: 188-byte packets starting with the 0x47 sync byte.
        func tsPacket(n: Int) -> Data {
            var d = Data()
            for _ in 0..<n {
                d.append(0x47)
                d.append(Data(repeating: 0x11, count: 187))
            }
            return d
        }

        let ts = tsPacket(n: 3)
        let wrapped = pngWrapper(payload: ts)

        // 1. PNG+TS -> TS
        check("png+ts strips to ts", HLSEngine.stripPNGPrefix(wrapped) == ts)
        check("stripped starts with 0x47", HLSEngine.stripPNGPrefix(wrapped).first == 0x47)

        // 2. Plain TS unchanged
        check("plain ts unchanged", HLSEngine.stripPNGPrefix(ts) == ts)

        // 3. Plain PNG (no TS after IEND) unchanged: byte after IEND CRC is not 0x47
        let realPng = pngWrapper(payload: Data(repeating: 0x42, count: 32))
        check("plain png unchanged", HLSEngine.stripPNGPrefix(realPng) == realPng)

        // 4. PNG followed by 0x47 but fewer than 1 byte payload: unchanged edge
        let oneByte = pngWrapper(payload: Data([0x47]))
        check("png+single-0x47 strips", HLSEngine.stripPNGPrefix(oneByte) == Data([0x47]))

        // 5. Empty and tiny data unchanged
        check("empty unchanged", HLSEngine.stripPNGPrefix(Data()).isEmpty)
        check("short unchanged", HLSEngine.stripPNGPrefix(Data([0x89, 0x50])) == Data([0x89, 0x50]))

        if failures > 0 {
            print("\(failures) FAILURE(S)")
            exit(1)
        }
        print("ALL PASS")
    }
}
