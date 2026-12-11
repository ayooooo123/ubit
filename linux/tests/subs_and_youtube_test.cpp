#define UBIT_NO_MAIN
#include "../src/main.cpp"
#include <atomic>
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <string>
#include <sys/stat.h>
#include <thread>
#include <vector>

using namespace ubit;

struct LoopbackStaticServer {
    int listen_fd = -1;
    int port = 0;
    std::atomic<int> hits{0};
    std::atomic<bool> stop{false};
    std::string raw_response;
    std::thread worker;

    explicit LoopbackStaticServer(std::string resp) : raw_response(std::move(resp)) {
        listen_fd = ::socket(AF_INET, SOCK_STREAM, 0);
        assert(listen_fd >= 0);
        int one = 1;
        ::setsockopt(listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr.sin_port = 0;
        assert(::bind(listen_fd, (sockaddr*)&addr, sizeof(addr)) == 0);
        assert(::listen(listen_fd, 16) == 0);
        socklen_t alen = sizeof(addr);
        assert(::getsockname(listen_fd, (sockaddr*)&addr, &alen) == 0);
        port = ntohs(addr.sin_port);
        worker = std::thread([this]() {
            while (!stop.load()) {
                int cfd = ::accept(listen_fd, nullptr, nullptr);
                if (cfd < 0) break;
                char buf[2048];
                (void)::recv(cfd, buf, sizeof(buf), 0);
                if (stop.load()) {
                    ::close(cfd);
                    break;
                }
                ++hits;
                (void)::send(cfd, raw_response.data(), raw_response.size(), 0);
                ::close(cfd);
            }
        });
    }

    ~LoopbackStaticServer() {
        stop.store(true);
        if (port > 0) {
            int wake_fd = ::socket(AF_INET, SOCK_STREAM, 0);
            if (wake_fd >= 0) {
                sockaddr_in addr{};
                addr.sin_family = AF_INET;
                addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
                addr.sin_port = htons((uint16_t)port);
                (void)::connect(wake_fd, (sockaddr*)&addr, sizeof(addr));
                ::close(wake_fd);
            }
        }
        if (worker.joinable()) worker.join();
        if (listen_fd >= 0) {
            ::close(listen_fd);
            listen_fd = -1;
        }
    }

    std::string url(const std::string& path) const {
        return "http://127.0.0.1:" + std::to_string(port) + path;
    }
};

struct Loopback429Server : LoopbackStaticServer {
    Loopback429Server()
        : LoopbackStaticServer(
              "HTTP/1.1 429 Too Many Requests\r\n"
              "Retry-After: 120\r\n"
              "Content-Length: 0\r\n"
              "Connection: close\r\n\r\n"
          ) {}
};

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
    const std::string& pub_date = "2024-06-01",
    const std::string& hls_manifest_url = ""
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
    if (!formats.empty() || !hls_manifest_url.empty()) {
        Json sd = Json::object();
        if (!formats.empty()) {
            Json arr = Json::array();
            for (const auto& f : formats) arr.a.push_back(f);
            sd["adaptiveFormats"] = std::move(arr);
        }
        if (!hls_manifest_url.empty()) {
            sd["hlsManifestUrl"] = hls_manifest_url;
        }
        r["streamingData"] = std::move(sd);
    }
    return r;
}

int main() {
    int passed_cases = 0;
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
        ++passed_cases;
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
        ++passed_cases;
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
        ++passed_cases;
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

        // Oversized Retry-After delta-seconds and far-future HTTP-date cap safely without overflow
        assert(HTTPClient::parse_retry_after_ms("99999999999999999999", now_epoch) == 86400LL * 365LL * 1000LL);
        assert(HTTPClient::compute_retry_delay_ms(429, "99999999999999999999", 0, 60000, now_epoch) == -1);
        assert(HTTPClient::parse_retry_after_ms("Fri, 31 Dec 9999 23:59:59 GMT", now_epoch) == 86400LL * 365LL * 1000LL);
        assert(HTTPClient::compute_retry_delay_ms(429, "Fri, 31 Dec 9999 23:59:59 GMT", 0, 60000, now_epoch) == -1);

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
        } catch (const RateLimitException& ex) {
            threw = std::string(ex.what()).find("429") != std::string::npos;
        }
        assert(threw);
        assert(player_after_watch_429 == 0);

        // Terminal media range 429 in verify_tail_playable stops immediately (1 player POST + 1 range GET, NO profile switch)
        {
            Loopback429Server srv;
            HTTPClient client;
            Json sample_fmt = Json::object();
            sample_fmt["itag"] = (int64_t)140;
            sample_fmt["url"] = srv.url("/videoplayback");
            sample_fmt["mimeType"] = "audio/mp4";
            sample_fmt["contentLength"] = "5000000";

            std::vector<std::string> range_player_calls;
            bool caught_429 = false;
            try {
                (void)YouTubeExtractor::extract_video_with_deps(
                    "dQw4w9WgXcQ",
                    false,
                    [&]() { return YouTubeExtractor::WatchContext{"CgtTEST", Json(), 200}; },
                    [&](const auto& prof, const std::string&) {
                        range_player_calls.push_back(prof.name);
                        return YouTubeExtractor::PlayerCallResult{make_player_resp("OK", {}, {sample_fmt}), 200};
                    },
                    [&](const std::string& url, int64_t clen, const std::string& ua) {
                        return YouTubeExtractor::verify_tail_playable(client, url, clen, ua);
                    },
                    [&](const std::string&, const std::string&) { return std::vector<MediaFormat>{}; }
                );
            } catch (const RateLimitException&) {
                caught_429 = true;
            }
            assert(caught_429);
            assert(range_player_calls.size() == 1 && range_player_calls[0] == "VISIONOS");
            assert(srv.hits.load() == 1);
        }

        // Terminal HLS manifest 429 stops immediately before IOS fallback (1 player POST + 1 HLS GET)
        {
            Loopback429Server srv;
            HTTPClient client;
            std::vector<std::string> hls_player_calls;
            bool caught_429 = false;
            try {
                (void)YouTubeExtractor::extract_video_with_deps(
                    "dQw4w9WgXcQ",
                    false,
                    [&]() { return YouTubeExtractor::WatchContext{"CgtTEST", Json(), 200}; },
                    [&](const auto& prof, const std::string&) {
                        hls_player_calls.push_back(prof.name);
                        return YouTubeExtractor::PlayerCallResult{
                            make_player_resp(
                                "OK",
                                {make_caption("en", "https://captions.example.test/t?exp=xpe", false)},
                                {},
                                "2024-06-01",
                                srv.url("/master.m3u8")
                            ),
                            200
                        };
                    },
                    [&](const std::string&, int64_t, const std::string&) { return false; },
                    [&](const std::string& manifest, const std::string& ua) {
                        return HLSEngine::extract_formats(client, manifest, {{"User-Agent", ua}}, "hls");
                    }
                );
            } catch (const RateLimitException&) {
                caught_429 = true;
            }
            assert(caught_429);
            assert(hls_player_calls.size() == 1 && hls_player_calls[0] == "VISIONOS");
            assert(srv.hits.load() == 1);
        }

        // Persisted preferred client runs first and is reported on success
        {
            std::vector<std::string> preferred_calls;
            std::string chosen_client;
            std::string chosen_visitor;
            Json sample_fmt = Json::object();
            sample_fmt["itag"] = (int64_t)18;
            sample_fmt["url"] = "https://media.example.test/v.mp4";
            sample_fmt["mimeType"] = "video/mp4";
            sample_fmt["contentLength"] = "1000000";
            (void)YouTubeExtractor::extract_video_with_deps(
                "dQw4w9WgXcQ",
                false,
                [&]() { return YouTubeExtractor::WatchContext{"CgtTEST", Json(), 200}; },
                [&](const auto& prof, const std::string&) {
                    preferred_calls.push_back(prof.name);
                    return YouTubeExtractor::PlayerCallResult{make_player_resp("OK", {}, {sample_fmt}), 200};
                },
                [&](const std::string&, int64_t, const std::string&) { return true; },
                [&](const std::string&, const std::string&) { return std::vector<MediaFormat>{}; },
                "IOS",
                [&](const std::string& name, const std::string& visitor) {
                    chosen_client = name;
                    chosen_visitor = visitor;
                }
            );
            assert(preferred_calls.size() == 1 && preferred_calls[0] == "IOS");
            assert(chosen_client == "IOS");
            assert(chosen_visitor == "CgtTEST");
        }

        // VISIONOS 1.04 request spec matches NewPipe v0.27.1 wire format and appends &cpn= to stream URLs
        {
            auto prof = YouTubeExtractor::visionos_profile_spec();
            auto spec = YouTubeExtractor::build_player_request("VQH8ZTgna3Q", prof, "CgtVISITOR", "AbCdEfGh12345678", "tParam123456");
            assert(spec.url == "https://youtubei.googleapis.com/youtubei/v1/player?prettyPrint=false&t=tParam123456&id=VQH8ZTgna3Q");
            assert(spec.headers["User-Agent"] == "com.google.visionos.youtube/1.04(RealityDevice17,1; U; CPU visionOS 26_6_0 like Mac OS X; US)");
            assert(spec.headers["X-Goog-Api-Format-Version"] == "2");
            assert(spec.headers.find("X-YouTube-Client-Name") == spec.headers.end());
            assert(spec.headers.find("Origin") == spec.headers.end());
            assert(spec.body["cpn"].str() == "AbCdEfGh12345678");
            assert(spec.body["context"]["client"]["clientVersion"].str() == "1.04");
            assert(spec.body["context"]["client"]["clientScreen"].str() == "WATCH");
            assert(spec.body["context"]["client"]["platform"].str() == "MOBILE");
            assert(spec.body["context"]["client"]["osVersion"].str() == "26.6.0.23O770");
            assert(spec.body["context"]["client"]["visitorData"].str() == "CgtVISITOR");
            assert(!spec.body["context"]["client"].has("userAgent"));
            assert(YouTubeExtractor::append_cpn("https://rr1.googlevideo.com/videoplayback?itag=140", "AbCdEfGh12345678")
                == "https://rr1.googlevideo.com/videoplayback?itag=140&cpn=AbCdEfGh12345678");
            assert(YouTubeExtractor::append_cpn("https://rr1.googlevideo.com/videoplayback?itag=140&cpn=existing", "AbCdEfGh12345678")
                == "https://rr1.googlevideo.com/videoplayback?itag=140&cpn=existing");

            Json fmt_with_cpn = Json::object();
            fmt_with_cpn["itag"] = (int64_t)140;
            fmt_with_cpn["url"] = "https://rr1.googlevideo.com/videoplayback?itag=140";
            fmt_with_cpn["mimeType"] = "audio/mp4";
            fmt_with_cpn["contentLength"] = "3000000";
            std::string probed_url;
            MediaInfo cpn_info = YouTubeExtractor::extract_video_with_deps(
                "VQH8ZTgna3Q",
                false,
                [&]() { return YouTubeExtractor::WatchContext{"CgtVISITOR", Json(), 200}; },
                [&](const auto&, const std::string&) {
                    Json r = make_player_resp("OK", {}, {fmt_with_cpn});
                    r["_ubitCpn"] = "AbCdEfGh12345678";
                    return YouTubeExtractor::PlayerCallResult{std::move(r), 200};
                },
                [&](const std::string& url, int64_t, const std::string&) {
                    probed_url = url;
                    return true;
                },
                [&](const std::string&, const std::string&) { return std::vector<MediaFormat>{}; }
            );
            assert(probed_url == "https://rr1.googlevideo.com/videoplayback?itag=140&cpn=AbCdEfGh12345678");
            assert(!cpn_info.formats.empty() && cpn_info.formats[0].url == probed_url);
        }
        ++passed_cases;
    }

    // 4. Linux CLI entry (`run_get`) passes `opts.subs_only` on first extractor call + final subtitle selection
    {
        fs::path cli_tmp = fs::temp_directory_path() / "ubit-cpp-cli-subs-test";
        std::error_code ec;
        fs::remove_all(cli_tmp, ec);
        fs::create_directories(cli_tmp, ec);
        ::setenv("UBIT_CONFIG_DIR", cli_tmp.c_str(), 1);

        bool observed_subs_only = false;
        int cli_tail_calls = 0;
        int cli_hls_calls = 0;
        bool download_called = false;
        std::string selected_url;

        Json sample_fmt = Json::object();
        sample_fmt["itag"] = (int64_t)140;
        sample_fmt["url"] = "https://media.example.test/a.m4a";
        sample_fmt["mimeType"] = "audio/mp4";
        sample_fmt["contentLength"] = "5000000";

        Json watch_blocked_human = make_player_resp("OK", {
            make_caption("en", "https://captions.example.test/t?v=1&exp=xpe", false),
        }, {sample_fmt});
        Json ios_usable_auto = make_player_resp("OK", {
            make_caption("en", "https://captions.example.test/t?v=1&exp=xpo", true),
        });

        int rc = run_get(
            {"--subs-only", "--sub-langs", "en", "--no-library", "--quiet", "-o", cli_tmp.string(), "https://www.youtube.com/watch?v=dQw4w9WgXcQ"},
            [&](const std::string&, const HTTPClient&, bool subs_only) -> MediaInfo {
                observed_subs_only = subs_only;
                return YouTubeExtractor::extract_video_with_deps(
                    "dQw4w9WgXcQ",
                    subs_only,
                    [&]() { return YouTubeExtractor::WatchContext{"CgtTEST", watch_blocked_human, 200}; },
                    [&](const auto&, const std::string&) { return YouTubeExtractor::PlayerCallResult{ios_usable_auto, 200}; },
                    [&](const std::string&, int64_t, const std::string&) { ++cli_tail_calls; return true; },
                    [&](const std::string&, const std::string&) { ++cli_hls_calls; return std::vector<MediaFormat>{}; }
                );
            },
            [&](const std::string&, const MediaInfo* pre, const Settings&, const DownloadOpts& opts, const EventCallbacks&, std::atomic<bool>&) -> fs::path {
                download_called = true;
                assert(opts.subs_only);
                assert(pre != nullptr);
                assert(pre->formats.empty());
                auto final_subs = choose_subtitles(pre->subtitles, opts.sub_langs);
                assert(final_subs.size() == 1);
                selected_url = final_subs[0].url;
                return cli_tmp / "out.en.vtt";
            }
        );
        assert(rc == 0);
        assert(observed_subs_only);
        assert(cli_tail_calls == 0);
        assert(cli_hls_calls == 0);
        assert(download_called);
        assert(selected_url.find("exp=xpo") != std::string::npos);

        // Normal CLI download passes subs_only == false on first extractor call
        bool normal_subs_only = true;
        int rc2 = run_get(
            {"--no-library", "--quiet", "-o", cli_tmp.string(), "https://www.youtube.com/watch?v=dQw4w9WgXcQ"},
            [&](const std::string&, const HTTPClient&, bool subs_only) -> MediaInfo {
                normal_subs_only = subs_only;
                MediaInfo inf;
                inf.id = "dQw4w9WgXcQ";
                inf.title = "Sample";
                inf.site = "YouTube";
                MediaFormat mf;
                mf.id = "140"; mf.url = "https://media.example.test/a.m4a"; mf.ext = "m4a";
                inf.formats.push_back(mf);
                return inf;
            },
            [&](const std::string&, const MediaInfo*, const Settings&, const DownloadOpts& opts, const EventCallbacks&, std::atomic<bool>&) -> fs::path {
                assert(!opts.subs_only);
                return cli_tmp / "out.m4a";
            }
        );
        assert(rc2 == 0);
        assert(!normal_subs_only);
        fs::remove_all(cli_tmp, ec);
        ++passed_cases;
    }

    // 5. Subtitle usability + human-over-auto selection, collision-safe normal/subs-only paths & existing sidecar protection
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

        // Blocked xpe human track loses to usable auto track regardless of order
        std::vector<SubtitleTrack> mixed = {
            {"en", "English", "https://captions.example.test/t?v=1&exp=xpe", "vtt", false},
            {"en", "English (auto)", "https://captions.example.test/t?v=1&exp=xpo", "vtt", true},
        };
        auto mixed_chosen = choose_subtitles(mixed, "en");
        assert(mixed_chosen.size() == 1);
        assert(mixed_chosen[0].url.find("exp=xpo") != std::string::npos);
        assert(mixed_chosen[0].is_auto);

        std::vector<SubtitleTrack> mixed_rev = {mixed[1], mixed[0]};
        auto mixed_rev_chosen = choose_subtitles(mixed_rev, "en");
        assert(mixed_rev_chosen.size() == 1);
        assert(mixed_rev_chosen[0].url.find("exp=xpo") != std::string::npos);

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

        // Normal download avoids replacing existing sidecar metadata when no matching media file exists
        fs::path existing_info = tmp / "onlysidecar.info.json";
        write_file_atomic(existing_info, "{\"existing\":true}", 17);
        fs::path resolved_media_info = resolve_download_path(tmp / "onlysidecar.mp4", {}, true);
        assert(resolved_media_info.filename().string() == "onlysidecar (2).mp4");

        fs::path resolved_media_no_info = resolve_download_path(tmp / "onlysidecar.mp4", {}, false);
        assert(resolved_media_no_info.filename().string() == "onlysidecar.mp4");

        fs::path resolved_media_vtt = resolve_download_path(tmp / "sample.mp4", {"en"}, false);
        assert(resolved_media_vtt.filename().string() == "sample (2).mp4");

        // write_sidecar_info_json refuses to overwrite an existing .info.json
        MediaInfo sample_info;
        sample_info.id = "id1";
        sample_info.title = "Sample";
        sample_info.site = "YouTube";
        sample_info.webpage_url = "https://www.youtube.com/watch?v=dQw4w9WgXcQ";
        bool overwrite_threw = false;
        try {
            write_sidecar_info_json(sample_info, tmp / "onlysidecar", nullptr, {});
        } catch (const std::exception&) {
            overwrite_threw = true;
        }
        assert(overwrite_threw);
        assert(read_file_text(existing_info) == "{\"existing\":true}");

        write_sidecar_info_json(sample_info, tmp / "fresh", nullptr, {{"en", "fresh.en.vtt"}});
        assert(read_file_text(tmp / "fresh.info.json").find("\"id\"") != std::string::npos);

        // TOCTOU race test: force a competing publish between the exists check and the atomic no-replace publish
        {
            fs::path race_dir = tmp / "race";
            fs::create_directories(race_dir, ec);
            MediaInfo loser_info = sample_info;
            loser_info.id = "loser";
            loser_info.title = "Loser Metadata";

            MediaInfo winner_info = sample_info;
            winner_info.id = "winner";
            winner_info.title = "Winner Metadata";

            bool hook_ran = false;
            bool race_threw = false;
            try {
                write_sidecar_info_json(loser_info, race_dir / "shared", nullptr, {}, [&]() {
                    hook_ran = true;
                    // While loser's unique staging file is on disk, winner publishes the same stem
                    write_sidecar_info_json(winner_info, race_dir / "shared", nullptr, {});
                });
            } catch (const std::exception&) {
                race_threw = true;
            }
            assert(hook_ran);
            assert(race_threw);

            std::string final_json = read_file_text(race_dir / "shared.info.json");
            assert(final_json.find("\"winner\"") != std::string::npos);
            assert(final_json.find("\"loser\"") == std::string::npos);

            // Verify zero leftover staging temp files remain in race_dir
            int file_count = 0;
            for (const auto& entry : fs::directory_iterator(race_dir)) {
                ++file_count;
                assert(entry.path().filename().string() == "shared.info.json");
            }
            assert(file_count == 1);
            ++passed_cases;
        }

        // Fault-injection tests: (a) capability-error rename(2) fallback & non-capability failure,
        // (b) stage fsync/close EIO, (c) post-open exception guard, (d) unlink-after-link failure,
        // (e) native exclusive-rename backend verification
        {
            const std::string payload = "{\"id\":\"fault\"}";

            // (a1) On capability errors (EINVAL, EOPNOTSUPP, ENOSYS, EPERM, EXDEV) from both
            // exclusive rename and link(), fall back to plain rename(2) of the fsynced staged file
            // when the destination is absent.
            for (int link_err : {EINVAL, EOPNOTSUPP, ENOSYS, EPERM, EXDEV}) {
                fs::path fdir = tmp / ("fault_cap_" + std::to_string(link_err));
                fs::create_directories(fdir, ec);
                fs::path target = fdir / "sidecar.info.json";

                bool rename_called = false;
                AtomicPublishOps ops;
                ops.rename_excl_fn = [link_err](const char*, const char*) { errno = link_err; return -1; };
                ops.link_fn = [link_err](const char*, const char*) { errno = link_err; return -1; };
                ops.rename_fn = [&](const char* src, const char* dst) {
                    rename_called = true;
                    return ::rename(src, dst);
                };

                write_file_atomic_noreplace(target, payload.data(), payload.size(), {}, &ops);
                assert(rename_called);
                assert(read_file_text(target) == payload);
                int remaining = 0;
                for (const auto& _ : fs::directory_iterator(fdir)) { (void)_; ++remaining; }
                assert(remaining == 1);

                // Re-check before plain rename(2) must catch an existing target without calling rename(2).
                bool rename_called_again = false;
                ops.rename_fn = [&](const char* src, const char* dst) {
                    rename_called_again = true;
                    return ::rename(src, dst);
                };
                bool exist_threw = false;
                const std::string other = "{\"id\":\"other\"}";
                try {
                    write_file_atomic_noreplace(target, other.data(), other.size(), {}, &ops);
                } catch (const std::exception& ex) {
                    exist_threw = std::string(ex.what()).find("already exists") != std::string::npos;
                }
                assert(exist_threw);
                assert(!rename_called_again);
                assert(read_file_text(target) == payload);
                remaining = 0;
                for (const auto& _ : fs::directory_iterator(fdir)) { (void)_; ++remaining; }
                assert(remaining == 1);
            }
            ++passed_cases;

            // (a1-lstat-eperm) If destination lookup returns EPERM (not confirmed ENOENT) with an
            // existing target, refuse to call plain rename(2), keep target unchanged, and remove stage.
            {
                fs::path ldir = tmp / "fault_lstat_eperm";
                fs::create_directories(ldir, ec);
                fs::path target = ldir / "sidecar.info.json";
                write_file_atomic(target, payload.data(), payload.size());

                bool rename_called = false;
                AtomicPublishOps ops;
                ops.rename_excl_fn = [](const char*, const char*) { errno = EPERM; return -1; };
                ops.link_fn = [](const char*, const char*) { errno = EPERM; return -1; };
                ops.lstat_fn = [](const char*, struct stat*) { errno = EPERM; return -1; };
                ops.rename_fn = [&](const char* src, const char* dst) {
                    rename_called = true;
                    return ::rename(src, dst);
                };

                bool threw = false;
                const std::string overwrite = "{\"id\":\"should_not_overwrite\"}";
                try {
                    write_file_atomic_noreplace(target, overwrite.data(), overwrite.size(), {}, &ops);
                } catch (const std::exception&) {
                    threw = true;
                }
                assert(threw);
                assert(!rename_called);
                assert(read_file_text(target) == payload);
                int remaining = 0;
                for (const auto& _ : fs::directory_iterator(ldir)) { (void)_; ++remaining; }
                assert(remaining == 1);
                ++passed_cases;
            }

            // (a1-e2e) End-to-end download_single_item with EPERM from BOTH renameat2 and link()
            // (Termux shared storage / FAT-like overlay): sidecars are written in full and download succeeds.
            {
                const std::string vtt_body =
                    "WEBVTT\n\n00:00:01.000 --> 00:00:03.000\nHello from fallback test\n";
                LoopbackStaticServer vtt_srv(
                    "HTTP/1.1 200 OK\r\n"
                    "Content-Type: text/vtt\r\n"
                    "Content-Length: " + std::to_string(vtt_body.size()) + "\r\n"
                    "Connection: close\r\n\r\n" + vtt_body
                );

                fs::path e2e_dir = tmp / "fault_eperm_download_e2e";
                fs::path e2e_cfg = tmp / "fault_eperm_download_cfg";
                fs::create_directories(e2e_dir, ec);
                fs::create_directories(e2e_cfg, ec);

                MediaInfo pre;
                pre.id = "e2e1";
                pre.title = "Fallback Clip";
                pre.site = "YouTube";
                pre.webpage_url = "https://www.youtube.com/watch?v=dQw4w9WgXcQ";
                pre.subtitles.push_back({"en", "English", vtt_srv.url("/cap.vtt"), "vtt", false});

                Settings s;
                s.folder = e2e_dir.string();
                s.site_folders = false;
                s.playlist_folders = false;

                DownloadOpts opts = DownloadOpts::from_settings(s);
                opts.output_dir = e2e_dir.string();
                opts.subs_only = true;
                opts.download_subs = true;
                opts.external_subs = true;
                opts.write_info_json = true;
                opts.sub_langs = "en";
                opts.filename_tpl = "{title}";
                opts.cookie_source = "none";

                int rename_excl_hits = 0;
                int link_hits = 0;
                int rename_hits = 0;
                AtomicPublishOps eperm_ops;
                eperm_ops.rename_excl_fn = [&](const char*, const char*) {
                    ++rename_excl_hits;
                    errno = EPERM;
                    return -1;
                };
                eperm_ops.link_fn = [&](const char*, const char*) {
                    ++link_hits;
                    errno = EPERM;
                    return -1;
                };
                eperm_ops.rename_fn = [&](const char* src, const char* dst) {
                    ++rename_hits;
                    return ::rename(src, dst);
                };

                bool done_called = false;
                fs::path done_path;
                EventCallbacks cb;
                cb.on_done = [&](const fs::path& p, int64_t, double) {
                    done_called = true;
                    done_path = p;
                };
                std::atomic<bool> cancel_flag{false};

                fs::path saved = download_single_item(
                    pre.webpage_url,
                    &pre,
                    s,
                    opts,
                    cb,
                    cancel_flag,
                    e2e_cfg,
                    &eperm_ops
                );
                assert(done_called);
                assert(saved == done_path);
                assert(rename_excl_hits == 2);
                assert(link_hits == 2);
                assert(rename_hits == 2);

                fs::path vtt_out = e2e_dir / "Fallback Clip.en.vtt";
                fs::path info_out = e2e_dir / "Fallback Clip.info.json";
                assert(fs::exists(vtt_out));
                assert(fs::exists(info_out));
                assert(read_file_text(vtt_out).find("Hello from fallback test") != std::string::npos);
                std::string info_text = read_file_text(info_out);
                assert(info_text.find("\"id\": \"e2e1\"") != std::string::npos);
                assert(info_text.find("Fallback Clip.en.vtt") != std::string::npos);
                int out_count = 0;
                for (const auto& _ : fs::directory_iterator(e2e_dir)) { (void)_; ++out_count; }
                assert(out_count == 2);
                ++passed_cases;
            }

            // (a1b) Non-capability link() errors (e.g. EACCES, ENOSPC) must NOT fall back to plain rename(2),
            // must leave no final file, and must clean up the staging file.
            for (int hard_err : {EACCES, ENOSPC}) {
                fs::path hdir = tmp / ("fault_noncap_" + std::to_string(hard_err));
                fs::create_directories(hdir, ec);
                fs::path target = hdir / "sidecar.info.json";

                bool rename_called = false;
                AtomicPublishOps ops;
                ops.rename_excl_fn = [](const char*, const char*) { errno = ENOSYS; return -1; };
                ops.link_fn = [hard_err](const char*, const char*) { errno = hard_err; return -1; };
                ops.rename_fn = [&](const char*, const char*) { rename_called = true; return 0; };

                bool threw = false;
                try {
                    write_file_atomic_noreplace(target, payload.data(), payload.size(), {}, &ops);
                } catch (const std::exception&) {
                    threw = true;
                }
                assert(threw);
                assert(!rename_called);
                assert(!fs::exists(target));
                int remaining = 0;
                for (const auto& _ : fs::directory_iterator(hdir)) { (void)_; ++remaining; }
                assert(remaining == 0);
            }
            ++passed_cases;

            // (a1c) If plain rename(2) itself fails on the capability fallback, clean up the stage and leave no final file.
            {
                fs::path rdir = tmp / "fault_plain_rename_eio";
                fs::create_directories(rdir, ec);
                fs::path target = rdir / "sidecar.info.json";

                AtomicPublishOps ops;
                ops.rename_excl_fn = [](const char*, const char*) { errno = ENOSYS; return -1; };
                ops.link_fn = [](const char*, const char*) { errno = EPERM; return -1; };
                ops.rename_fn = [](const char*, const char*) { errno = EIO; return -1; };

                bool threw = false;
                try {
                    write_file_atomic_noreplace(target, payload.data(), payload.size(), {}, &ops);
                } catch (const std::exception&) {
                    threw = true;
                }
                assert(threw);
                assert(!fs::exists(target));
                int remaining = 0;
                for (const auto& _ : fs::directory_iterator(rdir)) { (void)_; ++remaining; }
                assert(remaining == 0);
                ++passed_cases;
            }

            // (a2) When exclusive rename is unsupported (ENOSYS) and link() succeeds, publish works cleanly
            // and still refuses EEXIST without replacing.
            {
                fs::path ldir = tmp / "fault_link_ok";
                fs::create_directories(ldir, ec);
                fs::path target = ldir / "sidecar.info.json";

                AtomicPublishOps ops;
                ops.rename_excl_fn = [](const char*, const char*) { errno = ENOSYS; return -1; };

                write_file_atomic_noreplace(target, payload.data(), payload.size(), {}, &ops);
                assert(read_file_text(target) == payload);
                int remaining = 0;
                for (const auto& _ : fs::directory_iterator(ldir)) { (void)_; ++remaining; }
                assert(remaining == 1);

                bool eexist_threw = false;
                const std::string other = "{\"id\":\"other\"}";
                try {
                    write_file_atomic_noreplace(target, other.data(), other.size(), {}, &ops);
                } catch (const std::exception&) {
                    eexist_threw = true;
                }
                assert(eexist_threw);
                assert(read_file_text(target) == payload);
                remaining = 0;
                for (const auto& _ : fs::directory_iterator(ldir)) { (void)_; ++remaining; }
                assert(remaining == 1);
                ++passed_cases;
            }

            // (b1) Stage fsync() EIO must fail before publish, leave no final file, and clean up stage.
            {
                fs::path sdir = tmp / "fault_fsync_eio";
                fs::create_directories(sdir, ec);
                fs::path target = sdir / "sidecar.info.json";

                bool publish_reached = false;
                AtomicPublishOps ops;
                ops.fsync_fn = [](int) { errno = EIO; return -1; };
                ops.rename_excl_fn = [&](const char*, const char*) { publish_reached = true; return 0; };
                ops.link_fn = [&](const char*, const char*) { publish_reached = true; return 0; };

                bool threw = false;
                try {
                    write_file_atomic_noreplace(
                        target,
                        payload.data(),
                        payload.size(),
                        [&]() { publish_reached = true; },
                        &ops
                    );
                } catch (const std::exception&) {
                    threw = true;
                }
                assert(threw);
                assert(!publish_reached);
                assert(!fs::exists(target));
                int remaining = 0;
                for (const auto& _ : fs::directory_iterator(sdir)) { (void)_; ++remaining; }
                assert(remaining == 0);
                ++passed_cases;
            }

            // (b2) Stage close() EIO must fail before publish, leave no final file, and clean up stage.
            {
                fs::path cdir = tmp / "fault_close_eio";
                fs::create_directories(cdir, ec);
                fs::path target = cdir / "sidecar.info.json";

                bool publish_reached = false;
                AtomicPublishOps ops;
                ops.close_fn = [](int fd) {
                    (void)::close(fd);
                    errno = EIO;
                    return -1;
                };
                ops.rename_excl_fn = [&](const char*, const char*) { publish_reached = true; return 0; };
                ops.link_fn = [&](const char*, const char*) { publish_reached = true; return 0; };

                bool threw = false;
                try {
                    write_file_atomic_noreplace(
                        target,
                        payload.data(),
                        payload.size(),
                        [&]() { publish_reached = true; },
                        &ops
                    );
                } catch (const std::exception&) {
                    threw = true;
                }
                assert(threw);
                assert(!publish_reached);
                assert(!fs::exists(target));
                int remaining = 0;
                for (const auto& _ : fs::directory_iterator(cdir)) { (void)_; ++remaining; }
                assert(remaining == 0);
                ++passed_cases;
            }

            // (c) Exception right after open() (e.g. bad_alloc) must close the fd AND unlink the staging file.
            {
                fs::path odir = tmp / "fault_after_open";
                fs::create_directories(odir, ec);
                fs::path target = odir / "sidecar.info.json";

                int opened_fd = -1;
                int closed_fd = -1;
                fs::path stage_path;
                AtomicPublishOps ops;
                ops.after_open_fn = [&](int fd, const fs::path& sp) {
                    opened_fd = fd;
                    stage_path = sp;
                    assert(fd >= 0);
                    assert(fs::exists(sp));
                    throw std::bad_alloc();
                };
                ops.close_fn = [&](int fd) {
                    closed_fd = fd;
                    return ::close(fd);
                };

                bool caught_bad_alloc = false;
                try {
                    write_file_atomic_noreplace(target, payload.data(), payload.size(), {}, &ops);
                } catch (const std::bad_alloc&) {
                    caught_bad_alloc = true;
                }
                assert(caught_bad_alloc);
                assert(opened_fd >= 0);
                assert(closed_fd == opened_fd);
                assert(::fcntl(opened_fd, F_GETFD) == -1 && errno == EBADF);
                assert(!fs::exists(target));
                assert(!fs::exists(stage_path));
                int remaining = 0;
                for (const auto& _ : fs::directory_iterator(odir)) { (void)_; ++remaining; }
                assert(remaining == 0);
                ++passed_cases;
            }

            // (d) Unlink failure after hard-link publish must report the cleanup error while keeping the final file.
            {
                fs::path udir = tmp / "fault_unlink_after_link";
                fs::create_directories(udir, ec);
                fs::path target = udir / "sidecar.info.json";

                std::string failed_stage;
                AtomicPublishOps ops;
                ops.rename_excl_fn = [](const char*, const char*) { errno = ENOSYS; return -1; };
                ops.unlink_fn = [&](const char* sp) {
                    failed_stage = sp;
                    errno = EACCES;
                    return -1;
                };

                bool threw = false;
                std::string err_msg;
                try {
                    write_file_atomic_noreplace(target, payload.data(), payload.size(), {}, &ops);
                } catch (const std::exception& ex) {
                    threw = true;
                    err_msg = ex.what();
                }
                assert(threw);
                assert(err_msg.find("staging") != std::string::npos);
                assert(!failed_stage.empty());
                assert(fs::exists(target));
                assert(read_file_text(target) == payload);
                assert(fs::exists(failed_stage));
                (void)::unlink(failed_stage.c_str());
                ++passed_cases;
            }

            // (e) Assert the real platform exclusive-rename branch is used without falling back to link()
            // (and that __ANDROID__ uses the posix_link backend instead of raw SYS_renameat2).
            {
                const std::string backend = atomic_noreplace_backend();
#if defined(__linux__) && !defined(__ANDROID__) && defined(SYS_renameat2)
                assert(backend == "linux_renameat2_noreplace");
#elif defined(__APPLE__)
                assert(backend == "apple_renamex_excl");
#else
                assert(backend == "posix_link");
#endif
#if (defined(__linux__) && !defined(__ANDROID__) && defined(SYS_renameat2)) || defined(__APPLE__)
                fs::path ndir = tmp / "native_excl_rename";
                fs::create_directories(ndir, ec);
                fs::path target = ndir / "sidecar.info.json";

                bool link_called = false;
                AtomicPublishOps ops;
                ops.link_fn = [&](const char*, const char*) {
                    link_called = true;
                    errno = EACCES;
                    return -1;
                };

                write_file_atomic_noreplace(target, payload.data(), payload.size(), {}, &ops);
                assert(!link_called);
                assert(read_file_text(target) == payload);
                int remaining = 0;
                for (const auto& _ : fs::directory_iterator(ndir)) { (void)_; ++remaining; }
                assert(remaining == 1);

                bool second_threw = false;
                const std::string other = "{\"id\":\"other\"}";
                try {
                    write_file_atomic_noreplace(target, other.data(), other.size(), {}, &ops);
                } catch (const std::exception& ex) {
                    second_threw = std::string(ex.what()).find("already exists") != std::string::npos;
                }
                assert(second_threw);
                assert(!link_called);
                assert(read_file_text(target) == payload);
                remaining = 0;
                for (const auto& _ : fs::directory_iterator(ndir)) { (void)_; ++remaining; }
                assert(remaining == 1);
#endif
                std::printf("atomic_noreplace_backend=%s (verified)\n", backend.c_str());
                std::fflush(stdout);
                ++passed_cases;
            }
        }

        // Unwritable destination must throw on write_file_atomic_noreplace and write_file_atomic.
        // Test an invalid parent file (ENOTDIR, fails even as root) and chmod 0500 when non-root.
        fs::path not_a_dir = tmp / "not_a_dir";
        write_file_atomic(not_a_dir, "x", 1);
        auto expect_unwritable = [&](const fs::path& bad_target) {
            bool noreplace_threw = false;
            try {
                write_file_atomic_noreplace(bad_target, "{}", 2);
            } catch (const std::exception&) {
                noreplace_threw = true;
            }
            assert(noreplace_threw);
            bool atomic_threw = false;
            try {
                write_file_atomic(bad_target, "{}", 2);
            } catch (const std::exception&) {
                atomic_threw = true;
            }
            assert(atomic_threw);
        };
        expect_unwritable(not_a_dir / "sample.info.json");

        if (::geteuid() != 0) {
            fs::path ro_dir = tmp / "readonly";
            fs::create_directories(ro_dir, ec);
            ::chmod(ro_dir.c_str(), 0500);
            expect_unwritable(ro_dir / "sample.info.json");
            ::chmod(ro_dir.c_str(), 0700);
        }
        // A cached visitor that fails gets one fresh-visitor retry; a terminal 429 never retries.
        {
            fs::path recovery_dir = tmp / "yt-recovery";
            fs::create_directories(recovery_dir, ec);
            YouTubeSession session;
            session.visitor_data = "CgtCACHED";
            session.last_client = "ANDROID";
            save_youtube_session(recovery_dir, session);

            std::vector<std::string> seen;
            int attempts = 0;
            int fresh_calls = 0;
            MediaInfo ok;
            ok.id = "recovered";
            ok.title = "Recovered";
            MediaInfo out = YouTubeExtractor::run_with_session_recovery(
                session, recovery_dir,
                [&](const std::string& visitor) -> MediaInfo {
                    seen.push_back(visitor);
                    if (attempts++ == 0) throw std::runtime_error("player challenge");
                    return ok;
                },
                [&]() -> std::string { ++fresh_calls; return "CgtFRESH"; }
            );
            assert(seen.size() == 2 && seen[0] == "CgtCACHED" && seen[1] == "CgtFRESH");
            assert(out.title == "Recovered");
            assert(fresh_calls == 1);
            assert(session.visitor_data == "CgtFRESH");
            YouTubeSession saved = load_youtube_session(recovery_dir);
            assert(saved.visitor_data == "CgtFRESH");
            assert(saved.last_client == "ANDROID");

            int rl_calls = 0;
            bool rl_threw = false;
            try {
                YouTubeExtractor::run_with_session_recovery(
                    session, recovery_dir,
                    [&](const std::string&) -> MediaInfo {
                        ++rl_calls;
                        throw RateLimitException("429");
                    },
                    [&]() -> std::string { return "CgtNOPE"; }
                );
            } catch (const RateLimitException&) {
                rl_threw = true;
            }
            assert(rl_threw && rl_calls == 1);
            assert(session.visitor_data == "CgtFRESH");

            YouTubeSession empty_session;
            empty_session.visitor_data = "CgtCACHED";
            empty_session.last_client = "IOS";
            std::vector<std::string> empty_seen;
            int empty_attempts = 0;
            MediaInfo empty_ok;
            empty_ok.title = "EmptyOK";
            MediaInfo empty_out = YouTubeExtractor::run_with_session_recovery(
                empty_session, recovery_dir,
                [&](const std::string& visitor) -> MediaInfo {
                    empty_seen.push_back(visitor);
                    if (empty_attempts++ == 0) throw std::runtime_error("player challenge");
                    return empty_ok;
                },
                [&]() -> std::string { return ""; }
            );
            assert(empty_seen.size() == 2 && empty_seen[0] == "CgtCACHED" && empty_seen[1].empty());
            assert(empty_out.title == "EmptyOK");
            assert(empty_session.visitor_data.empty());
            ++passed_cases;
        }

        {
            fs::path recovery_fail_dir = tmp / "yt-recovery-fail";
            fs::create_directories(recovery_fail_dir, ec);
            YouTubeSession session;
            session.visitor_data = "CgtCACHED";
            session.last_client = "ANDROID";
            save_youtube_session(recovery_fail_dir, session);

            int calls = 0;
            int fresh_calls = 0;
            std::string first_message;
            bool threw = false;
            try {
                YouTubeExtractor::run_with_session_recovery(
                    session, recovery_fail_dir,
                    [&](const std::string&) -> MediaInfo {
                        ++calls;
                        if (calls == 1) throw std::runtime_error("first failure");
                        throw std::runtime_error("second failure");
                    },
                    [&]() -> std::string { ++fresh_calls; return "CgtFRESH"; }
                );
            } catch (const std::exception& e) {
                threw = true;
                first_message = e.what();
            }
            assert(threw);
            assert(calls == 2 && fresh_calls == 1);
            assert(first_message == "first failure");
            assert(session.visitor_data == "CgtCACHED");
            YouTubeSession saved = load_youtube_session(recovery_fail_dir);
            assert(saved.visitor_data == "CgtCACHED");
            assert(saved.last_client == "ANDROID");
            fs::remove_all(recovery_fail_dir, ec);
            ++passed_cases;
        }

        fs::remove_all(tmp, ec);
        ++passed_cases;
    }

    std::printf("subs_and_youtube_test PASSED (%d passed, 0 failed)\n", passed_cases);
    return 0;
}
