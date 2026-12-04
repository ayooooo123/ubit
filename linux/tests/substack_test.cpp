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
             "https://clifhigh.substack.com/archive?sort=new",
             "https://clifhigh.substack.com/podcast?sort=top",
         }) {
        auto rt = r(u);
        assert(rt.kind == SubstackExtractor::RouteKind::Publication);
        assert(rt.subdomain == "clifhigh");
    }
    for (const char* u : {
             "https://clifhigh.substack.com/about",
             "https://clifhigh.substack.com/notes",
             "https://clifhigh.substack.com/p/",
         }) {
        auto rt = r(u);
        assert(rt.kind == SubstackExtractor::RouteKind::Unsupported);
        assert(rt.error.find("/p/<slug>") != std::string::npos);
        assert(rt.error.find("/archive") != std::string::npos);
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
    Json j = Json::parse(read_fixture(dir, "post-video.json"));
    auto res = SubstackExtractor::parse_post(j, "https://clifhigh.substack.com");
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
    assert(info.formats.size() == 2);
    assert(info.formats[0].id == "mp4");
    assert(info.formats[0].url ==
           "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=mp4");
    assert(info.formats[0].ext == "mp4");
    assert(info.formats[0].proto == "http");
    assert(info.formats[0].vcodec == "avc1");
    assert(info.formats[0].acodec == "mp4a");
    assert(info.formats[0].width == 1920);
    assert(info.formats[0].height == 1080);

    assert(info.formats[1].id == "mp3");
    assert(info.formats[1].url ==
           "https://api.substack.com/api/v1/audio/upload/fbcc840d-5975-451d-9d45-d891ded2a5f7/src");
    assert(info.formats[1].ext == "mp3");
    assert(info.formats[1].vcodec == "none");
    assert(info.formats[1].acodec == "mp3");

    assert(info.subtitles.size() == 1);
    assert(info.subtitles[0].lang == "en");
    assert(info.subtitles[0].name == "Substack transcript (en)");
    assert(info.subtitles[0].ext == "vtt");
    assert(info.subtitles[0].is_auto == true);
    assert(info.subtitles[0].url.find("en.vtt") != std::string::npos);
}

static void test_post_audio(const std::string& dir) {
    Json j = Json::parse(read_fixture(dir, "post-audio.json"));
    auto res = SubstackExtractor::parse_post(j, "https://clifhigh.substack.com");
    assert(res.status == SubstackExtractor::PostStatus::Media);
    assert(res.parsed.hls_url.empty());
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
    Json j = Json::parse(read_fixture(dir, "post-text.json"));
    auto res = SubstackExtractor::parse_post(j, "https://clifhigh.substack.com");
    assert(res.status == SubstackExtractor::PostStatus::NoMedia);
}

static void test_post_paid(const std::string& dir) {
    // post-paid.json is derived from post-audio.json with audience set to "only_paid"
    // because clifhigh.substack.com has no paid posts.
    Json j = Json::parse(read_fixture(dir, "post-paid.json"));
    auto res = SubstackExtractor::parse_post(j, "https://clifhigh.substack.com");
    assert(res.status == SubstackExtractor::PostStatus::SubscribersOnly);
    assert(res.audience == "only_paid");
    assert(SubstackExtractor::subscribers_only_message(res.audience).find("audience: only_paid") != std::string::npos);

    Json locked = Json::parse(R"({"id":1,"slug":"locked","title":"Locked","audience":"everyone","free_unlock_required":true,"podcast_url":"https://api.substack.com/api/v1/audio/upload/x/src"})");
    auto lres = SubstackExtractor::parse_post(locked, "https://clifhigh.substack.com");
    assert(lres.status == SubstackExtractor::PostStatus::SubscribersOnly);
}

static void test_by_id(const std::string& dir) {
    Json j = Json::parse(read_fixture(dir, "by-id.json"));
    auto res = SubstackExtractor::parse_by_id(j);
    assert(res.ok);
    assert(res.subdomain == "clifhigh");
    assert(res.post.status == SubstackExtractor::PostStatus::Media);
    assert(res.post.parsed.info.id == "227724282");
    assert(res.post.parsed.info.formats.size() == 2);
    assert(res.post.parsed.hls_url ==
           "https://clifhigh.substack.com/api/v1/video/upload/cfe32146-f46f-45b6-8179-8d555acf9ff7/src?type=hls");
}

static void test_archive_listing(const std::string& dir) {
    // archive-page2.json is derived from the captured cursor page 2 with nextCursor set to null.
    std::string page1 = read_fixture(dir, "archive-page1.json");
    std::string page2 = read_fixture(dir, "archive-page2.json");
    std::vector<std::string> fetched;
    int delays = 0;

    MediaInfo info = SubstackExtractor::list_publication(
        "clifhigh",
        [&](const std::string& url) {
            fetched.push_back(url);
            if (fetched.size() == 1) return page1;
            if (fetched.size() == 2) return page2;
            throw std::runtime_error("unexpected third fetch");
        },
        [&]() { ++delays; }
    );

    assert(fetched.size() == 2);
    assert(fetched[0] == "https://clifhigh.substack.com/api/v1/archive?sort=new&limit=25");
    std::string expected_cursor = url_encode("eyJwb3N0X2RhdGUiOiIyMDI2LTA3LTIxVDE5OjI5OjAzLjk5NDEzOVoifQ==");
    assert(fetched[1] == "https://clifhigh.substack.com/api/v1/archive?sort=new&limit=25&cursor=" + expected_cursor);
    assert(delays == 1);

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
        {"id":11,"slug":"free-one","title":"Free","audience":"everyone","free_unlock_required":false,"podcast_url":"https://api.substack.com/api/v1/audio/upload/f1/src","post_date":"2026-12-01T00:00:00Z","publishedBylines":[{"name":"Author A"}]}
    ])";
    MediaInfo bare = SubstackExtractor::list_publication(
        "demo",
        [&](const std::string&) { return bare_array; },
        []() {}
    );
    assert(bare.entries.size() == 1);
    assert(bare.entries[0].url == "https://demo.substack.com/p/free-one");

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
    } catch (const std::runtime_error&) {
        threw = true;
    }
    assert(threw);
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
    test_post_paid(dir);
    test_by_id(dir);
    test_archive_listing(dir);
    test_repeated_cursor_stops(dir);
    test_archive_edge_cases(dir);

    auto names = ExtractorRegistry::site_names();
    bool has_substack = false;
    for (const auto& n : names) if (n == "Substack") has_substack = true;
    assert(has_substack);
    assert(names.size() == 36);

    std::cout << "substack_test: PASS\n";
    return 0;
}
