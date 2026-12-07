import Foundation

@main
struct YouTubeSessionTests {
    static func main() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ubit-youtube-session-\(UUID().uuidString)")

        let saved = YouTubeSession(visitorData: "Cgt-test-visitor", lastClient: "IOS")
        YouTubeSessionStore.save(saved, to: dir)
        let loaded = YouTubeSessionStore.load(from: dir)
        assert(loaded.visitorData == saved.visitorData)
        assert(loaded.lastClient == saved.lastClient)

        let missing = YouTubeSessionStore.load(from: dir.appendingPathComponent("missing"))
        assert(missing.visitorData.isEmpty)
        assert(missing.lastClient.isEmpty)

        try? FileManager.default.removeItem(at: dir)
        print("youtube session swift test passed")
    }
}
