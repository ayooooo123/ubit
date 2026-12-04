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
        testPostPaidAndGate(dir)
        testByID(dir)
        testTruncatedJSON(dir)
        await testFinalize(dir)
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
            r("https://clifhigh.substack.com?utm_source=x"),
            .publication(subdomain: "clifhigh"),
            "query-only publication URL"
        )
        expectEqual(
            r("https://clifhigh.substack.com#top"),
            .publication(subdomain: "clifhigh"),
            "fragment-only publication URL"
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
            "https://open.substack.com/pub/evil.com%23/p/x",
            "https://bad_sub.substack.com/p/x",
            "https://clifhigh.substack.com/p/a%2Fb",
            "https://clifhigh.substack.com/p/..",
        ] {
            if case .unsupported(let msg) = r(raw) {
                expectEqual(msg, SubstackParser.unsupportedURLMessage, "unsupported message for \(raw)")
            } else {
                fail("Expected .unsupported for \(raw), got \(String(describing: r(raw)))")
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
        expectEqual(
            parsed.mp4URL,
            "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=mp4",
            "video mp4URL"
        )
        expectEqual(info.formats.count, 1, "video direct format count (mp4 is fallback only)")
        let mp3 = info.formats[0]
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
        expect(parsed.mp4URL == nil, "post-audio should have no mp4URL")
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

    static func testPostPaidAndGate(_ dir: String) {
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

        // Fail-closed free_unlock_required gate: only absent, null, or JSON false are free.
        for unlockLiteral in ["true", #""true""#, #""false""#, "1", "0", "{}"] {
            let json = Data(#"{"id":1,"slug":"locked","title":"Locked","audience":"everyone","free_unlock_required":\#(unlockLiteral),"podcast_url":"https://api.substack.com/api/v1/audio/upload/x/src"}"#.utf8)
            let gateRes = SubstackParser.parsePost(data: json, origin: "https://clifhigh.substack.com")
            guard case .subscribersOnly = gateRes else {
                fail("free_unlock_required=\(unlockLiteral) expected .subscribersOnly")
            }
        }

        let freeCases: [(String, String)] = [
            ("absent", #"{"id":2,"slug":"free-absent","title":"Free","audience":"everyone","podcast_url":"https://api.substack.com/api/v1/audio/upload/x/src"}"#),
            ("null", #"{"id":3,"slug":"free-null","title":"Free","audience":"everyone","free_unlock_required":null,"podcast_url":"https://api.substack.com/api/v1/audio/upload/x/src"}"#),
            ("false", #"{"id":4,"slug":"free-false","title":"Free","audience":"everyone","free_unlock_required":false,"podcast_url":"https://api.substack.com/api/v1/audio/upload/x/src"}"#),
        ]
        for (label, raw) in freeCases {
            let gateRes = SubstackParser.parsePost(data: Data(raw.utf8), origin: "https://clifhigh.substack.com")
            guard case .media = gateRes else {
                fail("free_unlock_required=\(label) expected .media")
            }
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
        expectEqual(parsed.info.formats.count, 1, "by-id direct format count")
        expectEqual(
            parsed.hlsURL,
            "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=hls",
            "by-id hlsURL uses publication subdomain origin"
        )
        expectEqual(
            parsed.mp4URL,
            "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=mp4",
            "by-id mp4URL uses publication subdomain origin"
        )

        // Invalid publication.subdomain must produce .invalid (no fallback to canonical_url).
        guard var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var pub = root["publication"] as? [String: Any] else {
            fail("by-id fixture JSON structure")
        }
        pub["subdomain"] = "evil.com"
        root["publication"] = pub
        guard let badData = try? JSONSerialization.data(withJSONObject: root) else {
            fail("serialize modified by-id fixture")
        }
        if case .invalid = SubstackParser.parseByID(data: badData) {
            // ok
        } else {
            fail("by-id with publication.subdomain=evil.com expected .invalid")
        }
    }

    static func testTruncatedJSON(_ dir: String) {
        let archiveRaw = String(decoding: loadFixture(dir, "archive-page1.json"), as: UTF8.self)
        guard let range = archiveRaw.range(of: "\"posts\": [") ?? archiveRaw.range(of: "\"posts\":[") else {
            fail("archive fixture missing posts key")
        }
        let truncatedArchive = Data(archiveRaw[..<range.upperBound].utf8)
        var archiveErr: String? = nil
        do {
            _ = try SubstackParser.parseArchivePage(data: truncatedArchive)
            fail("truncated archive JSON must throw")
        } catch {
            archiveErr = error.localizedDescription
        }
        expectEqual(archiveErr, SubstackParser.invalidArchiveJSONMessage, "truncated archive exact error")

        let videoData = loadFixture(dir, "post-video.json")
        let truncatedVideo = videoData.prefix(videoData.count / 2)
        let postRes = SubstackParser.parsePost(data: Data(truncatedVideo), origin: "https://clifhigh.substack.com")
        if case .invalid(let msg) = postRes {
            expectEqual(msg, SubstackParser.invalidPostJSONMessage, "truncated post exact error")
        } else {
            fail("truncated video post expected .invalid")
        }

        let byIDData = loadFixture(dir, "by-id.json")
        let truncatedByID = byIDData.prefix(byIDData.count / 2)
        let byIDRes = SubstackParser.parseByID(data: Data(truncatedByID))
        if case .invalid(let msg) = byIDRes {
            expectEqual(msg, SubstackParser.invalidByIDJSONMessage, "truncated by-id exact error")
        } else {
            fail("truncated by-id expected .invalid")
        }
    }

    static func testFinalize(_ dir: String) async {
        let videoData = loadFixture(dir, "post-video.json")
        let parsed = SubstackParser.parsePost(data: videoData, origin: "https://clifhigh.substack.com")
        let expectedHLS = "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=hls"
        let expectedMP4 = "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=mp4"
        let expectedMP3 = "https://api.substack.com/api/v1/audio/upload/fbcc840d-5975-451d-9d45-d891ded2a5f7/src"

        // Case 1: HLS returns formats -> mp4 resolve never called, no mp4 format.
        do {
            var resolvedCalls: [String] = []
            var hlsCalls: [String] = []
            let fin = try await SubstackParser.finalizePost(
                parsed,
                resolve: { url in
                    resolvedCalls.append(url)
                    if url == expectedHLS { return "https://stream.mux.com/abc.m3u8?token=1" }
                    if url == expectedMP3 { return "https://substackcdn.com/audio/transcoded.mp3" }
                    fail("Unexpected resolve URL when HLS succeeds: \(url)")
                },
                hlsFormats: { playlist in
                    hlsCalls.append(playlist)
                    return [
                        MediaFormat(id: "hls-720p", url: "https://stream.mux.com/720.m3u8", ext: "mp4", proto: .hls, vcodec: "avc1", acodec: "mp4a", width: 1280, height: 720)
                    ]
                }
            )
            expectEqual(resolvedCalls, [expectedHLS, expectedMP3], "HLS-ok recorded resolve calls")
            expectEqual(hlsCalls, ["https://stream.mux.com/abc.m3u8?token=1"], "HLS-ok playlist URL")
            guard case .ok(let info) = fin else { fail("HLS-ok expected .ok") }
            expect(!info.formats.contains(where: { $0.id == "mp4" }), "HLS-ok must not include mp4 format")
            expectEqual(info.formats.map(\.id), ["hls-720p", "mp3"], "HLS-ok format IDs")
            expectEqual(info.formats[1].url, "https://substackcdn.com/audio/transcoded.mp3", "HLS-ok resolved mp3 url")
        } catch {
            fail("HLS-ok finalize threw unexpectedly: \(error)")
        }

        // Case 2: HLS returns no formats -> mp4 resolved once, no width/height.
        do {
            var resolvedCalls: [String] = []
            let fin = try await SubstackParser.finalizePost(
                parsed,
                resolve: { url in
                    resolvedCalls.append(url)
                    if url == expectedHLS { return "https://stream.mux.com/empty.m3u8" }
                    if url == expectedMP4 { return "https://stream.mux.com/abc/medium.mp4?token=2" }
                    if url == expectedMP3 { return "https://substackcdn.com/audio/transcoded.mp3" }
                    fail("Unexpected resolve URL in mp4 fallback: \(url)")
                },
                hlsFormats: { _ in [] }
            )
            expectEqual(resolvedCalls, [expectedHLS, expectedMP4, expectedMP3], "mp4-fallback recorded resolve calls")
            guard case .ok(let info) = fin else { fail("mp4-fallback expected .ok") }
            expectEqual(info.formats.map(\.id), ["mp4", "mp3"], "mp4-fallback format IDs")
            let mp4 = info.formats[0]
            expectEqual(mp4.url, "https://stream.mux.com/abc/medium.mp4?token=2", "mp4 resolved url")
            expect(mp4.width == nil && mp4.height == nil, "mp4 fallback must have no width/height")
        } catch {
            fail("mp4-fallback finalize threw unexpectedly: \(error)")
        }

        // Case 3: Every resolve throws -> .error result, not a raw thrown error.
        do {
            var resolvedCalls: [String] = []
            let fin = try await SubstackParser.finalizePost(
                parsed,
                resolve: { url in
                    resolvedCalls.append(url)
                    throw SubstackParserError("resolve boom")
                },
                hlsFormats: { _ in
                    fail("hlsFormats must not be called when hls resolve fails")
                }
            )
            expectEqual(resolvedCalls, [expectedHLS, expectedMP4, expectedMP3], "all-fail recorded resolve calls")
            if case .error(let msg) = fin {
                expectEqual(msg, "resolve boom", "all-fail error message")
            } else {
                fail("all-fail expected .error result")
            }
        } catch {
            fail("all-fail finalize must return .error, not throw: \(error)")
        }
    }

    static func testArchiveListing(_ dir: String) async {
        // archive-page2.json is derived from the captured cursor page 2 with nextCursor set to null.
        let page1 = loadFixture(dir, "archive-page1.json")
        let page2 = loadFixture(dir, "archive-page2.json")
        var fetchedURLs: [String] = []
        var events: [String] = []

        let listing: SubstackListingResult
        do {
            listing = try await SubstackParser.listPublication(
                subdomain: "clifhigh",
                fetchPage: { url in
                    events.append("fetch")
                    fetchedURLs.append(url)
                    if fetchedURLs.count == 1 { return page1 }
                    if fetchedURLs.count == 2 { return page2 }
                    fail("Unexpected third archive fetch: \(url)")
                },
                delay: {
                    events.append("delay")
                }
            )
        } catch {
            fail("listPublication threw unexpectedly: \(error)")
        }

        expectEqual(events, ["fetch", "delay", "fetch"], "archive exact fetch/delay order")
        expectEqual(fetchedURLs.count, 2, "archive fetch count")
        expectEqual(
            fetchedURLs[0],
            "https://clifhigh.substack.com/api/v1/archive?sort=new&limit=25",
            "page 1 archive URL"
        )
        expectEqual(
            fetchedURLs[1],
            "https://clifhigh.substack.com/api/v1/archive?sort=new&limit=25&cursor=eyJwb3N0X2RhdGUiOiIyMDI2LTA3LTIxVDE5OjI5OjAzLjk5NDEzOVoifQ%3D%3D",
            "page 2 literal archive URL with %3D%3D cursor"
        )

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
        // Bare JSON array root + gate edge cases + invalid slug skipped.
        let bareArray = Data("""
        [
          {"id":10,"slug":"paid-one","title":"Paid","audience":"only_paid","free_unlock_required":false,"podcast_url":"https://api.substack.com/api/v1/audio/upload/p1/src"},
          {"id":11,"slug":"str-true","title":"Locked","audience":"everyone","free_unlock_required":"true","podcast_url":"https://api.substack.com/api/v1/audio/upload/p2/src"},
          {"id":12,"slug":"str-false","title":"Locked","audience":"everyone","free_unlock_required":"false","podcast_url":"https://api.substack.com/api/v1/audio/upload/p3/src"},
          {"id":13,"slug":"num-one","title":"Locked","audience":"everyone","free_unlock_required":1,"podcast_url":"https://api.substack.com/api/v1/audio/upload/p4/src"},
          {"id":14,"slug":"num-zero","title":"Locked","audience":"everyone","free_unlock_required":0,"podcast_url":"https://api.substack.com/api/v1/audio/upload/p5/src"},
          {"id":15,"slug":"../x","title":"BadSlug","audience":"everyone","free_unlock_required":false,"podcast_url":"https://api.substack.com/api/v1/audio/upload/p6/src"},
          {"id":16,"slug":"free-absent","title":"Free Absent","audience":"everyone","podcast_url":"https://api.substack.com/api/v1/audio/upload/f1/src","post_date":"2026-12-01T00:00:00Z","publishedBylines":[{"name":"Author A"}]},
          {"id":17,"slug":"free-null","title":"Free Null","audience":"everyone","free_unlock_required":null,"podcast_url":"https://api.substack.com/api/v1/audio/upload/f2/src"},
          {"id":18,"slug":"free-false","title":"Free False","audience":"everyone","free_unlock_required":false,"podcast_url":"https://api.substack.com/api/v1/audio/upload/f3/src"}
        ]
        """.utf8)
        do {
            let res = try await SubstackParser.listPublication(
                subdomain: "demo",
                fetchPage: { _ in bareArray },
                delay: {}
            )
            guard case .ok(let info) = res else { fail("bare array expected .ok") }
            expectEqual(info.entries.map(\.id), ["16", "17", "18"], "archive gate + slug filtering")
            expectEqual(info.entries[0].url, "https://demo.substack.com/p/free-absent", "bare array entry url")
        } catch {
            fail("bare array threw: \(error)")
        }

        // Empty page ends listing even if nextCursor is present.
        var emptyFetches = 0
        do {
            let emptyRes = try await SubstackParser.listPublication(
                subdomain: "demo",
                fetchPage: { _ in
                    emptyFetches += 1
                    return Data(#"{"posts":[],"nextCursor":"should-not-follow"}"#.utf8)
                },
                delay: {}
            )
            guard case .noMedia = emptyRes else { fail("empty page expected .noMedia") }
            expectEqual(emptyFetches, 1, "empty page must not follow nextCursor")
        } catch {
            fail("empty page threw: \(error)")
        }

        // Failed second page must throw with exact error text.
        let page1 = loadFixture(dir, "archive-page1.json")
        var call = 0
        var caughtMessage: String? = nil
        do {
            _ = try await SubstackParser.listPublication(
                subdomain: "clifhigh",
                fetchPage: { _ in
                    call += 1
                    if call == 1 { return page1 }
                    throw SubstackParserError("HTTP 429")
                },
                delay: {}
            )
            fail("failed second page must throw")
        } catch {
            caughtMessage = error.localizedDescription
        }
        expectEqual(caughtMessage, "HTTP 429", "failed second page exact error text")

        // maxPages: 3 with unique cursor every page -> exactly 3 fetches, then limit error.
        var limitFetches = 0
        var limitMessage: String? = nil
        do {
            _ = try await SubstackParser.listPublication(
                subdomain: "demo",
                maxPages: 3,
                fetchPage: { _ in
                    limitFetches += 1
                    return Data(#"{"posts":[{"id":\#(limitFetches),"slug":"p-\#(limitFetches)","title":"P","audience":"everyone","free_unlock_required":false,"podcast_url":"https://api.substack.com/api/v1/audio/upload/x/src"}],"nextCursor":"cur-\#(limitFetches)"}"#.utf8)
                },
                delay: {}
            )
            fail("maxPages=3 must throw limit error")
        } catch {
            limitMessage = error.localizedDescription
        }
        expectEqual(limitFetches, 3, "maxPages=3 fetch count")
        expectEqual(limitMessage, "Substack archive listing stopped after 3 pages.", "maxPages=3 exact error message")
    }
}
