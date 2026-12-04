import Foundation

public enum SubstackRoute: Equatable, Sendable {
    case post(subdomain: String, slug: String)
    case byID(id: String)
    case publication(subdomain: String)
    case unsupported(String)
}

public struct SubstackParsedPost: Sendable {
    public var info: MediaInfo
    public var hlsURL: String?
    public var mp4URL: String?

    public init(info: MediaInfo, hlsURL: String?, mp4URL: String? = nil) {
        self.info = info
        self.hlsURL = hlsURL
        self.mp4URL = mp4URL
    }
}

public enum SubstackPostResult: Sendable {
    case media(SubstackParsedPost)
    case subscribersOnly(audience: String)
    case noMedia
    case invalid(String)
}

public enum SubstackFinalizeResult: Sendable {
    case ok(MediaInfo)
    case unsupported(String)
    case error(String)
}

public struct SubstackParserError: LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

public enum SubstackByIDResult: Sendable {
    case resolved(subdomain: String, result: SubstackPostResult)
    case invalid(String)
}

public enum SubstackListingResult: Sendable {
    case ok(MediaInfo)
    case noMedia
}

public enum SubstackParser {
    public static let unsupportedURLMessage =
        "Unsupported Substack URL. Supported forms are post URLs (https://<sub>.substack.com/p/<slug>) and publication listings (https://<sub>.substack.com/archive)."
    public static let noMediaPostMessage = "This Substack post has no video or audio."
    public static let noMediaPublicationMessage = "This Substack publication has no free video or audio posts."
    public static let invalidPostJSONMessage = "Could not parse Substack post JSON."
    public static let invalidByIDJSONMessage = "Could not parse Substack by-id response."
    public static let invalidArchiveJSONMessage = "Could not parse Substack archive JSON."

    public static func subscribersOnlyMessage(audience: String) -> String {
        let shown = audience.isEmpty ? "unknown" : audience
        return "This Substack post is for subscribers only (audience: \(shown)). uBit downloads free posts only."
    }

    public static func pageLimitMessage(maxPages: Int) -> String {
        "Substack archive listing stopped after \(maxPages) pages."
    }

    public static func isSubstackHost(_ rawURL: String) -> Bool {
        guard let host = URL(string: rawURL)?.host?.lowercased(), !host.isEmpty else { return false }
        return host == "substack.com" || host.hasSuffix(".substack.com")
    }

    public static func isValidSubdomain(_ raw: String) -> Bool {
        let s = raw.lowercased()
        let bytes = Array(s.utf8)
        guard !bytes.isEmpty, bytes.count <= 63 else { return false }
        if s == "www" || s == "api" || s == "open" { return false }
        func isAlphaNum(_ b: UInt8) -> Bool {
            (b >= 97 && b <= 122) || (b >= 48 && b <= 57)
        }
        guard isAlphaNum(bytes.first!), isAlphaNum(bytes.last!) else { return false }
        for b in bytes {
            if !(isAlphaNum(b) || b == 45) { return false }
        }
        return true
    }

    public static func isValidSlug(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard !bytes.isEmpty, bytes.count <= 255 else { return false }
        for b in bytes {
            let ok = (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 95 || b == 45
            if !ok { return false }
        }
        return true
    }

    public static func isFreePost(_ post: [String: Any]) -> Bool {
        guard let audience = trimmedNonEmpty(post["audience"]), audience == "everyone" else {
            return false
        }
        guard let unlock = post["free_unlock_required"] else {
            return true
        }
        if unlock is NSNull {
            return true
        }
        if let n = unlock as? NSNumber {
            guard isNSBoolean(n) else { return false }
            return !n.boolValue
        }
        return false
    }

    public static func origin(for subdomain: String) -> String {
        "https://\(subdomain.lowercased()).substack.com"
    }

    public static func postAPIURL(subdomain: String, slug: String) -> String {
        "\(origin(for: subdomain))/api/v1/posts/\(slug)"
    }

    public static func byIDAPIURL(id: String) -> String {
        "https://substack.com/api/v1/posts/by-id/\(id)"
    }

    private static let rfc3986Unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    public static func percentEncodeCursor(_ cursor: String) -> String {
        cursor.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved) ?? cursor
    }

    public static func archivePageURL(subdomain: String, cursor: String? = nil) -> String {
        let base = "\(origin(for: subdomain))/api/v1/archive?sort=new&limit=25"
        if let cursor, !cursor.isEmpty {
            return "\(base)&cursor=\(percentEncodeCursor(cursor))"
        }
        return base
    }

    public static func route(url: URL) -> SubstackRoute? {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let rawPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

        if host == "api.substack.com" {
            return nil
        }

        if host == "substack.com" || host == "www.substack.com" {
            if segments.count >= 2,
               segments[0].hasPrefix("@"),
               segments[0].count > 1,
               let id = parsePostIDSegment(segments[1]) {
                return .byID(id: id)
            }
            if segments.count >= 3,
               segments[0].lowercased() == "home",
               segments[1].lowercased() == "post",
               let id = parsePostIDSegment(segments[2]) {
                return .byID(id: id)
            }
            return nil
        }

        if host == "open.substack.com" {
            if segments.count >= 3,
               segments[0].lowercased() == "pub",
               segments[2].lowercased() == "p" {
                let sub = segments[1].lowercased()
                if segments.count >= 4, isValidSubdomain(sub), isValidSlug(segments[3]) {
                    return .post(subdomain: sub, slug: segments[3])
                }
                return .unsupported(unsupportedURLMessage)
            }
            return nil
        }

        let suffix = ".substack.com"
        guard host.hasSuffix(suffix) else { return nil }
        let sub = String(host.dropLast(suffix.count))
        guard isValidSubdomain(sub) else {
            return .unsupported(unsupportedURLMessage)
        }

        if segments.isEmpty {
            return .publication(subdomain: sub)
        }
        if segments.count == 1 {
            let first = segments[0].lowercased()
            if first == "archive" || first == "podcast" {
                return .publication(subdomain: sub)
            }
        }
        if segments.count >= 2, segments[0].lowercased() == "p" {
            if isValidSlug(segments[1]) {
                return .post(subdomain: sub, slug: segments[1])
            }
            return .unsupported(unsupportedURLMessage)
        }
        return .unsupported(unsupportedURLMessage)
    }

    public static func parsePost(data: Data, origin: String, fallbackSlug: String? = nil) -> SubstackPostResult {
        guard let obj = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [String: Any] else {
            return .invalid(invalidPostJSONMessage)
        }
        return parsePostObject(obj, origin: origin, fallbackSlug: fallbackSlug)
    }

    public static func parsePostObject(_ post: [String: Any], origin: String, fallbackSlug: String? = nil) -> SubstackPostResult {
        // 1. Free gate first: fail-closed check.
        if !isFreePost(post) {
            let audience = trimmedNonEmpty(post["audience"]) ?? "unknown"
            return .subscribersOnly(audience: audience)
        }

        let videoUpload = post["videoUpload"] as? [String: Any]
        let podcastUpload = post["podcastUpload"] as? [String: Any]

        var formats: [MediaFormat] = []
        var hlsURL: String? = nil
        var mp4URL: String? = nil

        // 2. Video (when videoUpload.id or video_upload_id is set, and videoUpload.state is absent or "transcoded").
        if let videoID = extractReadyVideoID(post: post, videoUpload: videoUpload) {
            hlsURL = "\(origin)/api/v1/video/upload/\(videoID)/src?type=hls"
            mp4URL = "\(origin)/api/v1/video/upload/\(videoID)/src?type=mp4"
        }

        // 3. Audio (when podcast_url is non-empty).
        if let podcastURL = nonEmptyString(post["podcast_url"]) {
            formats.append(MediaFormat(
                id: "mp3",
                url: podcastURL,
                ext: "mp3",
                proto: .http,
                vcodec: "none",
                acodec: "mp3"
            ))
        }

        // 5. Neither video nor audio.
        if formats.isEmpty && hlsURL == nil && mp4URL == nil {
            return .noMedia
        }

        // 6. Subtitles: first non-empty signed_captions among videoUpload.transcription,
        //    podcastUpload.transcription, videoUpload.extractedAudio.transcription.
        let subtitles = extractSubtitles(videoUpload: videoUpload, podcastUpload: podcastUpload)

        // 7. Metadata.
        let slug = nonEmptyString(post["slug"]) ?? fallbackSlug ?? ""
        let id = stringID(post["id"]) ?? (slug.isEmpty ? "substack" : slug)
        let title = trimmedNonEmpty(post["title"]) ?? (slug.isEmpty ? id : slug)
        let webpageURL = nonEmptyString(post["canonical_url"]) ?? (slug.isEmpty ? origin : "\(origin)/p/\(slug)")
        let author = firstBylineName(post)
        let uploadDate = extractUploadDate(post["post_date"])
        let description = trimmedNonEmpty(post["subtitle"]) ?? trimmedNonEmpty(post["description"])
        let duration = positiveDouble(videoUpload?["duration"]) ?? positiveDouble(post["podcast_duration"])
        let thumbnail = nonEmptyString(post["cover_image"]) ?? nonEmptyString(post["podcast_episode_image_url"])

        let info = MediaInfo(
            id: id,
            title: title,
            site: "Substack",
            webpageURL: webpageURL,
            author: author,
            uploadDate: uploadDate,
            description: description,
            duration: duration,
            thumbnail: thumbnail,
            formats: formats,
            subtitles: subtitles
        )
        return .media(SubstackParsedPost(info: info, hlsURL: hlsURL, mp4URL: mp4URL))
    }

    public static func parseByID(data: Data) -> SubstackByIDResult {
        guard let root = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [String: Any],
              let post = root["post"] as? [String: Any] else {
            return .invalid(invalidByIDJSONMessage)
        }
        let pub = root["publication"] as? [String: Any]
        var subdomain: String? = nil
        if let rawSub = trimmedNonEmpty(pub?["subdomain"]) {
            let candidate = rawSub.lowercased()
            guard isValidSubdomain(candidate) else {
                return .invalid("Substack by-id response has invalid publication subdomain.")
            }
            subdomain = candidate
        } else if let canonical = nonEmptyString(post["canonical_url"]), let curl = URL(string: canonical) {
            if let host = curl.host?.lowercased(), host.hasSuffix(".substack.com") {
                let candidate = String(host.dropLast(".substack.com".count))
                if isValidSubdomain(candidate) {
                    subdomain = candidate
                }
            }
        }
        guard let sub = subdomain, !sub.isEmpty else {
            return .invalid("Substack by-id response is missing publication subdomain.")
        }
        let postResult = parsePostObject(post, origin: origin(for: sub))
        return .resolved(subdomain: sub, result: postResult)
    }

    public static func finalizePost(
        _ result: SubstackPostResult,
        resolve: (String) async throws -> String,
        hlsFormats: (String) async throws -> [MediaFormat]
    ) async throws -> SubstackFinalizeResult {
        switch result {
        case .subscribersOnly(let audience):
            return .unsupported(subscribersOnlyMessage(audience: audience))
        case .noMedia:
            return .error(noMediaPostMessage)
        case .invalid(let msg):
            return .error(msg)
        case .media(var parsed):
            var finalFormats: [MediaFormat] = []
            var lastError: String? = nil
            var gotHLS = false

            if let hlsURL = parsed.hlsURL {
                do {
                    let resolvedHLS = try await resolve(hlsURL)
                    if !resolvedHLS.isEmpty {
                        let fmts = try await hlsFormats(resolvedHLS)
                        if !fmts.isEmpty {
                            finalFormats.append(contentsOf: fmts)
                            gotHLS = true
                        }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error.localizedDescription
                }
            }

            if !gotHLS, let mp4URL = parsed.mp4URL {
                do {
                    let resolvedMP4 = try await resolve(mp4URL)
                    if !resolvedMP4.isEmpty {
                        finalFormats.append(MediaFormat(
                            id: "mp4",
                            url: resolvedMP4,
                            ext: "mp4",
                            proto: .http,
                            vcodec: "avc1",
                            acodec: "mp4a"
                        ))
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error.localizedDescription
                }
            }

            for var fmt in parsed.info.formats {
                do {
                    let resolvedURL = try await resolve(fmt.url)
                    if !resolvedURL.isEmpty {
                        fmt.url = resolvedURL
                        finalFormats.append(fmt)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error.localizedDescription
                }
            }

            if finalFormats.isEmpty {
                return .error(lastError ?? noMediaPostMessage)
            }

            parsed.info.formats = finalFormats
            return .ok(parsed.info)
        }
    }

    public static func parseArchivePage(data: Data) throws -> (posts: [[String: Any]], nextCursor: String?) {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw SubstackParserError(invalidArchiveJSONMessage)
        }
        if let arr = parsed as? [[String: Any]] {
            return (arr, nil)
        }
        if let arr = parsed as? [Any] {
            return (arr.compactMap { $0 as? [String: Any] }, nil)
        }
        if let dict = parsed as? [String: Any] {
            guard let rawPosts = dict["posts"] as? [Any] else {
                throw SubstackParserError("Substack archive response missing posts array.")
            }
            let posts = rawPosts.compactMap { $0 as? [String: Any] }
            let nextCursor = nonEmptyString(dict["nextCursor"])
            return (posts, nextCursor)
        }
        throw SubstackParserError("Unexpected Substack archive JSON format.")
    }

    public static func listPublication(
        subdomain: String,
        maxPages: Int = 2000,
        fetchPage: (String) async throws -> Data,
        delay: () async throws -> Void
    ) async throws -> SubstackListingResult {
        if maxPages <= 0 {
            throw SubstackParserError(pageLimitMessage(maxPages: maxPages))
        }
        let sub = subdomain.lowercased()
        let baseOrigin = origin(for: sub)
        var entries: [PlaylistEntry] = []
        var seenEntryIDs = Set<String>()
        var seenCursors = Set<String>()
        var cursor: String? = nil
        var pageIndex = 0

        while true {
            if pageIndex > 0 {
                try await delay()
            }
            let pageURL = archivePageURL(subdomain: sub, cursor: cursor)
            let data = try await fetchPage(pageURL)
            let (posts, nextCursor) = try parseArchivePage(data: data)
            if posts.isEmpty { break }

            for post in posts {
                if let entry = parseArchiveEntry(post, origin: baseOrigin),
                   seenEntryIDs.insert(entry.id).inserted {
                    entries.append(entry)
                }
            }

            pageIndex += 1
            guard let next = nextCursor, !next.isEmpty else { break }
            guard seenCursors.insert(next).inserted else { break }
            if pageIndex >= maxPages {
                throw SubstackParserError(pageLimitMessage(maxPages: maxPages))
            }
            cursor = next
        }

        if entries.isEmpty {
            return .noMedia
        }

        let info = MediaInfo(
            id: sub,
            title: sub,
            site: "Substack",
            webpageURL: "\(baseOrigin)/archive",
            author: entries.first?.author,
            formats: [],
            entries: entries
        )
        return .ok(info)
    }

    // MARK: - Helpers

    private static func parseArchiveEntry(_ post: [String: Any], origin: String) -> PlaylistEntry? {
        guard isFreePost(post) else {
            return nil
        }

        let videoUpload = post["videoUpload"] as? [String: Any]
        let hasVideo = extractReadyVideoID(post: post, videoUpload: videoUpload) != nil
        let hasAudio = nonEmptyString(post["podcast_url"]) != nil
        guard hasVideo || hasAudio else { return nil }

        guard let slug = nonEmptyString(post["slug"]), isValidSlug(slug) else { return nil }
        let id = stringID(post["id"]) ?? slug
        let title = trimmedNonEmpty(post["title"]) ?? slug
        let url = "\(origin)/p/\(slug)"
        let duration = positiveDouble(videoUpload?["duration"]) ?? positiveDouble(post["podcast_duration"])
        let thumbnail = nonEmptyString(post["cover_image"]) ?? nonEmptyString(post["podcast_episode_image_url"])
        let author = firstBylineName(post)
        let uploadDate = extractUploadDate(post["post_date"])

        return PlaylistEntry(
            id: id,
            title: title,
            url: url,
            duration: duration,
            thumbnail: thumbnail,
            author: author,
            uploadDate: uploadDate
        )
    }

    private static func extractReadyVideoID(post: [String: Any], videoUpload: [String: Any]?) -> String? {
        guard let videoID = nonEmptyString(videoUpload?["id"]) ?? nonEmptyString(post["video_upload_id"]) else {
            return nil
        }
        if let state = nonEmptyString(videoUpload?["state"]), state != "transcoded" {
            return nil
        }
        return videoID
    }

    private static func extractSubtitles(videoUpload: [String: Any]?, podcastUpload: [String: Any]?) -> [SubtitleTrack] {
        let extractedAudio = videoUpload?["extractedAudio"] as? [String: Any]
        let candidates: [[String: Any]?] = [
            videoUpload?["transcription"] as? [String: Any],
            podcastUpload?["transcription"] as? [String: Any],
            extractedAudio?["transcription"] as? [String: Any],
        ]
        for transcription in candidates {
            guard let captions = transcription?["signed_captions"] as? [[String: Any]], !captions.isEmpty else {
                continue
            }
            var tracks: [SubtitleTrack] = []
            var seenLangs = Set<String>()
            for cap in captions {
                guard let lang = trimmedNonEmpty(cap["language"]),
                      let url = nonEmptyString(cap["url"]) else {
                    continue
                }
                if seenLangs.insert(lang).inserted {
                    tracks.append(SubtitleTrack(
                        lang: lang,
                        name: "Substack transcript (\(lang))",
                        url: url,
                        ext: "vtt",
                        isAutoGenerated: true
                    ))
                }
            }
            if !tracks.isEmpty {
                return tracks
            }
        }
        return []
    }

    private static func parsePostIDSegment(_ segment: String) -> String? {
        guard segment.hasPrefix("p-") else { return nil }
        let id = String(segment.dropFirst(2))
        guard !id.isEmpty, id.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) else {
            return nil
        }
        return id
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let s = value as? String, !s.isEmpty else { return nil }
        return s
    }

    private static func trimmedNonEmpty(_ value: Any?) -> String? {
        guard let s = value as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    private static func isNSBoolean(_ n: NSNumber) -> Bool {
        CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    private static func stringID(_ value: Any?) -> String? {
        if let s = trimmedNonEmpty(value) { return s }
        if let n = value as? NSNumber, !isNSBoolean(n) {
            return String(n.int64Value)
        }
        return nil
    }

    private static func positiveDouble(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, !isNSBoolean(n) else { return nil }
        let d = n.doubleValue
        return d.isFinite && d > 0 ? d : nil
    }

    private static func firstBylineName(_ post: [String: Any]) -> String? {
        guard let bylines = post["publishedBylines"] as? [[String: Any]] else { return nil }
        for b in bylines {
            if let name = trimmedNonEmpty(b["name"]) {
                return name
            }
        }
        return nil
    }

    private static func extractUploadDate(_ value: Any?) -> String? {
        guard let s = trimmedNonEmpty(value), s.count >= 10 else { return nil }
        return String(s.prefix(10))
    }
}
