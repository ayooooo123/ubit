#include "../src/extractors.hpp"
#include <cassert>
#include <cstdio>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

using namespace ubit;

static std::string read_fixture(const std::string& dir, const std::string& name) {
    std::ifstream f(dir + "/" + name);
    assert(f.good());
    std::ostringstream ss;
    ss << f.rdbuf();
    return ss.str();
}

int main(int argc, char** argv) {
    std::string dir = (argc > 1) ? argv[1] : "tests/fixtures/bitchute";

    // 1. URL routing
    {
        auto r1 = BitChuteExtractor::route(ParsedURL::parse("https://www.bitchute.com/video/SampleVid001/"));
        assert(r1.kind == BitChuteExtractor::RouteKind::Video && r1.id == "SampleVid001");

        auto r2 = BitChuteExtractor::route(ParsedURL::parse("https://bitchute.com/embed/SampleVid001"));
        assert(r2.kind == BitChuteExtractor::RouteKind::Video && r2.id == "SampleVid001");

        auto r3 = BitChuteExtractor::route(ParsedURL::parse("https://www.bitchute.com/channel/sample_creator/"));
        assert(r3.kind == BitChuteExtractor::RouteKind::Channel && r3.id == "sample_creator");

        auto r4 = BitChuteExtractor::route(ParsedURL::parse("https://api.bitchute.com/api/beta/video"));
        assert(r4.kind == BitChuteExtractor::RouteKind::None);

        auto r5 = BitChuteExtractor::route(ParsedURL::parse("https://www.bitchute.com/category/science/"));
        assert(r5.kind == BitChuteExtractor::RouteKind::Unsupported);
    }

    // 2. Video + media parsing
    std::string v_raw = read_fixture(dir, "video.json");
    std::string m_raw = read_fixture(dir, "video-media.json");
    {
        MediaInfo info = BitChuteExtractor::parse_video(v_raw, m_raw, "Fallback");
        assert(info.id == "SampleVid001");
        assert(info.title == "Sample Talk About Signals");
        assert(info.site == "BitChute");
        assert(info.author == "sample_creator");
        assert(info.upload_date == "2024-09-06");
        assert(info.duration == 2620.0);
        assert(info.formats.size() == 1);
        assert(info.formats[0].url == "https://media.example.test/ChanID987654/SampleVid001.mp4");
        assert(info.formats[0].ext == "mp4");
    }

    // 3. Error payload throws
    std::string nf_raw = read_fixture(dir, "not-found.json");
    {
        bool threw = false;
        try {
            (void)BitChuteExtractor::parse_video(nf_raw, m_raw, "Missing");
        } catch (const std::exception& ex) {
            threw = std::string(ex.what()).find("Not Found") != std::string::npos;
        }
        assert(threw);
    }

    // 4. Channel listing + pagination + deduplication
    std::string ch_raw = read_fixture(dir, "channel.json");
    std::string p1_raw = read_fixture(dir, "channel-videos-page1.json");
    std::string p2_raw = read_fixture(dir, "channel-videos-page2.json");
    {
        std::vector<int> offsets;
        int delays = 0;
        MediaInfo list = BitChuteExtractor::list_channel(
            "sample_creator",
            [&](const std::string&) { return ch_raw; },
            [&](const std::string& cid, int, int offset) -> std::string {
                assert(cid == "ChanID987654");
                offsets.push_back(offset);
                if (offset == 0) return p1_raw;
                if (offset == 2) return p2_raw;
                return "{\"videos\":[]}";
            },
            [&]() { ++delays; },
            10,
            2
        );
        assert(list.id == "ChanID987654");
        assert(list.title == "sample_creator");
        assert(list.site == "BitChute");
        assert(list.entries.size() == 3);
        assert(list.entries[0].id == "SampleVid001");
        assert(list.entries[0].duration == 3723.0);
        assert(list.entries[0].upload_date == "2024-09-06");
        assert(list.entries[1].id == "SampleVid002");
        assert(list.entries[2].id == "SampleVid003");
        assert(list.entries[2].upload_date == "2020-03-23");
        assert((offsets == std::vector<int>{0, 2, 4}));
        assert(delays == 2);
    }

    // 5. Site registry includes BitChute
    {
        auto names = ExtractorRegistry::site_names();
        bool found = false;
        for (const auto& n : names) if (n == "BitChute") found = true;
        assert(found);
        assert(names.size() == 37);
    }

    std::puts("bitchute_test PASSED");
    return 0;
}
