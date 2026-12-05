import Foundation

public protocol SiteExtractor: Sendable {
    var name: String { get }
    func matches(url: URL) -> Bool
    func extract(url: URL, client: HTTPClient) async throws -> MediaInfo
    func extract(url: URL, client: HTTPClient, subsOnly: Bool) async throws -> MediaInfo
}

public extension SiteExtractor {
    func extract(url: URL, client: HTTPClient, subsOnly: Bool) async throws -> MediaInfo {
        try await extract(url: url, client: client)
    }
}

public enum ExtractorError: LocalizedError, Equatable {
    case unsupported(String)
    case notFound(String)
    case drmProtected
    case loginRequired(String)
    case interactiveBrowserRequired(site: String, reason: String)
    case rateLimited(String)

    public var errorDescription: String? {
        switch self {
        case .unsupported(let m): return m
        case .notFound(let m): return m
        case .drmProtected: return "This media is protected by DRM and can't be downloaded."
        case .loginRequired(let site): return "\(site) asked to sign in. Open uBit's Browser (⌘B) and sign in to \(site), or pass --cookies."
        case .interactiveBrowserRequired(let site, let reason):
            let base = "\(site) requires interactive playback in uBit's Browser (macOS: run 'ubit browse <url>'). Headless extraction is not supported."
            let detail = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? base : "\(base) (\(detail))"
        case .rateLimited(let m): return m
        }
    }
}

public enum ExtractorUtils {
    public static func hostMatches(_ url: URL, domains: [String]) -> Bool {
        guard let h = url.host?.lowercased() else { return false }
        return domains.contains { h == $0 || h.hasSuffix("." + $0) }
    }

    public static func firstMatch(_ pattern: String, in text: String, group: Int = 1, options: NSRegularExpression.Options = []) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: options),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > group,
              m.range(at: group).location != NSNotFound,
              let r = Range(m.range(at: group), in: text) else {
            return nil
        }
        return String(text[r])
    }

    public static func allMatches(_ pattern: String, in text: String, group: Int = 1, options: NSRegularExpression.Options = []) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            guard m.numberOfRanges > group, m.range(at: group).location != NSNotFound, let r = Range(m.range(at: group), in: text) else { return nil }
            return String(text[r])
        }
    }

    /// Extracts a balanced JSON `{...}` or `[...]` value immediately following `marker` in HTML/JS text.
    public static func extractJSONAfter(_ marker: String, in text: String) -> Any? {
        guard let range = text.range(of: marker) else { return nil }
        var idx = range.upperBound
        while idx < text.endIndex && (text[idx].isWhitespace || text[idx] == "=") {
            idx = text.index(after: idx)
        }
        guard idx < text.endIndex, (text[idx] == "{" || text[idx] == "[") else { return nil }
        let openCh = text[idx]
        let closeCh: Character = (openCh == "{") ? "}" : "]"

        var depth = 0
        var inStr = false
        var quoteCh: Character = "\""
        var escaped = false
        let start = idx

        while idx < text.endIndex {
            let c = text[idx]
            if inStr {
                if escaped { escaped = false }
                else if c == "\\" { escaped = true }
                else if c == quoteCh { inStr = false }
            } else {
                if c == "\"" || c == "'" {
                    inStr = true
                    quoteCh = c
                } else if c == openCh {
                    depth += 1
                } else if c == closeCh {
                    depth -= 1
                    if depth == 0 {
                        let end = text.index(after: idx)
                        let sub = String(text[start..<end]).replacingOccurrences(of: ":undefined", with: ":null")
                        if let data = sub.data(using: .utf8) {
                            return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
                        }
                        return nil
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    public static func metaContent(_ prop: String, in html: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: prop)
        let patterns = [
            "<meta[^>]+(?:property|name|itemprop)=[\"']\(escaped)[\"'][^>]+content=[\"']([^\"']+)[\"']",
            "<meta[^>]+content=[\"']([^\"']+)[\"'][^>]+(?:property|name|itemprop)=[\"']\(escaped)[\"']",
        ]
        for p in patterns {
            if let val = firstMatch(p, in: html, options: [.caseInsensitive]) {
                return SponsorAndSubtitles.decodeHTMLEntities(val)
            }
        }
        return nil
    }

    public static func pageTitle(in html: String) -> String? {
        if let og = metaContent("og:title", in: html) ?? metaContent("twitter:title", in: html), !og.isEmpty {
            return og
        }
        if let t = firstMatch("<title[^>]*>([\\s\\S]*?)</title>", in: html, options: [.caseInsensitive]) {
            return SponsorAndSubtitles.decodeHTMLEntities(t.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    public static func unescapeJSString(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u0026", with: "&")
            .replacingOccurrences(of: "\\u002F", with: "/")
            .replacingOccurrences(of: "\\u003d", with: "=")
            .replacingOccurrences(of: "\\u003D", with: "=")
            .replacingOccurrences(of: "\\u0025", with: "%")
            .replacingOccurrences(of: "&amp;", with: "&")
        if let data = "\"\(s.replacingOccurrences(of: "\"", with: "\\\""))\"".data(using: .utf8),
           let decoded = try? JSONDecoder().decode(String.self, from: data) {
            s = decoded
        }
        return s
    }

    public static func formatUnixDate(_ ts: TimeInterval) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "yyyy-MM-dd"
        return df.string(from: Date(timeIntervalSince1970: ts))
    }
}

public enum ExtractorRegistry {
    public static let extractors: [SiteExtractor] = [
        YouTubeExtractor(),
        VimeoExtractor(),
        SoundCloudExtractor(),
        BilibiliExtractor(),
        TwitchExtractor(),
        KickExtractor(),
        RedditExtractor(),
        TwitterExtractor(),
        BlueskyExtractor(),
        TikTokExtractor(),
        InstagramExtractor(),
        FacebookExtractor(),
        ThreadsExtractor(),
        BandcampExtractor(),
        MixcloudExtractor(),
        DailymotionExtractor(),
        RumbleExtractor(),
        BitChuteExtractor(),
        SubstackExtractor(),
        OdyseeExtractor(),
        InternetArchiveExtractor(),
        ImgurExtractor(),
        TumblrExtractor(),
        PinterestExtractor(),
        StreamableExtractor(),
        LoomExtractor(),
        TEDExtractor(),
        VKExtractor(),
        DouyinExtractor(),
        KuaishouExtractor(),
        WeiboExtractor(),
        XiaohongshuExtractor(),
        GitHubMediaExtractor(),
        CoubExtractor(),
        NineGagExtractor(),
        MastodonExtractor(),
        PeerTubeExtractor(),
    ]

    public static var supportedSiteNames: [String] {
        Array(Set(extractors.map(\.name))).sorted()
    }

    public static func extract(
        url rawInput: String,
        client: HTTPClient,
        subsOnly: Bool = false,
        customExtractors: [SiteExtractor]? = nil
    ) async throws -> MediaInfo {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        // Support plain search queries via YouTube search (`ytsearch:` or non-URL string)
        if trimmed.hasPrefix("ytsearch:") {
            let q = String(trimmed.dropFirst("ytsearch:".count))
            return try await YouTubeExtractor().search(query: q, client: client)
        }
        let normalizedURLString: String
        if !trimmed.contains("://") {
            if trimmed.contains(".") && !trimmed.contains(" ") {
                normalizedURLString = "https://" + trimmed
            } else {
                return try await YouTubeExtractor().search(query: trimmed, client: client)
            }
        } else {
            normalizedURLString = trimmed
        }

        guard let parsedURL = URL(string: normalizedURLString) else {
            throw ExtractorError.unsupported("Invalid URL: \(rawInput)")
        }

        // Direct media / manifest URL shortcut (.mp4, .m4a, .webm, .mp3, .m3u8, .mpd)
        let pathExt = parsedURL.pathExtension.lowercased()
        let directHeaders = client.defaultHeaders.isEmpty ? nil : client.defaultHeaders
        if ["m3u8"].contains(pathExt) {
            let fmts = try await HLSEngine.extractFormats(client: client, playlistURL: parsedURL.absoluteString, headers: directHeaders)
            return MediaInfo(
                id: parsedURL.deletingPathExtension().lastPathComponent,
                title: parsedURL.deletingPathExtension().lastPathComponent.isEmpty ? "HLS Stream" : parsedURL.deletingPathExtension().lastPathComponent,
                site: parsedURL.host ?? "HLS",
                webpageURL: parsedURL.absoluteString,
                isLive: fmts.contains(where: \.isLive),
                formats: fmts
            )
        }
        if ["mpd"].contains(pathExt) {
            let (fmts, _, isDRM) = try await DASHEngine.extractFormats(client: client, mpdURL: parsedURL.absoluteString, headers: directHeaders)
            return MediaInfo(
                id: parsedURL.deletingPathExtension().lastPathComponent,
                title: parsedURL.deletingPathExtension().lastPathComponent.isEmpty ? "DASH Stream" : parsedURL.deletingPathExtension().lastPathComponent,
                site: parsedURL.host ?? "DASH",
                webpageURL: parsedURL.absoluteString,
                isLive: fmts.contains(where: \.isLive),
                isDRM: isDRM,
                formats: fmts
            )
        }
        if ["mp4", "m4a", "mov", "webm", "mp3", "wav", "flac", "opus", "mkv"].contains(pathExt) {
            let isAudio = ["m4a", "mp3", "wav", "flac", "opus"].contains(pathExt)
            let name = parsedURL.deletingPathExtension().lastPathComponent
            return MediaInfo(
                id: name.isEmpty ? "direct" : name,
                title: (name.removingPercentEncoding ?? name).isEmpty ? "Direct Media" : (name.removingPercentEncoding ?? name),
                site: parsedURL.host ?? "Web",
                webpageURL: parsedURL.absoluteString,
                formats: [MediaFormat(
                    id: "direct-\(pathExt)",
                    url: parsedURL.absoluteString,
                    ext: pathExt,
                    proto: .http,
                    vcodec: isAudio ? "none" : (pathExt == "webm" ? "vp9" : "avc1"),
                    acodec: pathExt == "webm" || pathExt == "opus" ? "opus" : "mp4a"
                )]
            )
        }

        // Dedicated site extractors
        let activeExtractors = customExtractors ?? extractors
        for ext in activeExtractors where ext.matches(url: parsedURL) {
            do {
                let info = try await ext.extract(url: parsedURL, client: client, subsOnly: subsOnly)
                if !info.formats.isEmpty || !info.entries.isEmpty || !info.subtitles.isEmpty || info.isDRM {
                    return info
                }
            } catch let e as ExtractorError {
                throw e
            } catch let e as HTTPError {
                if case .rateLimited = e {
                    throw e
                }
                if let fallback = try? await GenericExtractor.extract(url: parsedURL, client: client),
                   !fallback.formats.isEmpty {
                    return fallback
                }
                throw e
            } catch {
                // Fall back to generic HTML/manifest extractor if site-specific API changed
                if let fallback = try? await GenericExtractor.extract(url: parsedURL, client: client),
                   !fallback.formats.isEmpty {
                    return fallback
                }
                throw error
            }
        }

        return try await GenericExtractor.extract(url: parsedURL, client: client)
    }
}

public enum GenericExtractor {
    public enum DirectManifestKind: Equatable, Sendable {
        case hls
        case dash
    }

    public static func detectDirectManifestKind(contentType: String, body: String) -> DirectManifestKind? {
        let ct = contentType.lowercased()
        if ct.contains("mpegurl") { return .hls }
        if ct.contains("dash+xml") { return .dash }
        let prefix = String(body.prefix(512))
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        if prefix.hasPrefix("#EXTM3U") { return .hls }
        let lowPrefix = prefix.lowercased()
        if !lowPrefix.hasPrefix("<!doctype html") && !lowPrefix.hasPrefix("<html") {
            if prefix.hasPrefix("<MPD") || (prefix.hasPrefix("<?xml") && prefix.contains("<MPD")) {
                return .dash
            }
        }
        return nil
    }

    public static func detectInteractivePlayerIframe(in html: String, pageURL: URL) -> String? {
        let ignoredSubstrings = [
            "googletagmanager.com", "doubleclick.net", "googlesyndication.com",
            "googleadservices.com", "adservice.google", "facebook.com/tr",
            "facebook.com/plugins", "platform.twitter.com/widgets", "recaptcha",
            "hcaptcha", "challenges.cloudflare.com", "turnstile", "analytics",
            "scorecardresearch.com", "amazon-adsystem.com", "/pagead/", "/ads/"
        ]
        let iframeTags = ExtractorUtils.allMatches("(<iframe\\b[^>]*>)", in: html, options: [.caseInsensitive])
        guard !iframeTags.isEmpty else { return nil }

        let pageHost = pageURL.host?.lowercased()
        for tag in iframeTags {
            let lowTag = tag.lowercased()
            if lowTag.contains("display:none") || lowTag.contains("display: none")
                || lowTag.contains("visibility:hidden") || lowTag.contains("visibility: hidden") {
                continue
            }
            let widthAttr = ExtractorUtils.firstMatch("\\bwidth\\s*=\\s*[\"']?([^\"'\\s>]+)", in: tag, options: [.caseInsensitive])
            let heightAttr = ExtractorUtils.firstMatch("\\bheight\\s*=\\s*[\"']?([^\"'\\s>]+)", in: tag, options: [.caseInsensitive])
            if widthAttr == "0" || heightAttr == "0" || widthAttr == "1" || heightAttr == "1" {
                continue
            }

            let rawSrc = ExtractorUtils.firstMatch("\\b(?:src|data-src)\\s*=\\s*[\"']([^\"']+)[\"']", in: tag, options: [.caseInsensitive])?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawSrc.isEmpty else { continue }
            let lowSrc = rawSrc.lowercased()
            if lowSrc == "about:blank" || lowSrc.hasPrefix("javascript:") || lowSrc.hasPrefix("data:") {
                continue
            }
            if ignoredSubstrings.contains(where: { lowSrc.contains($0) }) {
                continue
            }

            let resolvedURL = URL(string: rawSrc, relativeTo: pageURL)?.absoluteURL
            let iframeHost = resolvedURL?.host?.lowercased()
            let isCrossOrigin = (iframeHost != nil && iframeHost != pageHost)

            let hasFullscreen = lowTag.contains("allowfullscreen")
            let allowAttr = ExtractorUtils.firstMatch("\\ballow\\s*=\\s*[\"']([^\"']+)[\"']", in: tag, options: [.caseInsensitive])?.lowercased() ?? ""
            let hasMediaAllow = allowAttr.contains("autoplay")
                || allowAttr.contains("fullscreen")
                || allowAttr.contains("encrypted-media")
                || allowAttr.contains("picture-in-picture")

            let idClassTitle = [
                ExtractorUtils.firstMatch("\\bid\\s*=\\s*[\"']([^\"']+)[\"']", in: tag, options: [.caseInsensitive]),
                ExtractorUtils.firstMatch("\\bclass\\s*=\\s*[\"']([^\"']+)[\"']", in: tag, options: [.caseInsensitive]),
                ExtractorUtils.firstMatch("\\bname\\s*=\\s*[\"']([^\"']+)[\"']", in: tag, options: [.caseInsensitive]),
                ExtractorUtils.firstMatch("\\btitle\\s*=\\s*[\"']([^\"']+)[\"']", in: tag, options: [.caseInsensitive]),
            ].compactMap { $0?.lowercased() }.joined(separator: " ")

            let hasPlayerMeta = ["player", "video", "embed", "stream", "media"].contains { idClassTitle.contains($0) }
            let lowPath = (resolvedURL?.path ?? lowSrc).lowercased()
            let hasPlayerPath = ["/embed", "/player", "/video", "/stream", "/watch", "/play"].contains { lowPath.contains($0) }
                || (iframeHost?.contains("player") == true)
                || (iframeHost?.contains("embed") == true)

            let parsedW = widthAttr.flatMap { Int($0.replacingOccurrences(of: "px", with: "")) }
            let parsedH = heightAttr.flatMap { Int($0.replacingOccurrences(of: "px", with: "")) }
            let isSizableCrossOrigin = isCrossOrigin && (
                (widthAttr?.contains("%") == true && heightAttr?.contains("%") == true)
                || ((parsedW ?? 0) >= 300 && (parsedH ?? 0) >= 180)
            )

            if hasFullscreen || hasMediaAllow || hasPlayerMeta || hasPlayerPath || isSizableCrossOrigin {
                return "Embedded interactive player iframe detected."
            }
        }
        return nil
    }

    public static func extract(url: URL, client: HTTPClient) async throws -> MediaInfo {
        let (data, resp) = try await client.fetchData(url: url.absoluteString)
        let finalURL = resp.url ?? url
        let ctype = (resp.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let manifestHeaders = client.defaultHeaders.isEmpty ? nil : client.defaultHeaders

        // Direct binary media Content-Type without file extension (excluding HLS audio/mpegurl)
        if !ctype.contains("mpegurl") && !ctype.contains("dash+xml") && (ctype.hasPrefix("video/") || ctype.hasPrefix("audio/")) {
            let isAudio = ctype.hasPrefix("audio/")
            let ext = isAudio ? "m4a" : (ctype.contains("webm") ? "webm" : "mp4")
            return MediaInfo(
                id: finalURL.lastPathComponent.isEmpty ? "media" : finalURL.lastPathComponent,
                title: finalURL.lastPathComponent.isEmpty ? (finalURL.host ?? "Media") : finalURL.lastPathComponent,
                site: finalURL.host ?? "Web",
                webpageURL: finalURL.absoluteString,
                formats: [MediaFormat(id: "direct", url: finalURL.absoluteString, ext: ext, proto: .http, vcodec: isAudio ? "none" : "avc1", acodec: "mp4a", filesize: Int64(data.count))]
            )
        }

        let html = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)

        // Extensionless HLS / DASH manifest detected by Content-Type or body prefix
        if let manifestKind = detectDirectManifestKind(contentType: ctype, body: html) {
            let baseName = finalURL.deletingPathExtension().lastPathComponent
            switch manifestKind {
            case .hls:
                let fmts = try await HLSEngine.extractFormats(client: client, playlistURL: finalURL.absoluteString, headers: manifestHeaders)
                return MediaInfo(
                    id: baseName.isEmpty ? String(abs(finalURL.absoluteString.hashValue)) : baseName,
                    title: baseName.isEmpty ? "HLS Stream" : baseName,
                    site: finalURL.host ?? "HLS",
                    webpageURL: finalURL.absoluteString,
                    isLive: fmts.contains(where: \.isLive),
                    formats: fmts
                )
            case .dash:
                let (fmts, _, isDRM) = try await DASHEngine.extractFormats(client: client, mpdURL: finalURL.absoluteString, headers: manifestHeaders)
                return MediaInfo(
                    id: baseName.isEmpty ? String(abs(finalURL.absoluteString.hashValue)) : baseName,
                    title: baseName.isEmpty ? "DASH Stream" : baseName,
                    site: finalURL.host ?? "DASH",
                    webpageURL: finalURL.absoluteString,
                    isLive: fmts.contains(where: \.isLive),
                    isDRM: isDRM,
                    formats: fmts
                )
            }
        }
        let title = ExtractorUtils.pageTitle(in: html) ?? finalURL.lastPathComponent
        let thumb = ExtractorUtils.metaContent("og:image", in: html) ?? ExtractorUtils.metaContent("twitter:image", in: html)
        let author = ExtractorUtils.metaContent("author", in: html) ?? ExtractorUtils.metaContent("og:site_name", in: html)
        let headers = ["Referer": finalURL.absoluteString]

        // Check embedded YouTube / Rumble iframes first
        if let ytEmbed = ExtractorUtils.firstMatch("(?:youtube\\.com/embed/|youtube-nocookie\\.com/embed/)([A-Za-z0-9_-]{11})", in: html) {
            return try await YouTubeExtractor().extract(url: URL(string: "https://www.youtube.com/watch?v=\(ytEmbed)")!, client: client)
        }
        if let rumbleEmbed = ExtractorUtils.firstMatch("rumble\\.com/embed/(v[a-z0-9]+)", in: html, options: [.caseInsensitive]) {
            return try await RumbleExtractor().extract(url: URL(string: "https://rumble.com/embed/\(rumbleEmbed)")!, client: client)
        }

        var formats: [MediaFormat] = []
        var seenURLs = Set<String>()

        func addCandidate(_ raw: String) async {
            let clean = ExtractorUtils.unescapeJSString(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, !clean.hasPrefix("blob:") else { return }
            guard let resolved = URL(string: clean, relativeTo: finalURL)?.absoluteURL.absoluteString else { return }
            guard seenURLs.insert(resolved).inserted else { return }
            let low = resolved.lowercased()
            if low.contains(".m3u8") {
                if let hls = try? await HLSEngine.extractFormats(client: client, playlistURL: resolved, headers: headers, idPrefix: "hls-\(formats.count)") {
                    formats.append(contentsOf: hls)
                }
            } else if low.contains(".mpd") {
                if let (dash, _, _) = try? await DASHEngine.extractFormats(client: client, mpdURL: resolved, headers: headers, idPrefix: "dash-\(formats.count)") {
                    formats.append(contentsOf: dash)
                }
            } else {
                let isAudio = low.contains(".mp3") || low.contains(".m4a") || low.contains(".opus") || low.contains(".wav")
                let ext = low.contains(".webm") ? "webm" : (low.contains(".mp3") ? "mp3" : (isAudio ? "m4a" : "mp4"))
                formats.append(MediaFormat(
                    id: "web-\(formats.count)",
                    url: resolved,
                    ext: ext,
                    proto: .http,
                    vcodec: isAudio ? "none" : "avc1",
                    acodec: "mp4a",
                    headers: headers
                ))
            }
        }

        // 1. OpenGraph & Twitter media meta tags
        for metaName in ["og:video:secure_url", "og:video:url", "og:video", "twitter:player:stream", "og:audio:secure_url", "og:audio"] {
            if let v = ExtractorUtils.metaContent(metaName, in: html),
               (v.contains(".mp4") || v.contains(".m3u8") || v.contains(".webm") || v.contains(".mp3") || v.contains(".m4a") || metaName.contains("stream")) {
                await addCandidate(v)
            }
        }

        // 2. JSON-LD VideoObject / AudioObject contentUrl & embedUrl
        for ldJSON in ExtractorUtils.allMatches("<script[^>]+type=[\"']application/ld\\+json[\"'][^>]*>([\\s\\S]*?)</script>", in: html, options: [.caseInsensitive]) {
            if let d = ldJSON.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: d) {
                for u in collectJSONLDMediaURLs(obj) {
                    await addCandidate(u)
                }
            }
        }

        // 3. HTML5 <video>, <audio>, <source src="...">
        for src in ExtractorUtils.allMatches("<(?:video|audio|source)[^>]+src=[\"']([^\"']+)[\"']", in: html, options: [.caseInsensitive]) {
            await addCandidate(src)
        }

        // 4. Inline HLS / MP4 URLs in page scripts
        for m3u8 in ExtractorUtils.allMatches("(https?:\\\\?/\\\\?/[^\"'\\s<>]+\\.m3u8(?:\\?[^\"'\\s<>]*)?)", in: html) {
            await addCandidate(m3u8)
        }
        if formats.isEmpty {
            for mp4 in ExtractorUtils.allMatches("(https?:\\\\?/\\\\?/[^\"'\\s<>]+\\.(?:mp4|m4a|webm)(?:\\?[^\"'\\s<>]*)?)", in: html) {
                await addCandidate(mp4)
            }
        }

        guard !formats.isEmpty else {
            let siteName = finalURL.host?.replacingOccurrences(of: "www.", with: "") ?? finalURL.absoluteString
            if let reason = detectInteractivePlayerIframe(in: html, pageURL: finalURL) {
                throw ExtractorError.interactiveBrowserRequired(site: siteName, reason: reason)
            }
            throw ExtractorError.notFound("No downloadable media found at \(finalURL.host ?? finalURL.absoluteString). Open it in uBit's Browser (⌘B) and play the video to capture its stream.")
        }

        return MediaInfo(
            id: String(abs(finalURL.absoluteString.hashValue)),
            title: title,
            site: finalURL.host?.replacingOccurrences(of: "www.", with: "") ?? "Web",
            webpageURL: finalURL.absoluteString,
            author: author,
            thumbnail: thumb,
            isLive: formats.contains(where: \.isLive),
            formats: formats
        )
    }

    private static func collectJSONLDMediaURLs(_ node: Any) -> [String] {
        var out: [String] = []
        if let dict = node as? [String: Any] {
            for k in ["contentUrl", "streamUrl"] {
                if let u = dict[k] as? String { out.append(u) }
            }
            for (_, v) in dict { out.append(contentsOf: collectJSONLDMediaURLs(v)) }
        } else if let arr = node as? [Any] {
            for item in arr { out.append(contentsOf: collectJSONLDMediaURLs(item)) }
        }
        return out
    }
}
