import Foundation

public enum BitChuteRoute: Equatable, Sendable {
    case video(id: String)
    case channel(idOrSlug: String)
    case unsupported(String)
}

public struct BitChuteChannelMeta: Equatable, Sendable {
    public var channelID: String
    public var name: String
    public var slug: String
    public var description: String?
    public var thumbnail: String?
    public var subscriberCount: Int64?
    public var videoCount: Int?
}

public enum BitChuteVideoResult: Sendable {
    case ok(MediaInfo)
    case notFound(String)
    case invalid(String)
}

public struct BitChuteParserError: LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

public enum BitChuteParser {
    public static let apiBase = "https://api.bitchute.com/api/beta"
    public static let unsupportedURLMessage =
        "Unsupported BitChute URL. Supported forms are video URLs (https://www.bitchute.com/video/<id>/) and channel URLs (https://www.bitchute.com/channel/<slug-or-id>/)."
    public static let invalidVideoJSONMessage = "Could not parse BitChute video JSON."
    public static let invalidMediaJSONMessage = "Could not parse BitChute media JSON."
    public static let invalidChannelJSONMessage = "Could not parse BitChute channel JSON."
    public static let invalidVideosJSONMessage = "Could not parse BitChute channel videos JSON."
    public static let noVideosMessage = "This BitChute channel listed no videos."

    public static func isBitChuteHost(_ rawURL: String) -> Bool {
        guard let host = URL(string: rawURL)?.host?.lowercased(), !host.isEmpty else { return false }
        return host == "bitchute.com" || host.hasSuffix(".bitchute.com")
    }

    public static func isValidIdentifier(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard !bytes.isEmpty, bytes.count <= 128 else { return false }
        for b in bytes {
            let ok = (b >= 65 && b <= 90)
                || (b >= 97 && b <= 122)
                || (b >= 48 && b <= 57)
                || b == 95
                || b == 45
            if !ok { return false }
        }
        return true
    }

    public static func route(url: URL) -> BitChuteRoute? {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        guard host == "bitchute.com" || host.hasSuffix(".bitchute.com") else { return nil }
        if host == "api.bitchute.com" { return nil }

        let rawPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard segments.count >= 2 else {
            return .unsupported(unsupportedURLMessage)
        }
        let kind = segments[0].lowercased()
        let ident = segments[1]
        if kind == "video" || kind == "embed" {
            return isValidIdentifier(ident) ? .video(id: ident) : .unsupported(unsupportedURLMessage)
        }
        if kind == "channel" {
            return isValidIdentifier(ident) ? .channel(idOrSlug: ident) : .unsupported(unsupportedURLMessage)
        }
        return .unsupported(unsupportedURLMessage)
    }

    public static func parseDuration(_ raw: Any?) -> Double? {
        if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            let d = n.doubleValue
            return d.isFinite && d > 0 ? d : nil
        }
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
            return nil
        }
        if let direct = Double(s), direct.isFinite, direct > 0 {
            return direct
        }
        var total = 0.0
        let parts = s.split(separator: ":")
        guard !parts.isEmpty else { return nil }
        for part in parts {
            guard let v = Double(part), v.isFinite, v >= 0 else { return nil }
            total = total * 60.0 + v
        }
        return total > 0 ? total : nil
    }

    public static func parseUploadDate(_ raw: Any?) -> String? {
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), s.count >= 10 else {
            return nil
        }
        let prefix = String(s.prefix(10))
        let bytes = Array(prefix.utf8)
        guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45 else { return nil }
        for idx in [0, 1, 2, 3, 5, 6, 8, 9] {
            if bytes[idx] < 48 || bytes[idx] > 57 { return nil }
        }
        return prefix
    }

    public static func parseVideo(videoData: Data, mediaData: Data, fallbackID: String) -> BitChuteVideoResult {
        guard let vObj = (try? JSONSerialization.jsonObject(with: videoData, options: [.fragmentsAllowed])) as? [String: Any] else {
            return .invalid(invalidVideoJSONMessage)
        }
        if let errMsg = firstErrorMessage(in: vObj) {
            return .notFound(errMsg)
        }
        guard let mObj = (try? JSONSerialization.jsonObject(with: mediaData, options: [.fragmentsAllowed])) as? [String: Any] else {
            return .invalid(invalidMediaJSONMessage)
        }
        if let errMsg = firstErrorMessage(in: mObj) {
            return .notFound(errMsg)
        }
        guard let mediaURL = nonEmptyString(mObj["media_url"]),
              mediaURL.hasPrefix("https://") || mediaURL.hasPrefix("http://") else {
            return .notFound("BitChute returned no playable media URL for \(fallbackID).")
        }

        let vid = nonEmptyString(vObj["video_id"]) ?? fallbackID
        let rawTitle = trimmedNonEmpty(vObj["video_name"]) ?? vid
        let title = rawTitle
        let desc = trimmedNonEmpty(vObj["description"])
        let channel = vObj["channel"] as? [String: Any]
        let author = trimmedNonEmpty(channel?["channel_name"])
        let uploadDate = parseUploadDate(vObj["date_published"])
        let duration = parseDuration(vObj["duration"])
        let thumbnail = nonEmptyString(vObj["thumbnail_url"])

        let ext = URL(string: mediaURL)?.pathExtension.lowercased()
        let finalExt = (ext?.isEmpty == false) ? ext! : "mp4"
        let fmt = MediaFormat(
            id: finalExt,
            url: mediaURL,
            ext: finalExt,
            proto: .http,
            vcodec: "avc1",
            acodec: "mp4a"
        )

        return .ok(MediaInfo(
            id: vid,
            title: title,
            site: "BitChute",
            webpageURL: "https://www.bitchute.com/video/\(vid)/",
            author: author,
            uploadDate: uploadDate,
            description: desc,
            duration: duration,
            thumbnail: thumbnail,
            formats: [fmt]
        ))
    }

    public static func parseChannel(data: Data) throws -> BitChuteChannelMeta {
        guard let obj = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [String: Any] else {
            throw BitChuteParserError(invalidChannelJSONMessage)
        }
        if let errMsg = firstErrorMessage(in: obj) {
            throw BitChuteParserError(errMsg)
        }
        guard let channelID = nonEmptyString(obj["channel_id"]), isValidIdentifier(channelID) else {
            throw BitChuteParserError("BitChute channel response is missing channel_id.")
        }
        let name = trimmedNonEmpty(obj["channel_name"]) ?? channelID
        let slug = trimmedNonEmpty(obj["url_slug"]) ?? channelID
        let desc = trimmedNonEmpty(obj["description"])
        let thumb = nonEmptyString(obj["thumbnail_url"])
        let subs = int64Value(obj["subscriber_count"])
        let vcount = int64Value(obj["video_count"]).map(Int.init)
        return BitChuteChannelMeta(
            channelID: channelID,
            name: name,
            slug: slug,
            description: desc,
            thumbnail: thumb,
            subscriberCount: subs,
            videoCount: vcount
        )
    }

    public static func parseChannelVideosPage(data: Data, defaultAuthor: String? = nil) throws -> [PlaylistEntry] {
        guard let obj = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [String: Any] else {
            throw BitChuteParserError(invalidVideosJSONMessage)
        }
        if let errMsg = firstErrorMessage(in: obj) {
            throw BitChuteParserError(errMsg)
        }
        guard let rawVideos = obj["videos"] as? [Any] else {
            throw BitChuteParserError("BitChute channel videos response is missing videos array.")
        }

        var entries: [PlaylistEntry] = []
        for item in rawVideos {
            guard let v = item as? [String: Any],
                  let vid = nonEmptyString(v["video_id"]),
                  isValidIdentifier(vid) else { continue }
            let title = trimmedNonEmpty(v["video_name"]) ?? vid
            let ch = v["channel"] as? [String: Any]
            let author = trimmedNonEmpty(ch?["channel_name"]) ?? defaultAuthor
            let dur = parseDuration(v["duration"])
            let thumb = nonEmptyString(v["thumbnail_url"])
            let uploadDate = parseUploadDate(v["date_published"])
            let views = int64Value(v["view_count"])
            entries.append(PlaylistEntry(
                id: vid,
                title: title,
                url: "https://www.bitchute.com/video/\(vid)/",
                duration: dur,
                thumbnail: thumb,
                author: author,
                uploadDate: uploadDate,
                viewCount: views
            ))
        }
        return entries
    }

    public static func listChannel(
        idOrSlug: String,
        maxPages: Int = 200,
        pageSize: Int = 50,
        fetchChannel: (String) async throws -> Data,
        fetchVideosPage: (String, Int, Int) async throws -> Data,
        delay: () async throws -> Void
    ) async throws -> MediaInfo {
        guard maxPages > 0, pageSize > 0 else {
            throw BitChuteParserError("Invalid BitChute pagination parameters.")
        }
        let metaData = try await fetchChannel(idOrSlug)
        let meta = try parseChannel(data: metaData)

        var entries: [PlaylistEntry] = []
        var seen = Set<String>()
        var offset = 0
        for page in 0..<maxPages {
            if page > 0 {
                try await delay()
            }
            let pageData = try await fetchVideosPage(meta.channelID, pageSize, offset)
            let pageEntries = try parseChannelVideosPage(data: pageData, defaultAuthor: meta.name)
            if pageEntries.isEmpty { break }

            var added = 0
            for entry in pageEntries {
                if seen.insert(entry.id).inserted {
                    entries.append(entry)
                    added += 1
                }
            }
            if pageEntries.count < pageSize || added == 0 {
                break
            }
            offset += pageEntries.count
        }

        guard !entries.isEmpty else {
            throw BitChuteParserError(noVideosMessage)
        }

        let subText: String? = meta.subscriberCount.map { count in
            let nf = NumberFormatter()
            nf.numberStyle = .decimal
            let formatted = nf.string(from: NSNumber(value: count)) ?? String(count)
            return "\(formatted) \(count == 1 ? "subscriber" : "subscribers")"
        }

        return MediaInfo(
            id: meta.channelID,
            title: meta.name,
            site: "BitChute",
            webpageURL: "https://www.bitchute.com/channel/\(meta.slug)/",
            author: meta.name,
            description: meta.description,
            thumbnail: meta.thumbnail,
            subscriberText: subText,
            formats: [],
            entries: entries
        )
    }

    // MARK: - Helpers

    private static func firstErrorMessage(in obj: [String: Any]) -> String? {
        guard let errs = obj["errors"] as? [[String: Any]], !errs.isEmpty else { return nil }
        for e in errs {
            if let m = trimmedNonEmpty(e["message"]) {
                return "BitChute: \(m)"
            }
        }
        return "BitChute API returned an error."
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

    private static func int64Value(_ value: Any?) -> Int64? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let v = n.int64Value
        return v >= 0 ? v : nil
    }
}
