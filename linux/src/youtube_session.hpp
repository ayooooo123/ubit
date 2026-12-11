#pragma once
#include <algorithm>
#include <filesystem>
#include <fstream>
#include <string>
#include <vector>
#include "json.hpp"

namespace ubit {

// One YouTube session per install: a stable visitor id and the last client that
// served playable formats. Both live beside the other ubit config files, so the
// CLI and the SDK keep the same session without a host-side API.
struct YouTubeSession {
    std::string visitor_data;
    std::string last_client;
};

inline std::filesystem::path youtube_session_path(const std::filesystem::path& config_dir) {
    return config_dir / "youtube-session.json";
}

inline YouTubeSession load_youtube_session(const std::filesystem::path& config_dir) {
    YouTubeSession s;
    if (config_dir.empty()) return s;
    std::ifstream f(youtube_session_path(config_dir), std::ios::binary);
    if (!f) return s;
    std::string text((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
    try {
        Json j = Json::parse(text);
        if (j.is_obj()) {
            s.visitor_data = j["visitor_data"].str();
            s.last_client = j["last_client"].str();
        }
    } catch (...) {
    }
    return s;
}

inline void save_youtube_session(const std::filesystem::path& config_dir, const YouTubeSession& s) {
    if (config_dir.empty()) return;
    std::error_code ec;
    std::filesystem::create_directories(config_dir, ec);
    auto path = youtube_session_path(config_dir);
    auto tmp = path;
    tmp += ".tmp";
    {
        std::ofstream f(tmp, std::ios::binary | std::ios::trunc);
        if (!f) return;
        Json j = Json::object();
        j["version"] = 1;
        j["visitor_data"] = s.visitor_data;
        j["last_client"] = s.last_client;
        f << j.dump();
    }
    std::filesystem::rename(tmp, path, ec);
    if (ec) {
        std::error_code ignored;
        std::filesystem::remove(tmp, ignored);
    }
}

// Default order: VISIONOS first (matches NewPipeExtractor v0.27.1: no PO token,
// direct adaptive + HLS streams), then ANDROID, IOS, and TVHTML5.
// A successful client moves to the front next time.
inline std::vector<std::string> youtube_client_order(const std::string& last_client) {
    std::vector<std::string> order = {"VISIONOS", "ANDROID", "IOS", "TVHTML5"};
    auto it = std::find(order.begin(), order.end(), last_client);
    if (it != order.end() && it != order.begin()) {
        std::string name = *it;
        order.erase(it);
        order.insert(order.begin(), name);
    }
    return order;
}

} // namespace ubit
