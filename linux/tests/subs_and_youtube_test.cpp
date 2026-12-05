#include "../src/engine.hpp"
#include <cassert>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <string>
#include <sys/stat.h>
#include <vector>

using namespace ubit;

static Json make_caption(const std::string& lang, const std::string& url, bool is_auto = false) {
    Json ct = Json::object();
    ct["languageCode"] = lang;
    ct["baseUrl"] = url;
    Json nm = Json::object();
    nm["simpleText"] = lang;
    ct["name"] = std::move(nm);
    if (is_auto) ct["kind"] = "asr";
    return ct;
}

static Json make_player_resp(
    const std::string& status,
    const std::vector<Json>& captions = {},
    const std::vector<Json>& formats = {},
    const std::string& pub_date = "2024-06-01"
) {
    Json r = Json::object();
    Json ps = Json::object(); ps["status"] = status;
    r["playabilityStatus"] = std::move(ps);
    Json vd = Json::object();
    vd["videoId"] = "dQw4w9WgXcQ";
    vd["title"] = "Sample Video";
    vd["author"] = "Sample Author";
    vd["lengthSeconds"] = "120";
    r["videoDetails"] = std::move(vd);
    if (!pub_date.empty()) {
        Json pm = Json::object(); pm["publishDate"] = pub_date;
        Json mf = Json::object(); mf["playerMicroformatRenderer"] = std::move(pm);
        r["microformat"] = std::move(mf);
    }
    if (!captions.empty()) {
        Json arr = Json::array();
        for (const auto& c : captions) arr.a.push_back(c);
        Json tl = Json::object(); tl["captionTracks"] = std::move(arr);
        Json cap = Json::object(); cap["playerCaptionsTracklistRenderer"] = std::move(tl);
        r["captions"] = std::move(cap);
    }
    if (!formats.empty()) {
        Json arr = Json::array();
        for (const auto& f : formats) arr.a.push_back(f);
        Json sd = Json::object(); sd["adaptiveFormats"] = std::move(arr);
        r["streamingData"] = std::move(sd);
    }
    return r;
}

int main() {
    // 1. Caption-only `--subs-only` flow makes ZERO media byte / HLS requests and upgrades mixed xpe per-language
    {
        std::vector<std::string> player_calls;
        int tail_calls = 0;
        int hls_calls = 0;
        Json sample_fmt = Json::object();
        sample_fmt["itag"] = (int64_t)140;
        sample_fmt["url"] = "https://media.example.test/a.m4a";
        sample_fmt["mimeType"] = "audio/mp4";
        sample_fmt["contentLength"] = "5000000";

        Json watch_resp = make_player_resp("OK", {
            make_caption("en", "https://captions.example.test/t?v=1&exp=xpe", true),
            make_caption("fr", "https://captions.example.test/t?v=1&lang=fr", false),
        }, {sample_fmt});

        Json ios_resp = make_player_resp("OK", {
            make_caption("en", "https://captions.example.test/t?v=1&exp=xpo", true),
            make_caption("de", "https://captions.example.test/t?v=1&lang=de", true),
        });

        MediaInfo info = YouTubeExtractor::extract_video_with_deps(
            "dQw4w9WgXcQ",
            /*subs_only=*/true,
            [&]() { return YouTubeExtractor::WatchContext{"CgtTEST", watch_resp, 200}; },
            [&](const auto& prof, const std::string&) {
                player_calls.push_back(prof.name);
                return YouTubeExtractor::PlayerCallResult{ios_resp, 200};
            },
            [&](const std::string&, int64_t, const std::string&) { ++tail_calls; return true; },
            [&](const std::string&, const std::string&) { ++hls_calls; return std::vector<MediaFormat>{}; }
        );

        assert(tail_calls == 0);
        assert(hls_calls == 0);
        assert(player_calls.size() == 1 && player_calls[0] == "IOS");
        assert(info.formats.empty());
        assert(info.subtitles.size() == 3);
        bool saw_en_xpo = false, saw_fr = false, saw_de = false;
        for (const auto& s : info.subtitles) {
            if (s.lang == "en" && s.url.find("exp=xpo") != std::string::npos) saw_en_xpo = true;
            if (s.lang == "fr" && s.url.find("lang=fr") != std::string::npos) saw_fr = true;
            if (s.lang == "de" && s.url.find("lang=de") != std::string::npos) saw_de = true;
        }
        assert(saw_en_xpo && saw_fr && saw_de);
    }

    // 1b. subs_only with valid non-xpe watch captions makes ZERO player calls
    {
        int player_calls = 0;
        Json watch_resp = make_player_resp("OK", {
            make_caption("en", "https://captions.example.test/t?v=1", false)
        });
        MediaInfo info = YouTubeExtractor::extract_video_with_deps(
            "dQw4w9WgXcQ",
            /*subs_only=*/true,
            [&]() { return YouTubeExtractor::WatchContext{"CgtTEST", watch_resp, 200}; },
            [&](const auto&, const std::string&) { ++player_calls; return YouTubeExtractor::PlayerCallResult{Json(), 200}; },
            [&](const std::string&, int64_t, const std::string&) { assert(false); return false; },
            [&](const std::string&, const std::string&) { assert(false); return std::vector<MediaFormat>{}; }
        );
        assert(player_calls == 0);
        assert(info.subtitles.size() == 1);
    }

    // 2. Normal mode preserves earlier valid captions and never calls IOS twice
    {
        std::vector<std::string> player_calls;
        Json sample_fmt = Json::object();
        sample_fmt["itag"] = (int64_t)140;
        sample_fmt["url"] = "https://media.example.test/a.m4a";
        sample_fmt["mimeType"] = "audio/mp4";
        sample_fmt["contentLength"] = "3000000";

        MediaInfo info = YouTubeExtractor::extract_video_with_deps(
            "dQw4w9WgXcQ",
            /*subs_only=*/false,
            [&]() { return YouTubeExtractor::WatchContext{"CgtTEST", Json(), 200}; },
            [&](const auto& prof, const std::string&) -> YouTubeExtractor::PlayerCallResult {
                player_calls.push_back(prof.name);
                if (std::string(prof.name) == "VISIONOS") {
                    return {make_player_resp("OK", {make_caption("es", "https://captions.example.test/es", false)}, {sample_fmt}), 200};
                }
                if (std::string(prof.name) == "IOS") {
                    return {make_player_resp("OK", {make_caption("en", "https://captions.example.test/en?exp=xpe", true)}, {sample_fmt}), 200};
                }
                // TVHTML5 wins stream probe with no captions
                return {make_player_resp("OK", {}, {sample_fmt}), 200};
            },
            [&](const std::string&, int64_t, const std::string& ua) {
                return ua.find("Tizen") != std::string::npos;
            },
            [&](const std::string&, const std::string&) { return std::vector<MediaFormat>{}; }
        );
        int ios_cnt = 0;
        for (const auto& p : player_calls) if (p == "IOS") ++ios_cnt;
        assert(ios_cnt == 1);
        bool has_es = false, has_en = false;
        for (const auto& s : info.subtitles) {
            if (s.lang == "es") has_es = true;
            if (s.lang == "en") has_en = true;
        }
        assert(has_es && has_en);
    }

    // 3. Retry-After parsing and terminal 429 stopping profile switch immediately
    {
        const int64_t now_epoch = 1796484960; // 2026-12-05 15:36:00 GMT
        assert(HTTPClient::parse_retry_after_ms("7", now_epoch) == 7000);
        assert(HTTPClient::parse_retry_after_ms("Sat, 05 Dec 2026 15:36:12 GMT", now_epoch) == 12000);
        assert(HTTPClient::parse_retry_after_ms("invalid", now_epoch) == -1);
        assert(HTTPClient::compute_retry_delay_ms(429, "9", 0, 60000, now_epoch) == 9000);
        assert(HTTPClient::compute_retry_delay_ms(429, "120", 0, 60000, now_epoch) == -1);
        assert(HTTPClient::compute_retry_delay_ms(503, "4", 0, 60000, now_epoch) == 4000);
        assert(HTTPClient::compute_retry_delay_ms(429, "", 1, 60000, now_epoch) == 700);

        // Terminal 429 on first profile stops immediately
        std::vector<std::string> calls_429;
        bool threw = false;
        try {
            (void)YouTubeExtractor::extract_video_with_deps(
                "dQw4w9WgXcQ",
                false,
                [&]() { return YouTubeExtractor::WatchContext{"CgtTEST", Json(), 200}; },
                [&](const auto& prof, const std::string&) {
                    calls_429.push_back(prof.name);
                    return YouTubeExtractor::PlayerCallResult{Json(), 429};
                },
                [&](const std::string&, int64_t, const std::string&) { return false; },
                [&](const std::string&, const std::string&) { return std::vector<MediaFormat>{}; }
            );
        } catch (const std::exception& ex) {
            threw = std::string(ex.what()).find("429") != std::string::npos;
        }
        assert(threw);
        assert(calls_429.size() == 1 && calls_429[0] == "VISIONOS");

        // Terminal 429 on watch page makes zero player calls
        int player_after_watch_429 = 0;
        threw = false;
        try {
            (void)YouTubeExtractor::extract_video_with_deps(
                "dQw4w9WgXcQ",
                true,
                [&]() { return YouTubeExtractor::WatchContext{"", Json(), 429}; },
                [&](const auto&, const std::string&) {
                    ++player_after_watch_429;
                    return YouTubeExtractor::PlayerCallResult{Json(), 200};
                },
                [&](const std::string&, int64_t, const std::string&) { return false; },
                [&](const std::string&, const std::string&) { return std::vector<MediaFormat>{}; }
            );
        } catch (const std::exception& ex) {
            threw = std::string(ex.what()).find("429") != std::string::npos;
        }
        assert(threw);
        assert(player_after_watch_429 == 0);
    }

    // 4. Subtitle human-over-auto selection & collision-safe output paths + unwritable failure
    {
        std::vector<SubtitleTrack> tracks = {
            {"en", "English (auto)", "https://example.test/auto.vtt", "vtt", true},
            {"en", "English", "https://example.test/human.vtt", "vtt", false},
            {"en", "English (auto 2)", "https://example.test/auto2.vtt", "vtt", true},
            {"e", "Short", "https://example.test/e.vtt", "vtt", false},
            {"fr", "French", "https://example.test/fr.vtt", "vtt", false},
        };
        auto chosen = choose_subtitles(tracks, "en");
        assert(chosen.size() == 1);
        assert(chosen[0].lang == "en");
        assert(!chosen[0].is_auto);
        assert(chosen[0].url == "https://example.test/human.vtt");

        fs::path tmp = fs::temp_directory_path() / "ubit-cpp-subs-test";
        std::error_code ec;
        fs::remove_all(tmp, ec);
        fs::create_directories(tmp, ec);

        fs::path existing = tmp / "sample.en.vtt";
        write_file_atomic(existing, "EXISTING", 8);

        fs::path resolved_stem = resolve_subs_only_stem(tmp / "sample", {"en"}, true);
        assert(resolved_stem.filename().string() == "sample (2)");

        fs::path unique_vtt = unique_destination_path(existing);
        assert(unique_vtt.filename().string() == "sample.en (2).vtt");

        // Unwritable directory must throw on write_file_atomic
        fs::path ro_dir = tmp / "readonly";
        fs::create_directories(ro_dir, ec);
        ::chmod(ro_dir.c_str(), 0500);
        bool write_threw = false;
        try {
            write_file_atomic(ro_dir / "sample.info.json", "{}", 2);
        } catch (const std::exception&) {
            write_threw = true;
        }
        ::chmod(ro_dir.c_str(), 0700);
        fs::remove_all(tmp, ec);
        assert(write_threw);
    }

    std::puts("subs_and_youtube_test PASSED");
    return 0;
}
