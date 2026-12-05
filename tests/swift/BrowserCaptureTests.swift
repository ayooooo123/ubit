import Foundation
import JavaScriptCore

// Tiny single-process loopback HTTP test server on 127.0.0.1:0 for offline integration tests.
private final class LoopbackHTTPServer: @unchecked Sendable {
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
    }

    private let listenFD: Int32
    let port: UInt16
    private let lock = NSLock()
    private var stopped = false
    private let handler: @Sendable (Request) -> Response
    private var recordedRequests: [Request] = []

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

    func requests() -> [Request] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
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
        var buf = [UInt8](repeating: 0, count: 4096)
        while raw.count < 65536 {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            raw.append(buf, count: n)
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
        lock.lock()
        recordedRequests.append(req)
        lock.unlock()

        let resp = handler(req)
        let reason: String
        switch resp.status {
        case 200: reason = "OK"
        case 302: reason = "Found"
        case 403: reason = "Forbidden"
        case 410: reason = "Gone"
        default: reason = "Status"
        }
        var headerText = "HTTP/1.1 \(resp.status) \(reason)\r\n"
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
struct BrowserCaptureTests {
    nonisolated(unsafe) static var failures = 0

    static func expect(_ cond: @autoclosure () -> Bool, _ msg: String, file: String = #file, line: Int = #line) {
        if !cond() {
            fputs("FAIL \(file):\(line): \(msg)\n", stderr)
            failures += 1
        }
    }

    static func main() async {
        testDirectManifestDetection()
        testInteractiveIframeClassification()
        testSniffedMediaOptionsAndHeaders()
        await testBrowserModelDetectionAndLiveTitle()
        testSnifferJSInJavaScriptCore()
        await testLoopbackExtensionlessAndRefreshErrors()

        if failures > 0 {
            fputs("browser capture swift tests: FAIL (\(failures) failure(s))\n", stderr)
            exit(1)
        }
        print("browser capture swift tests: PASS")
    }

    static func testDirectManifestDetection() {
        expect(
            GenericExtractor.detectDirectManifestKind(contentType: "application/vnd.apple.mpegurl", body: "") == .hls,
            "mpegurl content-type should detect HLS"
        )
        expect(
            GenericExtractor.detectDirectManifestKind(contentType: "audio/mpegurl", body: "") == .hls,
            "audio/mpegurl content-type should detect HLS"
        )
        expect(
            GenericExtractor.detectDirectManifestKind(contentType: "text/plain", body: "\u{FEFF}\n  #EXTM3U\n#EXT-X-VERSION:3\n") == .hls,
            "extensionless text/plain with BOM + #EXTM3U should detect HLS"
        )
        expect(
            GenericExtractor.detectDirectManifestKind(contentType: "application/dash+xml", body: "") == .dash,
            "dash+xml content-type should detect DASH"
        )
        expect(
            GenericExtractor.detectDirectManifestKind(
                contentType: "application/octet-stream",
                body: "<?xml version=\"1.0\"?>\n<MPD xmlns=\"urn:mpeg:dash:schema:mpd:2011\"></MPD>"
            ) == .dash,
            "extensionless octet-stream with XML + <MPD should detect DASH"
        )
        expect(
            GenericExtractor.detectDirectManifestKind(
                contentType: "text/html",
                body: "<!DOCTYPE html><html><body>Example docs about <MPD> tags</body></html>"
            ) == nil,
            "HTML document mentioning <MPD must not be detected as DASH"
        )
        expect(
            GenericExtractor.detectDirectManifestKind(contentType: "application/json", body: "{\"ok\":true}") == nil,
            "plain JSON must not be detected as manifest"
        )
        print("PASS [Direct manifest detection]")
    }

    static func testInteractiveIframeClassification() {
        let pageURL = URL(string: "https://watch.example.org/item/42")!

        let embedHTML = """
        <!doctype html><html><body>
        <iframe id="player_iframe" src="https://embed.example.net/v/abc" allowfullscreen></iframe>
        </body></html>
        """
        expect(
            GenericExtractor.detectInteractivePlayerIframe(in: embedHTML, pageURL: pageURL) != nil,
            "allowfullscreen player iframe should be classified as interactive"
        )

        let allowHTML = """
        <html><body>
        <iframe src="//player-cdn.example.net/e/99" allow="autoplay; fullscreen" width="100%" height="100%"></iframe>
        </body></html>
        """
        expect(
            GenericExtractor.detectInteractivePlayerIframe(in: allowHTML, pageURL: pageURL) != nil,
            "cross-origin iframe with allow=autoplay;fullscreen should be classified as interactive"
        )

        let trackerOnlyHTML = """
        <html><body>
        <iframe src="https://www.googletagmanager.com/ns.html?id=GTM-123" height="0" width="0" style="display:none;visibility:hidden"></iframe>
        <iframe src="https://googleads.g.doubleclick.net/pagead/ads?id=1" width="728" height="90"></iframe>
        <iframe src="https://challenges.cloudflare.com/cdn-cgi/challenge-platform/h/b/interactive-challenge/if/ov2/av0/rcv0/0/abc" width="300" height="65"></iframe>
        </body></html>
        """
        expect(
            GenericExtractor.detectInteractivePlayerIframe(in: trackerOnlyHTML, pageURL: pageURL) == nil,
            "GTM, ad, and verification iframes must not be misclassified as interactive player iframes"
        )

        let plainHTML = "<html><body><h1>Article</h1><p>No media here.</p></body></html>"
        expect(
            GenericExtractor.detectInteractivePlayerIframe(in: plainHTML, pageURL: pageURL) == nil,
            "plain HTML without iframes must return nil"
        )

        let err = ExtractorError.interactiveBrowserRequired(site: "watch.example.org", reason: "Embedded interactive player iframe detected.")
        let desc = err.localizedDescription
        expect(
            desc.contains("watch.example.org requires interactive playback in uBit's Browser (macOS: run 'ubit browse <url>'). Headless extraction is not supported."),
            "CLI error text must stay honest and instruct ubit browse <url>; got: \(desc)"
        )

        expect(MainAppViewModel.requiresInteractiveBrowser(for: err) == true, "interactiveBrowserRequired must trigger browser handoff")
        expect(MainAppViewModel.requiresInteractiveBrowser(for: ExtractorError.loginRequired("example.org")) == true, "loginRequired must trigger browser handoff")
        expect(MainAppViewModel.requiresInteractiveBrowser(for: ExtractorError.notFound("nope")) == false, "notFound must not force browser-only handoff")
        expect(MainAppViewModel.requiresInteractiveBrowser(for: HTTPError.status(500, "https://example.org")) == false, "HTTP 500 must not force browser-only handoff")
        print("PASS [Interactive iframe & error classification]")
    }

    static func testSniffedMediaOptionsAndHeaders() {
        let settings = Settings()
        let item = SniffedMediaItem(
            url: "https://cdn.example.net/stream/token123",
            kind: "HLS",
            title: "Player",
            pageURL: "https://site.example.org/watch/1",
            frameURL: "https://embed.example.net/player/1?autoplay=1",
            frameOrigin: "https://embed.example.net",
            contentType: "application/vnd.apple.mpegurl"
        )

        let opts = item.makeDownloadOptions(
            settings: settings,
            livePageTitle: "Episode 1 — Demo Film",
            userAgent: "TestWebKitUA/1.0"
        )
        expect(opts.referer == "https://embed.example.net/player/1?autoplay=1", "referer must prefer frameURL")
        expect(opts.extraHeaders["Origin"] == "https://embed.example.net", "Origin header must forward frameOrigin")
        expect(opts.userAgent == "TestWebKitUA/1.0", "userAgent must forward webView UA")
        expect(opts.cookieSource == "builtin", "cookieSource must be builtin")
        expect(opts.customTitle == "Episode 1 — Demo Film", "live page title must replace generic Player title")
        expect(opts.useCookieSession == true, "useCookieSession must be enabled for browser-captured items")
        expect(opts.capturedFromBrowser == true, "capturedFromBrowser must be true")
        expect(opts.sourcePageURL == "https://site.example.org/watch/1", "sourcePageURL must preserve top-level pageURL")

        let engine = DownloadEngine()
        let client = engine.makeClient(settings: settings, options: opts)
        expect(client.useCookieSession == true, "HTTPClient must honor options.useCookieSession")
        expect(client.shouldUseCookieSession(for: "https://cdn.example.net/seg/1.ts") == true, "cookie session must apply to CDN redirects/segments")
        let req = try? client.makeRequest(url: "https://cdn.example.net/seg/1.ts")
        expect(req?.value(forHTTPHeaderField: "Referer") == "https://embed.example.net/player/1?autoplay=1", "URLRequest must carry iframe Referer")
        expect(req?.value(forHTTPHeaderField: "Origin") == "https://embed.example.net", "URLRequest must carry iframe Origin")
        expect(req?.value(forHTTPHeaderField: "User-Agent") == "TestWebKitUA/1.0", "URLRequest must carry custom User-Agent")

        let fallbackItem = SniffedMediaItem(
            url: "https://cdn.example.net/direct.mp4",
            kind: "MP4",
            title: "My Clip",
            pageURL: "https://site.example.org/watch/2",
            frameURL: "",
            frameOrigin: "null",
            contentType: nil
        )
        let fallbackOpts = fallbackItem.makeDownloadOptions(settings: settings, livePageTitle: "Player", userAgent: nil)
        expect(fallbackOpts.referer == "https://site.example.org/watch/2", "empty frameURL must fall back to pageURL")
        // frameOrigin "null" derives Origin from frameURL when present; empty
        // frameURL (as here) leaves no Origin header.
        expect(fallbackOpts.extraHeaders["Origin"] == nil, "null frameOrigin with empty frameURL must not set Origin header")
        let derivedItem = SniffedMediaItem(
            url: "https://cdn.example.net/direct.mp4",
            kind: "MP4",
            title: "My Clip",
            pageURL: "https://site.example.org/watch/2",
            frameURL: "https://embed.example.net/player/9",
            frameOrigin: "null",
            contentType: nil
        )
        let derivedOpts = derivedItem.makeDownloadOptions(settings: settings, livePageTitle: "Player", userAgent: nil)
        expect(derivedOpts.extraHeaders["Origin"] == "https://embed.example.net", "null frameOrigin must derive Origin from frameURL host")
        expect(fallbackOpts.customTitle == "My Clip", "generic live title must not overwrite specific item title")
        expect(fallbackOpts.userAgent == HTTPClient.defaultBrowserUA, "nil UA must fall back to defaultBrowserUA")

        expect(DownloadEngine.staleHTTPStatusCode(from: HTTPError.staleLink(403)) == 403, "staleLink 403 detected")
        expect(DownloadEngine.staleHTTPStatusCode(from: HTTPError.status(410, "https://cdn.example.net")) == 410, "status 410 detected")
        expect(DownloadEngine.staleHTTPStatusCode(from: HTTPError.status(404, "https://cdn.example.net")) == nil, "status 404 is not stale")

        let expiredDesc = HTTPError.expiredBrowserStream(403).localizedDescription
        expect(expiredDesc.contains("403") && expiredDesc.contains("⌘B"), "expiredBrowserStream must explain HTTP code and Browser (⌘B) replay")
        print("PASS [SniffedMediaItem & header forwarding]")
    }

    @MainActor
    static func testBrowserModelDetectionAndLiveTitle() async {
        let model = BrowserModel()
        model.addressText = "https://site.example.org/watch/9"
        model.pageTitle = "Player"

        model.addDetected(
            url: "https://cdn.example.net/stream/master",
            kind: "HLS",
            frameURL: "https://embed.example.net/frame/9",
            frameOrigin: "https://embed.example.net",
            contentType: nil
        )
        expect(model.detectedMedia.count == 1, "first HLS stream should be recorded")
        expect(model.detectedMedia[0].title == "Player", "initial title should be Player")
        expect(model.detectedMedia[0].frameURL == "https://embed.example.net/frame/9", "frameURL recorded")
        expect(model.detectedMedia[0].frameOrigin == "https://embed.example.net", "frameOrigin recorded")

        // Duplicate URL with richer contentType should merge without creating a second entry
        model.addDetected(
            url: "https://cdn.example.net/stream/master",
            kind: "HLS",
            frameURL: "",
            frameOrigin: nil,
            contentType: "application/vnd.apple.mpegurl"
        )
        expect(model.detectedMedia.count == 1, "duplicate URL must not duplicate entry")
        expect(model.detectedMedia[0].contentType == "application/vnd.apple.mpegurl", "contentType should merge into existing item")

        // Segment URLs should be filtered out once HLS is captured
        model.addDetected(url: "https://cdn.example.net/stream/seg001.ts?token=abc", kind: "MP4")
        expect(model.detectedMedia.count == 1, "tokenized .ts segment must be ignored when HLS manifest is present")

        // Async document.title update should replace generic "Player" title on current-page items
        model.updatePageTitle("Feature Film (2026)")
        expect(model.pageTitle == "Feature Film (2026)", "model.pageTitle should update")
        expect(model.detectedMedia[0].title == "Feature Film (2026)", "generic Player title on detected item should update live")
        // Recapture selection: hls.js posts master first, then rendition playlists
        // within milliseconds. Newest-first list must yield the OLDEST new item
        // (the master), not a video-only or audio-only rendition.
        let recapModel = BrowserModel()
        let oldMaster = "https://old-host.example.net/video123/master.m3u8?token=expired"
        recapModel.addDetected(url: oldMaster, kind: "HLS", frameURL: "https://embed.example.net/f/9", frameOrigin: nil, contentType: nil)
        let known = Set(recapModel.detectedMedia.map(\.url))
        recapModel.addDetected(url: "https://new-host.example.net/video123/master.m3u8?token=newtok", kind: "HLS", frameURL: "https://embed.example.net/f/9", frameOrigin: nil, contentType: nil)
        recapModel.addDetected(url: "https://new-host.example.net/video123/1080p.m3u8?token=newtok", kind: "HLS", frameURL: "https://embed.example.net/f/9", frameOrigin: nil, contentType: nil)
        recapModel.addDetected(url: "https://new-host.example.net/video123/audio.m3u8?token=newtok", kind: "HLS", frameURL: "https://embed.example.net/f/9", frameOrigin: nil, contentType: nil)
        let picked = BrowserWindowController.pickFreshMedia(in: recapModel.detectedMedia, knownURLs: known, kind: "HLS", previousURL: oldMaster)
        expect(picked?.url == "https://new-host.example.net/video123/master.m3u8?token=newtok", "recapture must pick the fresh master playlist, not a rendition: got \(picked?.url ?? "nil")")
        // Without a previous URL the oldest new item still wins.
        let pickedNoPrev = BrowserWindowController.pickFreshMedia(in: recapModel.detectedMedia, knownURLs: known, kind: "HLS", previousURL: nil)
        expect(pickedNoPrev?.url == "https://new-host.example.net/video123/master.m3u8?token=newtok", "without previous URL the oldest fresh item (master) must be picked")
        print("PASS [BrowserModel detection & live title]")
    }

    static func testSnifferJSInJavaScriptCore() {
        func runHarness(isTopFrame: Bool, frameHref: String, frameOrigin: String) -> (media: [[String: Any]], routes: [String]) {
            let ctx = JSContext()!
            var jsErrors: [String] = []
            ctx.exceptionHandler = { _, exc in
                jsErrors.append(exc?.toString() ?? "unknown JS error")
            }

            let setup = """
            var __mediaPosts = [];
            var __routePosts = [];
            var __intervals = [];
            function setInterval(fn, ms) { __intervals.push(fn); return __intervals.length; }
            function setTimeout(fn, ms) { __intervals.push(fn); return __intervals.length; }
            function TextDecoder() {}
            TextDecoder.prototype.decode = function(arr) {
              var s = '';
              for (var i = 0; i < arr.length; i++) s += String.fromCharCode(arr[i]);
              return s;
            };
            function URL(u, base) {
              if (/^https?:\\/\\//i.test(u)) { this.href = u; return; }
              var m = (base || '').match(/^(https?:\\/\\/[^\\/]+)/i);
              var origin = m ? m[1] : '';
              this.href = u.startsWith('/') ? origin + u : origin + '/' + u;
            }
            var location = { href: \(jsonLiteral(frameHref)), origin: \(jsonLiteral(frameOrigin)) };
            var document = { querySelectorAll: function() { return []; } };
            var window = {
              location: location,
              webkit: {
                messageHandlers: {
                  ubitMedia: { postMessage: function(obj) { __mediaPosts.push(obj); } },
                  ubitRoute: { postMessage: function(href) { __routePosts.push(href); } }
                }
              }
            };
            window.top = \(isTopFrame ? "window" : "{}");
            function XMLHttpRequest() {
              this._listeners = {};
              this.responseType = '';
              this.response = null;
              this.responseURL = '';
              this._headers = {};
            }
            Object.defineProperty(XMLHttpRequest.prototype, 'responseText', {
              get: function() {
                if (this.responseType !== '' && this.responseType !== 'text') {
                  throw new Error('InvalidStateError: responseText is only accessible when responseType is text');
                }
                return this._text || '';
              }
            });
            XMLHttpRequest.prototype.open = function(method, url) { this._url = url; };
            XMLHttpRequest.prototype.addEventListener = function(ev, fn) {
              this._listeners[ev] = this._listeners[ev] || [];
              this._listeners[ev].push(fn);
            };
            XMLHttpRequest.prototype.getResponseHeader = function(name) {
              return this._headers[name.toLowerCase()] || '';
            };
            XMLHttpRequest.prototype._emitLoad = function() {
              var list = this._listeners['load'] || [];
              for (var i = 0; i < list.length; i++) list[i].call(this);
            };
            var __fetchMap = {};
            window.fetch = function(url) {
              return Promise.resolve(__fetchMap[url]);
            };
            """
            ctx.evaluateScript(setup)
            ctx.evaluateScript(BrowserSnifferScript.snifferJS)
            expect(jsErrors.isEmpty, "snifferJS must parse and run without JS exceptions: \(jsErrors)")

            let drive = """
            // 1. Test XHR with responseType = 'arraybuffer' containing extensionless #EXTM3U (throws if responseText accessed!)
            (function() {
              var xhr = new XMLHttpRequest();
              xhr.open('GET', '/playlist/opaque-token');
              xhr.responseType = 'arraybuffer';
              xhr.responseURL = 'https://cdn.example.net/playlist/opaque-token';
              xhr._headers['content-type'] = 'application/octet-stream';
              var payload = '#EXTM3U\\n#EXT-X-VERSION:3\\n#EXTINF:6.0,\\nseg0.ts\\n';
              var buf = new ArrayBuffer(payload.length);
              var view = new Uint8Array(buf);
              for (var i = 0; i < payload.length; i++) view[i] = payload.charCodeAt(i);
              xhr.response = buf;
              xhr._emitLoad();
            })();

            // 2. Test XHR with responseType = 'arraybuffer' containing short <MPD (< 128 bytes!)
            (function() {
              var xhr = new XMLHttpRequest();
              xhr.open('GET', '/dash/manifest');
              xhr.responseType = 'arraybuffer';
              xhr.responseURL = 'https://cdn.example.net/dash/manifest';
              xhr._headers['content-type'] = 'text/plain';
              var payload = '<MPD type="static"></MPD>';
              var buf = new ArrayBuffer(payload.length);
              var view = new Uint8Array(buf);
              for (var i = 0; i < payload.length; i++) view[i] = payload.charCodeAt(i);
              xhr.response = buf;
              xhr._emitLoad();
            })();

            // 3. Test fetch with non-binary Content-Type (text/html) serving #EXTM3U + image/png ignored
            function makeRes(url, ct, bodyStr) {
              return {
                url: url,
                type: 'basic',
                status: 200,
                headers: { get: function(k) { return k.toLowerCase() === 'content-type' ? ct : ''; } },
                clone: function() {
                  return { text: function() { return Promise.resolve(bodyStr); } };
                }
              };
            }
            __fetchMap['https://cdn.example.net/fetch/extless'] = makeRes(
              'https://cdn.example.net/fetch/extless',
              'text/html',
              '#EXTM3U\\n#EXT-X-STREAM-INF:BANDWIDTH=800000\\nvar.m3u8'
            );
            __fetchMap['https://cdn.example.net/img/poster'] = makeRes(
              'https://cdn.example.net/img/poster',
              'image/png',
              '#EXTM3U fake png'
            );
            window.fetch('https://cdn.example.net/fetch/extless');
            window.fetch('https://cdn.example.net/img/poster');
            """
            ctx.evaluateScript(drive)
            // Drain JS microtasks for fetch before simulating route change
            ctx.evaluateScript("void 0;")

            let routeDrive = """
            // 4. Simulate route change and tick all registered intervals
            location.href = \(jsonLiteral(frameHref + "#changed"));
            for (var i = 0; i < __intervals.length; i++) __intervals[i]();
            """
            ctx.evaluateScript(routeDrive)
            expect(jsErrors.isEmpty, "snifferJS driver must have zero JS exceptions: \(jsErrors)")
            let installed = ctx.evaluateScript("window.__ubitSnifferInstalled === true").toBool()
            expect(installed == true, "snifferJS must set window.__ubitSnifferInstalled guard")
            let intervalCount = Int(ctx.evaluateScript("__intervals.length").toNumber() ?? 0)
            expect(intervalCount >= 3, "snifferJS must schedule media-element scan, playback nudge, and perf-entry scan intervals; got \(intervalCount)")
            let intervalsBefore = Int(ctx.evaluateScript("__intervals.length").toNumber() ?? 0)
            ctx.evaluateScript(BrowserSnifferScript.snifferJS)
            let intervalsAfter = Int(ctx.evaluateScript("__intervals.length").toNumber() ?? 0)
            expect(intervalsBefore == intervalsAfter, "second snifferJS evaluation must not re-install intervals via __ubitSnifferInstalled guard")

            let media = (ctx.objectForKeyedSubscript("__mediaPosts")?.toArray() as? [[String: Any]]) ?? []
            let routes = (ctx.objectForKeyedSubscript("__routePosts")?.toArray() as? [String]) ?? []
            return (media, routes)
        }

        // Subframe test
        let sub = runHarness(isTopFrame: false, frameHref: "https://embed.example.net/p/77", frameOrigin: "https://embed.example.net")
        expect(sub.routes.isEmpty, "nested iframe must NEVER emit ubitRoute; got \(sub.routes)")
        expect(sub.media.contains { ($0["url"] as? String) == "https://cdn.example.net/playlist/opaque-token" && ($0["kind"] as? String) == "HLS" }, "XHR arraybuffer #EXTM3U must be detected without throwing on responseText")
        expect(sub.media.contains { ($0["url"] as? String) == "https://cdn.example.net/dash/manifest" && ($0["kind"] as? String) == "DASH" }, "short XHR arraybuffer <MPD must be detected without RangeError")
        expect(sub.media.contains { ($0["url"] as? String) == "https://cdn.example.net/fetch/extless" && ($0["kind"] as? String) == "HLS" }, "fetch with non-binary text/html serving #EXTM3U must be detected")
        expect(!sub.media.contains { ($0["url"] as? String) == "https://cdn.example.net/img/poster" }, "binary image/png fetch must not be sniffed as HLS")
        for m in sub.media {
            expect((m["frameURL"] as? String) == "https://embed.example.net/p/77", "every ubitMedia post must include frameURL")
            expect((m["frameOrigin"] as? String) == "https://embed.example.net", "every ubitMedia post must include frameOrigin")
        }

        // Top-level frame test
        let top = runHarness(isTopFrame: true, frameHref: "https://site.example.org/watch/1", frameOrigin: "https://site.example.org")
        expect(top.routes == ["https://site.example.org/watch/1#changed"], "top-level frame must still emit ubitRoute on SPA navigation")
        print("PASS [snifferJS JavaScriptCore execution]")
    }

    static func jsonLiteral(_ s: String) -> String {
        let data = try! JSONEncoder().encode(s)
        return String(decoding: data, as: UTF8.self)
    }

    static func testLoopbackExtensionlessAndRefreshErrors() async {
        let server: LoopbackHTTPServer
        do {
            server = try LoopbackHTTPServer { req in
                switch req.path {
                case "/stream/extless-hls":
                    let body = """
                    #EXTM3U
                    #EXT-X-VERSION:3
                    #EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=1280x720,CODECS="avc1.64001f,mp4a.40.2"
                    /stream/variant720
                    """
                    return .init(status: 200, contentType: "text/plain", body: body)
                case "/stream/extless-dash":
                    let body = """
                    <?xml version="1.0" encoding="UTF-8"?>
                    <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT10S">
                      <Period>
                        <AdaptationSet mimeType="video/mp4" codecs="avc1.64001f">
                          <Representation id="v720" width="1280" height="720" bandwidth="1200000">
                            <BaseURL>/stream/video720.mp4</BaseURL>
                          </Representation>
                        </AdaptationSet>
                      </Period>
                    </MPD>
                    """
                    return .init(status: 200, contentType: "application/xml", body: body)
                case "/interactive-page":
                    let body = """
                    <!doctype html><html><head><title>Embedded Watch</title></head><body>
                    <iframe id="player" src="https://embed.example.net/v/12345" allowfullscreen></iframe>
                    </body></html>
                    """
                    return .init(status: 200, contentType: "text/html", body: body)
                case "/expired-token":
                    return .init(status: 403, contentType: "text/plain", body: "Forbidden")
                case "/cookie-redirect":
                    return .init(
                        status: 302,
                        contentType: "text/plain",
                        extraHeaders: [
                            "Set-Cookie": "sid=redirect_cookie_ok; Path=/",
                            "Location": "/cookie-protected-hls",
                        ],
                        body: ""
                    )
                case "/cookie-protected-hls":
                    if (req.headers["cookie"] ?? "").contains("sid=redirect_cookie_ok") {
                        let body = """
                        #EXTM3U
                        #EXT-X-VERSION:3
                        #EXT-X-TARGETDURATION:4
                        #EXTINF:4.0,
                        /cookie-protected-seg
                        #EXT-X-ENDLIST
                        """
                        return .init(status: 200, contentType: "text/plain", body: body)
                    }
                    return .init(status: 403, contentType: "text/plain", body: "Missing session cookie")
                case let p where p.hasPrefix("/token-playlist"):
                    let body = """
                    #EXTM3U
                    #EXT-X-VERSION:3
                    #EXT-X-TARGETDURATION:4
                    #EXT-X-MAP:URI="/token-init.mp4"
                    #EXTINF:4.0,
                    /token-seg/0.mp4
                    #EXT-X-ENDLIST
                    """
                    return .init(status: 200, contentType: "text/plain", body: body)
                case let p where p.hasPrefix("/token-seg/") || p.hasPrefix("/token-init.mp4"):
                    // Segments are listed without the token query; the server
                    // requires the playlist's query on every request.
                    if p.contains("token=secret123") {
                        return .init(status: 200, contentType: "video/mp4", body: "SEGDATA")
                    }
                    return .init(status: 403, contentType: "text/plain", body: "Missing token")
                default:
                    return .init(status: 404, contentType: "text/plain", body: "Not Found")
                }
            }
        } catch {
            fputs("FAIL: could not start loopback server: \(error)\n", stderr)
            failures += 1
            return
        }
        defer { server.stop() }

        let base = "http://127.0.0.1:\(server.port)"
        let client = HTTPClient(
            extraHeaders: [
                "Referer": "https://embed.example.net/p/42",
                "Origin": "https://embed.example.net",
            ],
            useCookieSession: true
        )

        // 1. Extensionless HLS manifest extracted via GenericExtractor preserves iframe Referer & Origin
        do {
            let info = try await ExtractorRegistry.extract(url: "\(base)/stream/extless-hls", client: client)
            expect(!info.formats.isEmpty, "extensionless HLS manifest must extract formats")
            expect(info.formats.first?.proto == .hls, "extracted format proto must be .hls")
            expect(info.formats.first?.height == 720, "extracted HLS format height must be 720")
            expect(info.formats.first?.headers?["Referer"] == "https://embed.example.net/p/42", "HLS format must retain iframe Referer")
            expect(info.formats.first?.headers?["Origin"] == "https://embed.example.net", "HLS format must retain iframe Origin")
            let hlsReqs = server.requests().filter { $0.path == "/stream/extless-hls" }
            expect(hlsReqs.allSatisfy { $0.headers["referer"] == "https://embed.example.net/p/42" && $0.headers["origin"] == "https://embed.example.net" }, "server must receive iframe Referer & Origin headers")
        } catch {
            expect(false, "extensionless HLS extraction failed: \(error)")
        }

        // 2. Extensionless DASH manifest extracted via GenericExtractor
        do {
            let info = try await ExtractorRegistry.extract(url: "\(base)/stream/extless-dash", client: client)
            expect(!info.formats.isEmpty, "extensionless DASH manifest must extract formats")
            expect(info.formats.first?.height == 720, "extracted DASH format height must be 720")
        } catch {
            expect(false, "extensionless DASH extraction failed: \(error)")
        }

        // 3. Interactive iframe HTML page throws ExtractorError.interactiveBrowserRequired
        do {
            _ = try await ExtractorRegistry.extract(url: "\(base)/interactive-page", client: client)
            expect(false, "interactive iframe page must throw interactiveBrowserRequired")
        } catch ExtractorError.interactiveBrowserRequired(let site, _) {
            expect(site == "127.0.0.1", "site should be host 127.0.0.1; got \(site)")
        } catch {
            expect(false, "expected interactiveBrowserRequired, got \(error)")
        }

        // 4. Browser-captured tokenized stream returning 403 surfaces clear expiredBrowserStream error
        let engine = DownloadEngine()
        var browserOpts = DownloadRequestOptions()
        browserOpts.capturedFromBrowser = true
        browserOpts.useCookieSession = true
        browserOpts.cookieSource = "none"
        browserOpts.outputDir = FileManager.default.temporaryDirectory.path
        do {
            _ = try await engine.downloadSingle(
                url: "\(base)/expired-token",
                settings: Settings(),
                options: browserOpts
            )
            expect(false, "expired browser stream must throw")
        } catch HTTPError.expiredBrowserStream(let code) {
            expect(code == 403, "expected HTTP 403 expiredBrowserStream; got \(code)")
        } catch {
            expect(false, "expected HTTPError.expiredBrowserStream(403), got \(error)")
        }

        // 5. useCookieSession carries Set-Cookie across redirects into subsequent playlist fetch
        do {
            let info = try await ExtractorRegistry.extract(url: "\(base)/cookie-redirect", client: client)
            expect(!info.formats.isEmpty, "cookie-protected redirected extensionless HLS must extract when useCookieSession is true")
        } catch {
            expect(false, "cookie-protected redirect extraction failed: \(error)")
        }

        // Control: same redirected endpoint with useCookieSession = false must fail with HTTP 403
        let noCookieClient = HTTPClient(useCookieSession: false)
        do {
            _ = try await ExtractorRegistry.extract(url: "\(base)/cookie-redirect", client: noCookieClient)
            expect(false, "without useCookieSession, redirect cookie must NOT be persisted")
        } catch HTTPError.status(let code, _) {
            expect(code == 403, "expected HTTP 403 without cookie session; got \(code)")
        } catch {
            expect(false, "expected HTTP 403 without cookie session; got \(error)")
        }

        // 6. Tokenized HLS: playlist carries ?token=, segment/init URIs don't;
        //    the query must be inherited onto every resolved media URL.
        do {
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("ubit-token-hls-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: dest) }
            let (_, _) = try await HLSEngine.downloadStream(
                client: client,
                playlistURL: "\(base)/token-playlist?token=secret123",
                destination: dest,
                headers: nil,
                connections: 2
            )
            let segReqs = server.requests().filter { $0.path.hasPrefix("/token-seg/") || $0.path.hasPrefix("/token-init.mp4") }
            expect(segReqs.count >= 2, "init + segment must have been requested; got \(segReqs.count)")
            expect(segReqs.allSatisfy { $0.path.contains("token=secret123") }, "playlist query must be inherited onto segment/init URLs; got \(segReqs.map(\.path))")
        } catch {
            expect(false, "tokenized HLS download failed: \(error)")
        }
        print("PASS [Loopback extensionless HLS/DASH, cookie redirects & 403 browser refresh]")
    }
}
