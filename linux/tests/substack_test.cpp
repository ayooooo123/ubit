#include <cassert>
#include <cmath>
#include <fstream>
#include <iostream>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

#include "../src/extractors.hpp"

using namespace ubit;

static std::string read_fixture(const std::string& dir, const std::string& name) {
    std::string path = dir + "/" + name;
    std::ifstream f(path, std::ios::binary);
    if (!f) {
        std::cerr << "FAIL: could not open fixture " << path << "\n";
        std::exit(1);
    }
    std::ostringstream ss;
    ss << f.rdbuf();
    return ss.str();
}

static void test_routing() {
    auto r = [](const std::string& raw) {
        return SubstackExtractor::route(ParsedURL::parse(raw));
    };

    {
        auto rt = r("https://clifhigh.substack.com/p/material-one-and-material-two");
        assert(rt.kind == SubstackExtractor::RouteKind::Post);
        assert(rt.subdomain == "clifhigh");
        assert(rt.slug == "material-one-and-material-two");
    }
    {
        auto rt = r("https://clifhigh.substack.com/p/material-one-and-material-two/comments");
        assert(rt.kind == SubstackExtractor::RouteKind::Post);
        assert(rt.subdomain == "clifhigh");
        assert(rt.slug == "material-one-and-material-two");
    }
    {
        auto rt = r("https://open.substack.com/pub/clifhigh/p/material-one-and-material-two");
        assert(rt.kind == SubstackExtractor::RouteKind::Post);
        assert(rt.subdomain == "clifhigh");
        assert(rt.slug == "material-one-and-material-two");
    }
    {
        auto rt = r("https://substack.com/@clifhigh/p-227724282");
        assert(rt.kind == SubstackExtractor::RouteKind::ByID);
        assert(rt.id == "227724282");
    }
    {
        auto rt = r("https://www.substack.com/@clifhigh/p-227724282");
        assert(rt.kind == SubstackExtractor::RouteKind::ByID);
        assert(rt.id == "227724282");
    }
    {
        auto rt = r("https://substack.com/home/post/p-227724282");
        assert(rt.kind == SubstackExtractor::RouteKind::ByID);
        assert(rt.id == "227724282");
    }
    {
        auto rt = r("https://www.substack.com/home/post/p-227724282");
        assert(rt.kind == SubstackExtractor::RouteKind::ByID);
        assert(rt.id == "227724282");
    }
    for (const char* u : {
             "https://clifhigh.substack.com",
             "https://clifhigh.substack.com/",
             "https://clifhigh.substack.com?utm_source=x",
             "https://clifhigh.substack.com#top",
             "https://clifhigh.substack.com/archive?sort=new",
             "https://clifhigh.substack.com/podcast?sort=top",
         }) {
        auto rt = r(u);
        assert(rt.kind == SubstackExtractor::RouteKind::Publication);
        assert(rt.subdomain == "clifhigh");
    }
    {
        ParsedURL q = ParsedURL::parse("https://clifhigh.substack.com?utm_source=x");
        assert(q.host == "clifhigh.substack.com");
        assert(q.path == "/");
        assert(q.query == "utm_source=x");
        ParsedURL f = ParsedURL::parse("https://clifhigh.substack.com#top");
        assert(f.host == "clifhigh.substack.com");
        assert(f.path == "/");
        assert(f.query.empty());
    }
    for (const char* u : {
             "https://clifhigh.substack.com/about",
             "https://clifhigh.substack.com/notes",
             "https://clifhigh.substack.com/p/",
             "https://open.substack.com/pub/evil.com%23/p/x",
             "https://bad_sub.substack.com/p/x",
             "https://clifhigh.substack.com/p/a%2Fb",
             "https://clifhigh.substack.com/p/..",
         }) {
        auto rt = r(u);
        assert(rt.kind == SubstackExtractor::RouteKind::Unsupported);
        assert(rt.error == SubstackExtractor::kUnsupportedURLMessage);
        assert(SubstackExtractor::matches(ParsedURL::parse(u)));
    }
    for (const char* u : {
             "https://api.substack.com/api/v1/audio/upload/abc/src",
             "https://substack.com/",
             "https://www.substack.com/browse/technology",
             "https://substack.com/@clifhigh",
             "https://substack.com/@clifhigh/note/c-123",
             "https://open.substack.com/pub/clifhigh",
             "https://example.com/p/material-one-and-material-two",
         }) {
        auto rt = r(u);
        assert(rt.kind == SubstackExtractor::RouteKind::None);
        assert(!SubstackExtractor::matches(ParsedURL::parse(u)));
    }
}

static void test_post_video(const std::string& dir) {
    auto res = SubstackExtractor::parse_post(read_fixture(dir, "post-video.json"), "https://clifhigh.substack.com");
    assert(res.status == SubstackExtractor::PostStatus::Media);
    const MediaInfo& info = res.parsed.info;
    assert(info.id == "227724282");
    assert(info.title == "Material One and Material Two");
    assert(info.site == "Substack");
    assert(info.webpage_url == "https://clifhigh.substack.com/p/material-one-and-material-two");
    assert(info.author == "clif high");
    assert(info.upload_date == "2026-12-03");
    assert(std::fabs(info.duration - 65.4) < 0.2);
    assert(res.parsed.hls_url ==
           "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=hls");
    assert(res.parsed.mp4_url ==
           "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=mp4");
    assert(info.formats.size() == 1);
    assert(info.formats[0].id == "mp3");
    assert(info.formats[0].url ==
           "https://api.substack.com/api/v1/audio/upload/fbcc840d-5975-451d-9d45-d891ded2a5f7/src");
    assert(info.formats[0].ext == "mp3");
    assert(info.formats[0].vcodec == "none");
    assert(info.formats[0].acodec == "mp3");

    assert(info.subtitles.size() == 1);
    assert(info.subtitles[0].lang == "en");
    assert(info.subtitles[0].name == "Substack transcript (en)");
    assert(info.subtitles[0].ext == "vtt");
    assert(info.subtitles[0].is_auto == true);
    assert(info.subtitles[0].url.find("en.vtt") != std::string::npos);
}

static void test_post_audio(const std::string& dir) {
    auto res = SubstackExtractor::parse_post(read_fixture(dir, "post-audio.json"), "https://clifhigh.substack.com");
    assert(res.status == SubstackExtractor::PostStatus::Media);
    assert(res.parsed.hls_url.empty());
    assert(res.parsed.mp4_url.empty());
    assert(res.parsed.info.id == "179565817");
    assert(res.parsed.info.author == "clif high");
    assert(res.parsed.info.upload_date == "2025-11-21");
    assert(std::fabs(res.parsed.info.duration - 1008.67) < 0.5);
    assert(res.parsed.info.formats.size() == 1);
    assert(res.parsed.info.formats[0].id == "mp3");
    assert(res.parsed.info.formats[0].ext == "mp3");
    assert(res.parsed.info.formats[0].vcodec == "none");
    assert(res.parsed.info.formats[0].acodec == "mp3");
    assert(res.parsed.info.subtitles.size() == 1);
    assert(res.parsed.info.subtitles[0].lang == "en");
    assert(res.parsed.info.subtitles[0].ext == "vtt");
}

static void test_post_text(const std::string& dir) {
    auto res = SubstackExtractor::parse_post(read_fixture(dir, "post-text.json"), "https://clifhigh.substack.com");
    assert(res.status == SubstackExtractor::PostStatus::NoMedia);
}

static void test_post_paid_and_gate(const std::string& dir) {
    // post-paid.json is derived from post-audio.json with audience set to "only_paid"
    // because clifhigh.substack.com has no paid posts.
    auto res = SubstackExtractor::parse_post(read_fixture(dir, "post-paid.json"), "https://clifhigh.substack.com");
    assert(res.status == SubstackExtractor::PostStatus::SubscribersOnly);
    assert(res.audience == "only_paid");
    assert(SubstackExtractor::subscribers_only_message(res.audience).find("audience: only_paid") != std::string::npos);

    for (const char* lit : {"true", "\"true\"", "\"false\"", "1", "0", "{}"}) {
        std::string raw = std::string(R"({"id":1,"slug":"locked","title":"Locked","audience":"everyone","free_unlock_required":)") +
                          lit +
                          R"(,"podcast_url":"https://api.substack.com/api/v1/audio/upload/x/src"})";
        auto lres = SubstackExtractor::parse_post(raw, "https://clifhigh.substack.com");
        assert(lres.status == SubstackExtractor::PostStatus::SubscribersOnly);
    }

    for (const std::string& raw : {
             std::string(R"({"id":2,"slug":"free-absent","title":"Free","audience":"everyone","podcast_url":"https://api.substack.com/api/v1/audio/upload/x/src"})"),
             std::string(R"({"id":3,"slug":"free-null","title":"Free","audience":"everyone","free_unlock_required":null,"podcast_url":"https://api.substack.com/api/v1/audio/upload/x/src"})"),
             std::string(R"({"id":4,"slug":"free-false","title":"Free","audience":"everyone","free_unlock_required":false,"podcast_url":"https://api.substack.com/api/v1/audio/upload/x/src"})"),
         }) {
        auto fres = SubstackExtractor::parse_post(raw, "https://clifhigh.substack.com");
        assert(fres.status == SubstackExtractor::PostStatus::Media);
    }
}

static void test_by_id(const std::string& dir) {
    std::string raw = read_fixture(dir, "by-id.json");
    auto res = SubstackExtractor::parse_by_id(raw);
    assert(res.ok);
    assert(res.subdomain == "clifhigh");
    assert(res.post.status == SubstackExtractor::PostStatus::Media);
    assert(res.post.parsed.info.id == "227724282");
    assert(res.post.parsed.info.formats.size() == 1);
    assert(res.post.parsed.hls_url ==
           "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=hls");
    assert(res.post.parsed.mp4_url ==
           "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=mp4");

    // Invalid publication.subdomain must fail without falling back to canonical_url.
    Json bad = Json::parse(raw);
    bad["publication"]["subdomain"] = "evil.com";
    auto bad_res = SubstackExtractor::parse_by_id(bad.dump());
    assert(!bad_res.ok);
}

static void test_truncated_json(const std::string& dir) {
    std::string archive = read_fixture(dir, "archive-page1.json");
    auto pos = archive.find("\"posts\": [");
    if (pos != std::string::npos) pos += 10;
    else {
        pos = archive.find("\"posts\":[");
        assert(pos != std::string::npos);
        pos += 9;
    }
    std::string trunc_archive = archive.substr(0, pos);
    bool archive_threw = false;
    try {
        (void)SubstackExtractor::list_publication(
            "clifhigh",
            [&](const std::string&) { return trunc_archive; },
            []() {}
        );
    } catch (const std::runtime_error& e) {
        archive_threw = true;
        assert(std::string(e.what()) == SubstackExtractor::kInvalidArchiveJSONMessage);
    }
    assert(archive_threw);

    std::string video = read_fixture(dir, "post-video.json");
    std::string trunc_video = video.substr(0, video.size() / 2);
    bool video_threw = false;
    try {
        (void)SubstackExtractor::parse_post(trunc_video, "https://clifhigh.substack.com");
    } catch (const std::runtime_error& e) {
        video_threw = true;
        assert(std::string(e.what()) == SubstackExtractor::kInvalidPostJSONMessage);
    }
    assert(video_threw);

    std::string by_id = read_fixture(dir, "by-id.json");
    std::string trunc_by_id = by_id.substr(0, by_id.size() / 2);
    bool by_id_threw = false;
    try {
        (void)SubstackExtractor::parse_by_id(trunc_by_id);
    } catch (const std::runtime_error& e) {
        by_id_threw = true;
        assert(std::string(e.what()) == SubstackExtractor::kInvalidByIDJSONMessage);
    }
    assert(by_id_threw);
}

static void test_finalize(const std::string& dir) {
    std::string video_raw = read_fixture(dir, "post-video.json");
    const std::string expected_hls =
        "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=hls";
    const std::string expected_mp4 =
        "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=mp4";
    const std::string expected_mp3 =
        "https://api.substack.com/api/v1/audio/upload/fbcc840d-5975-451d-9d45-d891ded2a5f7/src";

    // Case 1: HLS returns formats -> mp4 resolve never called, no mp4 format.
    {
        auto parsed = SubstackExtractor::parse_post(video_raw, "https://clifhigh.substack.com");
        std::vector<std::string> resolved_calls;
        std::vector<std::string> hls_calls;
        auto fin = SubstackExtractor::finalize_post(
            std::move(parsed),
            [&](const std::string& url) -> std::string {
                resolved_calls.push_back(url);
                if (url == expected_hls) return "https://stream.mux.com/abc.m3u8?token=1";
                if (url == expected_mp3) return "https://substackcdn.com/audio/transcoded.mp3";
                assert(false && "mp4 resolve must not be called when HLS succeeds");
                return "";
            },
            [&](const std::string& playlist) -> std::vector<MediaFormat> {
                hls_calls.push_back(playlist);
                MediaFormat hf;
                hf.id = "hls-720p";
                hf.url = "https://stream.mux.com/720.m3u8";
                hf.ext = "mp4";
                hf.proto = "hls";
                hf.vcodec = "avc1";
                hf.acodec = "mp4a";
                hf.width = 1280;
                hf.height = 720;
                return {hf};
            }
        );
        assert(resolved_calls.size() == 2);
        assert(resolved_calls[0] == expected_hls);
        assert(resolved_calls[1] == expected_mp3);
        assert(hls_calls.size() == 1 && hls_calls[0] == "https://stream.mux.com/abc.m3u8?token=1");
        assert(fin.status == SubstackExtractor::FinalizeStatus::Ok);
        assert(fin.info.formats.size() == 2);
        assert(fin.info.formats[0].id == "hls-720p");
        assert(fin.info.formats[1].id == "mp3");
        assert(fin.info.formats[1].url == "https://substackcdn.com/audio/transcoded.mp3");
        for (const auto& f : fin.info.formats) assert(f.id != "mp4");
    }

    // Case 2: HLS returns none -> mp4 resolved once, no width/height.
    {
        auto parsed = SubstackExtractor::parse_post(video_raw, "https://clifhigh.substack.com");
        std::vector<std::string> resolved_calls;
        auto fin = SubstackExtractor::finalize_post(
            std::move(parsed),
            [&](const std::string& url) -> std::string {
                resolved_calls.push_back(url);
                if (url == expected_hls) return "https://stream.mux.com/empty.m3u8";
                if (url == expected_mp4) return "https://stream.mux.com/abc/medium.mp4?token=2";
                if (url == expected_mp3) return "https://substackcdn.com/audio/transcoded.mp3";
                assert(false && "unexpected resolve URL");
                return "";
            },
            [&](const std::string&) -> std::vector<MediaFormat> { return {}; }
        );
        assert(resolved_calls.size() == 3);
        assert(resolved_calls[0] == expected_hls);
        assert(resolved_calls[1] == expected_mp4);
        assert(resolved_calls[2] == expected_mp3);
        assert(fin.status == SubstackExtractor::FinalizeStatus::Ok);
        assert(fin.info.formats.size() == 2);
        assert(fin.info.formats[0].id == "mp4");
        assert(fin.info.formats[0].url == "https://stream.mux.com/abc/medium.mp4?token=2");
        assert(fin.info.formats[0].width == 0);
        assert(fin.info.formats[0].height == 0);
        assert(fin.info.formats[1].id == "mp3");
    }

    // Case 3: Every resolve throws -> error result, not a raw exception.
    {
        auto parsed = SubstackExtractor::parse_post(video_raw, "https://clifhigh.substack.com");
        std::vector<std::string> resolved_calls;
        auto fin = SubstackExtractor::finalize_post(
            std::move(parsed),
            [&](const std::string& url) -> std::string {
                resolved_calls.push_back(url);
                throw std::runtime_error("resolve boom");
            },
            [&](const std::string&) -> std::vector<MediaFormat> {
                assert(false && "hls_formats must not be called when hls resolve throws");
                return {};
            }
        );
        assert(resolved_calls.size() == 3);
        assert(resolved_calls[0] == expected_hls);
        assert(resolved_calls[1] == expected_mp4);
        assert(resolved_calls[2] == expected_mp3);
        assert(fin.status == SubstackExtractor::FinalizeStatus::Error);
        assert(fin.error == "resolve boom");
    }
}

static void test_archive_listing(const std::string& dir) {
    // archive-page2.json is derived from the captured cursor page 2 with nextCursor set to null.
    std::string page1 = read_fixture(dir, "archive-page1.json");
    std::string page2 = read_fixture(dir, "archive-page2.json");
    std::vector<std::string> fetched;
    std::vector<std::string> events;

    MediaInfo info = SubstackExtractor::list_publication(
        "clifhigh",
        [&](const std::string& url) {
            events.push_back("fetch");
            fetched.push_back(url);
            if (fetched.size() == 1) return page1;
            if (fetched.size() == 2) return page2;
            throw std::runtime_error("unexpected third fetch");
        },
        [&]() { events.push_back("delay"); }
    );

    assert(events.size() == 3);
    assert(events[0] == "fetch");
    assert(events[1] == "delay");
    assert(events[2] == "fetch");
    assert(fetched.size() == 2);
    assert(fetched[0] == "https://clifhigh.substack.com/api/v1/archive?sort=new&limit=25");
    assert(fetched[1] ==
           "https://clifhigh.substack.com/api/v1/archive?sort=new&limit=25&cursor=eyJwb3N0X2RhdGUiOiIyMDI2LTA3LTIxVDE5OjI5OjAzLjk5NDEzOVoifQ%3D%3D");

    assert(info.id == "clifhigh");
    assert(info.title == "clifhigh");
    assert(info.site == "Substack");
    assert(info.webpage_url == "https://clifhigh.substack.com/archive");
    assert(info.author == "clif high");
    assert(info.formats.empty());

    assert(info.entries.size() == 4);
    assert(info.entries[0].id == "227724282");
    assert(info.entries[1].id == "227561276");
    assert(info.entries[2].id == "227556298");
    assert(info.entries[3].id == "201036101");
    assert(info.entries[0].url == "https://clifhigh.substack.com/p/material-one-and-material-two");
    assert(info.entries[3].url == "https://clifhigh.substack.com/p/deflation-and-the-obvious-way-out");
    assert(info.entries[0].author == "clif high");
    assert(info.entries[0].upload_date == "2026-12-03");
}

static void test_repeated_cursor_stops(const std::string& dir) {
    std::string page1 = read_fixture(dir, "archive-page1.json");
    int fetches = 0;
    int delays = 0;

    MediaInfo info = SubstackExtractor::list_publication(
        "clifhigh",
        [&](const std::string&) {
            ++fetches;
            return page1;
        },
        [&]() { ++delays; }
    );

    assert(fetches == 2);
    assert(delays == 1);
    assert(info.entries.size() == 3);
}

static void test_archive_edge_cases(const std::string& dir) {
    std::string bare_array = R"([
        {"id":10,"slug":"paid-one","title":"Paid","audience":"only_paid","free_unlock_required":false,"podcast_url":"https://api.substack.com/api/v1/audio/upload/p1/src"},
        {"id":11,"slug":"str-true","title":"Locked","audience":"everyone","free_unlock_required":"true","podcast_url":"https://api.substack.com/api/v1/audio/upload/p2/src"},
        {"id":12,"slug":"str-false","title":"Locked","audience":"everyone","free_unlock_required":"false","podcast_url":"https://api.substack.com/api/v1/audio/upload/p3/src"},
        {"id":13,"slug":"num-one","title":"Locked","audience":"everyone","free_unlock_required":1,"podcast_url":"https://api.substack.com/api/v1/audio/upload/p4/src"},
        {"id":14,"slug":"num-zero","title":"Locked","audience":"everyone","free_unlock_required":0,"podcast_url":"https://api.substack.com/api/v1/audio/upload/p5/src"},
        {"id":15,"slug":"../x","title":"BadSlug","audience":"everyone","free_unlock_required":false,"podcast_url":"https://api.substack.com/api/v1/audio/upload/p6/src"},
        {"id":16,"slug":"free-absent","title":"Free Absent","audience":"everyone","podcast_url":"https://api.substack.com/api/v1/audio/upload/f1/src","post_date":"2026-12-01T00:00:00Z","publishedBylines":[{"name":"Author A"}]},
        {"id":17,"slug":"free-null","title":"Free Null","audience":"everyone","free_unlock_required":null,"podcast_url":"https://api.substack.com/api/v1/audio/upload/f2/src"},
        {"id":18,"slug":"free-false","title":"Free False","audience":"everyone","free_unlock_required":false,"podcast_url":"https://api.substack.com/api/v1/audio/upload/f3/src"}
    ])";
    MediaInfo bare = SubstackExtractor::list_publication(
        "demo",
        [&](const std::string&) { return bare_array; },
        []() {}
    );
    assert(bare.entries.size() == 3);
    assert(bare.entries[0].id == "16");
    assert(bare.entries[1].id == "17");
    assert(bare.entries[2].id == "18");
    assert(bare.entries[0].url == "https://demo.substack.com/p/free-absent");

    // Empty page stops listing even when nextCursor is present.
    int empty_fetches = 0;
    bool empty_threw = false;
    try {
        (void)SubstackExtractor::list_publication(
            "demo",
            [&](const std::string&) {
                ++empty_fetches;
                return std::string(R"({"posts":[],"nextCursor":"should-not-follow"})");
            },
            []() {}
        );
    } catch (const std::runtime_error& e) {
        empty_threw = true;
        assert(std::string(e.what()) == SubstackExtractor::kNoMediaPublicationMessage);
    }
    assert(empty_threw);
    assert(empty_fetches == 1);

    // Failed second page throws exact error message.
    std::string page1 = read_fixture(dir, "archive-page1.json");
    int call = 0;
    bool threw = false;
    try {
        (void)SubstackExtractor::list_publication(
            "clifhigh",
            [&](const std::string&) -> std::string {
                ++call;
                if (call == 1) return page1;
                throw std::runtime_error("HTTP 429");
            },
            []() {}
        );
    } catch (const std::runtime_error& e) {
        threw = true;
        assert(std::string(e.what()) == "HTTP 429");
    }
    assert(threw);

    // max_pages = 3 -> exactly 3 fetches, then limit error.
    int limit_fetches = 0;
    bool limit_threw = false;
    try {
        (void)SubstackExtractor::list_publication(
            "demo",
            [&](const std::string&) -> std::string {
                ++limit_fetches;
                std::string n = std::to_string(limit_fetches);
                return R"({"posts":[{"id":)" + n + R"(,"slug":"p-)" + n +
                       R"(","title":"P","audience":"everyone","free_unlock_required":false,"podcast_url":"https://api.substack.com/api/v1/audio/upload/x/src"}],"nextCursor":"cur-)" +
                       n + R"("})";
            },
            []() {},
            3
        );
    } catch (const std::runtime_error& e) {
        limit_threw = true;
        assert(std::string(e.what()) == "Substack archive listing stopped after 3 pages.");
    }
    assert(limit_threw);
    assert(limit_fetches == 3);
}

int main(int argc, char** argv) {
    if (argc < 2) {
        std::cerr << "Usage: substack_test <fixtures-dir>\n";
        return 2;
    }
    std::string dir = argv[1];

    test_routing();
    test_post_video(dir);
    test_post_audio(dir);
    test_post_text(dir);
    test_post_paid_and_gate(dir);
    test_by_id(dir);
    test_truncated_json(dir);
    test_finalize(dir);
    test_archive_listing(dir);
    test_repeated_cursor_stops(dir);
    test_archive_edge_cases(dir);

    auto names = ExtractorRegistry::site_names();
    bool has_substack = false;
    for (const auto& n : names) if (n == "Substack") has_substack = true;
    assert(has_substack);
    assert(names.size() >= 36);

    std::cout << "substack_test: PASS\n";
    return 0;
}
