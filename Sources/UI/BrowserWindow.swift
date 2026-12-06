import Foundation
import AppKit
import WebKit
import SwiftUI

public struct SniffedMediaItem: Identifiable, Hashable, Sendable {
    public var id: String { url }
    public var url: String
    public var kind: String     // "HLS", "DASH", "MP4", "WEBM", "AUDIO"
    public var title: String
    public var pageURL: String
    public var frameURL: String
    public var frameOrigin: String?
    public var contentType: String?

    public init(
        url: String,
        kind: String,
        title: String,
        pageURL: String,
        frameURL: String = "",
        frameOrigin: String? = nil,
        contentType: String? = nil
    ) {
        self.url = url
        self.kind = kind
        self.title = title
        self.pageURL = pageURL
        self.frameURL = frameURL
        self.frameOrigin = frameOrigin
        self.contentType = contentType
    }

    public static func isGenericTitle(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t.isEmpty { return true }
        return [
            "browser", "player", "video player", "stream", "video",
            "embed", "watch", "untitled", "loading", "loading...", "loading…"
        ].contains(t)
    }

    public static func resolveTitle(itemTitle: String, livePageTitle: String?, fallbackURL: String) -> String {
        let live = (livePageTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let current = itemTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !live.isEmpty && !isGenericTitle(live) && (current.isEmpty || isGenericTitle(current)) {
            return live
        }
        if !current.isEmpty { return current }
        if !live.isEmpty { return live }
        let last = URL(string: fallbackURL)?.deletingPathExtension().lastPathComponent ?? ""
        return last.isEmpty ? "Stream" : last
    }

    public func makeDownloadOptions(
        settings: Settings,
        livePageTitle: String? = nil,
        userAgent: String? = nil
    ) -> DownloadRequestOptions {
        var opts = DownloadRequestOptions.from(settings: settings)
        let cleanFrame = frameURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanFrame.hasPrefix("http://") || cleanFrame.hasPrefix("https://") {
            opts.referer = cleanFrame
        } else {
            opts.referer = pageURL
        }
        var origin = frameOrigin?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if origin.isEmpty || origin == "null" {
            origin = ""
            // Derive the embedding frame's origin from its URL when the sandbox
            // reports it as "null" (e.g. credentialless iframes).
            if let fu = URL(string: cleanFrame), let scheme = fu.scheme, let host = fu.host {
                let portSuffix = fu.port.map { ":\($0)" } ?? ""
                origin = "\(scheme)://\(host)\(portSuffix)"
            }
        }
        if !origin.isEmpty { opts.extraHeaders["Origin"] = origin }
        opts.userAgent = (userAgent?.isEmpty == false) ? userAgent : HTTPClient.defaultBrowserUA
        opts.cookieSource = "builtin"
        opts.customTitle = Self.resolveTitle(itemTitle: title, livePageTitle: livePageTitle, fallbackURL: url)
        opts.useCookieSession = true
        opts.capturedFromBrowser = true
        opts.sourcePageURL = pageURL
        return opts
    }
}

/// Capture/recapture through an isolated VM agent (`UBIT_VM_AGENT`, default
/// `http://127.0.0.1:8931`). The untrusted page loads inside the VM; this
/// host only receives JSON and maps it to `SniffedMediaItem`s, so the same
/// download-options pipeline (Origin header, referer, title) applies as for
/// local capture. Used by `ubit capture --vm` and, when `UBIT_VM_AGENT` is
/// set, by the app's auto-recapture for expired browser-captured streams.
public enum VMCaptureAgent {
    public struct AgentResponse: Codable {
        public var ok: Bool
        public var items: [AgentItem]
        public struct AgentItem: Codable {
            public var url: String
            public var kind: String
            public var title: String?
            public var pageURL: String?
            public var frameURL: String?
            public var frameOrigin: String?
            public var contentType: String?
        }
    }

    public static var endpoint: String {
        let base = ProcessInfo.processInfo.environment["UBIT_VM_AGENT"]
            ?? "http://127.0.0.1:8931"
        return base.hasSuffix("/capture") ? base : base + "/capture"
    }

    /// One-shot capture of `pageURL` inside the VM. Prefers the first HLS
    /// master; falls back to the first item.
    public static func capture(pageURL: String, timeout: TimeInterval) async -> SniffedMediaItem? {
        guard let reqURL = URL(string: endpoint) else { return nil }
        var req = URLRequest(url: reqURL)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout + 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["url": pageURL, "timeout": timeout]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(AgentResponse.self, from: data)
        else { return nil }
        let mapped = decoded.items.map {
            SniffedMediaItem(
                url: $0.url,
                kind: $0.kind,
                title: $0.title ?? "",
                pageURL: $0.pageURL ?? pageURL,
                frameURL: $0.frameURL ?? "",
                frameOrigin: $0.frameOrigin,
                contentType: $0.contentType
            )
        }
        return mapped.first(where: { $0.kind == "HLS" }) ?? mapped.first
    }

    /// Recapture provider shape for `QueueManager.recaptureProvider`: returns a
    /// fresh manifest URL of `kind` for `pageURL`, or nil.
    public static func recapture(pageURL: String, kind: String) async -> String? {
        await capture(pageURL: pageURL, timeout: 240)?.url
    }
}

@MainActor
public final class BrowserModel: ObservableObject {
    @Published public var addressText: String = "https://www.youtube.com"
    @Published public var pageTitle: String = "Browser"
    @Published public var isLoading: Bool = false
    @Published public var canGoBack: Bool = false
    @Published public var canGoForward: Bool = false
    @Published public var detectedMedia: [SniffedMediaItem] = []
    @Published public var toastMessage: String?

    fileprivate weak var webView: WKWebView?

    public func navigate(to raw: String) {
        var target = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        if !target.contains("://") {
            if target.contains(".") && !target.contains(" ") {
                target = "https://" + target
            } else {
                let q = target.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? target
                target = "https://duckduckgo.com/?q=\(q)"
            }
        }
        guard let u = URL(string: target) else { return }
        addressText = u.absoluteString
        detectedMedia.removeAll()
        webView?.load(URLRequest(url: u))
    }

    public func updatePageTitle(_ rawTitle: String) {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pageTitle = trimmed
        guard !SniffedMediaItem.isGenericTitle(trimmed) else { return }
        for i in detectedMedia.indices where detectedMedia[i].pageURL == addressText && SniffedMediaItem.isGenericTitle(detectedMedia[i].title) {
            detectedMedia[i].title = trimmed
        }
    }

    public func addDetected(
        url: String,
        kind: String,
        frameURL: String = "",
        frameOrigin: String? = nil,
        contentType: String? = nil
    ) {
        guard url.hasPrefix("http://") || url.hasPrefix("https://") else { return }
        // Ignore tiny tracking pixels or segment fragments when master playlist is already captured
        let low = url.lowercased()
        if low.contains("doubleclick.net") || low.contains("googlesyndication") || low.contains("/pagead/") { return }
        if (low.hasSuffix(".ts") || low.contains(".ts?") || low.hasSuffix(".m4s") || low.contains(".m4s?"))
            && detectedMedia.contains(where: { $0.kind == "HLS" || $0.kind == "DASH" }) {
            return
        }

        let liveTitle = currentLiveTitle(forPageURL: addressText)
        let resolvedTitle = SniffedMediaItem.resolveTitle(itemTitle: pageTitle, livePageTitle: liveTitle, fallbackURL: url)
        let cleanFrameURL = frameURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOrigin = frameOrigin?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedOrigin = (cleanOrigin?.isEmpty == false && cleanOrigin != "null") ? cleanOrigin : nil
        let cleanCT = contentType?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCT = (cleanCT?.isEmpty == false) ? cleanCT : nil

        if let idx = detectedMedia.firstIndex(where: { $0.url == url }) {
            if detectedMedia[idx].frameURL.isEmpty && !cleanFrameURL.isEmpty {
                detectedMedia[idx].frameURL = cleanFrameURL
            }
            if detectedMedia[idx].frameOrigin == nil, let origin = normalizedOrigin {
                detectedMedia[idx].frameOrigin = origin
            }
            if detectedMedia[idx].contentType == nil, let ct = normalizedCT {
                detectedMedia[idx].contentType = ct
            }
            if SniffedMediaItem.isGenericTitle(detectedMedia[idx].title), !SniffedMediaItem.isGenericTitle(resolvedTitle) {
                detectedMedia[idx].title = resolvedTitle
            }
            return
        }

        detectedMedia.insert(
            SniffedMediaItem(
                url: url,
                kind: kind,
                title: resolvedTitle,
                pageURL: addressText,
                frameURL: cleanFrameURL,
                frameOrigin: normalizedOrigin,
                contentType: normalizedCT
            ),
            at: 0
        )
    }

    private func currentLiveTitle(forPageURL pageURL: String) -> String? {
        if let wv = webView,
           let live = wv.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !live.isEmpty,
           wv.url?.absoluteString == pageURL || addressText == pageURL {
            return live
        }
        return pageTitle.isEmpty ? nil : pageTitle
    }

    public func downloadSniffed(_ item: SniffedMediaItem) {
        Task { @MainActor in
            await downloadSniffedAsync(item)
        }
    }

    public func downloadSniffedAsync(_ item: SniffedMediaItem) async {
        await exportCookiesAsync()
        enqueueSniffed(item)
    }

    public func downloadAllSniffed() {
        let items = detectedMedia
        guard !items.isEmpty else { return }
        Task { @MainActor in
            await exportCookiesAsync()
            for item in items {
                enqueueSniffed(item)
            }
        }
    }

    private func enqueueSniffed(_ item: SniffedMediaItem) {
        let liveTitle = currentLiveTitle(forPageURL: item.pageURL)
        let ua = webView?.customUserAgent ?? HTTPClient.defaultBrowserUA
        let opts = item.makeDownloadOptions(settings: Settings.load(), livePageTitle: liveTitle, userAgent: ua)
        let title = opts.customTitle ?? item.title
        QueueManager.shared.enqueue(url: item.url, title: title, pageURL: item.pageURL, optionsOverride: opts)
        showToast("Added \"\(title.prefix(36))\" to Downloads")
    }

    public func downloadCurrentPage() {
        guard !addressText.isEmpty else { return }
        let targetURL = addressText
        let title = currentLiveTitle(forPageURL: targetURL) ?? pageTitle
        Task { @MainActor in
            await exportCookiesAsync()
            QueueManager.shared.enqueue(url: targetURL, title: title, pageURL: targetURL)
            showToast("Added page to Downloads")
        }
    }

    public func exportCookiesAsync() async {
        let cookies: [HTTPCookie] = await withCheckedContinuation { cont in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                cont.resume(returning: cookies)
            }
        }
        try? CookieVault.writeNetscapeFile(cookies, to: AppPaths.cookiesFile)
    }

    public func exportCookiesNow() {
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
            try? CookieVault.writeNetscapeFile(cookies, to: AppPaths.cookiesFile)
        }
    }

    public static func clearAllBrowserData() {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.fetchDataRecords(ofTypes: types) { records in
            store.removeData(ofTypes: types, for: records) {}
        }
        try? FileManager.default.removeItem(at: AppPaths.cookiesFile)
    }

    private func showToast(_ msg: String) {
        toastMessage = msg
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if self.toastMessage == msg { self.toastMessage = nil }
        }
    }
}

private final class SnifferWebViewCoordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    weak var model: BrowserModel?
    private var titleObservation: NSKeyValueObservation?

    init(model: BrowserModel) {
        self.model = model
    }

    deinit {
        titleObservation?.invalidate()
    }

    func attach(to webView: WKWebView) {
        titleObservation?.invalidate()
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            let newTitle = wv.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !newTitle.isEmpty else { return }
            Task { @MainActor [weak self] in
                self?.model?.updatePageTitle(newTitle)
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let model else { return }
        if message.name == "ubitMedia", let dict = message.body as? [String: Any],
           let u = dict["url"] as? String, let kind = dict["kind"] as? String {
            let rawFrameURL = (dict["frameURL"] as? String) ?? message.frameInfo.request.url?.absoluteString ?? ""
            let rawOrigin = (dict["frameOrigin"] as? String) ?? ""
            let frameOrigin: String?
            if !rawOrigin.isEmpty && rawOrigin != "null" {
                frameOrigin = rawOrigin
            } else {
                let sec = message.frameInfo.securityOrigin
                if !sec.protocol.isEmpty && !sec.host.isEmpty {
                    let portSuffix = sec.port > 0 ? ":\(sec.port)" : ""
                    frameOrigin = "\(sec.protocol)://\(sec.host)\(portSuffix)"
                } else {
                    frameOrigin = nil
                }
            }
            let ct = (dict["contentType"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            Task { @MainActor in
                model.addDetected(url: u, kind: kind, frameURL: rawFrameURL, frameOrigin: frameOrigin, contentType: ct)
            }
        } else if message.name == "ubitRoute", message.frameInfo.isMainFrame, let href = message.body as? String {
            Task { @MainActor in
                if model.addressText != href {
                    model.addressText = href
                    model.detectedMedia.removeAll()
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor in
            model?.isLoading = true
            if let u = webView.url?.absoluteString { model?.addressText = u }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            model?.isLoading = false
            model?.canGoBack = webView.canGoBack
            model?.canGoForward = webView.canGoForward
            if let u = webView.url?.absoluteString { model?.addressText = u }
            if let t = webView.title, !t.isEmpty { model?.updatePageTitle(t) }
            model?.exportCookiesNow()
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if let http = navigationResponse.response as? HTTPURLResponse,
           let u = http.url?.absoluteString {
            let rawCT = http.value(forHTTPHeaderField: "Content-Type") ?? ""
            let ct = rawCT.lowercased()
            let frameURL = await MainActor.run { webView.url?.absoluteString ?? "" }
            let frameOrigin: String? = URL(string: frameURL).flatMap { parsed in
                guard let scheme = parsed.scheme, let host = parsed.host else { return nil }
                let portSuffix = parsed.port.map { ":\($0)" } ?? ""
                return "\(scheme)://\(host)\(portSuffix)"
            }
            let contentType = rawCT.isEmpty ? nil : rawCT
            if ct.contains("mpegurl") {
                await MainActor.run { model?.addDetected(url: u, kind: "HLS", frameURL: frameURL, frameOrigin: frameOrigin, contentType: contentType) }
            } else if ct.contains("dash+xml") {
                await MainActor.run { model?.addDetected(url: u, kind: "DASH", frameURL: frameURL, frameOrigin: frameOrigin, contentType: contentType) }
            } else if ct.hasPrefix("video/") {
                await MainActor.run { model?.addDetected(url: u, kind: "MP4", frameURL: frameURL, frameOrigin: frameOrigin, contentType: contentType) }
            } else if ct.hasPrefix("audio/") {
                await MainActor.run { model?.addDetected(url: u, kind: "AUDIO", frameURL: frameURL, frameOrigin: frameOrigin, contentType: contentType) }
            }
        }
        return .allow
    }
}

public enum BrowserSnifferScript {
    public static let snifferJS = """
    (() => {
      if (window.__ubitSnifferInstalled) return;
      window.__ubitSnifferInstalled = true;
      const post = (url, kind, ct) => {
        try {
          if (!url || typeof url !== 'string' || url.startsWith('blob:') || url.startsWith('data:')) return;
          const abs = new URL(url, location.href).href;
          const frameOrigin = (location.origin && location.origin !== 'null') ? location.origin : '';
          window.webkit.messageHandlers.ubitMedia.postMessage({
            url: abs,
            kind,
            frameURL: location.href,
            frameOrigin,
            contentType: ct || ''
          });
        } catch {}
      };
      const classify = (u, ct, bodyHead) => {
        const low = (u || '').toLowerCase();
        const c = (ct || '').toLowerCase();
        const head = (bodyHead || '').replace(/^\\uFEFF/, '').trim();
        const lowHead = head.toLowerCase();
        if (low.includes('.m3u8') || c.includes('mpegurl') || head.startsWith('#EXTM3U')) return 'HLS';
        if (low.includes('.mpd') || c.includes('dash+xml') || (!lowHead.startsWith('<!doctype html') && !lowHead.startsWith('<html') && head.includes('<MPD'))) return 'DASH';
        if (/\\.(mp4|mov)(\\?|$)/i.test(low) || c.startsWith('video/mp4')) return 'MP4';
        if (/\\.webm(\\?|$)/i.test(low) || c.startsWith('video/webm')) return 'WEBM';
        if (/\\.(m4a|mp3|opus|flac|wav)(\\?|$)/i.test(low) || c.startsWith('audio/')) return 'AUDIO';
        return null;
      };
      const isBinaryMediaCT = (ct) => {
        const c = (ct || '').toLowerCase();
        return c.startsWith('video/') || c.startsWith('audio/') || c.startsWith('image/') || c.startsWith('font/')
          || c.includes('application/wasm') || c.includes('application/pdf') || c.includes('application/zip');
      };
      const readHead = async (clone) => {
        try {
          if (clone.body && typeof clone.body.getReader === 'function') {
            const reader = clone.body.getReader();
            const dec = new TextDecoder('utf-8', { fatal: false });
            let out = '';
            while (out.length < 256) {
              const chunk = await reader.read();
              if (chunk.done) break;
              if (chunk.value) out += dec.decode(chunk.value, { stream: true });
            }
            reader.cancel().catch(() => {});
            return out.slice(0, 256).trim();
          }
          const t = await clone.text();
          return t.slice(0, 256).trim();
        } catch {
          return '';
        }
      };

      const origFetch = window.fetch;
      window.fetch = async function(...args) {
        const reqUrl = typeof args[0] === 'string' ? args[0] : (args[0] && args[0].url) || '';
        const k0 = classify(reqUrl, '', '');
        if (k0) post(reqUrl, k0, '');
        const res = await origFetch.apply(this, args);
        try {
          const ct = res.headers.get('content-type') || '';
          const targetUrl = res.url || reqUrl;
          const k = classify(targetUrl, ct, '');
          if (k) {
            post(targetUrl, k, ct);
          } else if (res.type !== 'opaque' && res.status >= 200 && res.status < 300 && !isBinaryMediaCT(ct)) {
            const cl = parseInt(res.headers.get('content-length') || '0', 10);
            if (!(cl > 4 * 1024 * 1024)) {
              readHead(res.clone()).then(head => {
                const k2 = classify(targetUrl, ct, head);
                if (k2) post(targetUrl, k2, ct);
              }).catch(() => {});
            }
          }
        } catch {}
        return res;
      };

      const origOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url, ...rest) {
        this.__ubitUrl = url;
        const k = classify(String(url || ''), '', '');
        if (k) post(String(url), k, '');
        if (!this.__ubitListenerAttached) {
          this.__ubitListenerAttached = true;
          this.addEventListener('load', () => {
            try {
              const ct = this.getResponseHeader('content-type') || '';
              const targetUrl = this.responseURL || String(this.__ubitUrl || '');
              let head = '';
              if (this.responseType === '' || this.responseType === 'text') {
                if (typeof this.responseText === 'string') {
                  head = this.responseText.slice(0, 256).trim();
                }
              } else if (this.responseType === 'arraybuffer' && this.response instanceof ArrayBuffer) {
                const len = Math.min(this.response.byteLength, 128);
                if (len > 0) {
                  head = new TextDecoder().decode(new Uint8Array(this.response, 0, len)).trim();
                }
              }
              const k2 = classify(targetUrl, ct, head);
              if (k2) post(targetUrl, k2, ct);
            } catch {}
          });
        }
        return origOpen.call(this, method, url, ...rest);
      };

      const scanMediaElements = () => {
        document.querySelectorAll('video, audio, source').forEach(el => {
          const src = el.currentSrc || el.src;
          if (src && !src.startsWith('blob:')) {
            post(src, classify(src, '', '') || (el.tagName === 'AUDIO' ? 'AUDIO' : 'MP4'), '');
          }
        });
      };

      setInterval(scanMediaElements, 1200);

      // Hands-off start: many embed players wait on a poster/big-play button
      // before fetching any manifest. Nudge playback (muted autoplay is always
      // allowed) so capture works without manual interaction; capped so a page
      // left open stops getting nudged after ~2 minutes.
      let nudgeCount = 0;
      const nudgePlayback = () => {
        try {
          document.querySelectorAll('[id*="bigPlay" i], button[aria-label*="play" i], .jw-bigplay')
            .forEach(b => { if (b.offsetParent !== null) b.click(); });
          document.querySelectorAll('video').forEach(v => {
            v.muted = true;
            v.autoplay = true;
            const p = v.play();
            if (p && p.catch) p.catch(() => {});
          });
        } catch {}
      };
      const nudgeTimer = setInterval(() => {
        if (++nudgeCount > 12) { clearInterval(nudgeTimer); return; }
        nudgePlayback();
      }, 10000);
      nudgePlayback();

      // Performance-resource safety net: some players fetch manifests through
      // opaque or wasm-mediated paths the hooks above never see. The resource
      // timing buffer still records them, so poll it for media-looking URLs.
      let lastPerfCount = 0;
      const scanPerformanceEntries = () => {
        try {
          const entries = performance.getEntriesByType('resource');
          if (entries.length <= lastPerfCount) return;
          const fresh = entries.slice(lastPerfCount);
          lastPerfCount = entries.length;
          for (const e of fresh) {
            const k = classify(e.name, '', '');
            if (k) post(e.name, k, '');
          }
        } catch {}
      };
      setInterval(scanPerformanceEntries, 1500);

      if (window === window.top) {
        // Follow top-level SPA pushState/replaceState address changes (e.g. YouTube video-to-video navigation)
        let lastHref = location.href;
        setInterval(() => {
          if (location.href !== lastHref) {
            lastHref = location.href;
            try { window.webkit.messageHandlers.ubitRoute.postMessage(lastHref); } catch {}
          }
        }, 400);
      }
    })();
    """
}

private struct SnifferWebViewRepresentable: NSViewRepresentable {
    @ObservedObject var model: BrowserModel

    private static let snifferJS = BrowserSnifferScript.snifferJS

    private static let builtinAdblockJSON = """
    [
      {"trigger":{"url-filter":"doubleclick\\\\.net"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"googlesyndication\\\\.com"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"googleadservices\\\\.com"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"youtube\\\\.com/api/stats/ads"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"youtube\\\\.com/pagead/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"adservice\\\\.google\\\\."},"action":{"type":"block"}},
      {"trigger":{"url-filter":"scorecardresearch\\\\.com"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"amazon-adsystem\\\\.com"},"action":{"type":"block"}}
    ]
    """

    func makeCoordinator() -> SnifferWebViewCoordinator {
        SnifferWebViewCoordinator(model: model)
    }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let ucc = WKUserContentController()
        ucc.add(context.coordinator, name: "ubitMedia")
        ucc.add(context.coordinator, name: "ubitRoute")
        ucc.addUserScript(WKUserScript(source: Self.snifferJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        cfg.userContentController = ucc

        if Settings.load().blockAds {
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "ubit-core-adblock",
                encodedContentRuleList: Self.builtinAdblockJSON
            ) { list, _ in
                if let list {
                    Task { @MainActor in
                        model.webView?.configuration.userContentController.add(list)
                    }
                }
            }
        }

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.customUserAgent = HTTPClient.defaultBrowserUA
        wv.navigationDelegate = context.coordinator
        wv.allowsBackForwardNavigationGestures = true
        context.coordinator.attach(to: wv)
        model.webView = wv
        if let u = URL(string: model.addressText) {
            wv.load(URLRequest(url: u))
        }
        return wv
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

public struct BrowserView: View {
    @ObservedObject var model: BrowserModel

    public init(model: BrowserModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Browser Toolbar
            HStack(spacing: 8) {
                Button(action: { model.webView?.goBack() }) {
                    Image(systemName: "chevron.left")
                }
                .disabled(!model.canGoBack)
                .buttonStyle(.borderless)

                Button(action: { model.webView?.goForward() }) {
                    Image(systemName: "chevron.right")
                }
                .disabled(!model.canGoForward)
                .buttonStyle(.borderless)

                Button(action: { model.webView?.reload() }) {
                    Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                }
                .buttonStyle(.borderless)

                TextField("Enter page URL or search", text: $model.addressText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.navigate(to: model.addressText) }

                Button("Download Page") {
                    model.downloadCurrentPage()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)

            Divider()

            HSplitView {
                ZStack(alignment: .bottom) {
                    SnifferWebViewRepresentable(model: model)
                        .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)

                    if let toast = model.toastMessage {
                        Text(toast)
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.regularMaterial, in: Capsule())
                            .padding(.bottom, 16)
                            .transition(.opacity)
                    }
                }

                // Right Side Panel: Media on This Page
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("Media on This Page")
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        if !model.detectedMedia.isEmpty {
                            Button("Download All") {
                                model.downloadAllSniffed()
                            }
                            .buttonStyle(.link)
                            .font(.system(size: 11))
                        }
                    }
                    .padding(12)

                    Divider()

                    if model.detectedMedia.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "waveform.and.magnifyingglass")
                                .font(.system(size: 24))
                                .foregroundStyle(.secondary)
                            Text("Play a video or audio stream on the page — every HLS, DASH, MP4, and audio stream it loads appears here ready to download.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(16)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(model.detectedMedia) { item in
                                    VStack(alignment: .leading, spacing: 5) {
                                        HStack {
                                            Text(item.kind)
                                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 2)
                                                .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
                                            Text(URL(string: item.url)?.host ?? "")
                                                .font(.system(size: 10))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                            Spacer()
                                            Button {
                                                model.downloadSniffed(item)
                                            } label: {
                                                Image(systemName: "arrow.down.circle.fill")
                                                    .font(.system(size: 15))
                                            }
                                            .buttonStyle(.borderless)
                                        }
                                        Text(item.url)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                            .truncationMode(.middle)
                                    }
                                    .padding(8)
                                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                                }
                            }
                            .padding(10)
                        }
                    }
                }
                .frame(minWidth: 240, idealWidth: 270, maxWidth: 340)
                .background(.thinMaterial)
            }
        }
    }
}

@MainActor
public final class BrowserWindowController {
    public static let shared = BrowserWindowController()
    public let model = BrowserModel()
    private var window: NSWindow?

    public func show(url: String? = nil) {
        if let url, !url.isEmpty {
            model.navigate(to: url)
        }
        if let win = window {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            if win.frame.width < 880 || win.frame.height < 580 {
                win.setContentSize(NSSize(width: max(win.frame.width, 1120), height: max(win.frame.height, 740)))
            }
            bringToFront(win)
            return
        }
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width = min(1240, max(960, screenFrame.width * 0.82))
        let height = min(820, max(660, screenFrame.height * 0.82))
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 880, height: 580)
        win.title = "uBit Browser — Sign In & Media Sniffer"
        win.center()
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: BrowserView(model: model))
        self.window = win
        bringToFront(win)
    }

    private func bringToFront(_ win: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
        }
    }

    /// Re-opens `pageURL` in the built-in browser and waits (up to ~4 min) for a
    /// fresh sniffed manifest of `kind`. Returns its URL, or nil on timeout.
    /// Used to auto-refresh browser-captured streams whose links expired.
    public func recapture(pageURL: String, kind: String) async -> String? {
        let known = Set(model.detectedMedia.map(\.url))
        show(url: pageURL)
        let deadline = Date().addingTimeInterval(240)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if Self.pickFreshMedia(in: model.detectedMedia, knownURLs: known, kind: kind, previousURL: nil) != nil {
                // hls.js loads the master and its renditions within milliseconds of
                // each other; give the burst a moment to settle before choosing.
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if let settled = Self.pickFreshMedia(
                    in: model.detectedMedia, knownURLs: known, kind: kind, previousURL: nil
                ) {
                    return settled.url
                }
            }
        }
        return nil
    }

    /// One-shot capture for headless consumers: opens `pageURL` in the
    /// built-in browser window and waits (up to `timeout` seconds) for the
    /// first sniffed manifest. Returns the item (URL, kind, frame info) or nil.
    public func captureOnce(pageURL: String, timeout: TimeInterval) async -> SniffedMediaItem? {
        model.detectedMedia.removeAll()
        show(url: nil)
        // The SwiftUI hierarchy creates the WKWebView asynchronously; navigate
        // only once it exists so the initial load is not dropped.
        let setupDeadline = Date().addingTimeInterval(15)
        while model.webView == nil && Date() < setupDeadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        model.navigate(to: pageURL)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if !model.detectedMedia.isEmpty {
                // Let the master/rendition burst settle, then pick the oldest
                // item (the master playlist for HLS players).
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if let settled = Self.pickFreshMedia(
                    in: model.detectedMedia, knownURLs: [], kind: "HLS", previousURL: nil
                ) {
                    return settled
                }
                if let first = model.detectedMedia.last { return first }
            }
        }
        return nil
    }

    /// Picks the best recaptured manifest from a newest-first media list.
    /// `detectedMedia` is newest-first (`insert(at: 0)`), so `last(where:)`
    /// is the OLDEST new item — for HLS the master playlist that hls.js loads
    /// before any per-rendition playlist. `previousURL` (optional) prefers an
    /// item whose last path component matches the expired stream's (host and
    /// token rotate between sessions, the file name does not).
    public static func pickFreshMedia(
        in media: [SniffedMediaItem], knownURLs: Set<String>, kind: String, previousURL: String?
    ) -> SniffedMediaItem? {
        let fresh = media.filter { $0.kind == kind && !knownURLs.contains($0.url) }
        if let previousURL {
            let prevName = URL(string: previousURL)?.lastPathComponent
            if let prevName, !prevName.isEmpty,
               let match = fresh.last(where: { URL(string: $0.url)?.lastPathComponent == prevName }) {
                return match
            }
        }
        return fresh.last
    }
}
