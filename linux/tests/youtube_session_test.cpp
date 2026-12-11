#include <cassert>
#include <filesystem>
#include <iostream>
#include <string>

#include "../src/youtube_session.hpp"

int main() {
    namespace fs = std::filesystem;
    using namespace ubit;

    fs::path dir = fs::temp_directory_path() / "ubit-youtube-session-test";
    fs::remove_all(dir);

    YouTubeSession saved;
    saved.visitor_data = "Cgt-test-visitor";
    saved.last_client = "IOS";
    save_youtube_session(dir, saved);

    YouTubeSession loaded = load_youtube_session(dir);
    assert(loaded.visitor_data == saved.visitor_data);
    assert(loaded.last_client == saved.last_client);

    auto preferred = youtube_client_order("IOS");
    assert(preferred.size() == 4);
    assert(preferred[0] == "IOS");
    assert(preferred[1] == "VISIONOS");

    auto fallback = youtube_client_order("");
    assert(fallback[0] == "VISIONOS");
    assert(fallback[1] == "ANDROID");
    assert(fallback[3] == "TVHTML5");

    auto unknown = youtube_client_order("NOT_A_CLIENT");
    assert(unknown[0] == "VISIONOS");

    fs::remove_all(dir);
    std::cout << "youtube session test passed\n";
    return 0;
}
