import Foundation
import JavaScriptCore
import CryptoKit

public struct YouTubeExtractor: SiteExtractor {
    public var name: String { "YouTube" }

    public init() {}

    public func matches(url: URL) -> Bool {
        ExtractorUtils.hostMatches(url, domains: ["youtube.com", "youtu.be", "youtube-nocookie.com"])
    }

    public func extract(url: URL, client: HTTPClient) async throws -> MediaInfo {
        try await extract(url: url, client: client, subsOnly: false)
    }

    public func extract(url: URL, client: HTTPClient, subsOnly: Bool) async throws -> MediaInfo {
        let path = url.path
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let qItems = comps?.queryItems ?? []
        let listID = qItems.first(where: { $0.name == "list" })?.value
        let videoID = Self.extractVideoID(from: url)

        if let listID, videoID == nil || path.hasPrefix("/playlist") {
            return try await extractPlaylist(listID: listID, webpageURL: url.absoluteString, client: client)
        }
        if path.hasPrefix("/results"), let q = qItems.first(where: { $0.name == "search_query" })?.value {
            return try await search(query: q, client: client)
        }
        if path.hasPrefix("/hashtag/") {
            let tag = path.replacingOccurrences(of: "/hashtag/", with: "").split(separator: "/").first.map(String.init) ?? ""
            return try await search(query: "#\(tag)", client: client)
        }
        if videoID == nil && (path.hasPrefix("/@") || path.hasPrefix("/channel/") || path.hasPrefix("/c/") || path.hasPrefix("/user/")) {
            return try await extractChannel(url: url, client: client)
        }
        guard let vid = videoID else {
            throw ExtractorError.notFound("Could not find a YouTube video, playlist, or channel at this link.")
        }
        return try await extractVideo(videoID: vid, client: client, subsOnly: subsOnly)
    }

    public static func extractVideoID(from url: URL) -> String? {
        let host = url.host?.lowercased() ?? ""
        let path = url.path
        if host == "youtu.be" || host.hasSuffix(".youtu.be") {
            let seg = path.split(separator: "/").first.map(String.init)
            if let s = seg, s.count == 11 { return s }
        }
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let v = comps.queryItems?.first(where: { $0.name == "v" })?.value, v.count == 11 {
            return v
        }
        for prefix in ["/shorts/", "/embed/", "/live/", "/v/"] {
            if path.hasPrefix(prefix) {
                let rest = String(path.dropFirst(prefix.count)).split(separator: "/").first.map(String.init) ?? ""
                if rest.count == 11 { return rest }
            }
        }
        return nil
    }

    // MARK: - Video Extraction (Multi-Client InnerTube + SAPISIDHASH Auth + JSC Cipher Fallback)

    public struct YTClientProfile: @unchecked Sendable {
        public let label: String
        public let name: String
        public let version: String
        public let clientNameHeader: String
        public let userAgent: String
        public let extraFields: [String: Any]
        public let supportsCookies: Bool
        public let requiresJS: Bool
    }

    /// Primary 2026 client: Apple VisionOS (`VISIONOS` 1.04, ID 101) — matches NewPipeExtractor v0.27.1:
    /// `youtubei.googleapis.com` endpoint, native visionOS UA, `WATCH`/`MOBILE` context, `cpn` nonce, no PO token.
    public static let visionOSProfile = YTClientProfile(
        label: "visionos",
        name: "VISIONOS",
        version: "1.04",
        clientNameHeader: "101",
        userAgent: "com.google.visionos.youtube/1.04(RealityDevice17,1; U; CPU visionOS 26_6_0 like Mac OS X; US)",
        extraFields: [
            "clientScreen": "WATCH",
            "platform": "MOBILE",
            "deviceMake": "Apple",
            "deviceModel": "RealityDevice17,1",
            "osName": "visionOS",
            "osVersion": "26.6.0.23O770",
        ],
        supportsCookies: false,
        requiresJS: false
    )

    private static let androidProfile = YTClientProfile(
        label: "android",
        name: "ANDROID",
        version: "20.10.38",
        clientNameHeader: "3",
        userAgent: "com.google.android.youtube/20.10.38 (Linux; U; Android 15) gzip",
        extraFields: [
            "androidSdkVersion": 35,
        ],
        supportsCookies: false,
        requiresJS: false
    )

    private static let iosProfile = YTClientProfile(
        label: "ios",
        name: "IOS",
        version: "21.26.4",
        clientNameHeader: "5",
        userAgent: "com.google.ios.youtube/21.26.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
        extraFields: [
            "deviceMake": "Apple",
            "deviceModel": "iPhone16,2",
            "osName": "iPhone",
            "osVersion": "18.3.2.22D82",
        ],
        supportsCookies: false,
        requiresJS: false
    )

    /// Signed-in & age-restricted fallback: Samsung Smart TV (`TVHTML5` UKS9800, ID 7) — zero GVS PO token + supports SAPISIDHASH cookies!
    private static let tvSamsungProfile = YTClientProfile(
        label: "tv_samsung",
        name: "TVHTML5",
        version: "5.20260707",
        clientNameHeader: "7",
        userAgent: "Mozilla/5.0 (SMART-TV; Linux; Tizen 2.4.0) AppleWebKit/538.1 (KHTML, like Gecko) Version/2.4.0 TV Safari/538.1",
        extraFields: [
            "deviceMake": "Samsung",
            "deviceModel": "UKS9800",
            "osName": "Tizen",
            "osVersion": "2.4.0",
        ],
        supportsCookies: true,
        requiresJS: true
    )

    private static let webProfile = YTClientProfile(
        label: "web",
        name: "WEB",
        version: "2.20261029.11.00",
        clientNameHeader: "1",
        userAgent: HTTPClient.defaultBrowserUA,
        extraFields: [:],
        supportsCookies: true,
        requiresJS: true
    )

    public struct WatchContext: @unchecked Sendable {
        public var visitorData: String?
        public var jsURL: String?
        public var sts: Int?
        public var playerResponse: [String: Any]?

        public init(visitorData: String? = nil, jsURL: String? = nil, sts: Int? = nil, playerResponse: [String: Any]? = nil) {
            self.visitorData = visitorData
            self.jsURL = jsURL
            self.sts = sts
            self.playerResponse = playerResponse
        }
    }

    private static func isRateLimitError(_ error: Error) -> Bool {
        if case ExtractorError.rateLimited = error { return true }
        if case HTTPError.rateLimited = error { return true }
        if case HTTPError.status(429, _) = error { return true }
        return false
    }

    private static func rateLimitExtractorError(_ error: Error) -> ExtractorError {
        if let e = error as? ExtractorError { return e }
        return ExtractorError.rateLimited(error.localizedDescription)
    }

    public static func isXPECaptionURL(_ rawURL: String) -> Bool {
        if let comps = URLComponents(string: rawURL), let items = comps.queryItems {
            for item in items where item.name == "exp" {
                let parts = (item.value ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if parts.contains("xpe") { return true }
            }
            return false
        }
        return rawURL.contains("exp=xpe")
    }

    public static func parseCaptionTracks(from source: [String: Any]?) -> [SubtitleTrack] {
        guard let tracklist = ((source?["captions"] as? [String: Any])?["playerCaptionsTracklistRenderer"] as? [String: Any])?["captionTracks"] as? [[String: Any]] else {
            return []
        }
        var out: [SubtitleTrack] = []
        for ct in tracklist {
            guard let base = ct["baseUrl"] as? String,
                  let lang = ct["languageCode"] as? String else { continue }
            let isAuto = (ct["kind"] as? String) == "asr"
            let nameObj = ct["name"] as? [String: Any]
            let dispName = (nameObj?["simpleText"] as? String)
                ?? (((nameObj?["runs"] as? [[String: Any]])?.first)?["text"] as? String)
                ?? lang
            let vttURL = base.contains("fmt=") ? base : (base + "&fmt=vtt")
            out.append(SubtitleTrack(lang: lang, name: dispName, url: vttURL, ext: "vtt", isAutoGenerated: isAuto))
        }
        return out
    }

    /// Merges subtitle lists across multiple responses per `(language, isAutoGenerated)`:
    /// preserves earlier valid (non-`exp=xpe`) tracks, upgrades any `exp=xpe` track when a
    /// non-`exp=xpe` replacement arrives, and appends newly discovered tracks.
    public static func mergeCaptionTracks(_ lists: [[SubtitleTrack]]) -> [SubtitleTrack] {
        struct TrackKey: Hashable {
            let lang: String
            let isAuto: Bool
        }
        var orderedKeys: [TrackKey] = []
        var byKey: [TrackKey: SubtitleTrack] = [:]
        for tracks in lists {
            for t in tracks {
                let key = TrackKey(lang: t.lang.lowercased(), isAuto: t.isAutoGenerated)
                if let existing = byKey[key] {
                    if isXPECaptionURL(existing.url) && !isXPECaptionURL(t.url) {
                        byKey[key] = t
                    }
                } else {
                    orderedKeys.append(key)
                    byKey[key] = t
                }
            }
        }
        return orderedKeys.compactMap { byKey[$0] }
    }

    private func fetchWatchContext(videoID: String, client: HTTPClient, cachedVisitor: String? = nil, skipSWFallback: Bool = false) async throws -> WatchContext {
        var ctx = WatchContext()
        ctx.visitorData = cachedVisitor
        do {
            let (html, _) = try await client.fetchText(
                url: "https://www.youtube.com/watch?v=\(videoID)&bpctr=9999999999&has_verified=1",
                headers: ["Accept-Language": "en-US,en;q=0.9"]
            )
            ctx.visitorData = ExtractorUtils.firstMatch("\"VISITOR_DATA\"\\s*:\\s*\"([^\"]+)\"", in: html)
            if let jsRel = ExtractorUtils.firstMatch("\"jsUrl\"\\s*:\\s*\"([^\"]+base\\.js)\"", in: html) {
                ctx.jsURL = jsRel.hasPrefix("http") ? jsRel : "https://www.youtube.com\(jsRel)"
            }
            ctx.sts = ExtractorUtils.firstMatch("\"signatureTimestamp\"\\s*:\\s*(\\d+)", in: html).flatMap(Int.init)
            if let ipr = ExtractorUtils.extractJSONAfter("var ytInitialPlayerResponse =", in: html) as? [String: Any] {
                ctx.playerResponse = ipr
            }
        } catch {
            if Self.isRateLimitError(error) {
                throw Self.rateLimitExtractorError(error)
            }
        }
        if !skipSWFallback && ctx.visitorData == nil {
            do {
                if let vd = try await fetchVisitorIdFromInnertube(client: client), !vd.isEmpty {
                    ctx.visitorData = vd
                }
            } catch {
                if Self.isRateLimitError(error) {
                    throw Self.rateLimitExtractorError(error)
                }
            }
        }
        if !skipSWFallback && ctx.visitorData == nil {
            do {
                let (sw, _) = try await client.fetchText(url: "https://www.youtube.com/sw.js_data", includeCookies: false)
                ctx.visitorData = ExtractorUtils.firstMatch("\"(Cgt[A-Za-z0-9_-]{10,})\"", in: sw)
            } catch {
                if Self.isRateLimitError(error) {
                    throw Self.rateLimitExtractorError(error)
                }
            }
        }
        if let cachedVisitor, !cachedVisitor.isEmpty { ctx.visitorData = cachedVisitor }
        return ctx
    }

    /// Verifies that YouTube's GVS CDN actually serves bytes near the END of the stream (catching >1.5MB PO-token 403 traps).
    private func verifyTailRangePlayable(url: String, contentLength: Int64?, userAgent: String, client: HTTPClient) async throws -> Bool {
        let clen = contentLength ?? 0
        let probeStart = clen > 131_072 ? (clen - 4096) : 0
        let probeEnd = clen > 131_072 ? (clen - 1) : 2047
        do {
            let chunk = try await client.fetchRangeBytes(
                url: url,
                range: ByteRange(start: probeStart, end: probeEnd),
                headers: ["User-Agent": userAgent]
            )
            return !chunk.isEmpty
        } catch {
            if Self.isRateLimitError(error) {
                throw Self.rateLimitExtractorError(error)
            }
            return false
        }
    }

    private func extractVideo(videoID: String, client: HTTPClient, subsOnly: Bool = false) async throws -> MediaInfo {
        let session = YouTubeSessionStore.load(from: AppPaths.appSupportDir)

        func attempt(cachedVisitor: String?) async throws -> MediaInfo {
            try await Self.extractVideoWithDeps(
                videoID: videoID,
                subsOnly: subsOnly,
                fetchWatch: {
                    do {
                        return try await self.fetchWatchContext(
                            videoID: videoID,
                            client: client,
                            cachedVisitor: cachedVisitor,
                            skipSWFallback: subsOnly
                        )
                    } catch {
                        if Self.isRateLimitError(error) {
                            var fallback = WatchContext()
                            fallback.visitorData = cachedVisitor
                            return fallback
                        }
                        throw error
                    }
                },
                callPlayer: { profile, visitorData, sts in
                    try await self.callPlayer(videoID: videoID, profile: profile, visitorData: visitorData, sts: sts, client: client)
                },
                loadSolver: { jsURL in
                    try? await self.loadPlayerCipherSolver(videoID: videoID, knownJSURL: jsURL, client: client)
                },
                verifyTail: { url, clen, ua in
                    try await self.verifyTailRangePlayable(url: url, contentLength: clen, userAgent: ua, client: client)
                },
                extractHLS: { manifestURL, ua in
                    try await HLSEngine.extractFormats(client: client, playlistURL: manifestURL, headers: ["User-Agent": ua], idPrefix: "hls")
                },
                sleepMs: { ms in
                    try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                },
                preferredClient: session.lastClient.isEmpty ? nil : session.lastClient,
                onChosenClient: { name, usedVisitor in
                    var updated = session
                    updated.lastClient = name
                    if let usedVisitor, !usedVisitor.isEmpty {
                        updated.visitorData = usedVisitor
                    } else if cachedVisitor == nil {
                        updated.visitorData = ""
                    }
                    YouTubeSessionStore.save(updated, to: AppPaths.appSupportDir)
                }
            )
        }

        let cachedVisitor = session.visitorData.isEmpty ? nil : session.visitorData
        do {
            return try await attempt(cachedVisitor: cachedVisitor)
        } catch let firstError {
            guard cachedVisitor != nil, !Self.isRateLimitError(firstError) else { throw firstError }
            do {
                return try await attempt(cachedVisitor: nil)
            } catch {
                throw firstError
            }
        }
    }

    public static func extractVideoWithDeps(
        videoID: String,
        subsOnly: Bool = false,
        fetchWatch: () async throws -> WatchContext,
        callPlayer: (YTClientProfile, String?, Int?) async throws -> [String: Any],
        loadSolver: (String?) async -> AnyObject? = { _ in nil },
        verifyTail: (String, Int64?, String) async throws -> Bool,
        extractHLS: (String, String) async throws -> [MediaFormat],
        sleepMs: (Int) async -> Void = { _ in },
        preferredClient: String? = nil,
        onChosenClient: ((String, String?) -> Void)? = nil
    ) async throws -> MediaInfo {
        let watchCtx: WatchContext
        do {
            watchCtx = try await fetchWatch()
        } catch {
            if isRateLimitError(error) { throw rateLimitExtractorError(error) }
            watchCtx = WatchContext()
        }

        // Fast path for `--subs-only`: never fetch media bytes, JS cipher bundles, or HLS manifests.
        if subsOnly {
            var captionLists: [[SubtitleTrack]] = []
            if let wp = watchCtx.playerResponse {
                let ws = parseCaptionTracks(from: wp)
                if !ws.isEmpty { captionLists.append(ws) }
            }
            var mergedSubs = mergeCaptionTracks(captionLists)
            var iosResp: [String: Any]?
            let needsIOS = watchCtx.playerResponse == nil
                || mergedSubs.isEmpty
                || mergedSubs.contains(where: { isXPECaptionURL($0.url) })
            if needsIOS {
                do {
                    let resp = try await callPlayer(Self.iosProfile, watchCtx.visitorData, nil)
                    iosResp = resp
                    let iosSubs = parseCaptionTracks(from: resp)
                    if !iosSubs.isEmpty {
                        captionLists.append(iosSubs)
                        mergedSubs = mergeCaptionTracks(captionLists)
                    }
                } catch {
                    if isRateLimitError(error) { throw rateLimitExtractorError(error) }
                }
            }

            let metaResp = watchCtx.playerResponse ?? iosResp
            guard let resp = metaResp else {
                throw ExtractorError.notFound("YouTube player request failed for \(videoID).")
            }
            let details = (resp["videoDetails"] as? [String: Any])
                ?? (iosResp?["videoDetails"] as? [String: Any])
                ?? [:]
            let micro = ((watchCtx.playerResponse?["microformat"] ?? resp["microformat"] ?? iosResp?["microformat"]) as? [String: Any])?["playerMicroformatRenderer"] as? [String: Any]
            let title = (details["title"] as? String) ?? videoID
            let author = (details["author"] as? String)
            let description = (details["shortDescription"] as? String) ?? ((micro?["description"] as? [String: Any])?["simpleText"] as? String)
            let duration = (details["lengthSeconds"] as? String).flatMap(Double.init)
            let uploadDate = ((micro?["publishDate"] as? String) ?? (micro?["uploadDate"] as? String)).map { String($0.prefix(10)) }
            let thumb = "https://i.ytimg.com/vi/\(videoID)/maxresdefault.jpg"

            if mergedSubs.isEmpty {
                throw ExtractorError.notFound("No matching subtitles available for YouTube video \(videoID).")
            }
            let chapters = SponsorAndSubtitles.chaptersFromDescription(description, totalDuration: duration)
            return MediaInfo(
                id: videoID,
                title: title,
                site: "YouTube",
                webpageURL: "https://www.youtube.com/watch?v=\(videoID)",
                author: author,
                uploadDate: uploadDate,
                description: description,
                duration: duration,
                thumbnail: thumb,
                isLive: false,
                formats: [],
                subtitles: mergedSubs,
                chapters: chapters
            )
        }

        // Honor YouTube pre-roll ad slot wait if requested (avoids transient 403 before stream activation)
        if let adSlots = watchCtx.playerResponse?["adSlots"] as? [Any], !adSlots.isEmpty,
           let adJSON = try? JSONSerialization.data(withJSONObject: adSlots),
           let adStr = String(data: adJSON, encoding: .utf8),
           let skipMsStr = ExtractorUtils.firstMatch("\"skipOffsetMilliseconds\"\\s*:\\s*\"?(\\d+)\"?", in: adStr),
           let skipMs = Int(skipMsStr), skipMs > 0 {
            await sleepMs(min(4000, skipMs))
        }

        var usedVisitor = watchCtx.visitorData
        var candidateProfiles: [YTClientProfile] = [
            Self.visionOSProfile,
            Self.androidProfile,
            Self.iosProfile,
            Self.tvSamsungProfile,
            Self.webProfile,
        ]
        if let preferredClient,
           let index = candidateProfiles.firstIndex(where: { $0.name == preferredClient }) {
            let preferred = candidateProfiles.remove(at: index)
            candidateProfiles.insert(preferred, at: 0)
        }

        var chosenResp: [String: Any]?
        var fallbackResp: [String: Any]?
        var fallbackMicro: [String: Any]?
        var chosenFormats: [MediaFormat] = []
        var chosenClientLabel: String?
        var chosenHLSManifest: String? = (watchCtx.playerResponse?["streamingData"] as? [String: Any])?["hlsManifestUrl"] as? String
        var chosenHLSUA: String = Self.visionOSProfile.userAgent
        var detectedLive = ((watchCtx.playerResponse?["videoDetails"] as? [String: Any])?["isLiveContent"] as? Bool == true) &&
            (((watchCtx.playerResponse?["videoDetails"] as? [String: Any])?["isLive"] as? Bool == true) ||
             ((watchCtx.playerResponse?["videoDetails"] as? [String: Any])?["lengthSeconds"] as? String).flatMap(Double.init) == 0)
        var cachedSolver: JSPlayerCipherSolver?
        var loadedSolver = false
        var lastReason: String?
        var iosTried = false
        var captionLists: [[SubtitleTrack]] = []
        if let wp = watchCtx.playerResponse {
            let ws = parseCaptionTracks(from: wp)
            if !ws.isEmpty { captionLists.append(ws) }
        }

        for profile in candidateProfiles {
            if profile.name == "IOS" { iosTried = true }
            let resp: [String: Any]
            do {
                resp = try await callPlayer(profile, usedVisitor, profile.requiresJS ? watchCtx.sts : nil)
            } catch {
                if isRateLimitError(error) {
                    throw rateLimitExtractorError(error)
                }
                continue
            }

            if let rv = (resp["responseContext"] as? [String: Any])?["visitorData"] as? String, !rv.isEmpty {
                usedVisitor = rv
            }
            let respCaps = parseCaptionTracks(from: resp)
            if !respCaps.isEmpty {
                captionLists.append(respCaps)
            }

            if let m = (resp["microformat"] as? [String: Any])?["playerMicroformatRenderer"] as? [String: Any], fallbackMicro == nil {
                fallbackMicro = m
            }
            let pStatus = (resp["playabilityStatus"] as? [String: Any])?["status"] as? String ?? ""
            if pStatus == "OK" && resp["videoDetails"] != nil && fallbackResp == nil {
                fallbackResp = resp
            }
            if pStatus != "OK" && resp["streamingData"] == nil {
                if let r = (resp["playabilityStatus"] as? [String: Any])?["reason"] as? String {
                    lastReason = r
                }
                continue
            }
            if let rvd = resp["videoDetails"] as? [String: Any],
               rvd["isLiveContent"] as? Bool == true,
               (rvd["isLive"] as? Bool == true || (rvd["lengthSeconds"] as? String).flatMap(Double.init) == 0) {
                detectedLive = true
            }
            guard let sd = resp["streamingData"] as? [String: Any] else { continue }

            if let hlsM = sd["hlsManifestUrl"] as? String, !hlsM.isEmpty {
                chosenHLSManifest = hlsM
                chosenHLSUA = profile.userAgent
            }
            if detectedLive, chosenHLSManifest != nil {
                chosenResp = resp
                chosenClientLabel = profile.name
                break
            }

            let rawFmts = ((sd["formats"] as? [[String: Any]]) ?? []) + ((sd["adaptiveFormats"] as? [[String: Any]]) ?? [])
            let hasCipher = rawFmts.contains { $0["url"] == nil && ($0["signatureCipher"] != nil || $0["cipher"] != nil) }
            let needsJS = hasCipher || (profile.requiresJS && !rawFmts.isEmpty)

            if needsJS && !loadedSolver {
                loadedSolver = true
                cachedSolver = await loadSolver(watchCtx.jsURL) as? JSPlayerCipherSolver
            }

            var parsed: [MediaFormat] = []
            let respCPN = resp["_ubitCpn"] as? String
            for f in rawFmts {
                guard let itag = f["itag"] as? Int else { continue }
                var streamURL = f["url"] as? String
                if streamURL == nil, let cipherStr = (f["signatureCipher"] as? String) ?? (f["cipher"] as? String),
                   let solver = cachedSolver {
                    streamURL = solver.resolveCipher(cipherStr)
                }
                guard var finalStreamURL = streamURL, !finalStreamURL.isEmpty else { continue }
                if let solver = cachedSolver {
                    finalStreamURL = solver.transformNParam(in: finalStreamURL)
                }
                if let respCPN, !respCPN.isEmpty {
                    finalStreamURL = Self.appendCPN(finalStreamURL, cpn: respCPN)
                }

                let mime = (f["mimeType"] as? String) ?? "video/mp4"
                let (ext, vcodec, acodec) = Self.parseYouTubeMime(mime)
                let width = f["width"] as? Int
                let height = f["height"] as? Int
                let fps = (f["fps"] as? Double) ?? (f["fps"] as? Int).map(Double.init)
                let bitrate = (f["averageBitrate"] as? Int64) ?? (f["bitrate"] as? Int64) ?? (f["bitrate"] as? Int).map(Int64.init)
                let clen = (f["contentLength"] as? String).flatMap(Int64.init)
                let qLabel = (f["qualityLabel"] as? String)

                var initR: ByteRange?
                if let ir = f["initRange"] as? [String: Any],
                   let s = (ir["start"] as? String).flatMap(Int64.init),
                   let e = (ir["end"] as? String).flatMap(Int64.init) {
                    initR = ByteRange(start: s, end: e)
                }
                var idxR: ByteRange?
                if let xr = f["indexRange"] as? [String: Any],
                   let s = (xr["start"] as? String).flatMap(Int64.init),
                   let e = (xr["end"] as? String).flatMap(Int64.init) {
                    idxR = ByteRange(start: s, end: e)
                }

                let audioTrackObj = f["audioTrack"] as? [String: Any]
                let trackId = audioTrackObj?["id"] as? String
                let trackName = audioTrackObj?["displayName"] as? String
                let audioIsDefault = audioTrackObj?["audioIsDefault"] as? Bool
                let lang = (f["language"] as? String) ?? trackId?.split(separator: ".").first.map(String.init)
                let lowId = (trackId ?? "").lowercased()
                let lowName = (trackName ?? "").lowercased()
                let lowLang = (lang ?? "").lowercased()
                let isDubOrDesc = lowName.range(of: #"\b(dubbed|descriptive)\b"#, options: .regularExpression) != nil
                let isOrig = !isDubOrDesc && (
                    lowId.hasSuffix(".4") ||
                    lowName.range(of: #"\b(original|orig)\b"#, options: .regularExpression) != nil ||
                    lowLang.contains("orig")
                )

                parsed.append(MediaFormat(
                    id: String(itag),
                    url: finalStreamURL,
                    ext: ext,
                    proto: .http,
                    vcodec: vcodec,
                    acodec: acodec,
                    width: width,
                    height: height,
                    fps: fps,
                    bitrate: bitrate,
                    filesize: clen,
                    audioSampleRate: (f["audioSampleRate"] as? String).flatMap(Int.init),
                    qualityLabel: qLabel,
                    headers: ["User-Agent": profile.userAgent],
                    initRange: initR,
                    indexRange: idxR,
                    language: lang,
                    audioTrackId: trackId,
                    audioTrackName: trackName,
                    audioIsDefault: audioIsDefault,
                    isOriginal: isOrig ? true : nil
                ))
            }

            // Pre-flight tail-range probe to reject partial-preview GVS PO-token 403 streams BEFORE downloading!
            if let probeTarget = parsed.first(where: { ($0.filesize ?? 0) > 2_000_000 }) ?? parsed.first {
                let playable: Bool
                do {
                    playable = try await verifyTail(probeTarget.url, probeTarget.filesize, profile.userAgent)
                } catch {
                    if isRateLimitError(error) { throw rateLimitExtractorError(error) }
                    playable = false
                }
                if playable {
                    chosenResp = resp
                    chosenFormats = parsed
                    chosenClientLabel = profile.name
                    break
                }
            } else if sd["hlsManifestUrl"] != nil {
                chosenResp = resp
                chosenClientLabel = profile.name
                break
            }
        }

        let metaResp = chosenResp ?? watchCtx.playerResponse ?? fallbackResp
        guard let resp = metaResp else {
            throw ExtractorError.notFound("YouTube player request failed for \(videoID).")
        }

        let details = (resp["videoDetails"] as? [String: Any])
            ?? (watchCtx.playerResponse?["videoDetails"] as? [String: Any])
            ?? (fallbackResp?["videoDetails"] as? [String: Any])
            ?? [:]
        let micro = ((watchCtx.playerResponse?["microformat"] ?? resp["microformat"]) as? [String: Any])?["playerMicroformatRenderer"] as? [String: Any]
            ?? fallbackMicro

        let title = (details["title"] as? String) ?? videoID
        let author = (details["author"] as? String)
        let description = (details["shortDescription"] as? String) ?? ((micro?["description"] as? [String: Any])?["simpleText"] as? String)
        let duration = (details["lengthSeconds"] as? String).flatMap(Double.init)
        let isLive = detectedLive || ((details["isLiveContent"] as? Bool == true) && ((details["isLive"] as? Bool == true) || duration == 0))
        let uploadDate = ((micro?["publishDate"] as? String) ?? (micro?["uploadDate"] as? String)).map { String($0.prefix(10)) }
        let thumb = "https://i.ytimg.com/vi/\(videoID)/maxresdefault.jpg"

        var formats: [MediaFormat] = []
        if isLive, let hlsManifest = chosenHLSManifest {
            do {
                let hlsFmts = try await extractHLS(hlsManifest, chosenHLSUA)
                for var hf in hlsFmts {
                    hf.isLive = true
                    formats.append(hf)
                }
            } catch {
                if isRateLimitError(error) { throw rateLimitExtractorError(error) }
            }
            if formats.isEmpty { formats = chosenFormats }
        } else {
            formats = chosenFormats
            if formats.isEmpty, let hlsManifest = chosenHLSManifest {
                do {
                    let hlsFmts = try await extractHLS(hlsManifest, chosenHLSUA)
                    for var hf in hlsFmts {
                        hf.isLive = isLive
                        formats.append(hf)
                    }
                } catch {
                    if isRateLimitError(error) { throw rateLimitExtractorError(error) }
                }
            }
        }

        // Merge captions from all already-fetched responses, preserving earlier valid tracks
        // and only querying IOS once if any language still needs a non-xpe fallback (or none found).
        var subtitles = mergeCaptionTracks(captionLists)
        if !iosTried && (subtitles.isEmpty || subtitles.contains(where: { isXPECaptionURL($0.url) })) {
            iosTried = true
            do {
                let iosResp = try await callPlayer(Self.iosProfile, usedVisitor, nil)
                let iosSubs = parseCaptionTracks(from: iosResp)
                if !iosSubs.isEmpty {
                    captionLists.append(iosSubs)
                    subtitles = mergeCaptionTracks(captionLists)
                }
            } catch {
                if isRateLimitError(error) { throw rateLimitExtractorError(error) }
            }
        }

        if formats.isEmpty && subtitles.isEmpty {
            if let r = lastReason, r.lowercased().contains("sign in") {
                throw ExtractorError.loginRequired("YouTube")
            }
            throw ExtractorError.notFound("YouTube: \(lastReason ?? "No playable non-DRM streams returned")")
        }

        let chapters = SponsorAndSubtitles.chaptersFromDescription(description, totalDuration: duration)
        if let chosenClient = chosenClientLabel {
            onChosenClient?(chosenClient, usedVisitor)
        }

        return MediaInfo(
            id: videoID,
            title: title,
            site: "YouTube",
            webpageURL: "https://www.youtube.com/watch?v=\(videoID)",
            author: author,
            uploadDate: uploadDate,
            description: description,
            duration: duration,
            thumbnail: thumb,
            isLive: isLive,
            formats: formats,
            subtitles: subtitles,
            chapters: chapters
        )
    }

    public struct PlayerRequestSpec: @unchecked Sendable {
        public let url: String
        public let headers: [String: String]
        public let body: [String: Any]
        public let cpn: String
    }

    private static let nonceAlphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

    public static func generateNonce(length: Int) -> String {
        guard length > 0 else { return "" }
        var out = String()
        out.reserveCapacity(length)
        for _ in 0..<length {
            out.append(nonceAlphabet[Int.random(in: 0..<nonceAlphabet.count)])
        }
        return out
    }

    public static func appendCPN(_ rawURL: String, cpn: String) -> String {
        guard !cpn.isEmpty else { return rawURL }
        if rawURL.contains("?cpn=") || rawURL.contains("&cpn=") {
            return rawURL
        }
        return rawURL + (rawURL.contains("?") ? "&cpn=" : "?cpn=") + cpn
    }

    public static func buildPlayerRequest(
        videoID: String,
        profile: YTClientProfile,
        visitorData: String?,
        sts: Int?,
        cpn: String? = nil,
        tParam: String? = nil
    ) -> PlayerRequestSpec {
        let isVisionOS = profile.name == "VISIONOS"
        let activeCPN = (cpn?.isEmpty == false) ? cpn! : generateNonce(length: 16)
        let activeT = (tParam?.isEmpty == false) ? tParam! : generateNonce(length: 12)

        var clientDict: [String: Any] = [
            "clientName": profile.name,
            "clientVersion": profile.version,
            "hl": "en",
            "gl": "US",
        ]
        if isVisionOS {
            clientDict["utcOffsetMinutes"] = 0
        } else {
            clientDict["userAgent"] = profile.userAgent
        }
        if let visitorData, !visitorData.isEmpty {
            clientDict["visitorData"] = visitorData
        }
        for (k, v) in profile.extraFields { clientDict[k] = v }

        var context: [String: Any] = ["client": clientDict]
        if isVisionOS {
            context["request"] = [
                "internalExperimentFlags": [] as [Any],
                "useSsl": true,
            ]
            context["user"] = [
                "lockedSafetyMode": false,
            ]
        }

        var bodyObj: [String: Any] = [
            "videoId": videoID,
            "context": context,
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]
        if isVisionOS {
            bodyObj["cpn"] = activeCPN
        }
        if let sts {
            bodyObj["playbackContext"] = [
                "contentPlaybackContext": [
                    "signatureTimestamp": sts,
                    "html5Preference": "HTML5_PREF_WANTS",
                ]
            ]
        }

        var headers: [String: String]
        let url: String
        if isVisionOS {
            headers = [
                "Content-Type": "application/json",
                "User-Agent": profile.userAgent,
                "X-Goog-Api-Format-Version": "2",
            ]
            url = "https://youtubei.googleapis.com/youtubei/v1/player?prettyPrint=false&t=\(activeT)&id=\(videoID)"
        } else {
            headers = [
                "Content-Type": "application/json",
                "User-Agent": profile.userAgent,
                "X-YouTube-Client-Name": profile.clientNameHeader,
                "X-YouTube-Client-Version": profile.version,
                "Origin": "https://www.youtube.com",
            ]
            if let visitorData, !visitorData.isEmpty {
                headers["X-Goog-Visitor-Id"] = visitorData
            }
            url = "https://www.youtube.com/youtubei/v1/player?prettyPrint=false"
        }

        return PlayerRequestSpec(url: url, headers: headers, body: bodyObj, cpn: activeCPN)
    }

    private func fetchVisitorIdFromInnertube(client: HTTPClient) async throws -> String? {
        let profile = Self.visionOSProfile
        var clientDict: [String: Any] = [
            "clientName": profile.name,
            "clientVersion": profile.version,
            "hl": "en",
            "gl": "US",
            "utcOffsetMinutes": 0,
        ]
        for (k, v) in profile.extraFields { clientDict[k] = v }
        let bodyObj: [String: Any] = [
            "context": [
                "client": clientDict,
                "request": [
                    "internalExperimentFlags": [] as [Any],
                    "useSsl": true,
                ],
                "user": [
                    "lockedSafetyMode": false,
                ],
            ]
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: bodyObj)
        let headers: [String: String] = [
            "Content-Type": "application/json",
            "User-Agent": profile.userAgent,
            "X-Goog-Api-Format-Version": "2",
        ]
        let json = try await client.fetchJSON(
            url: "https://www.youtube.com/youtubei/v1/visitor_id?prettyPrint=false",
            method: "POST",
            headers: headers,
            body: bodyData,
            includeCookies: false
        )
        let dict = json as? [String: Any]
        return (dict?["responseContext"] as? [String: Any])?["visitorData"] as? String
    }

    private func callPlayer(
        videoID: String,
        profile: YTClientProfile,
        visitorData: String?,
        sts: Int?,
        client: HTTPClient
    ) async throws -> [String: Any] {
        var activeVisitor = visitorData
        if profile.name == "VISIONOS", (activeVisitor ?? "").isEmpty {
            if let fetched = try? await fetchVisitorIdFromInnertube(client: client), !fetched.isEmpty {
                activeVisitor = fetched
            }
        }
        let spec = Self.buildPlayerRequest(
            videoID: videoID,
            profile: profile,
            visitorData: activeVisitor,
            sts: sts
        )
        let bodyData = try JSONSerialization.data(withJSONObject: spec.body)
        var headers = spec.headers

        if profile.supportsCookies,
           let sapisid = client.cookies.cookieValue(named: "SAPISID", forDomain: "youtube.com")
                ?? client.cookies.cookieValue(named: "__Secure-3PAPISID", forDomain: "youtube.com") {
            let ts = Int(Date().timeIntervalSince1970)
            let input = "\(ts) \(sapisid) https://www.youtube.com"
            let sha1 = Insecure.SHA1.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
            headers["Authorization"] = "SAPISIDHASH \(ts)_\(sha1)"
            headers["X-Origin"] = "https://www.youtube.com"
        }

        let json = try await client.fetchJSON(
            url: spec.url,
            method: "POST",
            headers: headers,
            body: bodyData,
            includeCookies: profile.supportsCookies
        )
        var out = (json as? [String: Any]) ?? [:]
        if profile.name == "VISIONOS" {
            out["_ubitCpn"] = spec.cpn
        }
        return out
    }

    private static func parseYouTubeMime(_ mime: String) -> (ext: String, vcodec: String?, acodec: String?) {
        // e.g. video/mp4; codecs="avc1.64002A, mp4a.40.2" or audio/mp4; codecs="mp4a.40.2"
        let mainPart = mime.split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces).lowercased() } ?? "video/mp4"
        let isAudioOnly = mainPart.hasPrefix("audio/")
        let isWebM = mainPart.contains("webm")
        let ext = isWebM ? "webm" : (isAudioOnly ? "m4a" : "mp4")

        let codecsStr = ExtractorUtils.firstMatch("codecs=\"([^\"]+)\"", in: mime) ?? ""
        let codecs = codecsStr.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }

        if isAudioOnly {
            return (ext, "none", codecs.first ?? (isWebM ? "opus" : "mp4a.40.2"))
        }
        if codecs.count >= 2 {
            return (ext, codecs[0], codecs[1])
        }
        return (ext, codecs.first ?? "avc1", "none")
    }

    // MARK: - Playlists, Channels & Search (InnerTube `browse` & `search` with Continuation Tokens)

    private func extractPlaylist(listID: String, webpageURL: String, client: HTTPClient) async throws -> MediaInfo {
        let browseID = listID.hasPrefix("VL") ? listID : "VL\(listID)"
        let resp = try await callInnerTube(endpoint: "browse", payload: ["browseId": browseID], client: client)

        let title = Self.findString(in: resp, keys: ["title"]) ?? "Playlist \(listID)"
        var entries: [PlaylistEntry] = []
        var continuation: String?
        Self.collectPlaylistItems(in: resp, entries: &entries, continuation: &continuation)

        // Follow continuation pages (no 100-video cap!)
        var pageCount = 0
        while let cont = continuation, pageCount < 25 {
            continuation = nil
            pageCount += 1
            if let nextResp = try? await callInnerTube(endpoint: "browse", payload: ["continuation": cont], client: client) {
                Self.collectPlaylistItems(in: nextResp, entries: &entries, continuation: &continuation)
            }
        }

        guard !entries.isEmpty else {
            throw ExtractorError.notFound("This YouTube playlist is empty or private.")
        }

        return MediaInfo(
            id: listID,
            title: title,
            site: "YouTube",
            webpageURL: webpageURL,
            thumbnail: entries.first?.thumbnail,
            entries: entries
        )
    }

    private func extractChannel(url: URL, client: HTTPClient) async throws -> MediaInfo {
        let (html, _) = try await client.fetchText(url: url.absoluteString)
        guard let initialData = ExtractorUtils.extractJSONAfter("var ytInitialData =", in: html)
                ?? ExtractorUtils.extractJSONAfter("ytInitialData =", in: html) else {
            throw ExtractorError.notFound("Could not read YouTube channel page.")
        }
        let channelTitle = ExtractorUtils.metaContent("og:title", in: html) ?? url.lastPathComponent
        let channelID = ExtractorUtils.firstMatch("\"externalId\":\"(UC[A-Za-z0-9_-]{22})\"", in: html)
            ?? ExtractorUtils.firstMatch("\"channelId\":\"(UC[A-Za-z0-9_-]{22})\"", in: html)
            ?? url.lastPathComponent

        // Convert channel ID UC... -> uploads playlist UU... for complete video feed!
        if channelID.hasPrefix("UC") && channelID.count == 24 {
            let uploadsList = "UU" + channelID.dropFirst(2)
            if var pl = try? await extractPlaylist(listID: uploadsList, webpageURL: url.absoluteString, client: client), !pl.entries.isEmpty {
                pl.title = channelTitle
                pl.id = channelID
                return pl
            }
        }

        var entries: [PlaylistEntry] = []
        var cont: String?
        Self.collectPlaylistItems(in: initialData, entries: &entries, continuation: &cont)
        return MediaInfo(
            id: channelID,
            title: channelTitle,
            site: "YouTube",
            webpageURL: url.absoluteString,
            thumbnail: entries.first?.thumbnail,
            entries: entries
        )
    }

    public func search(query: String, client: HTTPClient) async throws -> MediaInfo {
        let resp = try await callInnerTube(endpoint: "search", payload: ["query": query], client: client)
        var entries: [PlaylistEntry] = []
        var cont: String?
        Self.collectPlaylistItems(in: resp, entries: &entries, continuation: &cont)
        guard !entries.isEmpty else {
            throw ExtractorError.notFound("No YouTube results found for '\(query)'.")
        }
        return MediaInfo(
            id: "search-\(abs(query.hashValue))",
            title: "Search: \(query)",
            site: "YouTube",
            webpageURL: "https://www.youtube.com/results?search_query=\(query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query)",
            thumbnail: entries.first?.thumbnail,
            entries: entries
        )
    }

    private func callInnerTube(endpoint: String, payload: [String: Any], client: HTTPClient) async throws -> Any {
        var body: [String: Any] = [
            "context": [
                "client": [
                    "clientName": "WEB",
                    "clientVersion": Self.webProfile.version,
                    "hl": "en",
                    "gl": "US",
                ]
            ]
        ]
        for (k, v) in payload { body[k] = v }
        let data = try JSONSerialization.data(withJSONObject: body)
        return try await client.fetchJSON(
            url: "https://www.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false",
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "Origin": "https://www.youtube.com",
            ],
            body: data
        )
    }

    private static func findString(in obj: Any, keys: Set<String>) -> String? {
        if let dict = obj as? [String: Any] {
            if let meta = dict["playlistMetadataRenderer"] as? [String: Any], let t = meta["title"] as? String {
                return t
            }
            for k in keys {
                if let s = dict[k] as? String, !s.isEmpty { return s }
            }
            for (_, v) in dict {
                if let r = findString(in: v, keys: keys) { return r }
            }
        } else if let arr = obj as? [Any] {
            for item in arr {
                if let r = findString(in: item, keys: keys) { return r }
            }
        }
        return nil
    }

    private static func collectPlaylistItems(in node: Any, entries: inout [PlaylistEntry], continuation: inout String?) {
        if let dict = node as? [String: Any] {
            if let vr = (dict["playlistVideoRenderer"] as? [String: Any]) ?? (dict["videoRenderer"] as? [String: Any]) ?? (dict["reelItemRenderer"] as? [String: Any]) {
                if let vid = vr["videoId"] as? String, !entries.contains(where: { $0.id == vid }) {
                    let titleObj = vr["title"] as? [String: Any]
                    let title = (titleObj?["simpleText"] as? String)
                        ?? (((titleObj?["runs"] as? [[String: Any]])?.first)?["text"] as? String)
                        ?? vid
                    let durStr = (vr["lengthSeconds"] as? String)
                        ?? ((vr["lengthText"] as? [String: Any])?["simpleText"] as? String)
                    let dur = durStr.flatMap(SectionRange.parseTimestamp)
                    entries.append(PlaylistEntry(
                        id: vid,
                        title: title,
                        url: "https://www.youtube.com/watch?v=\(vid)",
                        duration: dur,
                        thumbnail: "https://i.ytimg.com/vi/\(vid)/mqdefault.jpg"
                    ))
                }
                return
            }
            if let lv = dict["lockupViewModel"] as? [String: Any] {
                let ctype = lv["contentType"] as? String ?? ""
                if let vid = lv["contentId"] as? String, vid.count == 11,
                   (ctype.isEmpty || ctype == "LOCKUP_CONTENT_TYPE_VIDEO"),
                   !entries.contains(where: { $0.id == vid }) {
                    let meta = (lv["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any]
                    let title = ((meta?["title"] as? [String: Any])?["content"] as? String) ?? vid
                    var dur: Double?
                    if let overlays = ((lv["contentImage"] as? [String: Any])?["thumbnailViewModel"] as? [String: Any])?["overlays"] as? [[String: Any]] {
                        for ov in overlays {
                            if let badges = (ov["thumbnailBottomOverlayViewModel"] as? [String: Any])?["badges"] as? [[String: Any]] {
                                for b in badges {
                                    if let txt = (b["thumbnailBadgeViewModel"] as? [String: Any])?["text"] as? String,
                                       txt.contains(":"),
                                       let parsed = SectionRange.parseTimestamp(txt) {
                                        dur = parsed
                                        break
                                    }
                                }
                            }
                            if dur != nil { break }
                        }
                    }
                    entries.append(PlaylistEntry(
                        id: vid,
                        title: title,
                        url: "https://www.youtube.com/watch?v=\(vid)",
                        duration: dur,
                        thumbnail: "https://i.ytimg.com/vi/\(vid)/mqdefault.jpg"
                    ))
                }
                return
            }
            if continuation == nil {
                if let ce = dict["continuationEndpoint"] as? [String: Any],
                   let cc = ce["continuationCommand"] as? [String: Any],
                   let token = cc["token"] as? String {
                    continuation = token
                } else if let cc = dict["continuationCommand"] as? [String: Any],
                          let token = cc["token"] as? String {
                    continuation = token
                }
            }
            for (_, v) in dict {
                collectPlaylistItems(in: v, entries: &entries, continuation: &continuation)
            }
        } else if let arr = node as? [Any] {
            for x in arr {
                collectPlaylistItems(in: x, entries: &entries, continuation: &continuation)
            }
        }
    }

    // MARK: - Lightweight Native JavaScriptCore Cipher Solver (0 KB Embedded JS AST Bloat!)

    private func loadPlayerCipherSolver(videoID: String, knownJSURL: String?, client: HTTPClient) async throws -> JSPlayerCipherSolver? {
        var resolvedJSURL = knownJSURL
        if resolvedJSURL == nil {
            let (embedHTML, _) = try await client.fetchText(url: "https://www.youtube.com/embed/\(videoID)")
            if let jsRel = ExtractorUtils.firstMatch("\"jsUrl\":\"([^\"]+base\\.js)\"", in: embedHTML) {
                resolvedJSURL = jsRel.hasPrefix("http") ? jsRel : "https://www.youtube.com\(jsRel)"
            }
        }
        guard let jsURL = resolvedJSURL else { return nil }
        let (jsCode, _) = try await client.fetchText(url: jsURL, includeCookies: false)
        return JSPlayerCipherSolver(playerJS: jsCode)
    }
}

private final class JSPlayerCipherSolver: @unchecked Sendable {
    private let lock = NSLock()
    private let ctx: JSContext?
    private var hasSigFn = false
    private var hasNFn = false

    init(playerJS: String) {
        let context = JSContext()
        self.ctx = context
        // 1. Signature decipher function
        if let sigFnName = ExtractorUtils.firstMatch("\\b[cs]\\s*&&\\s*[adf]\\.set\\([^,]+,\\s*encodeURIComponent\\(([a-zA-Z0-9$]+)\\(", in: playerJS)
            ?? ExtractorUtils.firstMatch("([a-zA-Z0-9$]+)\\s*=\\s*function\\(\\s*a\\s*\\)\\s*\\{\\s*a\\s*=\\s*a\\.split\\(\\s*\"\"\\s*\\)", in: playerJS) {
            let escapedFn = NSRegularExpression.escapedPattern(for: sigFnName)
            if let fnBody = ExtractorUtils.firstMatch("(?:var\\s+)?\(escapedFn)\\s*=\\s*(function\\(\\s*a\\s*\\)\\s*\\{[^}]+\\})", in: playerJS) {
                var script = ""
                if let helperObj = ExtractorUtils.firstMatch(";([a-zA-Z0-9$]{2,})\\.[a-zA-Z0-9$]+\\(a,\\d+\\)", in: fnBody) {
                    let escObj = NSRegularExpression.escapedPattern(for: helperObj)
                    if let objDecl = ExtractorUtils.firstMatch("(var\\s+\(escObj)\\s*=\\s*\\{[\\s\\S]*?\\};)", in: playerJS) {
                        script += objDecl + "\n"
                    }
                }
                script += "var __decipher = \(fnBody);"
                context?.evaluateScript(script)
                hasSigFn = true
            }
        }
        // 2. Throttle `n`-challenge function extraction
        if let nArrName = ExtractorUtils.firstMatch("\\.get\\(\"n\"\\)\\)&&\\(b=([a-zA-Z0-9$]+)(?:\\[(\\d+)\\])?\\([a-zA-Z0-9]\\)", in: playerJS) {
            var fnName = nArrName
            let escArr = NSRegularExpression.escapedPattern(for: nArrName)
            if let realFn = ExtractorUtils.firstMatch("var\\s+\(escArr)\\s*=\\s*\\[([a-zA-Z0-9$]+)\\]", in: playerJS) {
                fnName = realFn
            }
            let escFn = NSRegularExpression.escapedPattern(for: fnName)
            if let nBody = ExtractorUtils.firstMatch("\(escFn)\\s*=\\s*(function\\([a-zA-Z0-9]\\)\\{[\\s\\S]*?return\\s+[a-zA-Z0-9]\\.join\\(\"\"\\)\\})", in: playerJS) {
                context?.evaluateScript("var __nsolve = \(nBody);")
                if context?.exception == nil { hasNFn = true }
                context?.exception = nil
            }
        }
    }

    func resolveCipher(_ cipherQuery: String) -> String? {
        var comps = URLComponents()
        comps.percentEncodedQuery = cipherQuery
        let items = comps.queryItems ?? []
        guard var baseURL = items.first(where: { $0.name == "url" })?.value else { return nil }
        let sp = items.first(where: { $0.name == "sp" })?.value ?? "sig"
        if let s = items.first(where: { $0.name == "s" })?.value, hasSigFn {
            lock.lock()
            let decodedSig = ctx?.objectForKeyedSubscript("__decipher")?.call(withArguments: [s])?.toString()
            lock.unlock()
            if let sig = decodedSig, !sig.isEmpty, sig != "undefined" {
                let sep = baseURL.contains("?") ? "&" : "?"
                baseURL += "\(sep)\(sp)=\(sig.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? sig)"
            }
        }
        return baseURL
    }

    func transformNParam(in url: String) -> String {
        guard hasNFn, var comps = URLComponents(string: url),
              var items = comps.queryItems,
              let idx = items.firstIndex(where: { $0.name == "n" }),
              let oldN = items[idx].value else {
            return url
        }
        lock.lock()
        let newN = ctx?.objectForKeyedSubscript("__nsolve")?.call(withArguments: [oldN])?.toString()
        lock.unlock()
        if let newN, !newN.isEmpty, newN != "undefined", newN != oldN {
            items[idx].value = newN
            comps.queryItems = items
            return comps.url?.absoluteString ?? url
        }
        return url
    }
}
