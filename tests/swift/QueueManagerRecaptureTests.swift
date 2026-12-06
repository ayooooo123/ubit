// Headless QueueManager tests over a loopback server: working enqueue→done,
// auto-recapture swap on expired browser streams, the 2-attempt cap, and the
// non-browser no-recapture path. Standalone @main binary; run with the same
// swiftc source list as BrowserCaptureTests plus this file instead of it.
// Uses TSDemuxerTests-style valid MPEG-TS fixtures (H.264) so the full
// download pipeline (demux → mux → .done) runs offline.
import Foundation
import AppKit

private func hexBytes(_ hex: String) -> [UInt8] {
    var out: [UInt8] = []
    let chars = Array(hex)
    var i = 0
    while i + 1 < chars.count {
        out.append(UInt8(String(chars[i...(i + 1)]), radix: 16)!)
        i += 2
    }
    return out
}

private let spsBytes = hexBytes("6764000aacd9447b0110000003001000000303c0f1225960")
private let ppsBytes = hexBytes("68ebe3cb22c0")
private let audBytes: [UInt8] = [0x09, 0xf0]

private func makeSlice(isIDR: Bool, firstMBZero: Bool, tag: UInt8, bodyLen: Int) -> [UInt8] {
    var out: [UInt8] = [isIDR ? 0x65 : 0x41, firstMBZero ? 0x88 : 0x48]
    out.reserveCapacity(2 + bodyLen)
    for i in 0..<bodyLen {
        let v = UInt8(0x11 + ((Int(tag) * 17 + i * 7) % 0xe0))
        out.append(v)
    }
    return out
}

private func makePES(es: [UInt8], pts: Int64?, dts: Int64?) -> [UInt8] {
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

private func encodePTS(_ t: Int64, prefix: UInt8) -> [UInt8] {
    [
        prefix | UInt8(((t >> 30) & 0x07) << 1) | 0x01,
        UInt8((t >> 22) & 0xff),
        UInt8(((t >> 15) & 0x7f) << 1) | 0x01,
        UInt8((t >> 7) & 0xff),
        UInt8((t & 0x7f) << 1) | 0x01,
    ]
}

private func makePATPacket() -> [UInt8] {
    var pkt: [UInt8] = [
        0x47, 0x40, 0x00, 0x10,
        0x00,
        0x00, 0xb0, 0x0d,
        0x00, 0x01, 0xc1, 0x00, 0x00,
        0x00, 0x01, 0xf0, 0x00,
        0x00, 0x00, 0x00, 0x00,
    ]
    pkt.append(contentsOf: repeatElement(UInt8(0xff), count: 188 - pkt.count))
    return pkt
}

private func makePMTPacket() -> [UInt8] {
    var pkt: [UInt8] = [
        0x47, 0x50, 0x00, 0x10,
        0x00,
        0x02, 0xb0, 0x12,
        0x00, 0x01, 0xc1, 0x00, 0x00,
        0xe1, 0x00,
        0xf0, 0x00,
        0x1b, 0xe1, 0x00, 0xf0, 0x00,
        0x00, 0x00, 0x00, 0x00,
    ]
    pkt.append(contentsOf: repeatElement(UInt8(0xff), count: 188 - pkt.count))
    return pkt
}

private func buildTS(pesList: [[UInt8]]) -> Data {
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
            let b1: UInt8 = (first ? 0x40 : 0x00) | 0x01
            let b2: UInt8 = 0x00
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
            ts.append(contentsOf: pkt)
            cc = (cc + 1) & 0x0f
            first = false
        }
    }
    return ts
}

/// A tiny valid H.264 TS: SPS/PPS/AUD + IDR slice + non-IDR slice.
private func sampleTS() -> Data {
    let idr = [0x00, 0x00, 0x00, 0x01] + spsBytes
        + [0x00, 0x00, 0x00, 0x01] + ppsBytes
        + [0x00, 0x00, 0x00, 0x01] + audBytes
        + [0x00, 0x00, 0x00, 0x01] + makeSlice(isIDR: true, firstMBZero: true, tag: 1, bodyLen: 700)
    let pSlice = [0x00, 0x00, 0x00, 0x01] + audBytes
        + [0x00, 0x00, 0x00, 0x01] + makeSlice(isIDR: false, firstMBZero: false, tag: 2, bodyLen: 500)
    return buildTS(pesList: [
        makePES(es: idr, pts: 0, dts: 0),
        makePES(es: pSlice, pts: 3600, dts: 3000),
    ])
}

private final class QMTestServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
    }
    struct Response: Sendable {
        let status: Int
        let contentType: String
        let extraHeaders: [String: String]
        let body: Data
        init(status: Int = 200, contentType: String = "text/plain", extraHeaders: [String: String] = [:], body: String) {
            self.status = status
            self.contentType = contentType
            self.extraHeaders = extraHeaders
            self.body = Data(body.utf8)
        }
        init(status: Int = 200, contentType: String = "video/mp2t", extraHeaders: [String: String] = [:], body: Data) {
            self.status = status
            self.contentType = contentType
            self.extraHeaders = extraHeaders
            self.body = body
        }
    }

    private let listenFD: Int32
    let port: UInt16
    private let lock = NSLock()
    private var stopped = false
    private let handler: @Sendable (Request) -> Response

    init(handler: @escaping @Sendable (Request) -> Response) throws {
        self.handler = handler
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bound, listen(fd, 16) == 0 else {
            let err = Int(errno)
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: err)
        }

        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: actual.sin_port)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        close(listenFD)
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func acceptLoop() {
        while !isStopped() {
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 { break }
            handleClient(clientFD)
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { close(fd) }
        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while raw.count < 1 << 20 {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            raw.append(buf, count: n)
            if raw.count >= 8, raw.suffix(4) == Data([0x47]) + Data([0x47, 0x47]) { break }
            if let s = String(data: raw, encoding: .utf8), s.contains("\r\n\r\n") { break }
        }
        let text = String(decoding: raw, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        let reqLine = (lines.first ?? "").split(separator: " ")
        let method = reqLine.count > 0 ? String(reqLine[0]) : "GET"
        let path = reqLine.count > 1 ? String(reqLine[1]) : "/"
        var hdrs: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if let colon = line.firstIndex(of: ":") {
                let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                hdrs[k] = v
            }
        }
        let req = Request(method: method, path: path, headers: hdrs)
        let resp = handler(req)
        var headerText = "HTTP/1.1 \(resp.status) Status\r\n"
        headerText += "Content-Type: \(resp.contentType)\r\n"
        headerText += "Content-Length: \(resp.body.count)\r\n"
        headerText += "Connection: close\r\n"
        for (k, v) in resp.extraHeaders {
            headerText += "\(k): \(v)\r\n"
        }
        headerText += "\r\n"
        var payload = Data(headerText.utf8)
        payload.append(resp.body)
        _ = payload.withUnsafeBytes { ptr in
            write(fd, ptr.baseAddress, payload.count)
        }
    }
}

@main
struct QueueManagerRecaptureTests {
    static var failures = 0

    static func expect(_ cond: Bool, _ msg: String) {
        if !cond {
            failures += 1
            fputs("FAIL \(msg)\n", stderr)
        }
    }

    static func waitUntil(
        _ timeout: TimeInterval, _ interval: TimeInterval = 0.05,
        _ cond: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await MainActor.run(body: cond) { return true }
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
        return await MainActor.run(body: cond)
    }

    @MainActor
    static func run() async {
        let tsData = sampleTS()
        let server: QMTestServer
        do {
            server = try QMTestServer { req in
                switch req.path {
                case let p where p.hasPrefix("/expired-token"):
                    return .init(status: 403, contentType: "text/plain", body: "Forbidden")
                case let p where p.hasPrefix("/token-playlist"):
                    let body = """
                    #EXTM3U
                    #EXT-X-VERSION:3
                    #EXT-X-TARGETDURATION:4
                    #EXTINF:4.0,
                    /token-seg/0.ts
                    #EXT-X-ENDLIST
                    """
                    return .init(status: 200, contentType: "text/plain", body: body)
                case let p where p.hasPrefix("/token-seg/"):
                    if p.contains("token=secret123") {
                        return .init(status: 200, body: tsData)
                    }
                    return .init(status: 403, contentType: "text/plain", body: "Missing token")
                default:
                    return .init(status: 404, contentType: "text/plain", body: "Not Found")
                }
            }
        } catch {
            fputs("FAIL: loopback server: \(error)\n", stderr)
            exit(1)
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"
        let qm = QueueManager.shared

        func reset() {
            for it in qm.items { qm.cancelAndRemove(id: it.id) }
            qm.recaptureProvider = nil
        }

        // 1. Working URL reaches .done
        do {
            reset()
            var opts = DownloadRequestOptions()
            opts.cookieSource = "none"
            opts.outputDir = FileManager.default.temporaryDirectory.path
            qm.enqueue(url: "\(base)/token-playlist?token=secret123", optionsOverride: opts)
            let ok = await waitUntil(30) { qm.items.first?.state == .done }
            expect(ok, "working URL must reach .done; got \(qm.items.first?.state ?? .none) err=\(qm.items.first?.error ?? "")")
        }

        // 2. Expired browser stream: provider swaps URL, item reaches .done
        do {
            reset()
            var opts = DownloadRequestOptions()
            opts.cookieSource = "none"
            opts.outputDir = FileManager.default.temporaryDirectory.path
            opts.capturedFromBrowser = true
            opts.sourcePageURL = "\(base)/interactive-page"
            qm.enqueue(url: "\(base)/expired-token", optionsOverride: opts)
            let fresh = "\(base)/token-playlist?token=secret123"
            var calls: [(String, String)] = []
            qm.recaptureProvider = { pageURL, kind in
                calls.append((pageURL, kind))
                return fresh
            }
            let ok = await waitUntil(30) { qm.items.first?.state == .done }
            expect(ok, "recaptured item must reach .done; got \(qm.items.first?.state ?? .none) err=\(qm.items.first?.error ?? "")")
            expect(calls.count == 1, "provider must be called exactly once; got \(calls.count)")
            expect(calls.first?.1 == "HLS", "provider must be asked for kind HLS; got \(calls.first?.1 ?? "")")
            expect(calls.first?.0 == "\(base)/interactive-page", "provider must receive the source page URL")
            expect(qm.items.first?.url == fresh, "item URL must be swapped to the fresh manifest; got \(qm.items.first?.url ?? "")")
        }

        // 3. Provider whose fresh URL also 403s: capped at 2 attempts, item .failed
        do {
            reset()
            var opts = DownloadRequestOptions()
            opts.cookieSource = "none"
            opts.outputDir = FileManager.default.temporaryDirectory.path
            opts.capturedFromBrowser = true
            opts.sourcePageURL = "\(base)/interactive-page"
            qm.enqueue(url: "\(base)/expired-token", optionsOverride: opts)
            var calls = 0
            qm.recaptureProvider = { [base] _, _ in
                calls += 1
                // A fresh URL that still 403s: recapture is retried once more
                // (max 2 attempts) before the item fails permanently.
                return "\(base)/expired-token?retry=\(calls)"
            }
            let failed = await waitUntil(30) { qm.items.first?.state == .failed }
            expect(failed, "item must end .failed when recapture keeps failing; got \(qm.items.first?.state ?? .none)")
            expect(calls == 2, "provider must be attempted exactly 2 times; got \(calls)")
        }

        // 4. Non-browser 403 item: provider must NOT be called, item .failed
        do {
            reset()
            var opts = DownloadRequestOptions()
            opts.cookieSource = "none"
            opts.outputDir = FileManager.default.temporaryDirectory.path
            qm.enqueue(url: "\(base)/expired-token", optionsOverride: opts)
            var calls = 0
            qm.recaptureProvider = { _, _ in
                calls += 1
                return nil
            }
            let failed = await waitUntil(30) { qm.items.first?.state == .failed }
            expect(failed, "non-browser 403 item must fail; got \(qm.items.first?.state ?? .none)")
            expect(calls == 0, "provider must not be called for non-browser items; got \(calls)")
        }

        reset()
        if failures == 0 {
            print("queue manager recapture tests: PASS")
        } else {
            print("queue manager recapture tests: FAIL (\(failures) failure(s))")
            exit(1)
        }
    }

    static func main() async {
        // NSApp must exist before any .done event (sound notification path).
        _ = NSApplication.shared
        // Isolated config dir so LibraryStore/settings do not touch real data.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ubit-qm-tests-\(UUID().uuidString)").path
        try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        setenv("UBIT_CONFIG_DIR", tmp, 1)
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        await run()
    }
}
