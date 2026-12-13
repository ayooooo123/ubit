import Foundation

private var failures = 0

private func expect(_ cond: Bool, _ msg: String, file: String = #file, line: Int = #line) {
    if !cond {
        fputs("FAIL \(file):\(line): \(msg)\n", stderr)
        failures += 1
    }
}

private func expectThrows(_ expected: TranscriptError, _ msg: String, _ body: () throws -> Void, line: Int = #line) {
    do {
        try body()
        expect(false, "\(msg): expected \(expected), got success", line: line)
    } catch let e as TranscriptError {
        expect(e == expected, "\(msg): expected \(expected), got \(e)", line: line)
    } catch {
        expect(false, "\(msg): expected \(expected), got \(error)", line: line)
    }
}

@main
struct TranscriptTests {
    static func main() async {
        let dir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "tests/fixtures/transcript")

        // 1. WebVTT: header, NOTE and STYLE blocks skipped; tags stripped; entities decoded;
        //    independent captions keep their timing and Unicode.
        do {
            let doc = try Transcript.load(file: dir.appendingPathComponent("sample.vtt"))
            let texts = doc.cues.map(\.text)
            expect(texts == [
                "Welcome to the Café & bakery",
                "Welcome to the Café & bakery",
                "東京のラーメンは美味しい 🍜",
                "ﾊﾛｰ ワールド",
                "مرحبا بالعالم",
                "spread over two lines",
            ], "vtt texts: \(texts)")
            expect(doc.cues.prefix(2).map(\.start) == [1, 3.5] && doc.cues.prefix(2).map(\.end) == [3.5, 5], "independent timings")
            expect(doc.cues.last?.start == 3723.0, "hour timestamp parsed")

            let stamped = Transcript.timestampedText(doc.cues).components(separatedBy: "\n")
            expect(stamped.first == "[0:01] Welcome to the Café & bakery", "first stamped line: \(stamped.first ?? "nil")")
            expect(stamped.last == "[1:02:03] spread over two lines", "hour stamp: \(stamped.last ?? "nil")")
            expect(Transcript.plainText(doc.cues) == texts.joined(separator: "\n"), "plain text has no stamps")

            // 2. Search ignores case, accents and width.
            expect(Transcript.filtered(doc.cues, query: "CAFE").map(\.start) == [1, 3.5], "accent/case search")
            expect(Transcript.filtered(doc.cues, query: "ラーメン").count == 1, "Japanese search")
            expect(Transcript.filtered(doc.cues, query: "ハロー").count == 1, "half-width katakana matches full-width query")
            expect(Transcript.filtered(doc.cues, query: "بالعالم").count == 1, "Arabic search")
            expect(Transcript.filtered(doc.cues, query: "🍜").count == 1, "emoji search")
            expect(Transcript.filtered(doc.cues, query: "  ").count == doc.cues.count, "blank query keeps all")
            expect(Transcript.filtered(doc.cues, query: "zebra").isEmpty, "no match is empty")
        } catch {
            expect(false, "sample.vtt failed: \(error)")
        }

        for vtt in [false, true] {
            let separator = vtt ? "." : ","
            let header = vtt ? "WEBVTT\n\n" : ""
            let raw = [(1, "I"), (2, "I agree."), (3, "I agree."), (6, "I agree. Really.")]
                .map { start, text in
                    "\(start)\n00:00:0\(start)\(separator)000 --> 00:00:0\(start + 1)\(separator)000\n\(text)"
                }.joined(separator: "\n\n")
            let cues = Transcript.cues(fromRaw: header + raw)
            expect(Transcript.plainText(cues) == "I\nI agree.\nI agree.\nI agree. Really.", "independent repeats: \(cues)")
            let matches = Transcript.filtered(cues, query: "I agree.")
            expect(Transcript.timestampedText(matches) == "[0:02] I agree.\n[0:03] I agree.\n[0:06] I agree. Really.", "search and gap: \(matches)")
        }

        let gap = Transcript.cues(fromRaw: """
        WEBVTT

        00:00:00.000 --> 00:00:01.000
        Hello

        00:00:01.000 --> 00:00:01.010
        Hello

        00:00:01.110 --> 00:00:02.000
        Hello
        again
        """)
        expect(Transcript.plainText(gap) == "Hello\nHello\nHello again", "a gap breaks the rolling sequence")

        // 1b. YouTube auto-caption VTT rolls: each cue repeats the previous line, plus 10 ms repeat cues.
        do {
            let doc = try Transcript.load(file: dir.appendingPathComponent("youtube-auto.vtt"))
            let lines = Transcript.timestampedText(doc.cues).components(separatedBy: "\n")
            expect(lines == [
                "[0:00] so today we bake bread",
                "[0:03] with flour and café water",
                "[0:05] then we wait",
            ], "rolling auto-captions shown once each: \(lines)")
        } catch {
            expect(false, "youtube-auto.vtt: \(error)")
        }

        // 3. SRT with CRLF and comma decimals.
        do {
            let doc = try Transcript.load(file: dir.appendingPathComponent("sample.srt"))
            expect(doc.cues.map(\.text) == ["SRT uses commas", "Über Straße — naïve"], "srt texts: \(doc.cues.map(\.text))")
            expect(doc.cues.first?.start == 0.5, "srt comma decimal")
            expect(Transcript.filtered(doc.cues, query: "uber naive").count == 0, "query must be contiguous")
            expect(Transcript.filtered(doc.cues, query: "naive").count == 1, "srt diacritic search")
        } catch {
            expect(false, "sample.srt failed: \(error)")
        }

        // 4. YouTube XML behind a UTF-8 byte-order mark.
        do {
            let doc = try Transcript.load(file: dir.appendingPathComponent("youtube.xml"))
            expect(doc.cues.map(\.text) == ["It's \"quoted\"", "Ελληνικά κείμενο"], "xml texts: \(doc.cues.map(\.text))")
        } catch {
            expect(false, "youtube.xml failed: \(error)")
        }

        // 5. Malformed and empty caption files give the clear empty error, not a crash or blank output.
        expectThrows(.emptyCaptionFile, "malformed.vtt") { _ = try Transcript.load(file: dir.appendingPathComponent("malformed.vtt")) }
        expectThrows(.emptyCaptionFile, "empty.vtt") { _ = try Transcript.load(file: dir.appendingPathComponent("empty.vtt")) }

        // 6. Invalid UTF-8 bytes are replaced, and the readable cue survives.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ubit-transcript-\(UUID().uuidString).srt")
        var bytes = Data("1\n00:00:01,000 --> 00:00:02,000\nok ".utf8)
        bytes.append(contentsOf: [0xFF, 0xFE])
        bytes.append(Data(" end\n".utf8))
        try? bytes.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            let doc = try Transcript.load(file: tmp)
            expect(doc.cues.count == 1 && doc.cues[0].text.hasPrefix("ok ") && doc.cues[0].text.hasSuffix(" end"), "invalid UTF-8 cue: \(doc.cues)")
        } catch {
            expect(false, "invalid UTF-8 file failed: \(error)")
        }

        // 7. Stamps.
        expect(Transcript.stamp(0) == "0:00" && Transcript.stamp(59.9) == "0:59" && Transcript.stamp(3600) == "1:00:00", "stamp format")
        expect(Transcript.stamp(-4) == "0:00", "negative stamp clamps")

        // 8. Page captions: missing tracks and missing language fail before any request;
        //    language prefix picks a regional track; a refused caption URL reports a download failure.
        let client = HTTPClient(cookies: CookieVault.load(source: "none"))
        let bare = MediaInfo(id: "x", title: "No captions", site: "Test", webpageURL: "https://example.test/x")
        do {
            _ = try await Transcript.load(info: bare, lang: "", client: client)
            expect(false, "no captions should throw")
        } catch let e as TranscriptError {
            expect(e == .noCaptions, "no captions: \(e)")
            expect(e.localizedDescription == "no captions available for this video", "no captions message")
        } catch {
            expect(false, "no captions wrong error: \(error)")
        }

        let tracks = [
            SubtitleTrack(lang: "de", name: "Deutsch", url: "http://127.0.0.1:1/de.vtt"),
            SubtitleTrack(lang: "en-US", name: "English", url: "http://127.0.0.1:1/en.vtt", isAutoGenerated: true),
        ]
        expect(Transcript.selectTrack(tracks, lang: "en")?.lang == "en-US", "prefix match picks en-US")
        expect(Transcript.selectTrack(tracks, lang: "EN-us")?.lang == "en-US", "case-insensitive match")
        expect(Transcript.selectTrack(tracks, lang: "")?.lang == "de", "empty lang picks the human track")
        expect(Transcript.selectTrack(tracks, lang: "fr") == nil, "missing lang is nil")
        expect(Transcript.availableLangs(tracks) == ["de", "en-us"], "available langs sorted")

        var withTracks = bare
        withTracks.subtitles = tracks
        do {
            _ = try await Transcript.load(info: withTracks, lang: "fr", client: client)
            expect(false, "missing language should throw")
        } catch let e as TranscriptError {
            expect(e == .noLanguage("fr", available: ["de", "en-us"]), "no language: \(e)")
            expect(e.localizedDescription == "no captions in fr (available: de, en-us)", "no language message: \(e.localizedDescription)")
        } catch {
            expect(false, "missing language wrong error: \(error)")
        }
        do {
            _ = try await Transcript.load(info: withTracks, lang: "de", client: client)
            expect(false, "refused caption URL should throw")
        } catch let e as TranscriptError {
            if case .captionDownloadFailed = e {} else { expect(false, "refused URL: \(e)") }
        } catch {
            expect(false, "refused URL wrong error: \(error)")
        }

        // 9. Page captions happy path, still offline: serve the fixtures on 127.0.0.1 and let the real
        //    HTTPClient fetch the chosen track.
        let port = 18_000 + Int.random(in: 0..<2_000)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        server.arguments = ["python3", "-m", "http.server", String(port), "--bind", "127.0.0.1", "--directory", dir.path]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        do {
            try server.run()
            defer { server.terminate() }
            var served = withTracks
            served.subtitles = [
                SubtitleTrack(lang: "en", name: "English", url: "http://127.0.0.1:\(port)/sample.srt"),
                SubtitleTrack(lang: "ja", name: "日本語", url: "http://127.0.0.1:\(port)/sample.vtt"),
            ]
            var doc: TranscriptDocument?
            for _ in 0..<50 where doc == nil {
                doc = try? await Transcript.load(info: served, lang: "ja", client: client)
                if doc == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
            }
            expect(doc?.lang == "ja" && doc?.name == "日本語", "served track metadata: \(String(describing: doc))")
            let cues = doc?.cues ?? []
            expect(cues.count == 6 && cues[2].text == "東京のラーメンは美味しい 🍜", "served cues: \(cues)")
            expect(cues.starts(with: [
                TranscriptCue(start: 1, end: 3.5, text: "Welcome to the Café & bakery"),
                TranscriptCue(start: 3.5, end: 5, text: "Welcome to the Café & bakery"),
            ]), "served repeats must retain both time ranges: \(cues)")
            expect(doc?.source == "https://example.test/x", "source is the page URL")
        } catch {
            expect(false, "could not start python3 http.server: \(error)")
        }

        if failures > 0 {
            fputs("transcript tests: FAIL (\(failures) failure(s))\n", stderr)
            exit(1)
        }
        print("transcript tests: PASS")
    }
}
