import Foundation

private var failures = 0

private func expect(_ cond: Bool, _ msg: String, file: String = #file, line: Int = #line) {
    if !cond {
        fputs("FAIL \(file):\(line): \(msg)\n", stderr)
        failures += 1
    }
}

private func loadFixture(_ dir: String, _ name: String) -> Data {
    let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
    guard let d = try? Data(contentsOf: url) else {
        fatalError("Could not read fixture \(url.path)")
    }
    return d
}

@main
struct BitChuteParserTests {
    static func main() async {
        let dir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "tests/fixtures/bitchute"

        // 1. URL routing
        expect(BitChuteParser.route(url: URL(string: "https://www.bitchute.com/video/SampleVid001/")!) == .video(id: "SampleVid001"), "video route")
        expect(BitChuteParser.route(url: URL(string: "https://bitchute.com/embed/SampleVid001")!) == .video(id: "SampleVid001"), "embed route")
        expect(BitChuteParser.route(url: URL(string: "https://www.bitchute.com/channel/sample_creator/")!) == .channel(idOrSlug: "sample_creator"), "channel route")
        expect(BitChuteParser.route(url: URL(string: "https://api.bitchute.com/api/beta/video")!) == nil, "api subdomain ignored")
        expect(BitChuteParser.route(url: URL(string: "https://example.com/video/abc")!) == nil, "non-bitchute ignored")
        if case .unsupported = BitChuteParser.route(url: URL(string: "https://www.bitchute.com/category/science/")!) {
            // ok
        } else {
            expect(false, "unsupported category route")
        }

        // 2. Duration & upload date parsing
        expect(BitChuteParser.parseDuration("43:40") == 2620, "mm:ss duration")
        expect(BitChuteParser.parseDuration("1:02:03") == 3723, "hh:mm:ss duration")
        expect(BitChuteParser.parseUploadDate("2024-09-06T02:31:25.713357Z") == "2024-09-06", "iso date")
        expect(BitChuteParser.parseUploadDate("not-a-date") == nil, "bad date rejected")

        // 3. Video + media parsing
        let vData = loadFixture(dir, "video.json")
        let mData = loadFixture(dir, "video-media.json")
        switch BitChuteParser.parseVideo(videoData: vData, mediaData: mData, fallbackID: "Fallback") {
        case .ok(let info):
            expect(info.id == "SampleVid001", "video id")
            expect(info.title == "Sample Talk About Signals", "video title")
            expect(info.site == "BitChute", "site")
            expect(info.author == "sample_creator", "author")
            expect(info.uploadDate == "2024-09-06", "uploadDate")
            expect(info.duration == 2620, "duration")
            expect(info.formats.count == 1, "one format")
            expect(info.formats.first?.url == "https://media.example.test/ChanID987654/SampleVid001.mp4", "media url")
            expect(info.formats.first?.ext == "mp4", "mp4 ext")
        default:
            expect(false, "expected .ok for valid video fixtures")
        }

        // 4. Error handling on API error response
        let nfData = loadFixture(dir, "not-found.json")
        switch BitChuteParser.parseVideo(videoData: nfData, mediaData: mData, fallbackID: "Missing") {
        case .notFound(let msg):
            expect(msg.contains("Not Found"), "not found error message")
        default:
            expect(false, "expected .notFound for error payload")
        }

        // 5. Channel metadata + pagination + dedupe
        let chData = loadFixture(dir, "channel.json")
        let p1Data = loadFixture(dir, "channel-videos-page1.json")
        let p2Data = loadFixture(dir, "channel-videos-page2.json")
        let emptyData = Data("{\"videos\":[]}".utf8)

        var requestedOffsets: [Int] = []
        var delayCalls = 0
        do {
            let listing = try await BitChuteParser.listChannel(
                idOrSlug: "sample_creator",
                maxPages: 10,
                pageSize: 2,
                fetchChannel: { _ in chData },
                fetchVideosPage: { cid, _, offset in
                    expect(cid == "ChanID987654", "resolved channel_id passed to videos endpoint")
                    requestedOffsets.append(offset)
                    if offset == 0 { return p1Data }
                    if offset == 2 { return p2Data }
                    return emptyData
                },
                delay: { delayCalls += 1 }
            )
            expect(listing.id == "ChanID987654", "channel id")
            expect(listing.title == "sample_creator", "channel title")
            expect(listing.site == "BitChute", "channel site")
            expect(listing.webpageURL == "https://www.bitchute.com/channel/sample_creator/", "channel url")
            expect(listing.entries.count == 3, "deduped 3 entries across 2 pages")
            expect(listing.entries.map(\.id) == ["SampleVid001", "SampleVid002", "SampleVid003"], "entry ids order")
            expect(listing.entries[0].duration == 3723, "entry 0 hh:mm:ss duration")
            expect(listing.entries[0].uploadDate == "2024-09-06", "entry 0 date")
            expect(listing.entries[2].uploadDate == "2020-03-23", "entry 2 date")
            expect(requestedOffsets == [0, 2, 4], "offsets progressed cleanly")
            expect(delayCalls == 2, "delay called between pages")
        } catch {
            expect(false, "listChannel threw: \(error)")
        }

        if failures > 0 {
            fputs("BitChuteParserTests FAILED with \(failures) failure(s).\n", stderr)
            exit(1)
        }
        print("BitChuteParserTests PASSED")
    }
}
