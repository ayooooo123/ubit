import Foundation

@main
struct SubstackParserTests {
    static func fail(_ message: String, line: Int = #line) -> Never {
        fputs("FAIL (line \(line)): \(message)\n", stderr)
        exit(1)
    }

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() {
            fail(message, line: line)
        }
    }

    static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String, line: Int = #line) {
        if actual != expected {
            fail("\(label): expected \(expected), got \(actual)", line: line)
        }
    }

    static func loadFixture(_ dir: String, _ name: String) -> Data {
        let url = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url) else {
            fail("Could not read fixture \(name)")
        }
        return data
    }

    static func main() async {
        let args = CommandLine.arguments
        guard args.count >= 2 else {
            fputs("Usage: SubstackParserTests <fixtures-dir>\n", stderr)
            exit(2)
        }
        let dir = args[1]

        testRouting()
        testPostVideo(dir)
        testPostAudio(dir)
        testPostText(dir)
        testPostPaid(dir)
        testByID(dir)
        await testArchiveListing(dir)
        await testRepeatedCursorStops(dir)
        await testArchiveEdgeCases(dir)

        print("substack swift fixtures: PASS")
    }

    static func testRouting() {
        func r(_ raw: String) -> SubstackRoute? {
            guard let u = URL(string: raw) else { fail("Bad test URL: \(raw)") }
            return SubstackParser.route(url: u)
        }

        expectEqual(
            r("https://clifhigh.substack.com/p/material-one-and-material-two"),
            .post(subdomain: "clifhigh", slug: "material-one-and-material-two"),
            "standard post URL"
        )
        expectEqual(
            r("https://clifhigh.substack.com/p/material-one-and-material-two/comments"),
            .post(subdomain: "clifhigh", slug: "material-one-and-material-two"),
            "post URL with trailing segment"
        )
        expectEqual(
            r("https://open.substack.com/pub/clifhigh/p/material-one-and-material-two"),
            .post(subdomain: "clifhigh", slug: "material-one-and-material-two"),
            "open.substack.com post URL"
        )
        expectEqual(
            r("https://substack.com/@clifhigh/p-227724282"),
            .byID(id: "227724282"),
            "substack.com handle by-id URL"
        )
        expectEqual(
            r("https://www.substack.com/@clifhigh/p-227724282"),
            .byID(id: "227724282"),
            "www.substack.com handle by-id URL"
        )
        expectEqual(
            r("https://substack.com/home/post/p-227724282"),
            .byID(id: "227724282"),
            "substack.com home/post by-id URL"
        )
        expectEqual(
            r("https://www.substack.com/home/post/p-227724282"),
            .byID(id: "227724282"),
            "www.substack.com home/post by-id URL"
        )
        expectEqual(
            r("https://clifhigh.substack.com"),
            .publication(subdomain: "clifhigh"),
            "bare publication URL"
        )
        expectEqual(
            r("https://clifhigh.substack.com/"),
            .publication(subdomain: "clifhigh"),
            "root slash publication URL"
        )
        expectEqual(
            r("https://clifhigh.substack.com/archive?sort=new"),
            .publication(subdomain: "clifhigh"),
            "archive publication URL"
        )
        expectEqual(
            r("https://clifhigh.substack.com/podcast?sort=top"),
            .publication(subdomain: "clifhigh"),
            "podcast publication URL"
        )

        for raw in [
            "https://clifhigh.substack.com/about",
            "https://clifhigh.substack.com/notes",
            "https://clifhigh.substack.com/p/",
        ] {
            if case .unsupported(let msg) = r(raw) {
                expect(msg.contains("/p/<slug>") && msg.contains("/archive"), "unsupported message names supported forms: \(msg)")
            } else {
                fail("Expected .unsupported for \(raw)")
            }
        }

        for raw in [
            "https://api.substack.com/api/v1/audio/upload/abc/src",
            "https://substack.com/",
            "https://www.substack.com/browse/technology",
            "https://substack.com/@clifhigh",
            "https://substack.com/@clifhigh/note/c-123",
            "https://open.substack.com/pub/clifhigh",
            "https://example.com/p/material-one-and-material-two",
        ] {
            expect(r(raw) == nil, "Expected nil route for \(raw)")
        }
    }

    static func testPostVideo(_ dir: String) {
        let data = loadFixture(dir, "post-video.json")
        let res = SubstackParser.parsePost(data: data, origin: "https://clifhigh.substack.com")
        guard case .media(let parsed) = res else {
            fail("post-video expected .media")
        }
        let info = parsed.info
        expectEqual(info.id, "227724282", "video id")
        expectEqual(info.title, "Material One and Material Two", "video title")
        expectEqual(info.site, "Substack", "video site")
        expectEqual(info.webpageURL, "https://clifhigh.substack.com/p/material-one-and-material-two", "video webpageURL")
        expectEqual(info.author, "clif high", "video author")
        expectEqual(info.uploadDate, "2026-12-03", "video uploadDate")
        expect(abs((info.duration ?? 0) - 65.4) < 0.2, "video duration ~65, got \(String(describing: info.duration))")
        expectEqual(
            parsed.hlsURL,
            "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=hls",
            "video hlsURL"
        )
        expectEqual(info.formats.count, 2, "video progressive format count")
        let mp4 = info.formats[0]
        expectEqual(mp4.id, "mp4", "mp4 id")
        expectEqual(
            mp4.url,
            "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=mp4",
            "mp4 src url"
        )
        expectEqual(mp4.ext, "mp4", "mp4 ext")
        expectEqual(mp4.proto, .http, "mp4 proto")
        expectEqual(mp4.vcodec, "avc1", "mp4 vcodec")
        expectEqual(mp4.acodec, "mp4a", "mp4 acodec")
        expectEqual(mp4.width, 1920, "mp4 width")
        expectEqual(mp4.height, 1080, "mp4 height")

        let mp3 = info.formats[1]
        expectEqual(mp3.id, "mp3", "mp3 id")
        expectEqual(
            mp3.url,
            "https://api.substack.com/api/v1/audio/upload/fbcc840d-5975-451d-9d45-d891ded2a5f7/src",
            "mp3 src url"
        )
        expectEqual(mp3.ext, "mp3", "mp3 ext")
        expectEqual(mp3.vcodec, "none", "mp3 vcodec")
        expectEqual(mp3.acodec, "mp3", "mp3 acodec")

        expectEqual(info.subtitles.count, 1, "video subtitle count")
        let sub = info.subtitles[0]
        expectEqual(sub.lang, "en", "sub lang")
        expectEqual(sub.name, "Substack transcript (en)", "sub name")
        expectEqual(sub.ext, "vtt", "sub ext")
        expectEqual(sub.isAutoGenerated, true, "sub auto")
        expect(sub.url.contains("en.vtt"), "sub url contains en.vtt")
    }

    static func testPostAudio(_ dir: String) {
        let data = loadFixture(dir, "post-audio.json")
        let res = SubstackParser.parsePost(data: data, origin: "https://clifhigh.substack.com")
        guard case .media(let parsed) = res else {
            fail("post-audio expected .media")
        }
        expect(parsed.hlsURL == nil, "post-audio should have no hlsURL")
        expectEqual(parsed.info.id, "179565817", "audio id")
        expectEqual(parsed.info.author, "clif high", "audio author")
        expectEqual(parsed.info.uploadDate, "2025-11-21", "audio date")
        expect(abs((parsed.info.duration ?? 0) - 1008.67) < 0.5, "audio duration")
        expectEqual(parsed.info.formats.count, 1, "audio format count")
        expectEqual(parsed.info.formats[0].id, "mp3", "audio format id")
        expectEqual(parsed.info.formats[0].ext, "mp3", "audio format ext")
        expectEqual(parsed.info.formats[0].vcodec, "none", "audio format vcodec")
        expectEqual(parsed.info.formats[0].acodec, "mp3", "audio format acodec")
        expectEqual(parsed.info.subtitles.count, 1, "audio subtitle count")
        expectEqual(parsed.info.subtitles[0].lang, "en", "audio subtitle lang")
        expectEqual(parsed.info.subtitles[0].ext, "vtt", "audio subtitle ext")
    }

    static func testPostText(_ dir: String) {
        let data = loadFixture(dir, "post-text.json")
        let res = SubstackParser.parsePost(data: data, origin: "https://clifhigh.substack.com")
        guard case .noMedia = res else {
            fail("post-text expected .noMedia")
        }
    }

    static func testPostPaid(_ dir: String) {
        // post-paid.json is derived from post-audio.json with audience set to "only_paid"
        // because clifhigh.substack.com has no paid posts.
        let data = loadFixture(dir, "post-paid.json")
        let res = SubstackParser.parsePost(data: data, origin: "https://clifhigh.substack.com")
        guard case .subscribersOnly(let audience) = res else {
            fail("post-paid expected .subscribersOnly")
        }
        expectEqual(audience, "only_paid", "paid audience")
        expect(
            SubstackParser.subscribersOnlyMessage(audience: audience).contains("audience: only_paid"),
            "subscribersOnly message includes audience"
        )

        // Also check free_unlock_required == true blocks even when audience == "everyone".
        let unlockJSON = Data(#"{"id":1,"slug":"locked","title":"Locked","audience":"everyone","free_unlock_required":true,"podcast_url":"https://api.substack.com/api/v1/audio/upload/x/src"}"#.utf8)
        let unlockRes = SubstackParser.parsePost(data: unlockJSON, origin: "https://clifhigh.substack.com")
        guard case .subscribersOnly = unlockRes else {
            fail("free_unlock_required expected .subscribersOnly")
        }
    }

    static func testByID(_ dir: String) {
        let data = loadFixture(dir, "by-id.json")
        let res = SubstackParser.parseByID(data: data)
        guard case .resolved(let subdomain, let postRes) = res else {
            fail("by-id expected .resolved")
        }
        expectEqual(subdomain, "clifhigh", "by-id subdomain")
        guard case .media(let parsed) = postRes else {
            fail("by-id expected .media post")
        }
        expectEqual(parsed.info.id, "227724282", "by-id post id")
        expectEqual(parsed.info.formats.count, 2, "by-id format count")
        expectEqual(
            parsed.hlsURL,
            "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=hls",
            "by-id hlsURL uses publication subdomain origin"
        )
    }

    static func testArchiveListing(_ dir: String) async {
        // archive-page2.json is derived from the captured cursor page 2 with nextCursor set to null.
        let page1 = loadFixture(dir, "archive-page1.json")
        let page2 = loadFixture(dir, "archive-page2.json")
        var fetchedURLs: [String] = []
        var delayCalls = 0

        let listing: SubstackListingResult
        do {
            listing = try await SubstackParser.listPublication(
                subdomain: "clifhigh",
                fetchPage: { url in
                    fetchedURLs.append(url)
                    if fetchedURLs.count == 1 { return page1 }
                    if fetchedURLs.count == 2 { return page2 }
                    fail("Unexpected third archive fetch: \(url)")
                },
                delay: {
                    delayCalls += 1
                }
            )
        } catch {
            fail("listPublication threw unexpectedly: \(error)")
        }

        expectEqual(fetchedURLs.count, 2, "archive fetch count")
        expectEqual(
            fetchedURLs[0],
            "https://clifhigh.substack.com/api/v1/archive?sort=new&limit=25",
            "page 1 archive URL"
        )
        let expectedCursor = SubstackParser.percentEncodeCursor("eyJwb3N0X2RhdGUiOiIyMDI2LTA3LTIxVDE5OjI5OjAzLjk5NDEzOVoifQ==")
        expectEqual(
            fetchedURLs[1],
            "https://clifhigh.substack.com/api/v1/archive?sort=new&limit=25&cursor=\(expectedCursor)",
            "page 2 archive URL with encoded cursor"
        )
        expectEqual(delayCalls, 1, "archive delay count")

        guard case .ok(let info) = listing else {
            fail("archive expected .ok")
        }
        expectEqual(info.id, "clifhigh", "archive id")
        expectEqual(info.title, "clifhigh", "archive title")
        expectEqual(info.site, "Substack", "archive site")
        expectEqual(info.webpageURL, "https://clifhigh.substack.com/archive", "archive webpageURL")
        expectEqual(info.author, "clif high", "archive author")
        expect(info.formats.isEmpty, "archive formats must be empty")

        // page1 has 3 free video/audio posts + 3 text posts; page2 has 1 free video/audio post + 3 text posts.
        expectEqual(info.entries.count, 4, "archive kept entry count")
        expectEqual(info.entries.map(\.id), ["227724282", "227561276", "227556298", "201036101"], "archive entry ids")
        expectEqual(
            info.entries[0].url,
            "https://clifhigh.substack.com/p/material-one-and-material-two",
            "entry 0 url"
        )
        expectEqual(
            info.entries[3].url,
            "https://clifhigh.substack.com/p/deflation-and-the-obvious-way-out",
            "entry 3 url"
        )
        expectEqual(info.entries[0].author, "clif high", "entry 0 author")
        expectEqual(info.entries[0].uploadDate, "2026-12-03", "entry 0 uploadDate")
    }

    static func testRepeatedCursorStops(_ dir: String) async {
        let page1 = loadFixture(dir, "archive-page1.json")
        var fetches = 0
        var delays = 0
        do {
            let result = try await SubstackParser.listPublication(
                subdomain: "clifhigh",
                fetchPage: { _ in
                    fetches += 1
                    return page1
                },
                delay: {
                    delays += 1
                }
            )
            guard case .ok(let info) = result else {
                fail("repeated cursor expected .ok")
            }
            expectEqual(fetches, 2, "repeated cursor stops after 2 fetches")
            expectEqual(delays, 1, "repeated cursor calls delay once")
            expectEqual(info.entries.count, 3, "repeated cursor deduplicates entries")
        } catch {
            fail("repeated cursor threw: \(error)")
        }
    }

    static func testArchiveEdgeCases(_ dir: String) async {
        // Bare JSON array root + subscriber-only post filtered out.
        let bareArray = Data("""
        [
          {"id":10,"slug":"paid-one","title":"Paid","audience":"only_paid","free_unlock_required":false,"podcast_url":"https://api.substack.com/api/v1/audio/upload/p1/src"},
          {"id":11,"slug":"free-one","title":"Free","audience":"everyone","free_unlock_required":false,"podcast_url":"https://api.substack.com/api/v1/audio/upload/f1/src","post_date":"2026-12-01T00:00:00Z","publishedBylines":[{"name":"Author A"}]}
        ]
        """.utf8)
        do {
            let res = try await SubstackParser.listPublication(
                subdomain: "demo",
                fetchPage: { _ in bareArray },
                delay: {}
            )
            guard case .ok(let info) = res else { fail("bare array expected .ok") }
            expectEqual(info.entries.count, 1, "bare array keeps only free media post")
            expectEqual(info.entries[0].url, "https://demo.substack.com/p/free-one", "bare array entry url")
        } catch {
            fail("bare array threw: \(error)")
        }

        // Failed page must throw (never silently partial).
        let page1 = loadFixture(dir, "archive-page1.json")
        var call = 0
        var threw = false
        do {
            _ = try await SubstackParser.listPublication(
                subdomain: "clifhigh",
                fetchPage: { _ in
                    call += 1
                    if call == 1 { return page1 }
                    throw NSError(domain: "test", code: 429)
                },
                delay: {}
            )
        } catch {
            threw = true
        }
        expect(threw, "failed second page must throw")
    }
}
