// Live mid-stream token-expiry trial for uBit's QueueManager auto-recapture.
// Phase A: download the real captured manifest through QueueManager (egress
// via the VM SOCKS5 proxy) until several segments are on disk, then cancel
// the item (segment files stay in `.segs`).
// Phase B: enqueue the same stream with a corrupted manifest URL (token/path
// expired): earlier segments resume from disk, the first new fetch fails
// 403/410, auto-recapture swaps in a fresh manifest, and the download
// finishes. Engine: VM capture agent (default) or windowed macOS WKWebView.
// Usage: trial <page-url> <out-dir> [vm|local]
import Foundation
import AppKit

@main
struct VmRecaptureTrial {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count >= 3 else {
            fputs("usage: trial <page-url> <out-dir> [vm|local]\n", stderr)
            exit(2)
        }
        let pageURL = args[1]
        let outDir = args[2]
        let localMode = args.count > 3 && args[3] == "local"

        let app = NSApplication.shared
        let delegate = TrialAppDelegate()
        app.delegate = delegate
        Task { @MainActor in
            let code = await VmRecaptureTrial.run(pageURL: pageURL, outDir: outDir, localMode: localMode)
            app.stop(app)
            exit(code)
        }
        app.run()
        exit(0)
    }

    @MainActor
    static func makeOpts(item: SniffedMediaItem, outDir: String) -> DownloadRequestOptions {
        var opts = item.makeDownloadOptions(settings: Settings.load(), livePageTitle: nil, userAgent: nil)
        opts.cookieSource = "none"
        opts.outputDir = outDir
        opts.proxy = "socks5://127.0.0.1:1080" // egress through the VM
        opts.connections = 1 // gentle: the CDN rate-limits bursty fetches
        opts.maxQuality = "480" // keep the stream small so trials finish fast
        return opts
    }

    @MainActor
    static func run(pageURL: String, outDir: String, localMode: Bool) async -> Int32 {
        let engineLabel = localMode ? "macos-wkwebview" : "stand-in-vm"
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ubit-trial-\(UUID().uuidString)").path
        try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        setenv("UBIT_CONFIG_DIR", tmp, 1)
        defer { try? FileManager.default.removeItem(atPath: tmp) }

        // Capture once (the manifest that phase A downloads).
        let capStart = Date()
        let item: SniffedMediaItem?
        if localMode {
            item = await BrowserWindowController.shared.captureOnce(pageURL: pageURL, timeout: 240)
        } else {
            item = await VMCaptureAgent.capture(pageURL: pageURL, timeout: 240)
        }
        guard let item else {
            print("TRIAL_RESULT page=\(pageURL) engine=\(engineLabel) result=FAIL cause=capture-timeout")
            return 1
        }
        let capSecs = Date().timeIntervalSince(capStart)

        let qm = QueueManager.shared
        qm.recaptureProvider = { page, kind in
            if localMode {
                return await BrowserWindowController.shared.recapture(pageURL: page, kind: kind)
            }
            return await VMCaptureAgent.recapture(pageURL: page, kind: kind)
        }

        // Phase A: partial download, then cancel (segments stay on disk).
        let opts = makeOpts(item: item, outDir: outDir)
        qm.enqueue(url: item.url, pageURL: pageURL, optionsOverride: opts)
        let aStart = Date()
        var aDownloaded = 0
        while Date().timeIntervalSince(aStart) < 180 {
            try? await Task.sleep(nanoseconds: 300_000_000)
            let frac = await MainActor.run { qm.items.first?.fraction ?? 0 }
            aDownloaded = await MainActor.run { Int(qm.items.first?.downloadedBytes ?? 0) }
            let st = await MainActor.run { qm.items.first?.state.rawValue ?? "" }
            if frac >= 0.20 { break }
            if st == "done" { break } // short stream: nothing to expire
            if st == "failed" { break }
        }
        if let first = await MainActor.run(body: { qm.items.first }) {
            await MainActor.run { qm.cancelAndRemove(id: first.id, moveFileToTrash: false) }
        }
        guard aDownloaded > 0 else {
            print("TRIAL_RESULT page=\(pageURL) engine=\(engineLabel) result=FAIL cause=phaseA-no-bytes")
            return 1
        }

        // Corrupt the manifest so phase B's first new segment fetch fails
        // 403/410: replace the LAST numeric path segment (DASH-style ids) or,
        // if the path has none, every query value (token params).
        var corrupted = item.url
        let noQuery = (item.url as NSString).components(separatedBy: "?").first ?? item.url
        if let rng = noQuery.range(of: #"/\d+(?=/[^/]*$)"#, options: .regularExpression) {
            corrupted = item.url.replacingCharacters(
                in: rng,
                with: noQuery[rng].replacingOccurrences(of: #"\d+"#, with: "9999999", options: .regularExpression))
        } else if var comps = URLComponents(string: item.url), var q = comps.queryItems, !q.isEmpty {
            for i in q.indices { q[i].value = "corrupt\(i)" }
            comps.queryItems = q
            corrupted = comps.url?.absoluteString ?? item.url
        }

        // Phase B: expired token + resume from disk + auto-recapture.
        var bOpts = opts
        bOpts.customTitle = opts.customTitle // same destination => same .segs
        let bStart = Date()
        qm.enqueue(url: corrupted, pageURL: pageURL, optionsOverride: bOpts)
        var state = "?"
        var err = ""
        while Date().timeIntervalSince(bStart) < 900 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            let s = await MainActor.run { qm.items.first?.state.rawValue ?? "?" }
            let e = await MainActor.run { qm.items.first?.error ?? "" }
            state = s; err = e
            if s == "done" || s == "failed" { break }
        }
        let elapsed = Date().timeIntervalSince(bStart)
        let finalURL = await MainActor.run { qm.items.first?.url ?? "" }
        if state == "done" {
            print("TRIAL_RESULT page=\(pageURL) engine=\(engineLabel) result=PASS capture=\(Int(capSecs))s phaseA_bytes=\(aDownloaded) total=\(Int(elapsed))s swapped=\(finalURL != corrupted)")
            return 0
        }
        print("TRIAL_RESULT page=\(pageURL) engine=\(engineLabel) result=FAIL cause=end-state-\(state) err=\(err.prefix(120)) capture=\(Int(capSecs))s")
        return 1
    }
}

@MainActor
final class TrialAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
