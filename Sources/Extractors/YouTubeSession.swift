import Foundation

/// One YouTube session per install: a stable visitor id and the client that last
/// served a playable stream. The C++ engine writes the same file with the same keys.
public struct YouTubeSession: Codable, Sendable {
    public var visitorData: String
    public var lastClient: String

    enum CodingKeys: String, CodingKey {
        case visitorData = "visitor_data"
        case lastClient = "last_client"
    }

    public init(visitorData: String = "", lastClient: String = "") {
        self.visitorData = visitorData
        self.lastClient = lastClient
    }
}

public enum YouTubeSessionStore {
    private static let fileName = "youtube-session.json"

    public static func load(from directory: URL) -> YouTubeSession {
        let url = directory.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url),
              let session = try? JSONDecoder().decode(YouTubeSession.self, from: data) else {
            return YouTubeSession()
        }
        return session
    }

    public static func save(_ session: YouTubeSession, to directory: URL) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(session)
            try data.write(to: directory.appendingPathComponent(fileName), options: .atomic)
        } catch {
            // A missing session only costs the next request a fresh visitor.
        }
    }
}
