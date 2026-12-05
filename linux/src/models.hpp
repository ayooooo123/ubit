#pragma once
#include "json.hpp"
#include "crypto_http.hpp"
#include <filesystem>
#include <fstream>
#include <sstream>
#include <iomanip>
#include <optional>
#include <set>
#include <sys/stat.h>
#include <cerrno>
#include <cstdio>
#if defined(__linux__) && !defined(__ANDROID__)
#include <sys/syscall.h>
#endif

namespace ubit {

namespace fs = std::filesystem;

inline constexpr const char* UBIT_VERSION = "0.3.3";

struct ByteRange {
    int64_t start = 0;
    int64_t end = -1;
    int64_t length() const { return end >= start ? (end - start + 1) : 0; }
};

struct MediaFormat {
    std::string id;
    std::string url;
    std::string ext = "mp4";
    std::string proto = "http"; // "http", "hls", "dash"
    std::string vcodec;
    std::string acodec;
    int width = 0;
    int height = 0;
    double fps = 0.0;
    int64_t bitrate = 0;
    int64_t filesize = 0;
    std::string quality_label;
    std::map<std::string, std::string> headers;
    ByteRange init_range{0, -1};
    ByteRange index_range{0, -1};
    std::string audio_track_url;
    std::string language;
    std::string audio_track_id;
    std::string audio_track_name;
    std::optional<bool> audio_is_default;
    bool is_original = false;
    bool is_live = false;

    bool has_video() const {
        if (!vcodec.empty() && vcodec != "none") return true;
        return vcodec.empty() && height > 0;
    }
    bool has_audio() const {
        if (!audio_track_url.empty()) return true;
        if (!acodec.empty() && acodec != "none") return true;
        return acodec.empty() && !has_video();
    }
    bool is_h264() const {
        if (vcodec.empty()) return ext == "mp4" && has_video();
        std::string v = vcodec;
        for (char& c : v) c = (char)std::tolower((unsigned char)c);
        return v.find("avc") != std::string::npos || v.find("h264") != std::string::npos;
    }
    bool is_native_mp4() const { return ext == "mp4" || proto == "hls"; }
    bool is_aac() const {
        if (acodec.empty()) return (ext == "m4a" || ext == "mp4") && has_audio();
        std::string a = acodec;
        for (char& c : a) c = (char)std::tolower((unsigned char)c);
        return a.find("mp4a") != std::string::npos || a.find("aac") != std::string::npos;
    }
    std::string display_quality() const {
        if (!quality_label.empty()) return quality_label;
        if (height > 0) {
            if (fps > 31.0) return std::to_string(height) + "p" + std::to_string((int)std::round(fps));
            return std::to_string(height) + "p";
        }
        if (has_audio() && !has_video()) {
            if (bitrate > 0) return "Audio " + std::to_string(bitrate / 1000) + "k";
            return "Audio";
        }
        return id;
    }
    std::string short_codec() const {
        std::vector<std::string> parts;
        auto norm = [](std::string s) {
            for (char& c : s) c = (char)std::tolower((unsigned char)c);
            if (s.find("avc") != std::string::npos || s.find("h264") != std::string::npos) return std::string("h264");
            if (s.find("hev") != std::string::npos || s.find("hvc") != std::string::npos) return std::string("hevc");
            if (s.find("av01") != std::string::npos || s.find("av1") != std::string::npos) return std::string("av1");
            if (s.find("vp9") != std::string::npos || s.find("vp09") != std::string::npos) return std::string("vp9");
            if (s.find("mp4a") != std::string::npos || s.find("aac") != std::string::npos) return std::string("aac");
            if (s.find("opus") != std::string::npos) return std::string("opus");
            if (s.find("mp3") != std::string::npos) return std::string("mp3");
            auto dot = s.find('.');
            return dot == std::string::npos ? s : s.substr(0, dot);
        };
        if (!vcodec.empty() && vcodec != "none") parts.push_back(norm(vcodec));
        if (!acodec.empty() && acodec != "none") parts.push_back(norm(acodec));
        if (parts.empty()) return ext;
        return parts.size() == 2 ? (parts[0] + "+" + parts[1]) : parts[0];
    }

    Json to_json() const {
        Json j = Json::object();
        j["id"] = id;
        j["url"] = url;
        j["ext"] = ext;
        j["proto"] = proto;
        if (!vcodec.empty()) j["vcodec"] = vcodec;
        if (!acodec.empty()) j["acodec"] = acodec;
        if (width > 0) j["width"] = width;
        if (height > 0) j["height"] = height;
        if (fps > 0) j["fps"] = fps;
        if (bitrate > 0) j["bitrate"] = bitrate;
        if (filesize > 0) j["filesize"] = filesize;
        if (!quality_label.empty()) j["qualityLabel"] = quality_label;
        if (!language.empty()) j["language"] = language;
        if (!audio_track_id.empty()) j["audioTrackId"] = audio_track_id;
        if (!audio_track_name.empty()) j["audioTrackName"] = audio_track_name;
        if (audio_is_default.has_value()) j["audioIsDefault"] = *audio_is_default;
        if (is_original) j["isOriginal"] = true;
        if (!audio_track_url.empty()) j["audioTrackURL"] = audio_track_url;
        if (!audio_track_id.empty() || !audio_track_name.empty() || audio_is_default.has_value()) {
            Json at = Json::object();
            if (!audio_track_id.empty()) at["id"] = audio_track_id;
            if (!audio_track_name.empty()) at["displayName"] = audio_track_name;
            if (audio_is_default.has_value()) at["audioIsDefault"] = *audio_is_default;
            j["audioTrack"] = std::move(at);
        }
        if (index_range.end > 0 && index_range.end >= index_range.start) {
            Json ir = Json::object();
            ir["start"] = index_range.start;
            ir["end"] = index_range.end;
            j["indexRange"] = std::move(ir);
        }
        if (!headers.empty()) {
            Json hdr = Json::object();
            for (const auto& [k, v] : headers) hdr[k] = v;
            j["headers"] = std::move(hdr);
        }
        j["isLive"] = is_live;
        return j;
    }
};

struct SubtitleTrack {
    std::string lang;
    std::string name;
    std::string url;
    std::string ext = "vtt";
    bool is_auto = false;

    Json to_json() const {
        Json j = Json::object();
        j["lang"] = lang; j["name"] = name; j["url"] = url; j["ext"] = ext; j["isAutoGenerated"] = is_auto;
        return j;
    }
};

struct Chapter {
    std::string title;
    double start_time = 0.0;
    double end_time = 0.0;

    Json to_json() const {
        Json j = Json::object();
        j["title"] = title; j["startTime"] = start_time; j["endTime"] = end_time;
        return j;
    }
};

struct PlaylistEntry {
    std::string id;
    std::string title;
    std::string url;
    double duration = 0.0;
    std::string thumbnail;
    std::string author;
    std::string upload_date;
    std::string subscriber_text;
    bool verified = false;
    int64_t view_count = 0;
    int64_t like_count = 0;
    int64_t comment_count = 0;
    int height = 0;
    bool is_live = false;
    int64_t watching_now = 0;

    Json to_json() const {
        Json j = Json::object();
        j["id"] = id; j["title"] = title; j["url"] = url;
        if (duration > 0) j["duration"] = duration;
        if (!thumbnail.empty()) j["thumbnail"] = thumbnail;
        if (!author.empty()) j["author"] = author;
        if (!upload_date.empty()) j["uploadDate"] = upload_date;
        if (!subscriber_text.empty()) j["subscriberText"] = subscriber_text;
        if (verified) j["verified"] = true;
        if (view_count > 0) j["viewCount"] = view_count;
        if (like_count > 0) j["likeCount"] = like_count;
        if (comment_count > 0) j["commentCount"] = comment_count;
        if (height > 0) j["height"] = height;
        if (is_live) j["isLive"] = true;
        if (watching_now > 0) j["watchingNow"] = watching_now;
        return j;
    }
};

struct MediaInfo {
    std::string id;
    std::string title;
    std::string site;
    std::string webpage_url;
    std::string author;
    std::string upload_date;
    std::string description;
    double duration = 0.0;
    std::string thumbnail;
    std::string subscriber_text;
    bool verified = false;
    int next_page = 0;
    int total_pages = 0;
    bool is_live = false;
    bool is_drm = false;
    std::vector<MediaFormat> formats;
    std::vector<SubtitleTrack> subtitles;
    std::vector<Chapter> chapters;
    std::vector<PlaylistEntry> entries;

    Json to_json() const {
        Json j = Json::object();
        j["id"] = id;
        j["title"] = title;
        j["site"] = site;
        j["webpageURL"] = webpage_url;
        if (!author.empty()) j["author"] = author;
        if (!upload_date.empty()) j["uploadDate"] = upload_date;
        if (!description.empty()) j["description"] = description;
        if (duration > 0) j["duration"] = duration;
        if (!thumbnail.empty()) j["thumbnail"] = thumbnail;
        if (!subscriber_text.empty()) j["subscriberText"] = subscriber_text;
        if (verified) j["verified"] = true;
        if (next_page > 0) j["nextPage"] = next_page;
        if (total_pages > 0) j["totalPages"] = total_pages;
        j["isLive"] = is_live;
        j["isDRM"] = is_drm;
        Json fa = Json::array(); for (const auto& f : formats) fa.a.push_back(f.to_json()); j["formats"] = fa;
        Json sa = Json::array(); for (const auto& s : subtitles) sa.a.push_back(s.to_json()); j["subtitles"] = sa;
        Json ca = Json::array(); for (const auto& c : chapters) ca.a.push_back(c.to_json()); j["chapters"] = ca;
        Json ea = Json::array(); for (const auto& e : entries) ea.a.push_back(e.to_json()); j["entries"] = ea;
        return j;
    }
};

struct SectionRange {
    double start = -1.0;
    double end = -1.0;
    bool active() const { return start >= 0.0 || end >= 0.0; }

    static double parse_ts(const std::string& raw) {
        std::string s = raw;
        while (!s.empty() && std::isspace((unsigned char)s.front())) s.erase(s.begin());
        while (!s.empty() && std::isspace((unsigned char)s.back())) s.pop_back();
        if (s.empty()) return -1.0;
        std::vector<double> parts;
        size_t pos = 0;
        while (true) {
            auto col = s.find(':', pos);
            std::string seg = (col == std::string::npos) ? s.substr(pos) : s.substr(pos, col - pos);
            char* ep = nullptr;
            double v = std::strtod(seg.c_str(), &ep);
            if (!ep || ep == seg.c_str()) return -1.0;
            parts.push_back(v);
            if (col == std::string::npos) break;
            pos = col + 1;
        }
        if (parts.size() == 1) return parts[0];
        if (parts.size() == 2) return parts[0] * 60.0 + parts[1];
        if (parts.size() == 3) return parts[0] * 3600.0 + parts[1] * 60.0 + parts[2];
        return -1.0;
    }

    static bool parse(const std::string& spec, SectionRange& out) {
        auto dash = spec.find('-');
        if (dash == std::string::npos) return false;
        std::string lhs = spec.substr(0, dash);
        std::string rhs = spec.substr(dash + 1);
        out.start = lhs.empty() ? -1.0 : parse_ts(lhs);
        out.end = rhs.empty() ? -1.0 : parse_ts(rhs);
        if (!lhs.empty() && out.start < 0) return false;
        if (!rhs.empty() && out.end < 0) return false;
        if (out.start >= 0 && out.end >= 0 && out.end <= out.start) return false;
        return out.active();
    }
};

// MARK: - App Paths & Format Helpers

struct AppPaths {
    static fs::path temp_root() {
        if (const char* t = std::getenv("TMPDIR"); t && *t && ::access(t, W_OK) == 0) return fs::path(t);
        if (::access("/data/data/com.termux/files/usr/tmp", W_OK) == 0) return "/data/data/com.termux/files/usr/tmp";
        return "/tmp";
    }
    static fs::path home_dir() {
        if (const char* h = std::getenv("HOME"); h && *h) return fs::path(h);
        if (fs::exists("/data/data/com.termux/files/home")) return "/data/data/com.termux/files/home";
        return temp_root();
    }
    static fs::path config_dir() {
        if (const char* custom = std::getenv("UBIT_CONFIG_DIR"); custom && *custom) return fs::path(custom);
        if (const char* xdg = std::getenv("XDG_CONFIG_HOME"); xdg && *xdg) return fs::path(xdg) / "uBit";
        return home_dir() / ".config" / "uBit";
    }
    static fs::path downloads_dir() {
        fs::path termux_dl = home_dir() / "storage" / "downloads";
        if (fs::exists(termux_dl) && ::access(termux_dl.c_str(), W_OK) == 0) return termux_dl;
        if (::access("/sdcard/Download", W_OK) == 0) return "/sdcard/Download";
        fs::path d = home_dir() / "Downloads";
        std::error_code ec;
        fs::create_directories(d, ec);
        return fs::exists(d) ? d : home_dir();
    }
    static fs::path settings_file() { return config_dir() / "settings.json"; }
    static fs::path library_file()  { return config_dir() / "library.json"; }
    static fs::path subs_file()     { return config_dir() / "subscriptions.json"; }
    static fs::path cookies_file()  { return config_dir() / "cookies.txt"; }
    static fs::path work_dir()      { return config_dir() / "work"; }
    static fs::path ipc_socket()    { return config_dir() / "ubit.sock"; }

    static void ensure_dir(const fs::path& cfg) {
        std::error_code ec;
        fs::path wk = cfg / "work";
        fs::create_directories(cfg, ec);
        fs::create_directories(wk, ec);
        auto now = fs::file_time_type::clock::now();
        for (const auto& entry : fs::directory_iterator(wk, ec)) {
            std::error_code ec2;
            auto mtime = fs::last_write_time(entry.path(), ec2);
            if (!ec2 && (now - mtime) > std::chrono::hours(24)) {
                fs::remove_all(entry.path(), ec2);
            } else if (entry.is_directory(ec2) && fs::is_empty(entry.path(), ec2)) {
                fs::remove_all(entry.path(), ec2);
            }
        }
    }

    static void ensure() { ensure_dir(config_dir()); }
};

inline std::string expand_tilde(const std::string& p) {
    if (p == "~") return AppPaths::home_dir().string();
    if (p.rfind("~/", 0) == 0) return (AppPaths::home_dir() / p.substr(2)).string();
    if ((p == "/tmp" || p.rfind("/tmp/", 0) == 0) && ::access("/tmp", W_OK) != 0) {
        fs::path tr = AppPaths::temp_root();
        return p == "/tmp" ? tr.string() : (tr / p.substr(5)).string();
    }
    return p;
}

inline bool is_android_fuse_storage(const fs::path& p) {
    std::error_code ec;
    fs::path resolved = fs::weakly_canonical(p, ec);
    std::string s = ec ? p.string() : resolved.string();
    return s.rfind("/storage/", 0) == 0 || s.rfind("/sdcard/", 0) == 0 ||
           s.rfind("/mnt/", 0) == 0 || p.string().find("/storage/downloads") != std::string::npos;
}

/// Moves or streams `src` into `dst` safely across filesystems and Android Scoped Storage FUSE,
/// guaranteeing `fsync`, removing `src`, and verifying `dst` has exact non-zero byte length.
inline int64_t commit_file_verified(const fs::path& src, const fs::path& dst) {
    std::error_code ec;
    uintmax_t raw_sz = fs::file_size(src, ec);
    if (ec || raw_sz == 0 || raw_sz == (uintmax_t)-1) {
        throw std::runtime_error("Staged media file is empty (0 bytes): " + src.filename().string());
    }
    int64_t expected_sz = (int64_t)raw_sz;

    fs::create_directories(dst.parent_path(), ec);
    if (!fs::exists(dst.parent_path())) {
        throw std::runtime_error("Cannot create output directory: " + dst.parent_path().string());
    }

    if (!is_android_fuse_storage(dst) && ::rename(src.c_str(), dst.c_str()) == 0) {
        uintmax_t check_sz = fs::file_size(dst, ec);
        if (!ec && (int64_t)check_sz == expected_sz) return expected_sz;
    }

    int in_fd = ::open(src.c_str(), O_RDONLY);
    if (in_fd < 0) throw std::runtime_error("Cannot read staged file: " + src.string());

    int out_fd = ::open(dst.c_str(), O_CREAT | O_WRONLY | O_TRUNC, 0644);
    if (out_fd < 0) {
        ::close(in_fd);
        throw std::runtime_error("Cannot write to output path (check storage permissions / run termux-setup-storage): " + dst.string());
    }

    std::vector<uint8_t> buf(262144);
    int64_t total_written = 0;
    while (true) {
        ssize_t nr = ::read(in_fd, buf.data(), buf.size());
        if (nr < 0) {
            if (errno == EINTR) continue;
            ::close(in_fd); ::close(out_fd); ::unlink(dst.c_str());
            throw std::runtime_error("Read error while committing " + dst.filename().string());
        }
        if (nr == 0) break;
        size_t off = 0;
        while (off < (size_t)nr) {
            ssize_t nw = ::write(out_fd, buf.data() + off, (size_t)nr - off);
            if (nw < 0) {
                if (errno == EINTR) continue;
                ::close(in_fd); ::close(out_fd); ::unlink(dst.c_str());
                throw std::runtime_error("Write failed (disk full or permission denied): " + dst.string());
            }
            off += (size_t)nw;
        }
        total_written += nr;
    }
    ::fsync(out_fd);
    ::close(out_fd);
    ::close(in_fd);
    ::unlink(src.c_str());

    struct stat st{};
    if (::stat(dst.c_str(), &st) != 0 || st.st_size != expected_sz || total_written != expected_sz) {
        throw std::runtime_error("Output size verification failed for " + dst.string());
    }

#if !defined(__wasi__) && !defined(UBIT_SDK)
    if (is_android_fuse_storage(dst)) {
        std::error_code ec_abs;
        std::string abs_dst = fs::weakly_canonical(dst, ec_abs).string();
        if (abs_dst.empty()) abs_dst = dst.string();
        if (std::system("command -v termux-media-scan >/dev/null 2>&1") == 0) {
            std::string scan_cmd = "termux-media-scan \"" + abs_dst + "\" >/dev/null 2>&1 &";
            (void)std::system(scan_cmd.c_str());
        } else if (::access("/system/bin/am", X_OK) == 0) {
            std::string am_cmd = "/system/bin/am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d \"file://" + abs_dst + "\" >/dev/null 2>&1 &";
            (void)std::system(am_cmd.c_str());
        }
    }
#endif
    return expected_sz;
}

inline std::string format_bytes(int64_t b) {
    if (b < 1024) return std::to_string(b) + " B";
    const char* units[] = {"KB", "MB", "GB", "TB"};
    double v = (double)b;
    int idx = -1;
    while (v >= 1024.0 && idx < 3) { v /= 1024.0; ++idx; }
    char buf[64];
    std::snprintf(buf, sizeof(buf), v >= 100.0 ? "%.0f %s" : "%.1f %s", v, units[std::max(0, idx)]);
    return buf;
}

inline std::string format_duration(double sec) {
    if (!std::isfinite(sec) || sec < 0) return "0:00";
    int total = (int)std::round(sec);
    int h = total / 3600, m = (total % 3600) / 60, s = total % 60;
    char buf[64];
    if (h > 0) std::snprintf(buf, sizeof(buf), "%d:%02d:%02d", h, m, s);
    else std::snprintf(buf, sizeof(buf), "%d:%02d", m, s);
    return buf;
}

inline int64_t parse_rate_limit(std::string s) {
    while (!s.empty() && std::isspace((unsigned char)s.front())) s.erase(s.begin());
    while (!s.empty() && std::isspace((unsigned char)s.back())) s.pop_back();
    if (s.empty()) return 0;
    for (char& c : s) c = (char)std::toupper((unsigned char)c);
    double mult = 1.0;
    if (s.back() == 'B') s.pop_back();
    if (!s.empty() && s.back() == 'K') { mult = 1024.0; s.pop_back(); }
    else if (!s.empty() && s.back() == 'M') { mult = 1024.0 * 1024.0; s.pop_back(); }
    else if (!s.empty() && s.back() == 'G') { mult = 1024.0 * 1024.0 * 1024.0; s.pop_back(); }
    double v = std::atof(s.c_str());
    return v > 0 ? (int64_t)(v * mult) : 0;
}

inline std::string sanitize_filename(const std::string& raw) {
    std::string out;
    for (unsigned char c : raw) {
        if (c < 0x20 || c == '/' || c == '\\' || c == ':' || c == '*' || c == '?' || c == '"' || c == '<' || c == '>' || c == '|') {
            out.push_back('_');
        } else {
            out.push_back((char)c);
        }
    }
    while (!out.empty() && (out.front() == ' ' || out.front() == '.')) out.erase(out.begin());
    while (!out.empty() && out.back() == ' ') out.pop_back();
    if (out.empty()) out = "download";
    if (out.size() > 200) {
        size_t cut = 200;
        while (cut > 0 && ((unsigned char)out[cut] & 0xC0) == 0x80) --cut;
        out.resize(cut);
    }
    return out;
}

inline std::string render_template(const std::string& tpl, const MediaInfo& info, const std::string& qual, const std::string& ext) {
    std::string res = tpl.empty() ? "{title}" : tpl;
    auto repl = [&](const std::string& key, const std::string& val) {
        size_t p = 0;
        while ((p = res.find(key, p)) != std::string::npos) {
            res.replace(p, key.size(), val);
            p += val.size();
        }
    };
    repl("{title}", sanitize_filename(info.title));
    repl("{site}", sanitize_filename(info.site));
    repl("{author}", sanitize_filename(info.author.empty() ? "Unknown" : info.author));
    repl("{quality}", sanitize_filename(qual));
    repl("{date}", sanitize_filename(info.upload_date));
    repl("{id}", sanitize_filename(info.id));

    std::string cleaned;
    size_t start = 0;
    while (start <= res.size()) {
        auto sl = res.find('/', start);
        std::string seg = sanitize_filename(sl == std::string::npos ? res.substr(start) : res.substr(start, sl - start));
        if (!seg.empty()) {
            if (!cleaned.empty()) cleaned.push_back('/');
            cleaned += seg;
        }
        if (sl == std::string::npos) break;
        start = sl + 1;
    }
    if (cleaned.empty()) cleaned = sanitize_filename(info.title);
    return cleaned + "." + ext;
}

inline std::string read_file_text(const fs::path& p) {
    std::ifstream in(p, std::ios::binary);
    if (!in) return "";
    std::ostringstream ss;
    ss << in.rdbuf();
    return ss.str();
}

inline void write_file_atomic(const fs::path& p, const void* data, size_t len) {
    std::error_code ec;
    fs::create_directories(p.parent_path(), ec);
    fs::path tmp = p;
    tmp += ".tmp";
    int fd = ::open(tmp.c_str(), O_CREAT | O_WRONLY | O_TRUNC, 0644);
    if (fd < 0) throw std::runtime_error("Cannot write " + p.string());
    size_t off = 0;
    while (off < len) {
        ssize_t nw = ::write(fd, (const uint8_t*)data + off, len - off);
        if (nw <= 0) { ::close(fd); ::unlink(tmp.c_str()); throw std::runtime_error("Disk write failed: " + p.string()); }
        off += (size_t)nw;
    }
    ::fsync(fd);
    ::close(fd);
    if (::rename(tmp.c_str(), p.c_str()) != 0) {
        if (len > 0) commit_file_verified(tmp, p);
        else ::unlink(tmp.c_str());
    }
}

inline constexpr const char* atomic_noreplace_backend() {
#if defined(__linux__) && !defined(__ANDROID__) && defined(SYS_renameat2)
    return "linux_renameat2_noreplace";
#elif defined(__APPLE__)
    return "apple_renamex_excl";
#else
    return "posix_link";
#endif
}

struct AtomicPublishOps {
    std::function<void(int, const fs::path&)> after_open_fn;
    std::function<int(int)> fsync_fn;
    std::function<int(int)> close_fn;
    std::function<int(const char*, const char*)> rename_excl_fn;
    std::function<int(const char*, const char*)> link_fn;
    std::function<int(const char*, struct stat*)> lstat_fn;
    std::function<int(const char*, const char*)> rename_fn;
    std::function<int(const char*)> unlink_fn;
};

inline void write_file_atomic_noreplace(
    const fs::path& p,
    const void* data,
    size_t len,
    const std::function<void()>& before_publish = {},
    const AtomicPublishOps* ops = nullptr
) {
    std::error_code ec;
    if (!p.parent_path().empty()) fs::create_directories(p.parent_path(), ec);

    auto do_fsync = [&](int fd) -> int {
        return (ops && ops->fsync_fn) ? ops->fsync_fn(fd) : ::fsync(fd);
    };
    auto do_close = [&](int fd) -> int {
        return (ops && ops->close_fn) ? ops->close_fn(fd) : ::close(fd);
    };
    auto do_rename_excl = [&](const char* src, const char* dst) -> int {
        if (ops && ops->rename_excl_fn) return ops->rename_excl_fn(src, dst);
#if defined(__linux__) && !defined(__ANDROID__) && defined(SYS_renameat2)
#ifndef RENAME_NOREPLACE
        constexpr unsigned int kRenameNoReplace = 1u << 0;
#else
        constexpr unsigned int kRenameNoReplace = RENAME_NOREPLACE;
#endif
        return (int)::syscall(SYS_renameat2, AT_FDCWD, src, AT_FDCWD, dst, kRenameNoReplace);
#elif defined(__APPLE__)
        return ::renamex_np(src, dst, RENAME_EXCL);
#else
        (void)src;
        (void)dst;
        errno = ENOSYS;
        return -1;
#endif
    };
    auto do_link = [&](const char* src, const char* dst) -> int {
        return (ops && ops->link_fn) ? ops->link_fn(src, dst) : ::link(src, dst);
    };
    auto do_lstat = [&](const char* path, struct stat* st) -> int {
        return (ops && ops->lstat_fn) ? ops->lstat_fn(path, st) : ::lstat(path, st);
    };
    auto do_rename = [&](const char* src, const char* dst) -> int {
        return (ops && ops->rename_fn) ? ops->rename_fn(src, dst) : ::rename(src, dst);
    };
    auto do_unlink = [&](const char* path) -> int {
        return (ops && ops->unlink_fn) ? ops->unlink_fn(path) : ::unlink(path);
    };
    auto is_capability_error = [](int err) -> bool {
        if (err == EINVAL || err == EOPNOTSUPP || err == ENOSYS || err == EPERM || err == EXDEV) return true;
#ifdef ENOTSUP
        if (err == ENOTSUP) return true;
#endif
        return false;
    };

    auto write_all_fd = [&](int fd) -> bool {
        size_t off = 0;
        while (off < len) {
            ssize_t nw = ::write(fd, (const uint8_t*)data + off, len - off);
            if (nw < 0) {
                if (errno == EINTR) continue;
                return false;
            }
            if (nw == 0) return false;
            off += (size_t)nw;
        }
        return true;
    };

    static std::atomic<uint64_t> tmp_seq{0};
#ifdef __wasi__
    const uint64_t pid = 0;
#else
    const uint64_t pid = (uint64_t)::getpid();
#endif

    // Set up cleanup guard before open() with zero-allocation references so no subsequent
    // allocation or exception can leak the descriptor or staging file.
    struct StageGuard {
        const fs::path& path;
        const AtomicPublishOps* ops = nullptr;
        int fd = -1;
        bool unlink_on_exit = false;
        ~StageGuard() noexcept {
            if (fd >= 0) {
                if (ops && ops->close_fn) (void)ops->close_fn(fd);
                else (void)::close(fd);
                fd = -1;
            }
            if (unlink_on_exit && !path.empty()) {
                if (ops && ops->unlink_fn) (void)ops->unlink_fn(path.c_str());
                else (void)::unlink(path.c_str());
            }
        }
    };

    fs::path tmp;
    StageGuard guard{tmp, ops};
    for (int attempt = 0; attempt < 64; ++attempt) {
        uint64_t seq = ++tmp_seq;
        tmp = p;
        tmp += ".tmp." + std::to_string(pid) + "." + std::to_string(seq) + "." + std::to_string(attempt);
        int opened = ::open(tmp.c_str(), O_CREAT | O_EXCL | O_WRONLY, 0644);
        if (opened >= 0) {
            guard.fd = opened;
            guard.unlink_on_exit = true;
            break;
        }
        if (errno != EEXIST) throw std::runtime_error("Cannot write " + p.string());
    }
    if (guard.fd < 0) throw std::runtime_error("Cannot allocate staging file for " + p.string());

    if (ops && ops->after_open_fn) ops->after_open_fn(guard.fd, tmp);

    if (!write_all_fd(guard.fd)) {
        int werr = errno;
        throw std::runtime_error("Disk write failed: " + p.string() + ": " + std::strerror(werr));
    }
    while (do_fsync(guard.fd) != 0) {
        if (errno == EINTR) continue;
        int serr = errno;
        throw std::runtime_error("Disk fsync failed: " + p.string() + ": " + std::strerror(serr));
    }
    int fd_to_close = guard.fd;
    guard.fd = -1;
    if (do_close(fd_to_close) != 0) {
        int cerr = errno;
        throw std::runtime_error("Disk close failed: " + p.string() + ": " + std::strerror(cerr));
    }

    if (before_publish) before_publish();

    if (do_rename_excl(tmp.c_str(), p.c_str()) == 0) {
        guard.unlink_on_exit = false;
        return;
    }
    int rerr = errno;
    if (rerr == EEXIST) {
        throw std::runtime_error("Destination already exists: " + p.string());
    }
    if (!is_capability_error(rerr)) {
        throw std::runtime_error("Cannot atomically publish " + p.string() + ": " + std::strerror(rerr));
    }

    if (do_link(tmp.c_str(), p.c_str()) == 0) {
        guard.unlink_on_exit = false;
        if (do_unlink(tmp.c_str()) != 0 && errno != ENOENT) {
            int uerr = errno;
            throw std::runtime_error(
                "Published " + p.string() + " but failed to remove staging file " + tmp.string() + ": " + std::strerror(uerr)
            );
        }
        return;
    }
    int lerr = errno;
    if (lerr == EEXIST) {
        throw std::runtime_error("Destination already exists: " + p.string());
    }
    if (!is_capability_error(lerr)) {
        throw std::runtime_error("Cannot atomically publish " + p.string() + ": " + std::strerror(lerr));
    }

    // Fallback for file systems that lack both no-replace rename and hard links (e.g. WASI without
    // path_link, FUSE mounts, Android/Termux shared storage). Publish via plain rename(2) only on a
    // confirmed ENOENT lookup; any other lookup error (e.g. EPERM/EACCES) fails cleanly and removes
    // the stage. First-writer-wins is not guaranteed on this fallback path: between lstat(2)
    // returning ENOENT and rename(2), another writer can create the destination and rename(2) will
    // replace it (publishing the fsynced staged file still guarantees the file is never truncated).
    struct stat dst_st{};
    if (do_lstat(p.c_str(), &dst_st) == 0) {
        throw std::runtime_error("Destination already exists: " + p.string());
    }
    int st_err = errno;
    if (st_err != ENOENT) {
        throw std::runtime_error("Cannot verify destination absence " + p.string() + ": " + std::strerror(st_err));
    }
    if (do_rename(tmp.c_str(), p.c_str()) == 0) {
        guard.unlink_on_exit = false;
        return;
    }
    int perr = errno;
    throw std::runtime_error("Cannot publish " + p.string() + ": " + std::strerror(perr));
}

// MARK: - Settings

struct Settings {
    std::string folder = AppPaths::downloads_dir().string();
    std::string mode = "video";
    std::string quality = "best";
    bool compatible = true;
    std::string video_format = "mp4";
    std::string audio_format = "m4a";
    int concurrent = 4;
    int connections = 8;
    std::string rate_limit;
    std::string proxy;
    std::string cookies = "builtin";
    std::string tpl = "{title}";
    bool site_folders = false;
    bool playlist_folders = false;
    bool embed_metadata = true;
    bool embed_subtitles = true;
    bool subtitles = false;
    std::string subtitle_langs = "en";
    bool save_thumbnail = false;
    bool use_upload_date = false;
    std::string sponsors = "keep";

    static Settings load() { return load_from(AppPaths::config_dir()); }

    static Settings load_from(const fs::path& cfg) {
        Settings s;
        std::string txt = read_file_text(cfg / "settings.json");
        if (txt.empty()) return s;
        Json j = Json::parse(txt);
        if (!j.is_obj()) return s;
        if (j.has("folder")) s.folder = j["folder"].str(s.folder);
        if (j.has("mode")) s.mode = j["mode"].str(s.mode);
        if (j.has("quality")) s.quality = j["quality"].str(s.quality);
        if (j.has("compatible")) s.compatible = j["compatible"].boolean(s.compatible);
        if (j.has("videoFormat")) s.video_format = j["videoFormat"].str(s.video_format);
        if (j.has("audioFormat")) s.audio_format = j["audioFormat"].str(s.audio_format);
        if (j.has("concurrent")) s.concurrent = (int)j["concurrent"].i64(s.concurrent);
        if (j.has("connections")) s.connections = (int)j["connections"].i64(s.connections);
        if (j.has("rateLimit")) s.rate_limit = j["rateLimit"].str();
        if (j.has("proxy")) s.proxy = j["proxy"].str();
        if (j.has("cookies")) s.cookies = j["cookies"].str(s.cookies);
        if (j.has("template")) s.tpl = j["template"].str(s.tpl);
        if (j.has("siteFolders")) s.site_folders = j["siteFolders"].boolean();
        if (j.has("playlistFolders")) s.playlist_folders = j["playlistFolders"].boolean();
        if (j.has("embedMetadata")) s.embed_metadata = j["embedMetadata"].boolean(true);
        if (j.has("embedSubtitles")) s.embed_subtitles = j["embedSubtitles"].boolean(true);
        if (j.has("subtitles")) s.subtitles = j["subtitles"].boolean();
        if (j.has("subtitleLangs")) s.subtitle_langs = j["subtitleLangs"].str("en");
        if (j.has("saveThumbnail")) s.save_thumbnail = j["saveThumbnail"].boolean();
        if (j.has("useUploadDate")) s.use_upload_date = j["useUploadDate"].boolean();
        if (j.has("sponsors")) s.sponsors = j["sponsors"].str("keep");
        return s;
    }

    Json to_json() const {
        Json j = Json::object();
        j["folder"] = folder;
        j["mode"] = mode;
        j["quality"] = quality;
        j["compatible"] = compatible;
        j["videoFormat"] = video_format;
        j["audioFormat"] = audio_format;
        j["concurrent"] = concurrent;
        j["connections"] = connections;
        j["rateLimit"] = rate_limit;
        j["proxy"] = proxy;
        j["cookies"] = cookies;
        j["template"] = tpl;
        j["siteFolders"] = site_folders;
        j["playlistFolders"] = playlist_folders;
        j["embedMetadata"] = embed_metadata;
        j["embedSubtitles"] = embed_subtitles;
        j["subtitles"] = subtitles;
        j["subtitleLangs"] = subtitle_langs;
        j["saveThumbnail"] = save_thumbnail;
        j["useUploadDate"] = use_upload_date;
        j["sponsors"] = sponsors;
        return j;
    }

    void save() const {
        AppPaths::ensure();
        std::string s = to_json().dump(2);
        write_file_atomic(AppPaths::settings_file(), s.data(), s.size());
    }

    bool set_key(const std::string& k, const std::string& v) {
        auto pb = [](const std::string& x, bool& out) {
            if (x == "true" || x == "1" || x == "on" || x == "yes") { out = true; return true; }
            if (x == "false" || x == "0" || x == "off" || x == "no") { out = false; return true; }
            return false;
        };
        if (k == "folder") folder = expand_tilde(v);
        else if (k == "mode" && (v == "video" || v == "audio")) mode = v;
        else if (k == "quality") quality = v;
        else if (k == "compatible") return pb(v, compatible);
        else if (k == "videoFormat") video_format = v;
        else if (k == "audioFormat") audio_format = v;
        else if (k == "concurrent") { int n = std::atoi(v.c_str()); if (n < 1 || n > 16) return false; concurrent = n; }
        else if (k == "connections") { int n = std::atoi(v.c_str()); if (n < 1 || n > 32) return false; connections = n; }
        else if (k == "rateLimit") rate_limit = v;
        else if (k == "proxy") proxy = v;
        else if (k == "cookies") cookies = v;
        else if (k == "template") tpl = v;
        else if (k == "siteFolders") return pb(v, site_folders);
        else if (k == "playlistFolders") return pb(v, playlist_folders);
        else if (k == "embedMetadata") return pb(v, embed_metadata);
        else if (k == "embedSubtitles") return pb(v, embed_subtitles);
        else if (k == "subtitles") return pb(v, subtitles);
        else if (k == "subtitleLangs") subtitle_langs = v;
        else if (k == "saveThumbnail") return pb(v, save_thumbnail);
        else if (k == "useUploadDate") return pb(v, use_upload_date);
        else if (k == "sponsors" && (v == "keep" || v == "mark" || v == "remove")) sponsors = v;
        else return false;
        return true;
    }
};

// MARK: - Work-Stealing Multi-Connection Range Downloader (.part + .part.json resume)

struct StaleLinkException : std::runtime_error {
    explicit StaleLinkException(int code) : std::runtime_error("Stream link expired (HTTP " + std::to_string(code) + ")") {}
};

struct InterruptedException : std::runtime_error {
    InterruptedException() : std::runtime_error("Stopped") {}
};

class WorkStealingDownloader {
    struct WorkerSpan {
        int64_t cur = 0;
        int64_t end = -1;
    };

public:
    static void download(
        const HTTPClient& client,
        const std::string& url,
        const fs::path& dest,
        const std::map<std::string, std::string>& headers,
        int64_t known_size,
        int connections,
        std::atomic<bool>& cancel_flag,
        std::function<void(int64_t, int64_t)> on_progress
    ) {
        std::error_code ec;
        fs::create_directories(dest.parent_path(), ec);
        fs::path part_path = dest.string() + ".part";
        fs::path state_path = dest.string() + ".part.json";

        // Probe Range: bytes=0-0
        auto probe_hdrs = headers;
        probe_hdrs["Range"] = "bytes=0-0";
        auto pr = client.stream_request(url, "GET", probe_hdrs, "", true, [](const uint8_t*, size_t) { return false; });
        if (pr.status == 403 || pr.status == 410) throw StaleLinkException(pr.status);
        if (pr.status < 200 || pr.status >= 300) throw std::runtime_error("HTTP " + std::to_string(pr.status));

        bool accepts_ranges = (pr.status == 206);
        int64_t total_size = known_size;
        std::string cr = pr.header("content-range");
        if (auto sl = cr.rfind('/'); sl != std::string::npos) {
            int64_t parsed = std::atoll(cr.c_str() + sl + 1);
            if (parsed > 0) total_size = parsed;
        } else if (!pr.header("content-length").empty() && pr.status == 200) {
            total_size = std::atoll(pr.header("content-length").c_str());
        }

        if (!accepts_ranges || total_size <= 524288 || connections <= 1) {
            // Single-stream download
            FILE* f = std::fopen(part_path.c_str(), "wb");
            if (!f) throw std::runtime_error("Cannot open " + part_path.string());
            int64_t done = 0;
            auto r = client.stream_request(url, "GET", headers, "", true, [&](const uint8_t* ptr, size_t n) {
                if (cancel_flag.load()) return false;
                std::fwrite(ptr, 1, n, f);
                done += (int64_t)n;
                if (on_progress) on_progress(done, total_size);
                return true;
            });
            std::fflush(f);
            ::fsync(fileno(f));
            std::fclose(f);
            if (cancel_flag.load()) throw InterruptedException();
            if (r.status == 403 || r.status == 410) throw StaleLinkException(r.status);
            if (r.status < 200 || r.status >= 300) throw std::runtime_error("HTTP " + std::to_string(r.status));
            if (done <= 0 || (total_size > 0 && done < total_size)) {
                throw std::runtime_error("Incomplete stream download (" + std::to_string(done) + " bytes)");
            }
            commit_file_verified(part_path, dest);
            fs::remove(state_path, ec);
            return;
        }

        // Load or initialize .part + .part.json
        std::vector<ByteRange> completed;
        if (fs::exists(part_path) && fs::exists(state_path)) {
            Json sj = Json::parse(read_file_text(state_path));
            if (sj["totalSize"].i64() == total_size && sj["completed"].is_arr()) {
                for (const auto& item : sj["completed"].a) {
                    completed.push_back(ByteRange{item["start"].i64(), item["end"].i64()});
                }
            } else {
                int fd0 = ::open(part_path.c_str(), O_CREAT | O_RDWR | O_TRUNC, 0644);
                if (fd0 >= 0) { (void)::ftruncate(fd0, total_size); ::close(fd0); }
            }
        } else {
            int fd0 = ::open(part_path.c_str(), O_CREAT | O_RDWR | O_TRUNC, 0644);
            if (fd0 >= 0) { (void)::ftruncate(fd0, total_size); ::close(fd0); }
        }

        auto merge_completed = [&]() {
            std::sort(completed.begin(), completed.end(), [](const ByteRange& a, const ByteRange& b) { return a.start < b.start; });
            std::vector<ByteRange> m;
            for (const auto& r : completed) {
                if (!m.empty() && r.start <= m.back().end + 1) m.back().end = std::max(m.back().end, r.end);
                else m.push_back(r);
            }
            completed.swap(m);
        };
        auto calc_done = [&]() {
            int64_t s = 0;
            for (const auto& r : completed) s += r.length();
            return s;
        };
        auto save_state = [&]() {
            Json sj = Json::object();
            sj["totalSize"] = total_size;
            Json arr = Json::array();
            for (const auto& r : completed) {
                Json o = Json::object(); o["start"] = r.start; o["end"] = r.end;
                arr.a.push_back(std::move(o));
            }
            sj["completed"] = std::move(arr);
            std::string dump = sj.dump();
            write_file_atomic(state_path, dump.data(), dump.size());
        };

        merge_completed();
        if (calc_done() >= total_size) {
            commit_file_verified(part_path, dest);
            fs::remove(state_path, ec);
            return;
        }

        // Compute missing spans and split across initial queue
        std::vector<ByteRange> raw_missing;
        int64_t cur = 0;
        for (const auto& r : completed) {
            if (r.start > cur) raw_missing.push_back({cur, r.start - 1});
            cur = std::max(cur, r.end + 1);
        }
        if (cur < total_size) raw_missing.push_back({cur, total_size - 1});

        int num_workers = std::max(1, std::min(32, connections));
        int64_t rem_bytes = 0;
        for (const auto& r : raw_missing) rem_bytes += r.length();
        int64_t piece = std::max<int64_t>(524288, rem_bytes / (num_workers * 2));

        std::vector<ByteRange> pending;
        for (const auto& r : raw_missing) {
            int64_t p = r.start;
            while (p <= r.end) {
                int64_t pe = std::min(r.end, p + piece - 1);
                pending.push_back({p, pe});
                p = pe + 1;
            }
        }

        int fd = ::open(part_path.c_str(), O_RDWR);
        if (fd < 0) throw std::runtime_error("Cannot open " + part_path.string());

        std::mutex q_mu;
        std::map<int, WorkerSpan> active;
        int next_wid = 1;
        std::atomic<int> fatal_code{0};
        std::string fatal_msg;
        bool is_gvs = (url.find("googlevideo.com") != std::string::npos);
        int64_t max_window = is_gvs ? (8 * 1024 * 1024) : (int64_t)1e15;

        auto claim_work = [&](int& wid, ByteRange& out_r) -> bool {
            std::lock_guard<std::mutex> lk(q_mu);
            if (!pending.empty()) {
                out_r = pending.front();
                pending.erase(pending.begin());
                wid = next_wid++;
                active[wid] = {out_r.start, out_r.end};
                return true;
            }
            // Steal half of largest active worker span >= 1 MB
            int best_id = -1;
            int64_t best_rem = 0;
            for (const auto& [id, ws] : active) {
                int64_t rlen = ws.end - ws.cur + 1;
                if (rlen > best_rem) { best_rem = rlen; best_id = id; }
            }
            if (best_id < 0 || best_rem < 1048576) return false;
            auto& victim = active[best_id];
            int64_t mid = victim.cur + best_rem / 2;
            out_r = {mid, victim.end};
            victim.end = mid - 1;
            wid = next_wid++;
            active[wid] = {out_r.start, out_r.end};
            return true;
        };

        std::vector<WorkerThread> threads;
        for (int w = 0; w < num_workers; ++w) {
            threads.emplace_back([&]() {
                while (!cancel_flag.load() && fatal_code.load() == 0) {
                    int wid = 0;
                    ByteRange span;
                    if (!claim_work(wid, span)) break;

                    int64_t pos = span.start;
                    int attempts = 0;
                    while (pos <= span.end && !cancel_flag.load() && fatal_code.load() == 0) {
                        int64_t span_end;
                        {
                            std::lock_guard<std::mutex> lk(q_mu);
                            auto it = active.find(wid);
                            if (it == active.end() || pos > it->second.end) break;
                            span_end = it->second.end;
                        }
                        int64_t req_end = std::min(span_end, pos + max_window - 1);
                        auto rh = headers;
                        rh["Range"] = "bytes=" + std::to_string(pos) + "-" + std::to_string(req_end);

                        bool aborted_by_steal = false;
                        auto resp = client.stream_request(url, "GET", rh, "", true, [&](const uint8_t* ptr, size_t len) -> bool {
                            if (cancel_flag.load() || fatal_code.load() != 0) return false;
                            int64_t allow = 0;
                            int64_t total_now = 0;
                            bool keep = true;
                            {
                                std::lock_guard<std::mutex> lk(q_mu);
                                auto it = active.find(wid);
                                if (it == active.end() || pos > it->second.end) { aborted_by_steal = true; return false; }
                                int64_t clamped_end = std::min(it->second.end, pos + (int64_t)len - 1);
                                allow = clamped_end - pos + 1;
                                completed.push_back({pos, clamped_end});
                                merge_completed();
                                it->second.cur = clamped_end + 1;
                                if (it->second.cur > it->second.end) {
                                    active.erase(it);
                                    keep = false;
                                }
                                total_now = calc_done();
                            }
                            if (allow > 0) {
                                size_t off = 0;
                                while (off < (size_t)allow) {
                                    ssize_t nw = ::pwrite(fd, ptr + off, (size_t)allow - off, pos + (off_t)off);
                                    if (nw <= 0) break;
                                    off += (size_t)nw;
                                }
                                pos += allow;
                            }
                            if (on_progress) on_progress(total_now, total_size);
                            if (!keep) { aborted_by_steal = true; return false; }
                            return true;
                        });

                        if (aborted_by_steal || cancel_flag.load()) break;
                        if (resp.status == 403 || resp.status == 410) {
                            fatal_code.store(resp.status);
                            break;
                        }
                        if (resp.status != 206) {
                            if (++attempts >= 4) {
                                std::lock_guard<std::mutex> lk(q_mu);
                                fatal_msg = "HTTP " + std::to_string(resp.status);
                                fatal_code.store(1);
                                break;
                            }
                            std::this_thread::sleep_for(std::chrono::milliseconds(350 * attempts));
                            continue;
                        }
                        attempts = 0;
                    }
                    std::lock_guard<std::mutex> lk(q_mu);
                    active.erase(wid);
                }
            });
        }

        for (auto& t : threads) t.join();
        save_state();
        ::fsync(fd);
        ::close(fd);

        if (cancel_flag.load()) throw InterruptedException();
        int fc = fatal_code.load();
        if (fc == 403 || fc == 410) throw StaleLinkException(fc);
        if (fc != 0) throw std::runtime_error(fatal_msg.empty() ? "Range download failed" : fatal_msg);
        if (calc_done() < total_size) throw std::runtime_error("Incomplete range download");

        commit_file_verified(part_path, dest);
        fs::remove(state_path, ec);
    }
};

} // namespace ubit
