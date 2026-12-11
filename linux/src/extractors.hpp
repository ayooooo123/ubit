#pragma once
#include "mux.hpp"
#include "youtube_session.hpp"
#include <functional>
#include <random>

namespace ubit {

// MARK: - String / HTML / JSON Extraction Utilities (Zero Regex Library Bloat!)

namespace strutil {

inline std::string to_lower(std::string s) {
    for (char& c : s) c = (char)std::tolower((unsigned char)c);
    return s;
}

inline std::string trim(const std::string& s) {
    size_t a = 0, b = s.size();
    while (a < b && std::isspace((unsigned char)s[a])) ++a;
    while (b > a && std::isspace((unsigned char)s[b - 1])) --b;
    return s.substr(a, b - a);
}

inline bool host_matches(const ParsedURL& u, std::initializer_list<const char*> domains) {
    std::string h = to_lower(u.host);
    for (const char* d : domains) {
        std::string dm(d);
        if (h == dm) return true;
        if (h.size() > dm.size() && h.compare(h.size() - dm.size() - 1, dm.size() + 1, "." + dm) == 0) return true;
    }
    return false;
}

inline std::string query_param(const std::string& query, const std::string& key) {
    size_t p = 0;
    while (p < query.size()) {
        auto amp = query.find('&', p);
        std::string kv = (amp == std::string::npos) ? query.substr(p) : query.substr(p, amp - p);
        auto eq = kv.find('=');
        if (eq != std::string::npos && kv.substr(0, eq) == key) return url_decode(kv.substr(eq + 1));
        if (amp == std::string::npos) break;
        p = amp + 1;
    }
    return "";
}

inline std::string decode_html(std::string s) {
    const std::pair<const char*, const char*> reps[] = {
        {"&amp;", "&"}, {"&lt;", "<"}, {"&gt;", ">"}, {"&quot;", "\""},
        {"&#39;", "'"}, {"&apos;", "'"}, {"&#x27;", "'"}, {"&nbsp;", " "}
    };
    for (auto [k, v] : reps) {
        size_t p = 0;
        size_t kl = std::strlen(k), vl = std::strlen(v);
        while ((p = s.find(k, p)) != std::string::npos) {
            s.replace(p, kl, v);
            p += vl;
        }
    }
    return s;
}

inline std::string unescape_js(const std::string& raw) {
    Json j = Json::parse("\"" + raw + "\"");
    if (j.is_str() && !j.s.empty()) return decode_html(j.s);
    std::string s = raw;
    const std::pair<const char*, const char*> reps[] = {
        {"\\/", "/"}, {"\\u0026", "&"}, {"\\u002F", "/"}, {"\\u003d", "="}, {"\\u003D", "="}, {"&amp;", "&"}
    };
    for (auto [k, v] : reps) {
        size_t p = 0;
        while ((p = s.find(k, p)) != std::string::npos) { s.replace(p, std::strlen(k), v); p += std::strlen(v); }
    }
    return s;
}

/// Extracts balanced `{...}` or `[...]` JSON after `marker`.
inline Json json_after(const std::string& marker, const std::string& text) {
    auto pos = text.find(marker);
    if (pos == std::string::npos) return Json();
    size_t i = pos + marker.size();
    while (i < text.size() && (std::isspace((unsigned char)text[i]) || text[i] == '=')) ++i;
    if (i >= text.size() || (text[i] != '{' && text[i] != '[')) return Json();
    char open_c = text[i], close_c = (open_c == '{') ? '}' : ']';
    int depth = 0;
    bool in_str = false, esc = false;
    char qch = '"';
    size_t start = i;
    for (; i < text.size(); ++i) {
        char c = text[i];
        if (in_str) {
            if (esc) esc = false;
            else if (c == '\\') esc = true;
            else if (c == qch) in_str = false;
        } else {
            if (c == '"' || c == '\'') { in_str = true; qch = c; }
            else if (c == open_c) ++depth;
            else if (c == close_c) {
                if (--depth == 0) {
                    return Json::parse(text.substr(start, i - start + 1));
                }
            }
        }
    }
    return Json();
}

/// Finds `"key":"value"` or `"key":12345` in JS/HTML text without heavy regex DFA tables.
inline std::string find_json_field(const std::string& html, const std::string& key) {
    std::string needle = "\"" + key + "\"";
    size_t pos = 0;
    while ((pos = html.find(needle, pos)) != std::string::npos) {
        size_t i = pos + needle.size();
        while (i < html.size() && std::isspace((unsigned char)html[i])) ++i;
        if (i < html.size() && html[i] == ':') {
            ++i;
            while (i < html.size() && std::isspace((unsigned char)html[i])) ++i;
            if (i < html.size() && html[i] == '"') {
                ++i;
                std::string out;
                while (i < html.size() && html[i] != '"') {
                    if (html[i] == '\\' && i + 1 < html.size()) { out.push_back(html[i]); out.push_back(html[i+1]); i += 2; }
                    else out.push_back(html[i++]);
                }
                return unescape_js(out);
            } else if (i < html.size() && (std::isdigit((unsigned char)html[i]) || html[i] == '-')) {
                size_t st = i;
                while (i < html.size() && (std::isdigit((unsigned char)html[i]) || html[i] == '.')) ++i;
                return html.substr(st, i - st);
            }
        }
        pos += needle.size();
    }
    return "";
}

inline std::vector<std::string> find_all_json_fields(const std::string& html, const std::string& key) {
    std::vector<std::string> res;
    std::string needle = "\"" + key + "\"";
    size_t pos = 0;
    while ((pos = html.find(needle, pos)) != std::string::npos) {
        size_t i = pos + needle.size();
        while (i < html.size() && std::isspace((unsigned char)html[i])) ++i;
        if (i < html.size() && html[i] == ':') {
            ++i;
            while (i < html.size() && std::isspace((unsigned char)html[i])) ++i;
            if (i < html.size() && html[i] == '"') {
                ++i;
                std::string out;
                while (i < html.size() && html[i] != '"') {
                    if (html[i] == '\\' && i + 1 < html.size()) { out.push_back(html[i]); out.push_back(html[i+1]); i += 2; }
                    else out.push_back(html[i++]);
                }
                res.push_back(unescape_js(out));
            }
        }
        pos += needle.size();
    }
    return res;
}

inline std::string meta_content(const std::string& prop, const std::string& html) {
    std::string low = to_lower(html);
    std::string lp = to_lower(prop);
    size_t pos = 0;
    while ((pos = low.find("<meta", pos)) != std::string::npos) {
        auto gt = low.find('>', pos);
        if (gt == std::string::npos) break;
        std::string tag_low = low.substr(pos, gt - pos + 1);
        if (tag_low.find("\"" + lp + "\"") != std::string::npos || tag_low.find("'" + lp + "'") != std::string::npos) {
            auto cpos = tag_low.find("content=");
            if (cpos != std::string::npos) {
                size_t v = pos + cpos + 8;
                if (v < gt && (html[v] == '"' || html[v] == '\'')) {
                    char q = html[v++];
                    auto endq = html.find(q, v);
                    if (endq != std::string::npos && endq <= gt) return decode_html(html.substr(v, endq - v));
                }
            }
        }
        pos = gt + 1;
    }
    return "";
}

inline std::string page_title(const std::string& html) {
    std::string og = meta_content("og:title", html);
    if (!og.empty()) return og;
    std::string tw = meta_content("twitter:title", html);
    if (!tw.empty()) return tw;
    std::string low = to_lower(html);
    auto t0 = low.find("<title");
    if (t0 != std::string::npos) {
        auto gt = low.find('>', t0);
        auto t1 = low.find("</title>", gt == std::string::npos ? t0 : gt);
        if (gt != std::string::npos && t1 != std::string::npos && t1 > gt + 1) {
            return trim(decode_html(html.substr(gt + 1, t1 - gt - 1)));
        }
    }
    return "";
}

inline std::vector<std::string> scan_media_urls(const std::string& html, const std::string& ext_needle) {
    std::vector<std::string> out;
    size_t pos = 0;
    while ((pos = html.find(ext_needle, pos)) != std::string::npos) {
        // Walk backward to http:// or https://
        size_t s = pos;
        while (s > 0 && html[s-1] != '"' && html[s-1] != '\'' && !std::isspace((unsigned char)html[s-1]) && html[s-1] != '<' && html[s-1] != '(') --s;
        size_t e = pos + ext_needle.size();
        while (e < html.size() && html[e] != '"' && html[e] != '\'' && !std::isspace((unsigned char)html[e]) && html[e] != '>' && html[e] != ')') ++e;
        std::string cand = unescape_js(html.substr(s, e - s));
        if (cand.rfind("http://", 0) == 0 || cand.rfind("https://", 0) == 0) out.push_back(cand);
        pos = e;
    }
    return out;
}

inline std::string unix_to_date(int64_t ts) {
    time_t t = (time_t)ts;
    struct tm g{};
    gmtime_r(&t, &g);
    char buf[32];
    std::snprintf(buf, sizeof(buf), "%04d-%02d-%02d", g.tm_year + 1900, g.tm_mon + 1, g.tm_mday);
    return buf;
}

/// Returns the video id of the first `rumble.com/embed/v<id>` link in `html`, or "".
inline std::string find_rumble_embed(const std::string& html) {
    std::string low = to_lower(html);
    size_t pos = 0;
    const std::string needle = "rumble.com/embed/";
    while ((pos = low.find(needle, pos)) != std::string::npos) {
        size_t i = pos + needle.size();
        std::string id;
        while (i < low.size() && ((low[i] >= 'a' && low[i] <= 'z') || (low[i] >= '0' && low[i] <= '9'))) id.push_back(low[i++]);
        if (id.size() >= 2 && id[0] == 'v') return id;
        pos = i > pos ? i : pos + 1;
    }
    return "";
}

} // namespace strutil

// MARK: - Rumble (cookie clearance, page/video id split, live HLS)

struct RumbleExtractor {
    static constexpr const char* kBase = "https://rumble.com/";

    /// A Cloudflare challenge can arrive with HTTP 200, so the body decides.
    static bool is_challenge(const std::string& body) {
        if (body.size() > 200000) return false;
        std::string head = body.substr(0, 4096);
        size_t i = 0;
        while (i < head.size() && std::isspace((unsigned char)head[i])) ++i;
        if (i < head.size() && head[i] == '{') return false; // JSON payload, not a page
        std::string low = strutil::to_lower(head);
        return low.find("just a moment") != std::string::npos || low.find("cf-chl") != std::string::npos;
    }

    static std::runtime_error blocked() {
        return std::runtime_error("Rumble blocked this request with a Cloudflare challenge. Export cookies from a browser tab on rumble.com and pass --cookies <file>.");
    }

    /// Follows redirects by hand so `Set-Cookie` from each hop (Cloudflare answers a page
    /// with 307 + RNSC) is sent on the next one. Cookies the server set in this session win
    /// over the imported vault, so an exported one cannot pre-empt the fresh challenge cookie.
    static HTTPResponse fetch_jar(const HTTPClient& client, const std::string& start,
                                  const std::map<std::string, std::string>& hdrs,
                                  std::map<std::string, std::string>& jar, bool use_vault = true,
                                  int max_hops = 6) {
        std::string cur = start;
        for (int hop = 0; hop <= max_hops; ++hop) {
            ParsedURL u = ParsedURL::parse(cur);
            std::map<std::string, std::string> h = hdrs;
            std::string cookie;
            for (const auto& kv : jar) {
                if (!cookie.empty()) cookie += "; ";
                cookie += kv.first + "=" + kv.second;
            }
            if (use_vault) {
                std::string vault = client.cookies.header_for(u);
                size_t at = 0;
                while (at < vault.size()) {
                    size_t sep = vault.find("; ", at);
                    std::string pair = vault.substr(at, sep == std::string::npos ? std::string::npos : sep - at);
                    std::string name = pair.substr(0, pair.find('='));
                    if (!pair.empty() && jar.find(name) == jar.end()) {
                        if (!cookie.empty()) cookie += "; ";
                        cookie += pair;
                    }
                    if (sep == std::string::npos) break;
                    at = sep + 2;
                }
            }
            if (!cookie.empty()) h["Cookie"] = cookie;
            // stream_request would otherwise add the vault itself.
            auto r = client.stream_request(cur, "GET", h, "", false, nullptr, 0);
            for (int attempt = 0; attempt < 2 && (r.status < 0 || r.status >= 500); ++attempt) {
                std::this_thread::sleep_for(std::chrono::milliseconds(350 * (1 << attempt)));
                r = client.stream_request(cur, "GET", h, "", false, nullptr, 0);
            }
            std::string sc = r.header("set-cookie");
            if (!sc.empty() && r.status < 400) {
                if (auto semi = sc.find(';'); semi != std::string::npos) sc.resize(semi);
                if (auto eq = sc.find('='); eq != std::string::npos && eq > 0) {
                    jar[sc.substr(0, eq)] = sc.substr(eq + 1);
                }
            }
            std::string loc = r.header("location");
            if ((r.status == 301 || r.status == 302 || r.status == 303 || r.status == 307 || r.status == 308) && !loc.empty()) {
                cur = u.resolve(loc);
                continue;
            }
            r.final_url = cur;
            return r;
        }
        HTTPResponse err;
        err.status = -1;
        err.final_url = cur;
        return err;
    }

    /// One attempt from the live site. The jar wins over the vault, so an exported cookie
    /// cannot pre-empt the fresh challenge cookie; a block raises `blocked()`.
    static HTTPResponse fetch_cleared(const HTTPClient& client, const std::string& url,
                                      const std::map<std::string, std::string>& hdrs = {}) {
        std::map<std::string, std::string> jar;
        auto r = fetch_jar(client, url, hdrs, jar);
        if (r.status == 403 || (r.status >= 200 && r.status < 300 && is_challenge(r.text()))) throw blocked();
        if (r.status < 200 || r.status >= 300) {
            throw std::runtime_error(r.status < 0 ? "No response from " + ParsedURL::parse(url).host
                                                  : "HTTP " + std::to_string(r.status) + " fetching " + url);
        }
        return r;
    }

    /// `/v7hx052-some-slug.html` -> `v7hx052`
    static std::string video_id_from_link(const std::string& link) {
        size_t p = link.find("/v");
        if (p == std::string::npos) return "";
        size_t e = p + 1;
        while (e < link.size() && std::isalnum((unsigned char)link[e])) ++e;
        std::string cand = link.substr(p + 1, e - (p + 1));
        return valid_vid(cand) ? cand : "";
    }

    static void push_entry(MediaInfo& info, const std::string& vid, const std::string& title,
                           const std::string& url, double duration, const std::string& thumb,
                           const std::string& author, const std::string& uploadDate = {}) {
        if (!valid_vid(vid)) return;
        for (const auto& e : info.entries) if (e.id == vid) return;
        PlaylistEntry en;
        en.id = vid;
        en.title = title.empty() ? vid : strutil::trim(strutil::decode_html(title));
        en.url = url;
        en.duration = duration > 0 ? duration : 0.0;
        en.thumbnail = thumb;
        en.author = author;
        en.upload_date = uploadDate;
        info.entries.push_back(en);
    }

    static double clock_seconds(const std::string& v) {
        double total = 0;
        size_t start = 0;
        while (start <= v.size()) {
            size_t sep = v.find(':', start);
            std::string part = v.substr(start, sep == std::string::npos ? std::string::npos : sep - start);
            if (!part.empty() && part.size() <= 6) {
                total = total * 60 + std::atof(part.c_str());
            }
            if (sep == std::string::npos) break;
            start = sep + 1;
        }
        return total;
    }

    static std::map<std::string, std::string> parse_avatar_css(const std::string& html) {
        std::map<std::string, std::string> out;
        static const std::string kPrefix = "user-image--img--id-";
        size_t pos = 0;
        while (true) {
            pos = html.find(kPrefix, pos);
            if (pos == std::string::npos) break;
            size_t id_end = pos + kPrefix.size();
            while (id_end < html.size() && std::isdigit((unsigned char)html[id_end])) ++id_end;
            if (id_end == pos + kPrefix.size()) { pos += kPrefix.size(); continue; }
            std::string cls = html.substr(pos, id_end - pos);
            size_t brace = html.find('{', id_end);
            size_t close = brace == std::string::npos ? std::string::npos : html.find('}', brace);
            if (brace != std::string::npos && close != std::string::npos && brace - id_end < 32 && close - brace < 600) {
                std::string block = html.substr(brace + 1, close - brace - 1);
                size_t up = block.find("url(");
                if (up != std::string::npos) {
                    size_t us = up + 4;
                    size_t ue = block.find(')', us);
                    if (ue != std::string::npos) {
                        std::string u = strutil::trim(block.substr(us, ue - us));
                        if (u.size() >= 2 && ((u.front() == '"' && u.back() == '"') || (u.front() == '\'' && u.back() == '\''))) {
                            u = u.substr(1, u.size() - 2);
                        }
                        if (u.rfind("//", 0) == 0) u = "https:" + u;
                        if (u.rfind("http://", 0) == 0 || u.rfind("https://", 0) == 0) {
                            out[cls] = u;
                        }
                    }
                }
            }
            pos = id_end;
        }
        return out;
    }

    static std::string parse_follower_text(const std::string& card) {
        std::string low = strutil::to_lower(card);
        size_t pos = 0;
        while (true) {
            pos = low.find("follower", pos);
            if (pos == std::string::npos) return "";
            // Walk backward over whitespace and &nbsp; entities.
            size_t end = pos;
            while (end > 0) {
                if (std::isspace((unsigned char)card[end - 1])) { --end; continue; }
                if (end >= 6 && strutil::to_lower(card.substr(end - 6, 6)) == "&nbsp;") { end -= 6; continue; }
                break;
            }
            size_t start = end;
            while (start > 0) {
                char c = card[start - 1];
                if (std::isdigit((unsigned char)c) || c == ',' || c == '.' ||
                    c == 'K' || c == 'k' || c == 'M' || c == 'm' || c == 'B' || c == 'b') {
                    --start;
                } else {
                    break;
                }
            }
            if (start < end && std::isdigit((unsigned char)card[start])) {
                std::string num = card.substr(start, end - start);
                bool plural = (pos + 8 < low.size() && low[pos + 8] == 's');
                return num + (plural ? " followers" : " follower");
            }
            pos += 8;
        }
    }

    static MediaInfo channel_search_listing(const std::string& in, const HTTPClient& client) {
        const std::map<std::string, std::string> nav_headers{
            {"Accept", "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"},
            {"Accept-Language", "en-US,en;q=0.9"},
            {"Sec-Fetch-Mode", "navigate"},
            {"Sec-Fetch-Dest", "document"},
            {"Sec-Fetch-Site", "none"},
            {"Upgrade-Insecure-Requests", "1"},
        };
        auto r = fetch_cleared(client, in, nav_headers);
        const std::string html = r.text();

        MediaInfo info;
        info.site = "Rumble";
        info.webpage_url = r.final_url.empty() ? in : r.final_url;
        info.id = "search-channel";
        info.title = "Rumble channels";

        auto avatars = parse_avatar_css(html);
        std::set<std::string> seen;
        size_t at = 0;
        while (info.entries.size() < 100) {
            at = html.find("<article", at);
            if (at == std::string::npos) break;
            size_t end = html.find("</article>", at);
            if (end == std::string::npos) break;
            std::string card = html.substr(at, end - at);
            at = end + 10;

            std::string rel;
            size_t hp = 0;
            while (true) {
                hp = card.find("href=\"", hp);
                if (hp == std::string::npos) break;
                size_t hs = hp + 6;
                size_t he = card.find('"', hs);
                if (he == std::string::npos) break;
                std::string cand = card.substr(hs, he - hs);
                hp = he + 1;
                if (cand.rfind("/c/", 0) == 0 || cand.rfind("/user/", 0) == 0) {
                    rel = cand;
                    break;
                }
            }
            if (rel.empty()) continue;
            if (auto qm = rel.find('?'); qm != std::string::npos) rel.resize(qm);
            if (auto fm = rel.find('#'); fm != std::string::npos) rel.resize(fm);
            while (rel.size() > 1 && rel.back() == '/') rel.pop_back();
            std::string cid = rel.substr(1); // "c/nickjfuentes" or "user/..."
            std::string key = strutil::to_lower(cid);
            if (cid.size() < 3 || !seen.insert(key).second) continue;

            std::string slug = cid;
            if (auto sl = cid.find('/'); sl != std::string::npos) slug = cid.substr(sl + 1);

            std::string name;
            size_t h3 = card.find("<h3");
            if (h3 != std::string::npos) {
                size_t h3_end = card.find("</h3>", h3);
                std::string h3_seg = h3_end == std::string::npos ? card.substr(h3) : card.substr(h3, h3_end - h3);
                size_t sp = h3_seg.find("<span");
                if (sp != std::string::npos) {
                    size_t gt = h3_seg.find('>', sp);
                    size_t se = gt == std::string::npos ? std::string::npos : h3_seg.find('<', gt + 1);
                    if (gt != std::string::npos && se != std::string::npos) {
                        name = strutil::trim(strutil::decode_html(h3_seg.substr(gt + 1, se - gt - 1)));
                    }
                }
            }
            if (name.empty()) name = slug;

            std::string thumb;
            size_t ip = card.find("user-image--img--id-");
            if (ip != std::string::npos) {
                size_t ie = ip + 20;
                while (ie < card.size() && std::isdigit((unsigned char)card[ie])) ++ie;
                auto it = avatars.find(card.substr(ip, ie - ip));
                if (it != avatars.end()) thumb = it->second;
            }
            if (thumb.empty()) {
                size_t img = card.find("<img");
                if (img != std::string::npos) {
                    size_t sp = card.find("src=\"", img);
                    if (sp != std::string::npos && sp - img < 400) {
                        size_t ss = sp + 5, se = card.find('"', ss);
                        if (se != std::string::npos) {
                            std::string u = card.substr(ss, se - ss);
                            if (u.rfind("//", 0) == 0) u = "https:" + u;
                            if (u.rfind("http://", 0) == 0 || u.rfind("https://", 0) == 0) thumb = u;
                        }
                    }
                }
            }

            PlaylistEntry en;
            en.id = cid;
            en.title = name;
            en.url = "https://rumble.com/" + cid;
            en.thumbnail = thumb;
            en.author = slug;
            en.subscriber_text = parse_follower_text(card);
            en.verified = card.find("verification-badge-icon") != std::string::npos;
            info.entries.push_back(std::move(en));
        }

        if (info.entries.empty()) {
            throw std::runtime_error("Rumble search returned no channels for this query.");
        }
        return info;
    }

    static std::string format_commas(int64_t n) {
        if (n <= 0) return "";
        std::string s = std::to_string(n);
        std::string out;
        int rem = (int)(s.size() % 3);
        for (size_t i = 0; i < s.size(); ++i) {
            if (i > 0 && ((int)i - rem) % 3 == 0) out.push_back(',');
            out.push_back(s[i]);
        }
        return out;
    }

    static int parse_query_page(const std::string& query) {
        size_t pos = 0;
        while (pos < query.size()) {
            size_t amp = query.find('&', pos);
            std::string pair = query.substr(pos, amp == std::string::npos ? std::string::npos : amp - pos);
            if (pair.rfind("page=", 0) == 0) {
                int p = std::atoi(pair.c_str() + 5);
                if (p > 0) return p;
            }
            if (amp == std::string::npos) break;
            pos = amp + 1;
        }
        return 1;
    }

    static int parse_max_paginator_page(const std::string& html) {
        int max_p = 1;
        size_t pos = 0;
        while (true) {
            pos = html.find("page=", pos);
            if (pos == std::string::npos) break;
            size_t s = pos + 5;
            size_t e = s;
            while (e < html.size() && std::isdigit((unsigned char)html[e]) && e - s < 6) ++e;
            if (e > s) {
                int p = std::atoi(html.substr(s, e - s).c_str());
                if (p > max_p && p <= 5000) max_p = p;
            }
            pos = s;
        }
        return max_p;
    }

    static MediaInfo listing(const ParsedURL& u, const std::string& in, const HTTPClient& client,
                             bool is_search) {
        if (is_search && strutil::to_lower(u.path).find("/search/channel") != std::string::npos) {
            return channel_search_listing(in, client);
        }
        const std::map<std::string, std::string> nav_headers{
            {"Accept", "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"},
            {"Accept-Language", "en-US,en;q=0.9"},
            {"Sec-Fetch-Mode", "navigate"},
            {"Sec-Fetch-Dest", "document"},
            {"Sec-Fetch-Site", "none"},
            {"Upgrade-Insecure-Requests", "1"},
        };
        auto r = fetch_cleared(client, in, nav_headers);
        const std::string html = r.text();

        MediaInfo info;
        info.site = "Rumble";
        info.webpage_url = r.final_url.empty() ? in : r.final_url;
        std::string handle;
        if (!is_search) {
            std::string path = u.path;
            if (path.rfind("/c/", 0) == 0 || path.rfind("/user/", 0) == 0) {
                size_t start = path.find('/', 1) + 1;
                size_t end = path.find('/', start);
                handle = path.substr(start, end == std::string::npos ? std::string::npos : end - start);
            }
        }
        info.id = is_search ? "search" : (handle.empty() ? "channel" : handle);
        info.title = is_search ? "Rumble search" : (handle.empty() ? "Rumble channel" : handle);

        // Channel tabs embed the listing as JSON with rich per-video & channel metadata.
        static const std::string kJsonTag = "<script type=\"application/json\">";
        size_t tag = 0;
        while (info.entries.size() < 100) {
            tag = html.find(kJsonTag, tag);
            if (tag == std::string::npos) break;
            Json j = strutil::json_after(kJsonTag, html.substr(tag));
            tag += kJsonTag.size();
            if (!j.is_obj()) continue;
            const Json& items = j["items"];
            if (!items.is_arr()) continue;
            for (const auto& item : items.a) {
                if (item["object_type"].str() != "video") continue;
                std::string vid = item["permalink_id"].str();
                if (vid.empty()) vid = video_id_from_link(item["url"].str());
                const Json& by_obj = item["by"];
                std::string by = by_obj["name"].str();
                if (!is_search && !by.empty()) {
                    if (info.author.empty()) info.author = by;
                    if (info.title == handle || info.title == "Rumble channel") info.title = by;
                    if (info.thumbnail.empty()) {
                        std::string av = by_obj["thumb"].str();
                        if (!av.empty()) info.thumbnail = av;
                    }
                    if (!info.verified && by_obj["verified_badge"].b) info.verified = true;
                    if (info.subscriber_text.empty()) {
                        int64_t fol = by_obj["followers"].i64();
                        if (fol > 0) info.subscriber_text = format_commas(fol) + (fol == 1 ? " follower" : " followers");
                    }
                }
                size_t before = info.entries.size();
                push_entry(info, vid, item["title"].str(), item["url"].str(), item["duration"].dbl(),
                           item["thumb"].str(), by, item["upload_date"].str());
                if (info.entries.size() > before) {
                    auto& en = info.entries.back();
                    en.view_count = item["views"].i64();
                    en.like_count = item["rumble_votes"]["num_votes_up"].i64();
                    en.comment_count = item["comments"]["count"].i64();
                    en.height = (int)item["video_height"].i64();
                    en.is_live = item["live"].b;
                    en.watching_now = item["watching_now"].i64();
                }
            }
        }
        if (!is_search) {
            int cur_page = parse_query_page(u.query);
            int max_page = parse_max_paginator_page(html);
            if (max_page > 1) info.total_pages = max_page;
            if (max_page > cur_page) info.next_page = cur_page + 1;
        }

        // Search results are server-rendered articles.
        size_t at = 0;
        while (info.entries.size() < 100) {
            at = html.find("class=\"video-item--a\"", at);
            if (at == std::string::npos) break;
            size_t window_end = std::min(html.size(), at + 6000);
            size_t href = html.find("href=\"", at);
            if (href == std::string::npos || href > window_end) { ++at; continue; }
            size_t hs = href + 6, he = html.find('"', hs);
            std::string link = he == std::string::npos ? "" : html.substr(hs, he - hs);
            if (auto qm = link.find('?'); qm != std::string::npos) link.resize(qm);
            std::string vid = video_id_from_link(link);
            if (!link.empty() && link.rfind("/", 0) == 0) link = "https://rumble.com" + link;
            std::string title, thumb, clock;
            size_t tp = html.find("video-item--title>", at);
            if (tp != std::string::npos && tp < window_end) {
                size_t ts = tp + 18, te = html.find('<', ts);
                if (te != std::string::npos) title = html.substr(ts, te - ts);
            }
            std::string author;
            static const std::string kByA = "video-item--by-a", kByAInner = "<div class=ellipsis-1>";
            size_t bp = html.find(kByA, at);
            if (bp != std::string::npos && bp < window_end) {
                size_t dp0 = html.find(kByAInner, bp);
                if (dp0 != std::string::npos && dp0 < window_end) {
                    size_t gt = dp0 + kByAInner.size();
                    size_t ae = html.find('<', gt);
                    if (ae != std::string::npos) author = html.substr(gt, ae - gt);
                }
            }
            size_t dp = html.find("data-value=\"", at);
            if (dp != std::string::npos && dp < window_end) {
                size_t ds = dp + 12, de = html.find('"', ds);
                if (de != std::string::npos) clock = html.substr(ds, de - ds);
            }
            size_t ip = html.find("video-item--img", at);
            if (ip != std::string::npos && ip < window_end) {
                size_t sp = html.find("src=\"", ip);
                if (sp != std::string::npos && sp < window_end) {
                    size_t ss = sp + 5, se = html.find('"', ss);
                    if (se != std::string::npos) thumb = html.substr(ss, se - ss);
                }
            }
            push_entry(info, vid, title, link, clock_seconds(clock), thumb, author);
            at += 16;
        }

        if (info.entries.empty()) {
            throw std::runtime_error(is_search ? "Rumble search returned no videos for this query."
                                              : "This Rumble channel page listed no videos.");
        }
        return info;
    }

    static bool valid_vid(const std::string& s) {
        if (s.size() < 2 || s[0] != 'v') return false;
        for (size_t i = 1; i < s.size(); ++i) {
            char c = s[i];
            if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'))) return false;
        }
        return true;
    }

    static std::string id_from_path(const std::string& path) {
        const std::string pre = "/embed/";
        if (path.rfind(pre, 0) != 0) return "";
        std::string rest = path.substr(pre.size());
        auto slash = rest.find('/');
        std::string cand = slash == std::string::npos ? rest : rest.substr(0, slash);
        return valid_vid(cand) ? cand : "";
    }

    static std::string page_video_id(const std::string& html) {
        if (std::string eu = strutil::find_json_field(html, "embedUrl"); !eu.empty()) {
            if (std::string v = strutil::find_rumble_embed(eu); valid_vid(v)) return v;
        }
        if (std::string v = strutil::find_rumble_embed(html); valid_vid(v)) return v;
        if (std::string v = strutil::find_json_field(html, "video"); valid_vid(v)) return v;
        return "";
    }

    static MediaInfo extract(const ParsedURL& u, const std::string& in, const HTTPClient& client) {
        std::string vid = id_from_path(u.path);
        std::string webpage = in;
        if (vid.empty()) {
            std::string low = strutil::to_lower(u.path);
            bool is_search = low.find("/search") != std::string::npos;
            bool is_channel = low.rfind("/c/", 0) == 0 || low.rfind("/user/", 0) == 0;
            if (is_search || is_channel) return listing(u, in, client, is_search);
            const std::map<std::string, std::string> nav_headers{
                {"Accept", "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"},
                {"Accept-Language", "en-US,en;q=0.9"},
                {"Sec-Fetch-Mode", "navigate"},
                {"Sec-Fetch-Dest", "document"},
                {"Sec-Fetch-Site", "none"},
                {"Upgrade-Insecure-Requests", "1"},
            };
            auto r = fetch_cleared(client, in, nav_headers);
            webpage = r.final_url.empty() ? in : r.final_url;
            vid = page_video_id(r.text());
            if (vid.empty()) throw std::runtime_error("Could not find a Rumble video ID on this page.");
        }

        const std::map<std::string, std::string> api_headers{{"Referer", webpage}};
        Json obj;
        bool have = false;
        std::string last_error;
        for (const char* ep : {"u3", "u2", "u1"}) {
            try {
                auto r = fetch_cleared(client, std::string("https://rumble.com/embedJS/") + ep +
                                                   "/?request=video&ver=2&v=" + vid, api_headers);
                Json j = Json::parse(r.text());
                if (j.is_obj() && (j.has("u") || j.has("ua") || j.has("title"))) { obj = j; have = true; break; }
            } catch (const std::exception& e) {
                last_error = e.what();
                if (last_error.find("Cloudflare challenge") != std::string::npos) throw;
            }
        }
        if (!have) throw std::runtime_error(last_error.empty() ? "Rumble embed API returned no video data for " + vid : last_error);

        const bool is_live = obj["live"].i64() == 2 || (obj["live"].i64() != 0 && obj["duration"].dbl() <= 0.0);
        const double top_fps = obj["fps"].dbl();

        MediaInfo info;
        info.id = vid;
        info.site = "Rumble";
        info.webpage_url = webpage;
        info.author = obj["author"]["name"].str();
        info.thumbnail = obj["i"].str();
        info.is_live = is_live;
        if (!is_live) info.duration = obj["duration"].dbl();
        std::string pub = obj["pubDate"].str();
        if (pub.size() >= 10) info.upload_date = pub.substr(0, 10);
        std::string title = strutil::trim(strutil::decode_html(obj["title"].str()));
        info.title = title.empty() ? vid : title;

        std::vector<std::string> seen_urls, used_ids;
        auto seen = [](const std::vector<std::string>& v, const std::string& s) {
            return std::find(v.begin(), v.end(), s) != v.end();
        };
        auto unique_id = [&used_ids](const std::string& base) {
            if (std::find(used_ids.begin(), used_ids.end(), base) == used_ids.end()) {
                used_ids.push_back(base);
                return base;
            }
            for (int n = 2;; ++n) {
                std::string cand = base + "-" + std::to_string(n);
                if (std::find(used_ids.begin(), used_ids.end(), cand) == used_ids.end()) {
                    used_ids.push_back(cand);
                    return cand;
                }
            }
        };

        auto add_stream = [&](const std::string& kind, const std::string& res_key, const Json& item) {
            std::string url = item["url"].str();
            if (url.empty()) return;
            if (url.rfind("//", 0) == 0) url = "https:" + url;
            std::string kind_low = strutil::to_lower(kind);
            std::string probe = url;
            if (auto q = probe.find('?'); q != std::string::npos) probe.resize(q);
            std::string url_ext;
            if (auto dot = probe.rfind('.'); dot != std::string::npos && probe.find('/', dot) == std::string::npos) {
                url_ext = strutil::to_lower(probe.substr(dot + 1));
            }
            if (kind_low == "tar" || kind_low == "timeline" || url_ext == "tar") return;
            if (seen(seen_urls, url)) return;

            const Json& meta = item["meta"];
            int mw = (int)meta["w"].i64();
            int mh = (int)meta["h"].i64();
            int key_h = std::atoi(res_key.c_str());
            int width = mw > 0 ? mw : 0;
            int height = mh > 0 ? mh : (key_h > 0 ? key_h : 0);
            int64_t bitrate = meta["bitrate"].i64();
            if (bitrate > 0 && bitrate < 100000) bitrate *= 1000; // Rumble reports kbps
            int64_t filesize = meta["size"].i64();
            bool item_live = is_live || (meta["live"].is_bool() && meta["live"].b);
            bool hls = kind_low == "hls" || url_ext == "m3u8" || url.find(".m3u8") != std::string::npos;

            if (hls) {
                seen_urls.push_back(url);
                auto hf = HLSEngine::extract_formats(client, url, api_headers, "hls");
                if (!hf.empty()) {
                    for (auto& f : hf) {
                        if (seen(seen_urls, f.url)) continue;
                        seen_urls.push_back(f.url);
                        if (item_live) f.is_live = true;
                        if (f.width == 0 && width > 0) f.width = width;
                        if (f.height == 0 && height > 0) f.height = height;
                        if (f.bitrate == 0 && bitrate > 0) f.bitrate = bitrate;
                        if (f.fps == 0.0 && top_fps > 0.0) f.fps = top_fps;
                        f.id = unique_id(f.id);
                        info.formats.push_back(std::move(f));
                    }
                    return;
                }
                MediaFormat f;
                f.id = unique_id("hls-" + (res_key.empty() ? (height > 0 ? std::to_string(height) + "p" : "auto") : res_key));
                f.url = url;
                f.ext = "mp4";
                f.proto = "hls";
                f.vcodec = "avc1";
                f.acodec = "mp4a";
                f.width = width;
                f.height = height;
                f.fps = top_fps;
                f.bitrate = bitrate;
                f.filesize = filesize;
                f.headers = api_headers;
                f.is_live = item_live;
                info.formats.push_back(std::move(f));
                return;
            }

            seen_urls.push_back(url);
            MediaFormat f;
            if (kind_low == "webm" || url_ext == "webm") {
                f.ext = "webm"; f.vcodec = "vp9"; f.acodec = "opus";
            } else if (kind_low == "mp4" || url_ext == "mp4") {
                f.ext = "mp4"; f.vcodec = "avc1"; f.acodec = "mp4a";
            } else if (kind_low == "audio" || url_ext == "m4a" || url_ext == "mp3" || url_ext == "opus" || url_ext == "ogg") {
                f.ext = url_ext.empty() ? "m4a" : url_ext;
                f.vcodec = "none";
                f.acodec = f.ext == "mp3" ? "mp3" : (f.ext == "opus" ? "opus" : "mp4a");
            } else {
                f.ext = url_ext.empty() ? kind_low : url_ext;
                f.vcodec = f.ext == "webm" ? "vp9" : "avc1";
                f.acodec = f.ext == "webm" ? "opus" : "mp4a";
            }
            std::string base = kind_low;
            if (!res_key.empty()) base += "-" + res_key;
            else if (height > 0) base += "-" + std::to_string(height);
            f.id = unique_id(base);
            f.url = url;
            f.width = width;
            f.height = height;
            f.fps = top_fps;
            f.bitrate = bitrate;
            f.filesize = filesize;
            f.is_live = item_live;
            info.formats.push_back(std::move(f));
        };

        auto append_kind = [&](const std::string& kind, const Json& kd) {
            if (!kd.is_obj()) return;
            std::string lk = strutil::to_lower(kind);
            if (lk == "hls") {
                size_t before = info.formats.size();
                if (kd["auto"].is_obj()) add_stream(kind, "auto", kd["auto"]);
                std::vector<std::string> keys;
                for (const auto& kv : kd.o) if (kv.first != "auto") keys.push_back(kv.first);
                std::sort(keys.begin(), keys.end(), [](const std::string& a, const std::string& b) {
                    return std::atoi(a.c_str()) > std::atoi(b.c_str());
                });
                // The auto playlist already lists every variant when it is a master playlist.
                if (info.formats.size() - before >= keys.size()) return;
                for (const auto& rk : keys) if (kd[rk].is_obj()) add_stream(kind, rk, kd[rk]);
            } else {
                std::vector<std::string> keys;
                for (const auto& kv : kd.o) keys.push_back(kv.first);
                std::sort(keys.begin(), keys.end(), [](const std::string& a, const std::string& b) {
                    return std::atoi(a.c_str()) > std::atoi(b.c_str());
                });
                for (const auto& rk : keys) if (kd[rk].is_obj()) add_stream(kind, rk, kd[rk]);
            }
        };

        const Json& ua = obj["ua"];
        if (ua.is_obj()) {
            std::vector<std::string> kinds;
            for (const auto& kv : ua.o) kinds.push_back(kv.first);
            std::sort(kinds.begin(), kinds.end(), [&](const std::string& a, const std::string& b) {
                auto rank = [&](const std::string& k) {
                    std::string lk = strutil::to_lower(k);
                    if (lk == "hls") return is_live ? 0 : 1;
                    if (lk == "mp4") return is_live ? 1 : 0;
                    if (lk == "webm") return 2;
                    return 3;
                };
                int ra = rank(a), rb = rank(b);
                return ra != rb ? ra < rb : a < b;
            });
            for (const auto& kind : kinds) append_kind(kind, ua[kind]);
        }
        const Json& ud = obj["u"];
        if (ud.is_obj()) {
            std::vector<std::string> kinds;
            for (const auto& kv : ud.o) kinds.push_back(kv.first);
            std::sort(kinds.begin(), kinds.end());
            for (const auto& kind : kinds) {
                const Json& item = ud[kind];
                if (!item.is_obj()) continue;
                add_stream(kind, "", item);
            }
        }

        std::stable_sort(info.formats.begin(), info.formats.end(), [&](const MediaFormat& a, const MediaFormat& b) {
            if (is_live && (a.proto == "hls") != (b.proto == "hls")) return a.proto == "hls";
            if (!is_live && (a.ext == "mp4") != (b.ext == "mp4")) return a.ext == "mp4";
            if (a.height != b.height) return a.height > b.height;
            return a.bitrate > b.bitrate;
        });

        auto add_caption = [&](const std::string& key, const Json& d) {
            std::string path = d["path"].str(d["url"].str());
            if (path.empty()) return;
            std::string full;
            if (path.rfind("http://", 0) == 0 || path.rfind("https://", 0) == 0) full = path;
            else if (path.rfind("//", 0) == 0) full = "https:" + path;
            else full = std::string(kBase) + (path[0] == '/' ? "" : "/") + path;
            std::string code = strutil::trim(key.empty() ? d["lang"].str(d["code"].str("en")) : key);
            if (code.empty()) code = "en";
            std::string name = strutil::trim(d["language"].str(d["name"].str(d["label"].str(code))));
            if (name.empty()) name = code;
            SubtitleTrack st;
            st.lang = code;
            st.name = name;
            st.url = full;
            st.ext = strutil::to_lower(full).find(".srt") != std::string::npos ? "srt" : "vtt";
            st.is_auto = strutil::to_lower(name).find("auto") != std::string::npos;
            info.subtitles.push_back(std::move(st));
        };
        const Json& cc = obj["cc"];
        if (cc.is_obj()) {
            for (const auto& kv : cc.o) if (kv.second.is_obj()) add_caption(kv.first, kv.second);
        } else if (cc.is_arr()) {
            for (const auto& e : cc.a) if (e.is_obj()) add_caption("", e);
        }

        if (info.formats.empty()) throw std::runtime_error("No playable media streams found for Rumble video " + vid);
        return info;
    }
};

// MARK: - Substack (free video/audio posts, by-id, publication archive listing)

struct SubstackExtractor {
    static constexpr const char* kUnsupportedURLMessage =
        "Unsupported Substack URL. Supported forms are post URLs (https://<sub>.substack.com/p/<slug>) and publication listings (https://<sub>.substack.com/archive).";
    static constexpr const char* kNoMediaPostMessage =
        "This Substack post has no video or audio.";
    static constexpr const char* kNoMediaPublicationMessage =
        "This Substack publication has no free video or audio posts.";
    static constexpr const char* kInvalidPostJSONMessage =
        "Could not parse Substack post JSON.";
    static constexpr const char* kInvalidByIDJSONMessage =
        "Could not parse Substack by-id response.";
    static constexpr const char* kInvalidArchiveJSONMessage =
        "Could not parse Substack archive JSON.";

    enum class RouteKind { None, Post, ByID, Publication, Unsupported };

    struct Route {
        RouteKind kind = RouteKind::None;
        std::string subdomain;
        std::string slug;
        std::string id;
        std::string error;
    };

    struct ParsedPost {
        MediaInfo info;
        std::string hls_url;
        std::string mp4_url;
    };

    enum class PostStatus { Media, SubscribersOnly, NoMedia, Invalid };

    struct PostResult {
        PostStatus status = PostStatus::Invalid;
        ParsedPost parsed;
        std::string audience;
        std::string error;
    };

    struct ByIDResult {
        bool ok = false;
        std::string subdomain;
        PostResult post;
        std::string error;
    };

    enum class FinalizeStatus { Ok, Unsupported, Error };

    struct FinalizeResult {
        FinalizeStatus status = FinalizeStatus::Error;
        MediaInfo info;
        std::string error;
    };

    static std::string subscribers_only_message(const std::string& audience) {
        std::string shown = audience.empty() ? "unknown" : audience;
        return "This Substack post is for subscribers only (audience: " + shown + "). uBit downloads free posts only.";
    }

    static std::string page_limit_message(int max_pages) {
        return "Substack archive listing stopped after " + std::to_string(max_pages) + " pages.";
    }

    static bool is_substack_host(const std::string& raw_url) {
        std::string host = strutil::to_lower(ParsedURL::parse(raw_url).host);
        if (host == "substack.com") return true;
        static const std::string kSuffix = ".substack.com";
        return host.size() > kSuffix.size() &&
               host.compare(host.size() - kSuffix.size(), kSuffix.size(), kSuffix) == 0;
    }

    static bool is_valid_subdomain(const std::string& raw) {
        std::string s = strutil::to_lower(raw);
        if (s.empty() || s.size() > 63) return false;
        if (s == "www" || s == "api" || s == "open") return false;
        auto is_alnum_lower = [](unsigned char c) {
            return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9');
        };
        if (!is_alnum_lower((unsigned char)s.front()) || !is_alnum_lower((unsigned char)s.back())) {
            return false;
        }
        for (unsigned char c : s) {
            if (!(is_alnum_lower(c) || c == '-')) return false;
        }
        return true;
    }

    static bool is_valid_slug(const std::string& raw) {
        if (raw.empty() || raw.size() > 255) return false;
        for (unsigned char c : raw) {
            bool ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                      (c >= '0' && c <= '9') || c == '_' || c == '-';
            if (!ok) return false;
        }
        return true;
    }

    static bool is_free_post(const Json& post) {
        if (!post.is_obj()) return false;
        auto aud_it = post.o.find("audience");
        if (aud_it == post.o.end() || !aud_it->second.is_str()) return false;
        if (strutil::trim(aud_it->second.s) != "everyone") return false;
        auto it = post.o.find("free_unlock_required");
        if (it == post.o.end() || it->second.is_null()) return true;
        if (it->second.is_bool()) return !it->second.b;
        return false;
    }

    struct CompleteJsonScanner {
        const std::string& s;
        size_t i = 0;

        void skip_ws() {
            while (i < s.size() && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || s[i] == '\n')) {
                ++i;
            }
        }

        bool scan_string() {
            if (i >= s.size() || s[i] != '"') return false;
            ++i;
            while (i < s.size()) {
                unsigned char c = (unsigned char)s[i++];
                if (c == '"') return true;
                if (c < 0x20) return false;
                if (c == '\\') {
                    if (i >= s.size()) return false;
                    char e = s[i++];
                    if (e == '"' || e == '\\' || e == '/' || e == 'b' || e == 'f' || e == 'n' || e == 'r' || e == 't') {
                        continue;
                    }
                    if (e == 'u') {
                        if (i + 4 > s.size()) return false;
                        for (int k = 0; k < 4; ++k) {
                            if (!std::isxdigit((unsigned char)s[i++])) return false;
                        }
                        continue;
                    }
                    return false;
                }
            }
            return false;
        }

        bool scan_number() {
            if (i < s.size() && s[i] == '-') ++i;
            if (i >= s.size()) return false;
            if (s[i] == '0') {
                ++i;
            } else if (s[i] >= '1' && s[i] <= '9') {
                while (i < s.size() && s[i] >= '0' && s[i] <= '9') ++i;
            } else {
                return false;
            }
            if (i < s.size() && s[i] == '.') {
                ++i;
                if (i >= s.size() || s[i] < '0' || s[i] > '9') return false;
                while (i < s.size() && s[i] >= '0' && s[i] <= '9') ++i;
            }
            if (i < s.size() && (s[i] == 'e' || s[i] == 'E')) {
                ++i;
                if (i < s.size() && (s[i] == '+' || s[i] == '-')) ++i;
                if (i >= s.size() || s[i] < '0' || s[i] > '9') return false;
                while (i < s.size() && s[i] >= '0' && s[i] <= '9') ++i;
            }
            return true;
        }

        bool scan_value(int depth) {
            if (depth > 512) return false;
            skip_ws();
            if (i >= s.size()) return false;
            char c = s[i];
            if (c == '"') return scan_string();
            if (c == '{') {
                ++i;
                skip_ws();
                if (i >= s.size()) return false;
                if (s[i] == '}') { ++i; return true; }
                while (true) {
                    if (!scan_string()) return false;
                    skip_ws();
                    if (i >= s.size() || s[i] != ':') return false;
                    ++i;
                    if (!scan_value(depth + 1)) return false;
                    skip_ws();
                    if (i >= s.size()) return false;
                    if (s[i] == ',') { ++i; skip_ws(); continue; }
                    if (s[i] == '}') { ++i; return true; }
                    return false;
                }
            }
            if (c == '[') {
                ++i;
                skip_ws();
                if (i >= s.size()) return false;
                if (s[i] == ']') { ++i; return true; }
                while (true) {
                    if (!scan_value(depth + 1)) return false;
                    skip_ws();
                    if (i >= s.size()) return false;
                    if (s[i] == ',') { ++i; skip_ws(); continue; }
                    if (s[i] == ']') { ++i; return true; }
                    return false;
                }
            }
            if (c == 't') {
                if (s.compare(i, 4, "true") != 0) return false;
                i += 4;
                return true;
            }
            if (c == 'f') {
                if (s.compare(i, 5, "false") != 0) return false;
                i += 5;
                return true;
            }
            if (c == 'n') {
                if (s.compare(i, 4, "null") != 0) return false;
                i += 4;
                return true;
            }
            if (c == '-' || (c >= '0' && c <= '9')) return scan_number();
            return false;
        }
    };

    static bool is_complete_json(const std::string& raw) {
        CompleteJsonScanner sc{raw, 0};
        if (!sc.scan_value(0)) return false;
        sc.skip_ws();
        return sc.i == raw.size();
    }

    static Json parse_complete_json(const std::string& raw, const char* err_msg) {
        if (!is_complete_json(raw)) {
            throw std::runtime_error(err_msg);
        }
        return Json::parse(raw);
    }

    static std::string origin_for(const std::string& subdomain) {
        return "https://" + strutil::to_lower(subdomain) + ".substack.com";
    }

    static std::string post_api_url(const std::string& subdomain, const std::string& slug) {
        return origin_for(subdomain) + "/api/v1/posts/" + slug;
    }

    static std::string by_id_api_url(const std::string& id) {
        return "https://substack.com/api/v1/posts/by-id/" + id;
    }

    static std::string archive_page_url(const std::string& subdomain, const std::string& cursor = "") {
        std::string base = origin_for(subdomain) + "/api/v1/archive?sort=new&limit=25";
        if (!cursor.empty()) base += "&cursor=" + url_encode(cursor);
        return base;
    }

    static std::string parse_post_id_segment(const std::string& seg) {
        if (seg.size() <= 2 || seg.rfind("p-", 0) != 0) return "";
        for (size_t i = 2; i < seg.size(); ++i) {
            if (!std::isdigit((unsigned char)seg[i])) return "";
        }
        return seg.substr(2);
    }

    static std::vector<std::string> split_path_segments(const std::string& path) {
        std::vector<std::string> segs;
        size_t pos = 0;
        while (pos < path.size()) {
            while (pos < path.size() && path[pos] == '/') ++pos;
            if (pos >= path.size()) break;
            size_t end = path.find('/', pos);
            if (end == std::string::npos) {
                segs.push_back(path.substr(pos));
                break;
            }
            segs.push_back(path.substr(pos, end - pos));
            pos = end + 1;
        }
        return segs;
    }

    static Route route(const ParsedURL& u) {
        std::string host = strutil::to_lower(u.host);
        if (host.empty() || host == "api.substack.com") return {};
        auto segs = split_path_segments(u.path);

        if (host == "substack.com" || host == "www.substack.com") {
            if (segs.size() >= 2 && segs[0].size() > 1 && segs[0][0] == '@') {
                std::string id = parse_post_id_segment(segs[1]);
                if (!id.empty()) return {RouteKind::ByID, "", "", id, ""};
            }
            if (segs.size() >= 3 && strutil::to_lower(segs[0]) == "home" && strutil::to_lower(segs[1]) == "post") {
                std::string id = parse_post_id_segment(segs[2]);
                if (!id.empty()) return {RouteKind::ByID, "", "", id, ""};
            }
            return {};
        }

        if (host == "open.substack.com") {
            if (segs.size() >= 3 && strutil::to_lower(segs[0]) == "pub" && strutil::to_lower(segs[2]) == "p") {
                std::string sub = strutil::to_lower(segs[1]);
                if (segs.size() >= 4 && is_valid_subdomain(sub) && is_valid_slug(segs[3])) {
                    return {RouteKind::Post, sub, segs[3], "", ""};
                }
                return {RouteKind::Unsupported, "", "", "", kUnsupportedURLMessage};
            }
            return {};
        }

        static const std::string kSuffix = ".substack.com";
        if (host.size() <= kSuffix.size() ||
            host.compare(host.size() - kSuffix.size(), kSuffix.size(), kSuffix) != 0) {
            return {};
        }
        std::string sub = host.substr(0, host.size() - kSuffix.size());
        if (!is_valid_subdomain(sub)) {
            return {RouteKind::Unsupported, "", "", "", kUnsupportedURLMessage};
        }

        if (segs.empty()) {
            return {RouteKind::Publication, sub, "", "", ""};
        }
        if (segs.size() == 1) {
            std::string first = strutil::to_lower(segs[0]);
            if (first == "archive" || first == "podcast") {
                return {RouteKind::Publication, sub, "", "", ""};
            }
        }
        if (segs.size() >= 2 && strutil::to_lower(segs[0]) == "p") {
            if (is_valid_slug(segs[1])) {
                return {RouteKind::Post, sub, segs[1], "", ""};
            }
            return {RouteKind::Unsupported, sub, "", "", kUnsupportedURLMessage};
        }
        return {RouteKind::Unsupported, sub, "", "", kUnsupportedURLMessage};
    }

    static bool matches(const ParsedURL& u) {
        return route(u).kind != RouteKind::None;
    }

    static std::string ready_video_id(const Json& post) {
        const Json& vu = post["videoUpload"];
        std::string vid;
        if (vu.is_obj() && vu["id"].is_str() && !vu["id"].s.empty()) {
            vid = vu["id"].s;
        } else if (post["video_upload_id"].is_str() && !post["video_upload_id"].s.empty()) {
            vid = post["video_upload_id"].s;
        }
        if (vid.empty()) return "";
        if (vu.is_obj() && vu["state"].is_str() && !vu["state"].s.empty() && vu["state"].s != "transcoded") {
            return "";
        }
        return vid;
    }

    static std::string first_byline_name(const Json& post) {
        const Json& bl = post["publishedBylines"];
        if (!bl.is_arr()) return "";
        for (const auto& b : bl.a) {
            if (b.is_obj() && b["name"].is_str()) {
                std::string n = strutil::trim(b["name"].s);
                if (!n.empty()) return n;
            }
        }
        return "";
    }

    static std::string upload_date_from_post(const Json& post) {
        if (!post["post_date"].is_str()) return "";
        std::string pd = strutil::trim(post["post_date"].s);
        return pd.size() >= 10 ? pd.substr(0, 10) : "";
    }

    static std::vector<SubtitleTrack> extract_subtitles(const Json& post) {
        const Json& vu = post["videoUpload"];
        const Json& pu = post["podcastUpload"];
        const Json* candidates[3] = {
            vu.is_obj() ? &vu["transcription"] : nullptr,
            pu.is_obj() ? &pu["transcription"] : nullptr,
            (vu.is_obj() && vu["extractedAudio"].is_obj()) ? &vu["extractedAudio"]["transcription"] : nullptr
        };
        for (const Json* tr : candidates) {
            if (!tr || !tr->is_obj()) continue;
            const Json& sc = (*tr)["signed_captions"];
            if (!sc.is_arr() || sc.a.empty()) continue;
            std::vector<SubtitleTrack> tracks;
            std::set<std::string> seen_langs;
            for (const auto& cap : sc.a) {
                if (!cap.is_obj()) continue;
                std::string lang = cap["language"].is_str() ? strutil::trim(cap["language"].s) : "";
                std::string url = cap["url"].is_str() ? cap["url"].s : "";
                if (lang.empty() || url.empty()) continue;
                if (seen_langs.insert(lang).second) {
                    SubtitleTrack st;
                    st.lang = lang;
                    st.name = "Substack transcript (" + lang + ")";
                    st.url = url;
                    st.ext = "vtt";
                    st.is_auto = true;
                    tracks.push_back(std::move(st));
                }
            }
            if (!tracks.empty()) return tracks;
        }
        return {};
    }

    static PostResult parse_post(const std::string& raw, const std::string& origin, const std::string& fallback_slug = "") {
        Json post = parse_complete_json(raw, kInvalidPostJSONMessage);
        return parse_post(post, origin, fallback_slug);
    }

    static PostResult parse_post(const Json& post, const std::string& origin, const std::string& fallback_slug = "") {
        PostResult res;
        if (!post.is_obj()) {
            res.status = PostStatus::Invalid;
            res.error = kInvalidPostJSONMessage;
            return res;
        }

        // 1. Free gate first: fail-closed check.
        if (!is_free_post(post)) {
            std::string audience = post["audience"].is_str() ? strutil::trim(post["audience"].s) : "";
            res.status = PostStatus::SubscribersOnly;
            res.audience = audience.empty() ? "unknown" : audience;
            return res;
        }

        const Json& vu = post["videoUpload"];
        std::vector<MediaFormat> formats;
        std::string hls_url;
        std::string mp4_url;

        // 2. Video
        std::string vid = ready_video_id(post);
        if (!vid.empty()) {
            hls_url = origin + "/api/v1/video/upload/" + vid + "/src?type=hls";
            mp4_url = origin + "/api/v1/video/upload/" + vid + "/src?type=mp4";
        }

        // 3. Audio
        std::string podcast_url = post["podcast_url"].is_str() ? post["podcast_url"].s : "";
        if (!podcast_url.empty()) {
            MediaFormat mp3;
            mp3.id = "mp3";
            mp3.url = podcast_url;
            mp3.ext = "mp3";
            mp3.proto = "http";
            mp3.vcodec = "none";
            mp3.acodec = "mp3";
            formats.push_back(std::move(mp3));
        }

        // 5. Neither video nor audio
        if (formats.empty() && hls_url.empty() && mp4_url.empty()) {
            res.status = PostStatus::NoMedia;
            return res;
        }

        // 6 & 7. Subtitles & metadata
        std::string slug = (post["slug"].is_str() && !post["slug"].s.empty()) ? post["slug"].s : fallback_slug;
        std::string id = post.has("id") ? strutil::trim(post["id"].str()) : "";
        if (id.empty()) id = slug.empty() ? "substack" : slug;
        std::string title = post["title"].is_str() ? strutil::trim(post["title"].s) : "";
        if (title.empty()) title = slug.empty() ? id : slug;
        std::string webpage = (post["canonical_url"].is_str() && !post["canonical_url"].s.empty())
            ? post["canonical_url"].s
            : (slug.empty() ? origin : (origin + "/p/" + slug));
        std::string sub_txt = post["subtitle"].is_str() ? strutil::trim(post["subtitle"].s) : "";
        std::string desc_txt = post["description"].is_str() ? strutil::trim(post["description"].s) : "";
        double dur = 0.0;
        if (vu.is_obj() && vu["duration"].dbl() > 0.0) dur = vu["duration"].dbl();
        else if (post["podcast_duration"].dbl() > 0.0) dur = post["podcast_duration"].dbl();
        std::string thumb = (post["cover_image"].is_str() && !post["cover_image"].s.empty())
            ? post["cover_image"].s
            : (post["podcast_episode_image_url"].is_str() ? post["podcast_episode_image_url"].s : "");

        MediaInfo info;
        info.id = id;
        info.title = title;
        info.site = "Substack";
        info.webpage_url = webpage;
        info.author = first_byline_name(post);
        info.upload_date = upload_date_from_post(post);
        info.description = !sub_txt.empty() ? sub_txt : desc_txt;
        info.duration = dur;
        info.thumbnail = thumb;
        info.formats = std::move(formats);
        info.subtitles = extract_subtitles(post);

        res.status = PostStatus::Media;
        res.parsed.info = std::move(info);
        res.parsed.hls_url = std::move(hls_url);
        res.parsed.mp4_url = std::move(mp4_url);
        return res;
    }

    static ByIDResult parse_by_id(const std::string& raw) {
        Json root = parse_complete_json(raw, kInvalidByIDJSONMessage);
        return parse_by_id(root);
    }

    static ByIDResult parse_by_id(const Json& root) {
        ByIDResult out;
        if (!root.is_obj() || !root["post"].is_obj()) {
            out.error = kInvalidByIDJSONMessage;
            return out;
        }
        const Json& post = root["post"];
        std::string sub;
        std::string raw_pub_sub;
        if (root["publication"].is_obj() && root["publication"]["subdomain"].is_str()) {
            raw_pub_sub = strutil::trim(root["publication"]["subdomain"].s);
        }
        if (!raw_pub_sub.empty()) {
            std::string cand = strutil::to_lower(raw_pub_sub);
            if (!is_valid_subdomain(cand)) {
                out.error = "Substack by-id response has invalid publication subdomain.";
                return out;
            }
            sub = cand;
        } else if (post["canonical_url"].is_str() && !post["canonical_url"].s.empty()) {
            ParsedURL cu = ParsedURL::parse(post["canonical_url"].s);
            std::string h = strutil::to_lower(cu.host);
            static const std::string kSuffix = ".substack.com";
            if (h.size() > kSuffix.size() && h.compare(h.size() - kSuffix.size(), kSuffix.size(), kSuffix) == 0) {
                std::string cand = h.substr(0, h.size() - kSuffix.size());
                if (is_valid_subdomain(cand)) {
                    sub = cand;
                }
            }
        }
        if (sub.empty()) {
            out.error = "Substack by-id response is missing publication subdomain.";
            return out;
        }
        out.ok = true;
        out.subdomain = sub;
        out.post = parse_post(post, origin_for(sub));
        return out;
    }

    static FinalizeResult finalize_post(
        PostResult res,
        const std::function<std::string(const std::string&)>& resolve,
        const std::function<std::vector<MediaFormat>(const std::string&)>& hls_formats
    ) {
        if (res.status == PostStatus::SubscribersOnly) {
            return {FinalizeStatus::Unsupported, {}, subscribers_only_message(res.audience)};
        }
        if (res.status == PostStatus::NoMedia) {
            return {FinalizeStatus::Error, {}, kNoMediaPostMessage};
        }
        if (res.status != PostStatus::Media) {
            return {FinalizeStatus::Error, {}, res.error.empty() ? "Invalid Substack post." : res.error};
        }

        std::vector<MediaFormat> final_formats;
        std::string last_error;
        bool got_hls = false;

        if (!res.parsed.hls_url.empty()) {
            try {
                std::string resolved_hls = resolve(res.parsed.hls_url);
                if (!resolved_hls.empty()) {
                    auto hf = hls_formats(resolved_hls);
                    if (!hf.empty()) {
                        for (auto& f : hf) final_formats.push_back(std::move(f));
                        got_hls = true;
                    }
                }
            } catch (const std::exception& e) {
                last_error = e.what();
            } catch (...) {
                last_error = "Failed to resolve HLS stream.";
            }
        }

        if (!got_hls && !res.parsed.mp4_url.empty()) {
            try {
                std::string resolved_mp4 = resolve(res.parsed.mp4_url);
                if (!resolved_mp4.empty()) {
                    MediaFormat mp4;
                    mp4.id = "mp4";
                    mp4.url = std::move(resolved_mp4);
                    mp4.ext = "mp4";
                    mp4.proto = "http";
                    mp4.vcodec = "avc1";
                    mp4.acodec = "mp4a";
                    final_formats.push_back(std::move(mp4));
                }
            } catch (const std::exception& e) {
                last_error = e.what();
            } catch (...) {
                last_error = "Failed to resolve MP4 stream.";
            }
        }

        for (auto& f : res.parsed.info.formats) {
            try {
                std::string resolved_url = resolve(f.url);
                if (!resolved_url.empty()) {
                    f.url = std::move(resolved_url);
                    final_formats.push_back(std::move(f));
                }
            } catch (const std::exception& e) {
                last_error = e.what();
            } catch (...) {
                last_error = "Failed to resolve media stream.";
            }
        }

        if (final_formats.empty()) {
            return {FinalizeStatus::Error, {}, last_error.empty() ? std::string(kNoMediaPostMessage) : last_error};
        }

        res.parsed.info.formats = std::move(final_formats);
        return {FinalizeStatus::Ok, std::move(res.parsed.info), ""};
    }

    static MediaInfo list_publication(
        const std::string& subdomain,
        const std::function<std::string(const std::string&)>& fetch_page,
        const std::function<void()>& delay,
        int max_pages = 2000
    ) {
        if (max_pages <= 0) {
            throw std::runtime_error(page_limit_message(max_pages));
        }
        std::string sub = strutil::to_lower(subdomain);
        std::string base_origin = origin_for(sub);
        std::vector<PlaylistEntry> entries;
        std::set<std::string> seen_ids;
        std::set<std::string> seen_cursors;
        std::string cursor;
        int page_index = 0;

        while (true) {
            if (page_index > 0 && delay) delay();
            std::string page_url = archive_page_url(sub, cursor);
            std::string raw = fetch_page(page_url);
            Json root = parse_complete_json(raw, kInvalidArchiveJSONMessage);

            const std::vector<Json>* posts_ptr = nullptr;
            std::string next_cursor;
            if (root.is_arr()) {
                posts_ptr = &root.a;
            } else if (root.is_obj()) {
                if (!root["posts"].is_arr()) {
                    throw std::runtime_error("Substack archive response missing posts array.");
                }
                posts_ptr = &root["posts"].a;
                if (root["nextCursor"].is_str()) next_cursor = root["nextCursor"].s;
            } else {
                throw std::runtime_error("Unexpected Substack archive JSON format.");
            }

            if (posts_ptr->empty()) break;

            for (const auto& post : *posts_ptr) {
                if (!is_free_post(post)) continue;

                bool has_video = !ready_video_id(post).empty();
                bool has_audio = post["podcast_url"].is_str() && !post["podcast_url"].s.empty();
                if (!has_video && !has_audio) continue;

                std::string slug = post["slug"].is_str() ? post["slug"].s : "";
                if (!is_valid_slug(slug)) continue;

                std::string id = post.has("id") ? strutil::trim(post["id"].str()) : "";
                if (id.empty()) id = slug;
                if (!seen_ids.insert(id).second) continue;

                std::string title = post["title"].is_str() ? strutil::trim(post["title"].s) : "";
                if (title.empty()) title = slug;
                const Json& vu = post["videoUpload"];
                double dur = 0.0;
                if (vu.is_obj() && vu["duration"].dbl() > 0.0) dur = vu["duration"].dbl();
                else if (post["podcast_duration"].dbl() > 0.0) dur = post["podcast_duration"].dbl();
                std::string thumb = (post["cover_image"].is_str() && !post["cover_image"].s.empty())
                    ? post["cover_image"].s
                    : (post["podcast_episode_image_url"].is_str() ? post["podcast_episode_image_url"].s : "");

                PlaylistEntry en;
                en.id = id;
                en.title = title;
                en.url = base_origin + "/p/" + slug;
                en.duration = dur;
                en.thumbnail = thumb;
                en.author = first_byline_name(post);
                en.upload_date = upload_date_from_post(post);
                entries.push_back(std::move(en));
            }

            ++page_index;
            if (next_cursor.empty()) break;
            if (!seen_cursors.insert(next_cursor).second) break;
            if (page_index >= max_pages) {
                throw std::runtime_error(page_limit_message(max_pages));
            }
            cursor = next_cursor;
        }

        if (entries.empty()) {
            throw std::runtime_error(kNoMediaPublicationMessage);
        }

        MediaInfo info;
        info.id = sub;
        info.title = sub;
        info.site = "Substack";
        info.webpage_url = base_origin + "/archive";
        info.author = entries.front().author;
        info.entries = std::move(entries);
        return info;
    }

    static void pace_substack_request(const std::string& raw_url) {
        if (!is_substack_host(raw_url)) return;
        using clock = std::chrono::steady_clock;
        static std::mutex mu;
        static clock::time_point next_slot{};
        static bool initialized = false;

        clock::time_point slot;
        {
            std::lock_guard<std::mutex> lk(mu);
            auto now = clock::now();
            if (!initialized || now >= next_slot) {
                slot = now;
                initialized = true;
            } else {
                slot = next_slot;
            }
            next_slot = slot + std::chrono::seconds(1);
        }
        auto now = clock::now();
        if (slot > now) {
            std::this_thread::sleep_until(slot);
        }
    }

    static std::string fetch_json_no_cookies(const HTTPClient& client, const std::string& url) {
        pace_substack_request(url);
        auto r = client.fetch(url, "GET", {}, "", false);
        if (r.status < 200 || r.status >= 300) {
            throw std::runtime_error(r.status < 0
                ? ("No response from " + ParsedURL::parse(url).host)
                : ("HTTP " + std::to_string(r.status) + " fetching " + url));
        }
        return r.text();
    }

    static std::string resolve_head_url(const HTTPClient& client, const std::string& url) {
        pace_substack_request(url);
        auto r = client.fetch(url, "HEAD", {}, "", false);
        if ((r.status == 200 || r.status == 206) && !r.final_url.empty()) {
            return r.final_url;
        }
        throw std::runtime_error(r.status < 0
            ? ("No response resolving " + url)
            : ("HTTP " + std::to_string(r.status) + " resolving " + url));
    }

    static MediaInfo finalize_post(PostResult res, const HTTPClient& client) {
        FinalizeResult fin = finalize_post(
            std::move(res),
            [&](const std::string& raw_url) { return resolve_head_url(client, raw_url); },
            [&](const std::string& resolved_hls) { return HLSEngine::extract_formats(client, resolved_hls); }
        );
        if (fin.status != FinalizeStatus::Ok) {
            throw std::runtime_error(fin.error.empty() ? std::string(kNoMediaPostMessage) : fin.error);
        }
        return fin.info;
    }

    static MediaInfo extract(const ParsedURL& u, const std::string& /*raw_url*/, const HTTPClient& client) {
        Route rt = route(u);
        if (rt.kind == RouteKind::None) {
            throw std::runtime_error(kUnsupportedURLMessage);
        }
        if (rt.kind == RouteKind::Unsupported) {
            throw std::runtime_error(rt.error);
        }
        if (rt.kind == RouteKind::Publication) {
            return list_publication(
                rt.subdomain,
                [&](const std::string& page_url) { return fetch_json_no_cookies(client, page_url); },
                []() {}
            );
        }
        if (rt.kind == RouteKind::Post) {
            std::string api_url = post_api_url(rt.subdomain, rt.slug);
            return finalize_post(parse_post(fetch_json_no_cookies(client, api_url), origin_for(rt.subdomain), rt.slug), client);
        }
        std::string api_url = by_id_api_url(rt.id);
        ByIDResult br = parse_by_id(fetch_json_no_cookies(client, api_url));
        if (!br.ok) throw std::runtime_error(br.error);
        return finalize_post(std::move(br.post), client);
    }
};

// MARK: - BitChute (video + paginated channel listings)

struct BitChuteExtractor {
    static constexpr const char* kApiBase = "https://api.bitchute.com/api/beta";
    static constexpr const char* kUnsupportedURLMessage =
        "Unsupported BitChute URL. Supported forms are video URLs (https://www.bitchute.com/video/<id>/) and channel URLs (https://www.bitchute.com/channel/<slug-or-id>/).";
    static constexpr const char* kNoVideosMessage = "This BitChute channel listed no videos.";

    enum class RouteKind { None, Video, Channel, Unsupported };
    struct Route {
        RouteKind kind = RouteKind::None;
        std::string id;
        std::string error;
    };

    struct ChannelMeta {
        std::string channel_id;
        std::string name;
        std::string slug;
        std::string description;
        std::string thumbnail;
        int64_t subscriber_count = -1;
        int video_count = -1;
    };

    static bool is_valid_id(const std::string& raw) {
        if (raw.empty() || raw.size() > 128) return false;
        for (unsigned char c : raw) {
            bool ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '-';
            if (!ok) return false;
        }
        return true;
    }

    static Route route(const ParsedURL& u) {
        std::string host = strutil::to_lower(u.host);
        if (host.empty()) return {};
        if (host != "bitchute.com" && !(host.size() > 13 && host.compare(host.size() - 13, 13, ".bitchute.com") == 0)) {
            return {};
        }
        if (host == "api.bitchute.com") return {};

        std::vector<std::string> segs;
        size_t pos = 0;
        while (pos < u.path.size()) {
            while (pos < u.path.size() && u.path[pos] == '/') ++pos;
            if (pos >= u.path.size()) break;
            size_t end = u.path.find('/', pos);
            if (end == std::string::npos) end = u.path.size();
            segs.push_back(u.path.substr(pos, end - pos));
            pos = end;
        }
        if (segs.size() < 2) return {RouteKind::Unsupported, "", kUnsupportedURLMessage};
        std::string kind = strutil::to_lower(segs[0]);
        if (kind == "video" || kind == "embed") {
            return is_valid_id(segs[1])
                ? Route{RouteKind::Video, segs[1], ""}
                : Route{RouteKind::Unsupported, "", kUnsupportedURLMessage};
        }
        if (kind == "channel") {
            return is_valid_id(segs[1])
                ? Route{RouteKind::Channel, segs[1], ""}
                : Route{RouteKind::Unsupported, "", kUnsupportedURLMessage};
        }
        return {RouteKind::Unsupported, "", kUnsupportedURLMessage};
    }

    static bool matches(const ParsedURL& u) {
        return route(u).kind != RouteKind::None;
    }

    static double parse_duration(const Json& val) {
        if (val.is_num()) {
            double d = val.dbl();
            return std::isfinite(d) && d > 0.0 ? d : 0.0;
        }
        if (!val.is_str()) return 0.0;
        std::string s = strutil::trim(val.str());
        if (s.empty()) return 0.0;
        double ts = SectionRange::parse_ts(s);
        return ts > 0.0 ? ts : 0.0;
    }

    static std::string parse_upload_date(const Json& val) {
        if (!val.is_str()) return "";
        std::string s = strutil::trim(val.str());
        if (s.size() < 10) return "";
        std::string d = s.substr(0, 10);
        if (d[4] != '-' || d[7] != '-') return "";
        const int idxs[] = {0, 1, 2, 3, 5, 6, 8, 9};
        for (int i : idxs) if (d[(size_t)i] < '0' || d[(size_t)i] > '9') return "";
        return d;
    }

    static std::string first_error(const Json& obj) {
        if (!obj.is_obj() || !obj.has("errors") || !obj["errors"].is_arr() || obj["errors"].a.empty()) return "";
        for (const auto& e : obj["errors"].a) {
            if (e.is_obj() && e["message"].is_str()) {
                std::string m = strutil::trim(e["message"].str());
                if (!m.empty()) return "BitChute: " + m;
            }
        }
        return "BitChute API returned an error.";
    }

    static MediaInfo parse_video(const std::string& video_json, const std::string& media_json, const std::string& fallback_id) {
        Json vobj = Json::parse(video_json);
        if (!vobj.is_obj()) throw std::runtime_error("Could not parse BitChute video JSON.");
        if (std::string err = first_error(vobj); !err.empty()) throw std::runtime_error(err);

        Json mobj = Json::parse(media_json);
        if (!mobj.is_obj()) throw std::runtime_error("Could not parse BitChute media JSON.");
        if (std::string err = first_error(mobj); !err.empty()) throw std::runtime_error(err);

        std::string media_url = mobj["media_url"].str();
        if (media_url.rfind("https://", 0) != 0 && media_url.rfind("http://", 0) != 0) {
            throw std::runtime_error("BitChute returned no playable media URL for " + fallback_id + ".");
        }

        std::string vid = vobj["video_id"].str();
        if (vid.empty()) vid = fallback_id;
        std::string title = strutil::trim(vobj["video_name"].str());
        if (title.empty()) title = vid;

        MediaInfo info;
        info.id = vid;
        info.title = title;
        info.site = "BitChute";
        info.webpage_url = "https://www.bitchute.com/video/" + vid + "/";
        if (vobj["channel"].is_obj()) info.author = strutil::trim(vobj["channel"]["channel_name"].str());
        info.upload_date = parse_upload_date(vobj["date_published"]);
        info.description = strutil::trim(vobj["description"].str());
        info.duration = parse_duration(vobj["duration"]);
        info.thumbnail = vobj["thumbnail_url"].str();

        std::string ext = "mp4";
        ParsedURL mu = ParsedURL::parse(media_url);
        if (auto dot = mu.path.rfind('.'); dot != std::string::npos && dot + 1 < mu.path.size()) {
            ext = strutil::to_lower(mu.path.substr(dot + 1));
        }
        MediaFormat f;
        f.id = ext;
        f.url = media_url;
        f.ext = ext;
        f.proto = "http";
        f.vcodec = "avc1";
        f.acodec = "mp4a";
        info.formats.push_back(std::move(f));
        return info;
    }

    static ChannelMeta parse_channel(const std::string& raw_json) {
        Json obj = Json::parse(raw_json);
        if (!obj.is_obj()) throw std::runtime_error("Could not parse BitChute channel JSON.");
        if (std::string err = first_error(obj); !err.empty()) throw std::runtime_error(err);
        std::string cid = obj["channel_id"].str();
        if (!is_valid_id(cid)) throw std::runtime_error("BitChute channel response is missing channel_id.");
        ChannelMeta m;
        m.channel_id = cid;
        m.name = strutil::trim(obj["channel_name"].str());
        if (m.name.empty()) m.name = cid;
        m.slug = strutil::trim(obj["url_slug"].str());
        if (m.slug.empty()) m.slug = cid;
        m.description = strutil::trim(obj["description"].str());
        m.thumbnail = obj["thumbnail_url"].str();
        if (obj["subscriber_count"].is_num()) m.subscriber_count = obj["subscriber_count"].i64();
        if (obj["video_count"].is_num()) m.video_count = (int)obj["video_count"].i64();
        return m;
    }

    static std::vector<PlaylistEntry> parse_channel_videos_page(const std::string& raw_json, const std::string& default_author = "") {
        Json obj = Json::parse(raw_json);
        if (!obj.is_obj()) throw std::runtime_error("Could not parse BitChute channel videos JSON.");
        if (std::string err = first_error(obj); !err.empty()) throw std::runtime_error(err);
        if (!obj.has("videos") || !obj["videos"].is_arr()) {
            throw std::runtime_error("BitChute channel videos response is missing videos array.");
        }
        std::vector<PlaylistEntry> out;
        for (const auto& v : obj["videos"].a) {
            if (!v.is_obj()) continue;
            std::string vid = v["video_id"].str();
            if (!is_valid_id(vid)) continue;
            PlaylistEntry e;
            e.id = vid;
            e.title = strutil::trim(v["video_name"].str());
            if (e.title.empty()) e.title = vid;
            e.url = "https://www.bitchute.com/video/" + vid + "/";
            e.duration = parse_duration(v["duration"]);
            e.thumbnail = v["thumbnail_url"].str();
            e.author = v["channel"].is_obj() ? strutil::trim(v["channel"]["channel_name"].str()) : "";
            if (e.author.empty()) e.author = default_author;
            e.upload_date = parse_upload_date(v["date_published"]);
            if (v["view_count"].is_num()) e.view_count = v["view_count"].i64();
            out.push_back(std::move(e));
        }
        return out;
    }

    template <typename FetchChannelFn, typename FetchPageFn, typename DelayFn>
    static MediaInfo list_channel(
        const std::string& id_or_slug,
        FetchChannelFn&& fetch_channel,
        FetchPageFn&& fetch_page,
        DelayFn&& delay,
        int max_pages = 200,
        int page_size = 50
    ) {
        ChannelMeta meta = parse_channel(fetch_channel(id_or_slug));
        std::vector<PlaylistEntry> entries;
        std::set<std::string> seen;
        int offset = 0;
        for (int page = 0; page < max_pages; ++page) {
            if (page > 0) delay();
            auto page_entries = parse_channel_videos_page(fetch_page(meta.channel_id, page_size, offset), meta.name);
            if (page_entries.empty()) break;
            int added = 0;
            for (auto& e : page_entries) {
                if (seen.insert(e.id).second) {
                    entries.push_back(std::move(e));
                    ++added;
                }
            }
            if ((int)page_entries.size() < page_size || added == 0) break;
            offset += (int)page_entries.size();
        }
        if (entries.empty()) throw std::runtime_error(kNoVideosMessage);

        MediaInfo info;
        info.id = meta.channel_id;
        info.title = meta.name;
        info.site = "BitChute";
        info.webpage_url = "https://www.bitchute.com/channel/" + meta.slug + "/";
        info.author = meta.name;
        info.description = meta.description;
        info.thumbnail = meta.thumbnail;
        if (meta.subscriber_count >= 0) {
            info.subscriber_text = std::to_string(meta.subscriber_count) + (meta.subscriber_count == 1 ? " subscriber" : " subscribers");
        }
        info.entries = std::move(entries);
        return info;
    }

    static std::string post_json(const HTTPClient& client, const std::string& endpoint, const Json& payload) {
        auto r = client.fetch(std::string(kApiBase) + "/" + endpoint, "POST", {{"Content-Type", "application/json"}}, payload.dump(), false);
        if (r.status < 200 || r.status >= 300) {
            throw std::runtime_error("HTTP " + std::to_string(r.status) + " from BitChute");
        }
        return r.text();
    }

    static MediaInfo extract(const ParsedURL& u, const HTTPClient& client) {
        Route rt = route(u);
        if (rt.kind == RouteKind::None || rt.kind == RouteKind::Unsupported) {
            throw std::runtime_error(rt.error.empty() ? kUnsupportedURLMessage : rt.error);
        }
        if (rt.kind == RouteKind::Video) {
            Json req = Json::object();
            req["video_id"] = rt.id;
            std::string v_raw = post_json(client, "video", req);
            std::string m_raw = post_json(client, "video/media", req);
            return parse_video(v_raw, m_raw, rt.id);
        }
        return list_channel(
            rt.id,
            [&](const std::string& ident) {
                Json req = Json::object();
                req["channel_id"] = ident;
                return post_json(client, "channel", req);
            },
            [&](const std::string& cid, int limit, int offset) {
                Json req = Json::object();
                req["channel_id"] = cid;
                req["limit"] = (int64_t)limit;
                req["offset"] = (int64_t)offset;
                return post_json(client, "channel/videos", req);
            },
            []() {
#ifndef __wasi__
                std::this_thread::sleep_for(std::chrono::milliseconds(200));
#endif
            }
        );
    }
};

// MARK: - Generic HTML5 / OpenGraph / JSON-LD / HLS / MP4 Extractor

struct GenericExtractor {
    static MediaInfo extract(const ParsedURL& u, const std::string& raw_url, const HTTPClient& client, const std::string& force_site = "") {
        auto resp = client.fetch(raw_url);
        if (resp.status < 200 || resp.status >= 300) {
            throw std::runtime_error("HTTP " + std::to_string(resp.status) + " fetching " + u.host);
        }
        ParsedURL fin = ParsedURL::parse(resp.final_url.empty() ? raw_url : resp.final_url);
        std::string ct = strutil::to_lower(resp.header("content-type"));
        if (ct.rfind("video/", 0) == 0 || ct.rfind("audio/", 0) == 0) {
            bool aud = ct.rfind("audio/", 0) == 0;
            std::string dext = aud ? "m4a" : "mp4";
            if (ct.find("webm") != std::string::npos) dext = "webm";
            else if (ct.find("matroska") != std::string::npos) dext = "mkv";
            else if (ct.find("flac") != std::string::npos) dext = "flac";
            else if (ct.find("wav") != std::string::npos) dext = "wav";
            else if (ct.find("opus") != std::string::npos) dext = "opus";
            else if (ct.find("ogg") != std::string::npos) dext = "ogg";
            else if (ct.find("mpeg") != std::string::npos && aud) dext = "mp3";
            MediaInfo info; info.id = "direct"; info.title = fin.host; info.site = force_site.empty() ? fin.host : force_site; info.webpage_url = resp.final_url;
            MediaFormat f; f.id = "direct"; f.url = resp.final_url.empty() ? raw_url : resp.final_url; f.ext = dext;
            f.vcodec = aud ? "none" : (dext == "webm" ? "vp9" : "avc1");
            f.acodec = dext == "mp3" ? "mp3" : (dext == "opus" || dext == "ogg" ? "opus" : (dext == "flac" ? "flac" : "mp4a"));
            info.formats.push_back(f);
            return info;
        }

        std::string html = resp.text();
        // Embedded Rumble iframe: use the Rumble extractor so formats and live state are real.
        if (std::string rid = strutil::find_rumble_embed(html); !rid.empty()) {
            std::string embed_url = "https://rumble.com/embed/" + rid;
            return RumbleExtractor::extract(ParsedURL::parse(embed_url), embed_url, client);
        }
        MediaInfo info;
        info.id = std::to_string(std::hash<std::string>{}(resp.final_url) & 0x7fffffff);
        info.title = strutil::page_title(html);
        if (info.title.empty()) info.title = fin.host;
        info.site = force_site.empty() ? fin.host : force_site;
        info.webpage_url = resp.final_url.empty() ? raw_url : resp.final_url;
        info.thumbnail = strutil::meta_content("og:image", html);
        info.author = strutil::meta_content("author", html);
        std::map<std::string, std::string> hdrs = {{"Referer", info.webpage_url}};

        std::set<std::string> seen;
        auto add_url = [&](const std::string& cand) {
            if (cand.empty() || cand.rfind("blob:", 0) == 0) return;
            std::string abs = fin.resolve(cand);
            if (!seen.insert(abs).second) return;
            std::string low = strutil::to_lower(abs);
            if (low.find(".m3u8") != std::string::npos) {
                auto hls = HLSEngine::extract_formats(client, abs, hdrs, "hls-" + std::to_string(info.formats.size()));
                for (auto& hf : hls) info.formats.push_back(std::move(hf));
            } else {
                std::string ext = "mp4";
                for (const char* k : {"webm", "mkv", "mp3", "m4a", "opus", "ogg", "flac", "wav", "aac"}) {
                    std::string dotk = std::string(".") + k;
                    if (low.find(dotk) != std::string::npos) { ext = k; break; }
                }
                bool aud = (ext == "mp3" || ext == "m4a" || ext == "opus" || ext == "ogg" || ext == "flac" || ext == "wav" || ext == "aac");
                MediaFormat f;
                f.id = "web-" + std::to_string(info.formats.size());
                f.url = abs;
                f.ext = ext;
                f.vcodec = aud ? "none" : (ext == "webm" ? "vp9" : "avc1");
                f.acodec = ext == "mp3" ? "mp3" : (ext == "opus" || ext == "ogg" ? "opus" : (ext == "flac" ? "flac" : "mp4a"));
                f.headers = hdrs;
                info.formats.push_back(std::move(f));
            }
        };

        for (const char* mp : {"og:video:secure_url", "og:video:url", "og:video", "twitter:player:stream", "og:audio"}) {
            std::string v = strutil::meta_content(mp, html);
            if (!v.empty()) add_url(v);
        }
        for (const auto& u_s : strutil::find_all_json_fields(html, "contentUrl")) add_url(u_s);
        for (const auto& u_s : strutil::scan_media_urls(html, ".m3u8")) add_url(u_s);
        if (info.formats.empty()) {
            for (const auto& u_s : strutil::scan_media_urls(html, ".mp4")) add_url(u_s);
            for (const auto& u_s : strutil::scan_media_urls(html, ".webm")) add_url(u_s);
        }
        if (info.formats.empty()) throw std::runtime_error("No downloadable media found on " + fin.host);
        return info;
    }
};

// MARK: - YouTube Multi-Client Extractor (VISIONOS 1.04 + Watch VISITOR_DATA + Tail-Range Probe + Playlists/Search)

class YouTubeExtractor {
public:
    struct Profile {
        const char* name;
        const char* version;
        const char* id_hdr;
        const char* ua;
        std::map<std::string, std::string> extra;
        bool cookies;
        int android_sdk = 0;
    };

    struct PlayerRequestSpec {
        std::string url;
        std::map<std::string, std::string> headers;
        Json body;
        std::string cpn;
    };

    static Profile visionos_profile_spec() {
        return {
            "VISIONOS", "1.04", "101",
            "com.google.visionos.youtube/1.04(RealityDevice17,1; U; CPU visionOS 26_6_0 like Mac OS X; US)",
            {
                {"clientScreen", "WATCH"},
                {"platform", "MOBILE"},
                {"deviceMake", "Apple"},
                {"deviceModel", "RealityDevice17,1"},
                {"osName", "visionOS"},
                {"osVersion", "26.6.0.23O770"}
            },
            false
        };
    }

    static std::string generate_nonce(size_t len) {
        static constexpr char kAlphabet[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
        std::mt19937_64 rng(
            (uint64_t)std::chrono::steady_clock::now().time_since_epoch().count() ^
            (uint64_t)std::random_device{}()
        );
        std::uniform_int_distribution<size_t> dist(0, sizeof(kAlphabet) - 2);
        std::string out;
        out.reserve(len);
        for (size_t i = 0; i < len; ++i) out.push_back(kAlphabet[dist(rng)]);
        return out;
    }

    static std::string append_cpn(const std::string& raw_url, const std::string& cpn) {
        if (cpn.empty()) return raw_url;
        if (raw_url.find("?cpn=") != std::string::npos || raw_url.find("&cpn=") != std::string::npos) {
            return raw_url;
        }
        return raw_url + (raw_url.find('?') != std::string::npos ? "&cpn=" : "?cpn=") + cpn;
    }

    static PlayerRequestSpec build_player_request(
        const std::string& vid,
        const Profile& prof,
        const std::string& visitor_data,
        const std::string& cpn_override = "",
        const std::string& t_override = ""
    ) {
        const bool is_visionos = std::strcmp(prof.name, "VISIONOS") == 0;
        const std::string active_cpn = cpn_override.empty() ? generate_nonce(16) : cpn_override;
        const std::string active_t = t_override.empty() ? generate_nonce(12) : t_override;

        Json c = Json::object();
        c["clientName"] = prof.name;
        c["clientVersion"] = prof.version;
        c["hl"] = "en";
        c["gl"] = "US";
        if (is_visionos) {
            c["utcOffsetMinutes"] = 0;
        } else {
            c["userAgent"] = prof.ua;
        }
        if (!visitor_data.empty()) c["visitorData"] = visitor_data;
        if (prof.android_sdk > 0) c["androidSdkVersion"] = prof.android_sdk;
        for (const auto& [k, v] : prof.extra) c[k] = v;

        Json ctx = Json::object();
        ctx["client"] = c;
        if (is_visionos) {
            Json req_obj = Json::object();
            req_obj["internalExperimentFlags"] = Json::array();
            req_obj["useSsl"] = true;
            ctx["request"] = req_obj;
            Json user_obj = Json::object();
            user_obj["lockedSafetyMode"] = false;
            ctx["user"] = user_obj;
        }

        Json body = Json::object();
        body["videoId"] = vid;
        body["context"] = ctx;
        body["contentCheckOk"] = true;
        body["racyCheckOk"] = true;
        if (is_visionos) body["cpn"] = active_cpn;

        PlayerRequestSpec spec;
        spec.cpn = active_cpn;
        spec.body = std::move(body);
        if (is_visionos) {
            spec.url = "https://youtubei.googleapis.com/youtubei/v1/player?prettyPrint=false&t=" + active_t + "&id=" + vid;
            spec.headers = {
                {"Content-Type", "application/json"},
                {"User-Agent", prof.ua},
                {"X-Goog-Api-Format-Version", "2"}
            };
        } else {
            spec.url = "https://www.youtube.com/youtubei/v1/player?prettyPrint=false";
            spec.headers = {
                {"Content-Type", "application/json"},
                {"User-Agent", prof.ua},
                {"X-YouTube-Client-Name", prof.id_hdr},
                {"X-YouTube-Client-Version", prof.version},
                {"Origin", "https://www.youtube.com"}
            };
            if (!visitor_data.empty()) spec.headers["X-Goog-Visitor-Id"] = visitor_data;
        }
        return spec;
    }

private:

    static std::string extract_vid(const ParsedURL& u) {
        if (strutil::host_matches(u, {"youtu.be"})) {
            std::string p = u.path;
            if (!p.empty() && p[0] == '/') p.erase(p.begin());
            auto sl = p.find('/');
            std::string id = sl == std::string::npos ? p : p.substr(0, sl);
            if (id.size() == 11) return id;
        }
        std::string v = strutil::query_param(u.query, "v");
        if (v.size() == 11) return v;
        for (const char* pfx : {"/shorts/", "/embed/", "/live/", "/v/"}) {
            if (u.path.rfind(pfx, 0) == 0) {
                std::string rest = u.path.substr(std::strlen(pfx));
                auto sl = rest.find('/');
                std::string id = sl == std::string::npos ? rest : rest.substr(0, sl);
                if (id.size() == 11) return id;
            }
        }
        return "";
    }

public:
    static bool verify_tail_playable(const HTTPClient& client, const std::string& url, int64_t clen, const std::string& ua) {
        int64_t s = clen > 131072 ? (clen - 4096) : 0;
        int64_t e = clen > 131072 ? (clen - 1) : 2047;
        try {
            auto chunk = client.fetch_range(url, s, e, {{"User-Agent", ua}});
            return !chunk.empty();
        } catch (const RateLimitException&) {
            throw;
        } catch (...) {
            return false;
        }
    }

    struct PlayerCallResult {
        Json json;
        int status = 0;
    };

    struct WatchContext {
        std::string visitor_data;
        Json player_response;
        int status = 0;
    };

private:
    static std::string fetch_visionos_visitor_id(const HTTPClient& client) {
        try {
            const Profile prof = visionos_profile_spec();
            Json c = Json::object();
            c["clientName"] = prof.name;
            c["clientVersion"] = prof.version;
            c["hl"] = "en";
            c["gl"] = "US";
            c["utcOffsetMinutes"] = 0;
            for (const auto& [k, v] : prof.extra) c[k] = v;
            Json req_obj = Json::object();
            req_obj["internalExperimentFlags"] = Json::array();
            req_obj["useSsl"] = true;
            Json user_obj = Json::object();
            user_obj["lockedSafetyMode"] = false;
            Json ctx = Json::object();
            ctx["client"] = c;
            ctx["request"] = req_obj;
            ctx["user"] = user_obj;
            Json body = Json::object();
            body["context"] = ctx;
            std::map<std::string, std::string> hdrs = {
                {"Content-Type", "application/json"},
                {"User-Agent", prof.ua},
                {"X-Goog-Api-Format-Version", "2"}
            };
            auto resp = client.fetch("https://www.youtube.com/youtubei/v1/visitor_id?prettyPrint=false", "POST", hdrs, body.dump(), false, 1);
            if (resp.status == 200) {
                Json parsed = Json::parse(resp.text());
                std::string v = parsed["responseContext"]["visitorData"].str();
                if (!v.empty()) return v;
            }
        } catch (...) {}
        return "";
    }

    static PlayerCallResult call_player(const HTTPClient& client, const std::string& vid, const Profile& prof, const std::string& visitor_data) {
        const bool is_visionos = std::strcmp(prof.name, "VISIONOS") == 0;
        std::string active_visitor = visitor_data;
        if (is_visionos && active_visitor.empty()) {
            active_visitor = fetch_visionos_visitor_id(client);
        }
        PlayerRequestSpec spec = build_player_request(vid, prof, active_visitor);
        auto hdrs = std::move(spec.headers);

        if (prof.cookies) {
            std::string sap = client.cookies.value_named("SAPISID", "youtube.com");
            if (sap.empty()) sap = client.cookies.value_named("__Secure-3PAPISID", "youtube.com");
            if (!sap.empty()) {
                int64_t ts = std::chrono::duration_cast<std::chrono::seconds>(std::chrono::system_clock::now().time_since_epoch()).count();
                std::string sig = sha1_hex(std::to_string(ts) + " " + sap + " https://www.youtube.com");
                hdrs["Authorization"] = "SAPISIDHASH " + std::to_string(ts) + "_" + sig;
                hdrs["X-Origin"] = "https://www.youtube.com";
            }
        }

        auto resp = client.fetch(spec.url, "POST", hdrs, spec.body.dump(), prof.cookies);
        Json out = resp.status == 200 ? Json::parse(resp.text()) : Json();
        if (is_visionos && out.is_obj()) {
            out["_ubitCpn"] = spec.cpn;
        }
        return {std::move(out), resp.status};
    }

public:
    static bool is_xpe_caption_url(const std::string& raw_url) {
        ParsedURL pu = ParsedURL::parse(raw_url);
        if (!pu.query.empty()) {
            std::string exp_val = strutil::query_param(pu.query, "exp");
            if (!exp_val.empty()) {
                size_t p = 0;
                while (p <= exp_val.size()) {
                    size_t c = exp_val.find(',', p);
                    std::string tok = strutil::to_lower(strutil::trim(c == std::string::npos ? exp_val.substr(p) : exp_val.substr(p, c - p)));
                    if (tok == "xpe") return true;
                    if (c == std::string::npos) break;
                    p = c + 1;
                }
                return false;
            }
        }
        return raw_url.find("exp=xpe") != std::string::npos;
    }

private:
    static std::vector<SubtitleTrack> parse_caption_tracks(const Json& src) {
        std::vector<SubtitleTrack> out;
        if (!src.is_obj() || !src.has("captions")) return out;
        const Json& tlist = src["captions"]["playerCaptionsTracklistRenderer"]["captionTracks"];
        if (!tlist.is_arr()) return out;
        for (const auto& ct : tlist.a) {
            std::string burl = ct["baseUrl"].str();
            std::string lang = ct["languageCode"].str();
            if (burl.empty() || lang.empty()) continue;
            if (burl.find("fmt=") == std::string::npos) burl += "&fmt=vtt";
            std::string name = ct["name"]["simpleText"].str();
            if (name.empty() && ct["name"]["runs"].is_arr() && !ct["name"]["runs"].a.empty()) {
                name = ct["name"]["runs"].at(0)["text"].str();
            }
            if (name.empty()) name = lang;
            out.push_back({lang, name, burl, "vtt", ct["kind"].str() == "asr"});
        }
        return out;
    }

    static std::vector<SubtitleTrack> merge_caption_tracks(const std::vector<std::vector<SubtitleTrack>>& lists) {
        std::vector<std::pair<std::string, bool>> order;
        std::map<std::pair<std::string, bool>, SubtitleTrack> by_key;
        for (const auto& tracks : lists) {
            for (const auto& t : tracks) {
                auto key = std::make_pair(strutil::to_lower(t.lang), t.is_auto);
                auto it = by_key.find(key);
                if (it != by_key.end()) {
                    if (is_xpe_caption_url(it->second.url) && !is_xpe_caption_url(t.url)) {
                        it->second = t;
                    }
                } else {
                    order.push_back(key);
                    by_key.emplace(key, t);
                }
            }
        }
        std::vector<SubtitleTrack> out;
        out.reserve(order.size());
        for (const auto& k : order) out.push_back(by_key.at(k));
        return out;
    }

    static void collect_items(const Json& node, std::vector<PlaylistEntry>& entries, std::string& cont) {
        if (node.is_obj()) {
            const Json* vr = nullptr;
            if (node.has("playlistVideoRenderer")) vr = &node["playlistVideoRenderer"];
            else if (node.has("videoRenderer")) vr = &node["videoRenderer"];
            else if (node.has("reelItemRenderer")) vr = &node["reelItemRenderer"];
            if (vr && vr->is_obj()) {
                std::string vid = (*vr)["videoId"].str();
                if (!vid.empty()) {
                    bool dup = false;
                    for (const auto& e : entries) if (e.id == vid) { dup = true; break; }
                    if (!dup) {
                        std::string t = (*vr)["title"]["simpleText"].str();
                        if (t.empty() && (*vr)["title"]["runs"].is_arr() && !(*vr)["title"]["runs"].a.empty())
                            t = (*vr)["title"]["runs"].at(0)["text"].str();
                        double dur = SectionRange::parse_ts((*vr)["lengthSeconds"].str());
                        if (dur < 0) dur = SectionRange::parse_ts((*vr)["lengthText"]["simpleText"].str());
                        entries.push_back({vid, t.empty() ? vid : t, "https://www.youtube.com/watch?v=" + vid, std::max(0.0, dur), "https://i.ytimg.com/vi/" + vid + "/mqdefault.jpg", ""});
                    }
                }
                return;
            }
            if (node.has("lockupViewModel") && node["lockupViewModel"].is_obj()) {
                const Json& lv = node["lockupViewModel"];
                std::string ctype = lv["contentType"].str();
                std::string vid = lv["contentId"].str();
                if (ctype == "LOCKUP_CONTENT_TYPE_VIDEO" && vid.size() == 11) {
                    bool dup = false;
                    for (const auto& e : entries) if (e.id == vid) { dup = true; break; }
                    if (!dup) {
                        std::string t = lv["metadata"]["lockupMetadataViewModel"]["title"]["content"].str();
                        double dur = 0.0;
                        const Json& overlays = lv["contentImage"]["thumbnailViewModel"]["overlays"];
                        if (overlays.is_arr()) {
                            for (const auto& ov : overlays.a) {
                                const Json& badges = ov["thumbnailBottomOverlayViewModel"]["badges"];
                                if (!badges.is_arr()) continue;
                                for (const auto& b : badges.a) {
                                    std::string txt = b["thumbnailBadgeViewModel"]["text"].str();
                                    if (txt.find(':') != std::string::npos) {
                                        double p = SectionRange::parse_ts(txt);
                                        if (p > 0.0) { dur = p; break; }
                                    }
                                }
                                if (dur > 0.0) break;
                            }
                        }
                        entries.push_back({vid, t.empty() ? vid : t, "https://www.youtube.com/watch?v=" + vid, dur, "https://i.ytimg.com/vi/" + vid + "/mqdefault.jpg", ""});
                    }
                }
                return;
            }
            if (cont.empty()) {
                if (node.has("continuationEndpoint")) {
                    cont = node["continuationEndpoint"]["continuationCommand"]["token"].str();
                } else if (node.has("continuationCommand")) {
                    cont = node["continuationCommand"]["token"].str();
                }
            }
            for (const auto& [_, v] : node.o) collect_items(v, entries, cont);
        } else if (node.is_arr()) {
            for (const auto& x : node.a) collect_items(x, entries, cont);
        }
    }

public:
    static MediaInfo search(const std::string& query, const HTTPClient& client) {
        Json body = Json::object();
        Json c = Json::object(); c["clientName"] = "WEB"; c["clientVersion"] = "2.20261029.11.00"; c["hl"] = "en"; c["gl"] = "US";
        Json ctx = Json::object(); ctx["client"] = c;
        body["context"] = ctx; body["query"] = query;
        std::map<std::string, std::string> hdrs = {
            {"Content-Type", "application/json"},
            {"Origin", "https://www.youtube.com"},
            {"X-YouTube-Client-Name", "1"},
            {"X-YouTube-Client-Version", "2.20261029.11.00"},
        };
        MediaInfo info; info.id = "search"; info.title = "Search: " + query; info.site = "YouTube";
        info.webpage_url = "https://www.youtube.com/results?search_query=" + url_encode(query);
        std::string cont;
        auto r = client.fetch("https://www.youtube.com/youtubei/v1/search?prettyPrint=false", "POST", hdrs, body.dump());
        if (r.status == 200) {
            Json root = Json::parse(r.text());
            collect_items(root, info.entries, cont);
        }
        int fallback_status = 0;
        if (info.entries.empty()) {
            auto hr = client.fetch(
                info.webpage_url,
                "GET",
                {{"Cookie", "CONSENT=YES+cb.20210328-17-p0.en+FX+417"}},
                "",
                false
            );
            fallback_status = hr.status;
            if (hr.status == 200) {
                std::string html = hr.text();
                Json root = strutil::json_after("var ytInitialData =", html);
                if (root.is_null()) root = strutil::json_after("ytInitialData =", html);
                collect_items(root, info.entries, cont);
            }
        }
        if (info.entries.empty()) {
            if (r.status != 200 && fallback_status != 200) {
                int code = (r.status > 0) ? r.status : fallback_status;
                throw std::runtime_error("YouTube search failed (HTTP " + std::to_string(code) + ")");
            }
            throw std::runtime_error("No YouTube results for '" + query + "'");
        }
        return info;
    }

    static MediaInfo extract_playlist(const std::string& list_id, const std::string& raw_url, const HTTPClient& client) {
        std::string bid = list_id.rfind("VL", 0) == 0 ? list_id : ("VL" + list_id);
        auto call_browse = [&](const std::string& field, const std::string& val) {
            Json body = Json::object();
            Json c = Json::object(); c["clientName"] = "WEB"; c["clientVersion"] = "2.20261029.11.00"; c["hl"] = "en"; c["gl"] = "US";
            Json ctx = Json::object(); ctx["client"] = c;
            body["context"] = ctx; body[field] = val;
            std::map<std::string, std::string> hdrs = {
                {"Content-Type", "application/json"},
                {"Origin", "https://www.youtube.com"},
                {"X-YouTube-Client-Name", "1"},
                {"X-YouTube-Client-Version", "2.20261029.11.00"},
            };
            auto r = client.fetch("https://www.youtube.com/youtubei/v1/browse?prettyPrint=false", "POST", hdrs, body.dump());
            return r.status == 200 ? Json::parse(r.text()) : Json();
        };
        Json root = call_browse("browseId", bid);
        MediaInfo info; info.id = list_id; info.site = "YouTube"; info.webpage_url = raw_url;
        info.title = root["metadata"]["playlistMetadataRenderer"]["title"].str("Playlist " + list_id);
        std::string cont;
        collect_items(root, info.entries, cont);
        for (int p = 0; p < 20 && !cont.empty(); ++p) {
            std::string tok = cont; cont.clear();
            collect_items(call_browse("continuation", tok), info.entries, cont);
        }
        if (info.entries.empty()) throw std::runtime_error("Playlist is empty or private");
        return info;
    }

    template <typename FetchWatchFn, typename CallPlayerFn, typename VerifyTailFn, typename ExtractHLSFn>
    static MediaInfo extract_video_with_deps(
        const std::string& vid,
        bool subs_only,
        FetchWatchFn&& fetch_watch,
        CallPlayerFn&& call_player_fn,
        VerifyTailFn&& verify_tail_fn,
        ExtractHLSFn&& extract_hls_fn,
        const std::string& preferred_client = "",
        std::function<void(const std::string&, const std::string&)> on_chosen = {}
    ) {
        const Profile android_profile = {
            "ANDROID", "20.10.38", "3", "com.google.android.youtube/20.10.38 (Linux; U; Android 15) gzip",
            {{"osName","Android"},{"osVersion","15"}}, false, 35
        };
        const Profile visionos_profile = visionos_profile_spec();
        const Profile ios_profile = {
            "IOS", "21.26.4", "5", "com.google.ios.youtube/21.26.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
            {{"deviceMake","Apple"},{"deviceModel","iPhone16,2"},{"osName","iPhone"},{"osVersion","18.3.2.22D82"}}, false
        };
        const Profile tv_profile = {
            "TVHTML5", "5.20260707", "7", "Mozilla/5.0 (SMART-TV; Linux; Tizen 2.4.0) AppleWebKit/538.1 (KHTML, like Gecko) Version/2.4.0 TV Safari/538.1",
            {{"deviceMake","Samsung"},{"deviceModel","UKS9800"},{"osName","Tizen"},{"osVersion","2.4.0"}}, true
        };
        const std::vector<Profile> all_profiles = {android_profile, visionos_profile, ios_profile, tv_profile};
        std::vector<Profile> profiles;
        for (const auto& name : youtube_client_order(preferred_client)) {
            for (const auto& profile : all_profiles) {
                if (name == profile.name) { profiles.push_back(profile); break; }
            }
        }

        WatchContext watch_ctx = fetch_watch();
        if (watch_ctx.status == 429) {
            throw RateLimitException("YouTube rate-limited this request (HTTP 429).");
        }
        std::string visitor_data = watch_ctx.visitor_data;
        const Json& watch_ipr = watch_ctx.player_response;

        auto any_xpe = [](const std::vector<SubtitleTrack>& tracks) -> bool {
            for (const auto& t : tracks) if (is_xpe_caption_url(t.url)) return true;
            return false;
        };

        // Fast path for `--subs-only`: never fetch media bytes or HLS manifests.
        if (subs_only) {
            std::vector<std::vector<SubtitleTrack>> caption_lists;
            if (watch_ipr.is_obj()) {
                auto ws = parse_caption_tracks(watch_ipr);
                if (!ws.empty()) caption_lists.push_back(std::move(ws));
            }
            auto merged_subs = merge_caption_tracks(caption_lists);
            Json ios_json;
            bool needs_ios = !watch_ipr.is_obj() || merged_subs.empty() || any_xpe(merged_subs);
            if (needs_ios) {
                PlayerCallResult ir = call_player_fn(ios_profile, visitor_data);
                if (ir.status == 429) {
                    throw RateLimitException("YouTube rate-limited this request (HTTP 429).");
                }
                if (ir.json.is_obj()) {
                    ios_json = std::move(ir.json);
                    auto isubs = parse_caption_tracks(ios_json);
                    if (!isubs.empty()) {
                        caption_lists.push_back(std::move(isubs));
                        merged_subs = merge_caption_tracks(caption_lists);
                    }
                }
            }

            const Json& meta_r = watch_ipr.is_obj() ? watch_ipr : ios_json;
            if (!meta_r.is_obj()) throw std::runtime_error("YouTube player request failed");
            const Json& vd = meta_r.has("videoDetails") ? meta_r["videoDetails"] : ios_json["videoDetails"];
            const Json& mf_r = watch_ipr.has("microformat")
                ? watch_ipr["microformat"]["playerMicroformatRenderer"]
                : (meta_r.has("microformat") ? meta_r["microformat"]["playerMicroformatRenderer"] : ios_json["microformat"]["playerMicroformatRenderer"]);

            if (merged_subs.empty()) {
                throw std::runtime_error("No matching subtitles available for YouTube video " + vid + ".");
            }
            MediaInfo info;
            info.id = vid;
            info.title = vd["title"].str(vid);
            info.site = "YouTube";
            info.webpage_url = "https://www.youtube.com/watch?v=" + vid;
            info.author = vd["author"].str();
            info.description = vd["shortDescription"].str();
            info.duration = vd["lengthSeconds"].dbl();
            info.upload_date = mf_r["publishDate"].str().substr(0, 10);
            if (info.upload_date.empty()) info.upload_date = mf_r["uploadDate"].str().substr(0, 10);
            info.thumbnail = "https://i.ytimg.com/vi/" + vid + "/maxresdefault.jpg";
            info.subtitles = std::move(merged_subs);
            info.chapters = SponsorAndSubs::chapters_from_description(info.description, info.duration);
            return info;
        }

        Json chosen_resp, fallback_resp;
        std::vector<MediaFormat> chosen_fmts;
        std::string hls_manifest, hls_ua, last_reason, chosen_client;
        bool detected_live = false;
        bool ios_tried = false;
        std::vector<std::vector<SubtitleTrack>> caption_lists;
        if (watch_ipr.is_obj()) {
            auto ws = parse_caption_tracks(watch_ipr);
            if (!ws.empty()) caption_lists.push_back(std::move(ws));
            const Json& wvd = watch_ipr["videoDetails"];
            if (wvd.is_obj() && wvd["isLiveContent"].boolean() && (wvd["isLive"].boolean() || wvd["lengthSeconds"].dbl() == 0.0)) {
                detected_live = true;
            }
            const Json& wsd = watch_ipr["streamingData"];
            if (wsd.is_obj() && wsd.has("hlsManifestUrl") && !wsd["hlsManifestUrl"].str().empty()) {
                hls_manifest = wsd["hlsManifestUrl"].str();
                hls_ua = visionos_profile.ua;
            }
        }

        for (const auto& prof : profiles) {
            if (std::strcmp(prof.name, "IOS") == 0) ios_tried = true;
            PlayerCallResult pr = call_player_fn(prof, visitor_data);
            if (pr.status == 429) {
                throw RateLimitException("YouTube rate-limited this request (HTTP 429).");
            }
            Json resp = std::move(pr.json);
            if (!resp.is_obj()) continue;
            std::string rv = resp["responseContext"]["visitorData"].str();
            if (!rv.empty()) visitor_data = rv;

            auto rcaps = parse_caption_tracks(resp);
            if (!rcaps.empty()) caption_lists.push_back(std::move(rcaps));

            std::string st = resp["playabilityStatus"]["status"].str();
            if (st == "OK" && resp.has("videoDetails") && !fallback_resp.is_obj()) {
                fallback_resp = resp;
            }
            if (st != "OK" && !resp.has("streamingData")) {
                std::string r = resp["playabilityStatus"]["reason"].str();
                if (!r.empty()) last_reason = r;
                continue;
            }
            const Json& rvd = resp["videoDetails"];
            const bool resp_live = rvd.is_obj() && rvd["isLiveContent"].boolean() && (rvd["isLive"].boolean() || rvd["lengthSeconds"].dbl() == 0.0);
            if (resp_live) detected_live = true;

            const Json& sd = resp["streamingData"];
            if (sd.has("hlsManifestUrl") && !sd["hlsManifestUrl"].str().empty()) {
                hls_manifest = sd["hlsManifestUrl"].str();
                hls_ua = prof.ua;
            }
            if (detected_live && !hls_manifest.empty()) {
                chosen_resp = resp;
                chosen_client = prof.name;
                break;
            }

            std::vector<Json> raw_fmts;
            if (sd["formats"].is_arr()) for (const auto& x : sd["formats"].a) raw_fmts.push_back(x);
            if (sd["adaptiveFormats"].is_arr()) for (const auto& x : sd["adaptiveFormats"].a) raw_fmts.push_back(x);

            std::vector<MediaFormat> parsed;
            const std::string resp_cpn = resp["_ubitCpn"].str();
            for (const auto& f : raw_fmts) {
                std::string furl = f["url"].str();
                if (furl.empty()) continue;
                if (!resp_cpn.empty()) furl = append_cpn(furl, resp_cpn);
                MediaFormat mf;
                mf.id = std::to_string(f["itag"].i64());
                mf.url = furl;
                mf.proto = "http";
                std::string mime = f["mimeType"].str("video/mp4");
                bool is_aud = mime.rfind("audio/", 0) == 0;
                bool is_webm = mime.find("webm") != std::string::npos;
                mf.ext = is_webm ? "webm" : (is_aud ? "m4a" : "mp4");
                auto cq1 = mime.find("codecs=\"");
                std::string cstr = (cq1 != std::string::npos) ? mime.substr(cq1 + 8, mime.find('"', cq1 + 8) - (cq1 + 8)) : "";
                auto comma = cstr.find(',');
                if (is_aud) { mf.vcodec = "none"; mf.acodec = cstr.empty() ? "mp4a.40.2" : cstr; }
                else if (comma != std::string::npos) { mf.vcodec = cstr.substr(0, comma); mf.acodec = strutil::trim(cstr.substr(comma + 1)); }
                else { mf.vcodec = cstr.empty() ? "avc1" : cstr; mf.acodec = "none"; }

                mf.width = (int)f["width"].i64();
                mf.height = (int)f["height"].i64();
                mf.fps = f["fps"].dbl();
                mf.bitrate = f.has("averageBitrate") ? f["averageBitrate"].i64() : f["bitrate"].i64();
                mf.filesize = f["contentLength"].i64();
                mf.quality_label = f["qualityLabel"].str();
                mf.headers["User-Agent"] = prof.ua;
                if (f["initRange"].is_obj()) {
                    mf.init_range = {f["initRange"]["start"].i64(), f["initRange"]["end"].i64()};
                }
                if (f["indexRange"].is_obj()) {
                    mf.index_range = {f["indexRange"]["start"].i64(), f["indexRange"]["end"].i64()};
                }
                if (f["audioTrack"].is_obj()) {
                    const Json& at = f["audioTrack"];
                    mf.audio_track_id = at["id"].str();
                    mf.audio_track_name = at["displayName"].str();
                    if (at.has("audioIsDefault")) {
                        mf.audio_is_default = at["audioIsDefault"].boolean();
                    }
                }
                if (f.has("language")) {
                    mf.language = f["language"].str();
                } else if (!mf.audio_track_id.empty()) {
                    auto dot = mf.audio_track_id.find('.');
                    mf.language = (dot == std::string::npos) ? mf.audio_track_id : mf.audio_track_id.substr(0, dot);
                }
                {
                    auto has_word = [](const std::string& hay, const std::string& needle) -> bool {
                        size_t p = 0;
                        while ((p = hay.find(needle, p)) != std::string::npos) {
                            bool left_ok = (p == 0) || !std::isalnum((unsigned char)hay[p - 1]);
                            bool right_ok = (p + needle.size() == hay.size()) || !std::isalnum((unsigned char)hay[p + needle.size()]);
                            if (left_ok && right_ok) return true;
                            p += needle.size();
                        }
                        return false;
                    };
                    std::string low_id = strutil::to_lower(mf.audio_track_id);
                    std::string low_name = strutil::to_lower(mf.audio_track_name);
                    std::string low_lang = strutil::to_lower(mf.language);
                    bool dub_or_desc = has_word(low_name, "dubbed") || has_word(low_name, "descriptive");
                    bool ends_dot4 = low_id.size() >= 2 && low_id.compare(low_id.size() - 2, 2, ".4") == 0;
                    mf.is_original = !dub_or_desc && (
                        ends_dot4 ||
                        has_word(low_name, "original") ||
                        has_word(low_name, "orig") ||
                        low_lang.find("orig") != std::string::npos
                    );
                }
                parsed.push_back(std::move(mf));
            }

            if (!parsed.empty()) {
                const MediaFormat* probe = &parsed[0];
                for (const auto& pf : parsed) if (pf.filesize > 2000000) { probe = &pf; break; }
                if (verify_tail_fn(probe->url, probe->filesize, prof.ua)) {
                    chosen_resp = resp;
                    chosen_fmts = std::move(parsed);
                    chosen_client = prof.name;
                    break;
                } else {
                    last_reason = "stream preview ended early";
                }
            } else if (!hls_manifest.empty()) {
                chosen_resp = resp;
                chosen_client = prof.name;
                break;
            }
        }

        const Json& meta_r = chosen_resp.is_obj() ? chosen_resp : (watch_ipr.is_obj() ? watch_ipr : fallback_resp);
        if (!meta_r.is_obj()) throw std::runtime_error("YouTube player request failed");

        const Json& vd = meta_r.has("videoDetails") ? meta_r["videoDetails"] : (watch_ipr.has("videoDetails") ? watch_ipr["videoDetails"] : fallback_resp["videoDetails"]);
        const Json& mf_r = watch_ipr.has("microformat") ? watch_ipr["microformat"]["playerMicroformatRenderer"] : meta_r["microformat"]["playerMicroformatRenderer"];

        MediaInfo info;
        info.id = vid;
        info.title = vd["title"].str(vid);
        info.site = "YouTube";
        info.webpage_url = "https://www.youtube.com/watch?v=" + vid;
        info.author = vd["author"].str();
        info.description = vd["shortDescription"].str();
        info.duration = vd["lengthSeconds"].dbl();
        info.is_live = detected_live || (vd["isLiveContent"].boolean() && (vd["isLive"].boolean() || info.duration == 0.0));
        info.upload_date = mf_r["publishDate"].str().substr(0, 10);
        if (info.upload_date.empty()) info.upload_date = mf_r["uploadDate"].str().substr(0, 10);
        info.thumbnail = "https://i.ytimg.com/vi/" + vid + "/maxresdefault.jpg";
        if (info.is_live && !hls_manifest.empty()) {
            auto hfmts = extract_hls_fn(hls_manifest, hls_ua);
            for (auto& hf : hfmts) { hf.is_live = true; info.formats.push_back(std::move(hf)); }
            if (info.formats.empty()) info.formats = std::move(chosen_fmts);
        } else {
            info.formats = std::move(chosen_fmts);
            if (info.formats.empty() && !hls_manifest.empty()) {
                auto hfmts = extract_hls_fn(hls_manifest, hls_ua);
                for (auto& hf : hfmts) { hf.is_live = info.is_live; info.formats.push_back(std::move(hf)); }
            }
        }

        info.subtitles = merge_caption_tracks(caption_lists);
        if (!ios_tried && (info.subtitles.empty() || any_xpe(info.subtitles))) {
            ios_tried = true;
            PlayerCallResult ir = call_player_fn(ios_profile, visitor_data);
            if (ir.status == 429) {
                throw RateLimitException("YouTube rate-limited this request (HTTP 429).");
            }
            if (ir.json.is_obj()) {
                auto isubs = parse_caption_tracks(ir.json);
                if (!isubs.empty()) {
                    caption_lists.push_back(std::move(isubs));
                    info.subtitles = merge_caption_tracks(caption_lists);
                }
            }
        }
        if (info.formats.empty() && info.subtitles.empty()) {
            throw std::runtime_error("YouTube: " + (last_reason.empty() ? "No playable non-DRM streams" : last_reason));
        }
        info.chapters = SponsorAndSubs::chapters_from_description(info.description, info.duration);
        if (on_chosen && !chosen_client.empty()) on_chosen(chosen_client, visitor_data);
        return info;
    }

    // One retry with a fresh visitor if the player ladder fails and the session
    // had one cached. The fresh visitor stays in memory; the saved session is
    // replaced only when the retry succeeds. A terminal rate limit is not retried.
    template <typename AttemptFn, typename FreshVisitorFn>
    static MediaInfo run_with_session_recovery(
        YouTubeSession& session,
        const std::filesystem::path& config_dir,
        AttemptFn&& attempt,
        FreshVisitorFn&& fresh_visitor
    ) {
        try {
            return attempt(session.visitor_data);
        } catch (const RateLimitException&) {
            throw;
        } catch (...) {
            std::exception_ptr first = std::current_exception();
            std::string original = session.visitor_data;
            if (original.empty()) std::rethrow_exception(first);
            std::string fresh;
            try { fresh = fresh_visitor(); } catch (...) {}
            session.visitor_data = fresh;
            try {
                MediaInfo info = attempt(session.visitor_data);
                if (fresh != original) save_youtube_session(config_dir, session);
                return info;
            } catch (...) {
                session.visitor_data = original;
                std::rethrow_exception(first);
            }
        }
    }

    static std::string fetch_fresh_visitor(const HTTPClient& client, const std::string& video_id) {
        try {
            std::string iv = fetch_visionos_visitor_id(client);
            if (!iv.empty()) return iv;
            auto sw = client.fetch("https://www.youtube.com/sw.js_data", "GET", {}, "", false, 1);
            if (sw.status == 200) {
                std::string text = sw.text();
                auto pos = text.find("\"Cgt");
                if (pos != std::string::npos) {
                    auto q = text.find('"', pos + 1);
                    if (q != std::string::npos) return text.substr(pos + 1, q - pos - 1);
                }
            }
            auto wr = client.fetch(
                "https://www.youtube.com/watch?v=" + video_id + "&bpctr=9999999999&has_verified=1",
                "GET", {}, "", true, 1
            );
            if (wr.status == 200) {
                std::string html = wr.text();
                std::string v = strutil::find_json_field(html, "VISITOR_DATA");
                if (!v.empty()) return v;
                Json ipr = strutil::json_after("var ytInitialPlayerResponse =", html);
                v = ipr["responseContext"]["visitorData"].str();
                if (!v.empty()) return v;
            }
        } catch (...) {}
        return "";
    }

    static void fill_upload_date(MediaInfo& info, const HTTPClient& client, const std::string& video_id) {
        if (!info.upload_date.empty()) return;
        try {
            auto wr = client.fetch(
                "https://www.youtube.com/watch?v=" + video_id + "&bpctr=9999999999&has_verified=1",
                "GET", {}, "", true, 1
            );
            if (wr.status != 200) return;
            std::string html = wr.text();
            Json ipr = strutil::json_after("var ytInitialPlayerResponse =", html);
            std::string date = ipr["microformat"]["playerMicroformatRenderer"]["publishDate"].str();
            if (date.empty()) date = ipr["microformat"]["playerMicroformatRenderer"]["uploadDate"].str();
            if (date.empty()) date = strutil::find_json_field(html, "uploadDate");
            if (!date.empty()) info.upload_date = date;
        } catch (...) {}
    }

    static MediaInfo extract(const ParsedURL& u, const std::string& raw_url, const HTTPClient& client, bool subs_only = false) {
        std::string vid = extract_vid(u);
        std::string list_id = strutil::query_param(u.query, "list");
        if (!list_id.empty() && (vid.empty() || u.path.rfind("/playlist", 0) == 0)) {
            return extract_playlist(list_id, raw_url, client);
        }
        if (u.path.rfind("/results", 0) == 0) {
            return search(strutil::query_param(u.query, "search_query"), client);
        }
        if (vid.empty() && (u.path.rfind("/@", 0) == 0 || u.path.rfind("/channel/", 0) == 0 || u.path.rfind("/c/", 0) == 0)) {
            auto r = client.fetch(raw_url);
            if (r.status == 429) throw RateLimitException("YouTube rate-limited this request (HTTP 429).");
            std::string html = r.text();
            std::string cid = strutil::find_json_field(html, "externalId");
            if (cid.size() == 24 && cid.rfind("UC", 0) == 0) {
                auto pl = extract_playlist("UU" + cid.substr(2), raw_url, client);
                std::string pt = strutil::page_title(html);
                if (!pt.empty()) pl.title = pt;
                return pl;
            }
        }
        if (vid.empty()) throw std::runtime_error("Could not extract YouTube video ID");

        YouTubeSession session = load_youtube_session(std::filesystem::path(client.config_dir));
        const std::filesystem::path config_dir(client.config_dir);
        auto attempt = [&](const std::string& cached_visitor) -> MediaInfo {
            return extract_video_with_deps(
            vid,
            subs_only,
            [&]() -> WatchContext {
                WatchContext wc;
                wc.status = 200;
                wc.visitor_data = cached_visitor;
                return wc;
            },
            [&](const Profile& prof, const std::string& vd) -> PlayerCallResult {
                return call_player(client, vid, prof, vd);
            },
            [&](const std::string& url, int64_t clen, const std::string& ua) -> bool {
                return verify_tail_playable(client, url, clen, ua);
            },
            [&](const std::string& manifest, const std::string& ua) -> std::vector<MediaFormat> {
                return HLSEngine::extract_formats(client, manifest, {{"User-Agent", ua}}, "hls");
            },
            session.last_client,
            [&](const std::string& client_name, const std::string& used_visitor) {
                session.last_client = client_name;
                if (!used_visitor.empty()) session.visitor_data = used_visitor;
                save_youtube_session(config_dir, session);
            }
            );
        };
        MediaInfo info = run_with_session_recovery(
            session, config_dir, attempt, [&]() { return fetch_fresh_visitor(client, vid); }
        );
        fill_upload_date(info, client, vid);
        return info;
    }
};

// MARK: - Unified 36-Site Extractor Registry

class ExtractorRegistry {
public:
    static std::vector<std::string> site_names() {
        return {
            "9GAG", "Bandcamp", "Bilibili", "BitChute", "Bluesky", "Coub", "Dailymotion", "Douyin",
            "Facebook", "GitHub", "Imgur", "Instagram", "Internet Archive", "Kick",
            "Kuaishou", "Loom", "Mastodon", "Mixcloud", "Odysee", "PeerTube", "Pinterest",
            "Reddit", "Rumble", "SoundCloud", "Streamable", "Substack", "TED", "Threads",
            "TikTok", "Tumblr", "Twitch", "VK", "Vimeo", "Weibo", "X", "Xiaohongshu", "YouTube"
        };
    }

    static MediaInfo extract(const std::string& raw_input, const HTTPClient& client, bool subs_only = false) {
        std::string in = strutil::trim(raw_input);
        if (in.rfind("ytsearch:", 0) == 0) return YouTubeExtractor::search(in.substr(9), client);
        if (in.find("://") == std::string::npos) {
            if (in.find('.') != std::string::npos && in.find(' ') == std::string::npos) in = "https://" + in;
            else return YouTubeExtractor::search(in, client);
        }
        ParsedURL u = ParsedURL::parse(in);

        // Direct file / HLS / DASH check
        auto dot = u.path.rfind('.');
        std::string pext = (dot != std::string::npos) ? strutil::to_lower(u.path.substr(dot + 1)) : "";
        if (pext == "m3u8") {
            MediaInfo info; info.id = "hls"; info.title = "HLS Stream"; info.site = u.host; info.webpage_url = in;
            info.formats = HLSEngine::extract_formats(client, in);
            for (const auto& f : info.formats) if (f.is_live) info.is_live = true;
            return info;
        }
        if (pext == "mp4" || pext == "m4a" || pext == "webm" || pext == "mkv" || pext == "mp3" || pext == "wav" || pext == "flac" || pext == "opus" || pext == "ogg" || pext == "aac") {
            bool aud = (pext == "m4a" || pext == "mp3" || pext == "wav" || pext == "flac" || pext == "opus" || pext == "ogg" || pext == "aac");
            auto sl = u.path.rfind('/');
            std::string stem = (sl == std::string::npos) ? u.path : u.path.substr(sl + 1);
            if (auto d2 = stem.rfind('.'); d2 != std::string::npos) stem.resize(d2);
            MediaInfo info; info.id = stem.empty() ? "direct" : stem; info.title = url_decode(info.id); info.site = u.host; info.webpage_url = in;
            MediaFormat f; f.id = "direct-" + pext; f.url = in; f.ext = pext;
            f.vcodec = aud ? "none" : (pext == "webm" ? "vp9" : "avc1");
            f.acodec = pext == "mp3" ? "mp3" : (pext == "opus" || pext == "ogg" ? "opus" : "mp4a");
            info.formats.push_back(f);
            return info;
        }

        // 1. YouTube
        if (strutil::host_matches(u, {"youtube.com", "youtu.be", "youtube-nocookie.com"})) {
            return YouTubeExtractor::extract(u, in, client, subs_only);
        }

        // 2. SoundCloud
        if (strutil::host_matches(u, {"soundcloud.com", "on.soundcloud.com"})) {
            auto pr = client.fetch(in);
            std::string html = pr.text();
            std::string fin_u = pr.final_url.empty() ? in : pr.final_url;
            std::string cid = strutil::find_json_field(html, "client_id");
            if (cid.size() != 32) {
                for (const auto& js_u : strutil::scan_media_urls(html, ".js")) {
                    if (js_u.find("sndcdn.com/assets/") == std::string::npos) continue;
                    auto jr = client.fetch(js_u, "GET", {}, "", false);
                    auto p = jr.text().find("client_id:\"");
                    if (p != std::string::npos && p + 43 <= jr.text().size()) {
                        cid = jr.text().substr(p + 11, 32);
                        break;
                    }
                }
            }
            if (cid.empty()) throw std::runtime_error("Could not find SoundCloud client_id");
            auto rr = client.fetch("https://api-v2.soundcloud.com/resolve?url=" + url_encode(fin_u) + "&client_id=" + cid);
            Json res = Json::parse(rr.text());
            MediaInfo info;
            info.id = std::to_string(res["id"].i64());
            info.title = res["title"].str("SoundCloud");
            info.site = "SoundCloud";
            info.webpage_url = fin_u;
            info.author = res["user"]["username"].str();
            info.duration = res["duration"].dbl() / 1000.0;
            info.upload_date = res["created_at"].str().substr(0, 10);
            info.thumbnail = res["artwork_url"].str();
            for (size_t p = 0; (p = info.thumbnail.find("-large.", p)) != std::string::npos;) info.thumbnail.replace(p, 7, "-t500x500.");

            if (res["kind"].str() == "playlist" && res["tracks"].is_arr()) {
                for (const auto& t : res["tracks"].a) {
                    if (!t["permalink_url"].str().empty())
                        info.entries.push_back({std::to_string(t["id"].i64()), t["title"].str("Track"), t["permalink_url"].str(), t["duration"].dbl() / 1000.0, "", ""});
                }
                return info;
            }
            std::string tauth = res["track_authorization"].str();
            if (res["media"]["transcodings"].is_arr()) {
                for (const auto& tc : res["media"]["transcodings"].a) {
                    std::string pr_s = tc["format"]["protocol"].str();
                    if (pr_s.find("encrypted") != std::string::npos) continue;
                    std::string lu = tc["url"].str() + "?client_id=" + cid + (tauth.empty() ? "" : "&track_authorization=" + tauth);
                    Json lj = Json::parse(client.fetch(lu).text());
                    std::string au = lj["url"].str();
                    if (au.empty()) continue;
                    bool opus = tc["format"]["mime_type"].str().find("opus") != std::string::npos;
                    MediaFormat mf;
                    mf.id = pr_s + "-" + (opus ? "opus" : "mp3");
                    mf.url = au;
                    mf.ext = opus ? "opus" : "mp3";
                    mf.proto = (pr_s.find("hls") != std::string::npos || au.find(".m3u8") != std::string::npos) ? "hls" : "http";
                    mf.vcodec = "none";
                    mf.acodec = opus ? "opus" : "mp3";
                    mf.bitrate = opus ? 160000 : 128000;
                    mf.quality_label = opus ? "Audio (OPUS)" : "Audio (MP3)";
                    info.formats.push_back(std::move(mf));
                }
            }
            if (info.formats.empty()) throw std::runtime_error("No downloadable SoundCloud streams");
            return info;
        }

        // 3. Vimeo
        if (strutil::host_matches(u, {"vimeo.com"})) {
            std::string vid;
            for (size_t i = 0; i < u.path.size(); ++i) {
                if (std::isdigit((unsigned char)u.path[i])) {
                    size_t j = i;
                    while (j < u.path.size() && std::isdigit((unsigned char)u.path[j])) ++j;
                    if (j - i >= 6) { vid = u.path.substr(i, j - i); break; }
                    i = j;
                }
            }
            if (vid.empty()) throw std::runtime_error("Not a Vimeo video URL");
            auto cr = client.fetch("https://player.vimeo.com/video/" + vid + "/config", "GET", {{"Referer", "https://vimeo.com/"}});
            Json cfg = Json::parse(cr.text());
            MediaInfo info; info.id = vid; info.title = cfg["video"]["title"].str("Vimeo " + vid); info.site = "Vimeo"; info.webpage_url = in;
            info.author = cfg["video"]["owner"]["name"].str(); info.duration = cfg["video"]["duration"].dbl();
            info.thumbnail = cfg["video"]["thumbs"]["base"].str();
            bool saw_drm = false;
            const Json& files = cfg["request"]["files"];
            if (files["progressive"].is_arr()) {
                for (const auto& p : files["progressive"].a) {
                    MediaFormat f; f.id = "http-" + p["quality"].str(); f.url = p["url"].str(); f.ext = "mp4";
                    f.vcodec = "avc1"; f.acodec = "mp4a"; f.width = (int)p["width"].i64(); f.height = (int)p["height"].i64();
                    f.headers["Referer"] = "https://vimeo.com/";
                    if (!f.url.empty()) info.formats.push_back(std::move(f));
                }
            }
            if (files["hls"]["cdns"].is_obj()) {
                for (const auto& [_, cv] : files["hls"]["cdns"].o) {
                    std::string m3u8 = cv["url"].str(cv["avc_url"].str());
                    if (m3u8.find("/drm/") != std::string::npos) { saw_drm = true; continue; }
                    if (!m3u8.empty()) {
                        auto hf = HLSEngine::extract_formats(client, m3u8, {{"Referer", "https://vimeo.com/"}});
                        for (auto& x : hf) info.formats.push_back(std::move(x));
                        break;
                    }
                }
            }
            if (info.formats.empty() && saw_drm) info.is_drm = true;
            return info;
        }

        // 4. X / Twitter
        if (strutil::host_matches(u, {"x.com", "twitter.com", "vxtwitter.com", "fxtwitter.com", "fixupx.com"})) {
            auto st = u.path.find("/status/");
            if (st != std::string::npos) {
                size_t a = st + 8, b = a;
                while (b < u.path.size() && std::isdigit((unsigned char)u.path[b])) ++b;
                std::string tid = u.path.substr(a, b - a);
                auto vxr = client.fetch("https://api.vxtwitter.com/Twitter/status/" + tid, "GET", {}, "", false);
                Json vx = Json::parse(vxr.text());
                if (vx["media_extended"].is_arr()) {
                    MediaInfo info; info.id = tid; info.title = vx["text"].str("X " + tid).substr(0, 100); info.site = "X";
                    info.webpage_url = "https://x.com/i/status/" + tid; info.author = vx["user_screen_name"].str();
                    for (size_t i = 0; i < vx["media_extended"].a.size(); ++i) {
                        const auto& m = vx["media_extended"].at(i);
                        if (m["type"].str() == "video" || m["type"].str() == "gif") {
                            MediaFormat f; f.id = "mp4-" + std::to_string(i); f.url = m["url"].str(); f.ext = "mp4";
                            f.vcodec = "avc1"; f.acodec = "mp4a"; f.width = (int)m["size"]["width"].i64(); f.height = (int)m["size"]["height"].i64();
                            if (info.thumbnail.empty()) info.thumbnail = m["thumbnail_url"].str();
                            if (!f.url.empty()) info.formats.push_back(std::move(f));
                        }
                    }
                    if (!info.formats.empty()) return info;
                }
            }
        }

        // 5. Reddit
        if (strutil::host_matches(u, {"reddit.com", "redd.it"})) {
            auto pr = client.fetch(in);
            ParsedURL fin = ParsedURL::parse(pr.final_url.empty() ? in : pr.final_url);
            std::string p = fin.path;
            while (!p.empty() && p.back() == '/') p.pop_back();
            auto jr = client.fetch("https://www.reddit.com" + p + ".json?raw_json=1", "GET", {{"Accept", "application/json"}});
            Json root = Json::parse(jr.text());
            if (root.is_arr() && !root.a.empty()) {
                Json post = root.at(0)["data"]["children"].at(0)["data"];
                if (post["crosspost_parent_list"].is_arr() && !post["crosspost_parent_list"].a.empty())
                    post = post["crosspost_parent_list"].at(0);
                Json rv = post["secure_media"]["reddit_video"];
                if (!rv.is_obj()) rv = post["preview"]["reddit_video_preview"];
                if (rv.is_obj()) {
                    MediaInfo info; info.id = post["id"].str("reddit"); info.title = post["title"].str("Reddit Video");
                    info.site = "Reddit"; info.webpage_url = pr.final_url; info.author = post["author"].str(); info.duration = rv["duration"].dbl();
                    if (!rv["hls_url"].str().empty()) info.formats = HLSEngine::extract_formats(client, rv["hls_url"].str());
                    if (!rv["fallback_url"].str().empty()) {
                        MediaFormat fb; fb.id = "fallback"; fb.url = rv["fallback_url"].str(); fb.ext = "mp4"; fb.vcodec = "avc1"; fb.acodec = "none"; fb.height = (int)rv["height"].i64();
                        info.formats.push_back(fb);
                    }
                    if (!info.formats.empty()) return info;
                }
            }
        }

        // 6. Bluesky
        if (strutil::host_matches(u, {"bsky.app"})) {
            auto pp = u.path.find("/profile/");
            auto po = u.path.find("/post/");
            if (pp != std::string::npos && po != std::string::npos) {
                std::string handle = u.path.substr(pp + 9, po - (pp + 9));
                std::string rkey = u.path.substr(po + 6);
                std::string at_uri = url_encode("at://" + handle + "/app.bsky.feed.post/" + rkey);
                Json root = Json::parse(client.fetch("https://public.api.bsky.app/xrpc/app.bsky.feed.getPostThread?depth=0&parentHeight=0&uri=" + at_uri, "GET", {}, "", false).text());
                Json post = root["thread"]["post"];
                Json media = post["embed"].has("media") ? post["embed"]["media"] : post["embed"];
                std::string pl = media["playlist"].str();
                if (!pl.empty()) {
                    MediaInfo info; info.id = rkey; info.title = post["record"]["text"].str("Bluesky " + rkey).substr(0, 100);
                    info.site = "Bluesky"; info.webpage_url = in; info.author = handle; info.thumbnail = media["thumbnail"].str();
                    info.formats = HLSEngine::extract_formats(client, pl);
                    return info;
                }
            }
        }

        // 7. Bilibili
        if (strutil::host_matches(u, {"bilibili.com", "b23.tv"})) {
            auto pr = client.fetch(in);
            ParsedURL fin = ParsedURL::parse(pr.final_url.empty() ? in : pr.final_url);
            auto bv = fin.path.find("BV");
            if (bv != std::string::npos && bv + 12 <= fin.path.size()) {
                std::string bvid = fin.path.substr(bv, 12);
                std::map<std::string, std::string> bh = {{"Referer", "https://www.bilibili.com/"}};
                Json v = Json::parse(client.fetch("https://api.bilibili.com/x/web-interface/view?bvid=" + bvid, "GET", bh).text())["data"];
                int64_t cid = v["cid"].i64();
                Json pd = Json::parse(client.fetch("https://api.bilibili.com/x/player/playurl?bvid=" + bvid + "&cid=" + std::to_string(cid) + "&qn=120&fnval=4048&fourk=1", "GET", bh).text())["data"];
                MediaInfo info; info.id = bvid; info.title = v["title"].str(bvid); info.site = "Bilibili"; info.webpage_url = fin.origin() + fin.path_and_query;
                info.author = v["owner"]["name"].str(); info.duration = v["duration"].dbl(); info.thumbnail = v["pic"].str();
                for (const auto& vf : pd["dash"]["video"].a) {
                    MediaFormat f; f.id = "v-" + std::to_string(vf["id"].i64()); f.url = vf["baseUrl"].str(vf["base_url"].str()); f.ext = "mp4";
                    f.vcodec = vf["codecs"].str("avc1"); f.acodec = "none"; f.width = (int)vf["width"].i64(); f.height = (int)vf["height"].i64(); f.bitrate = vf["bandwidth"].i64(); f.headers = bh;
                    if (!f.url.empty()) info.formats.push_back(std::move(f));
                }
                for (const auto& af : pd["dash"]["audio"].a) {
                    MediaFormat f; f.id = "a-" + std::to_string(af["id"].i64()); f.url = af["baseUrl"].str(af["base_url"].str()); f.ext = "m4a";
                    f.vcodec = "none"; f.acodec = "mp4a.40.2"; f.bitrate = af["bandwidth"].i64(); f.headers = bh;
                    if (!f.url.empty()) info.formats.push_back(std::move(f));
                }
                if (!info.formats.empty()) return info;
            }
        }

        // 8. Twitch & Kick & Streamable & Dailymotion & Internet Archive
        if (strutil::host_matches(u, {"streamable.com"})) {
            std::string code = u.path.substr(u.path.rfind('/') + 1);
            Json obj = Json::parse(client.fetch("https://api.streamable.com/videos/" + code).text());
            if (obj["files"].is_obj()) {
                MediaInfo info; info.id = code; info.title = obj["title"].str("Streamable " + code); info.site = "Streamable"; info.webpage_url = in; info.duration = obj["duration"].dbl();
                for (const auto& [k, fv] : obj["files"].o) {
                    std::string fu = fv["url"].str();
                    if (fu.rfind("//", 0) == 0) fu = "https:" + fu;
                    if (!fu.empty()) {
                        MediaFormat f; f.id = k; f.url = fu; f.ext = "mp4"; f.vcodec = "avc1"; f.acodec = "mp4a"; f.height = (int)fv["height"].i64(); f.filesize = fv["size"].i64();
                        info.formats.push_back(f);
                    }
                }
                if (!info.formats.empty()) return info;
            }
        }
        if (strutil::host_matches(u, {"dailymotion.com", "dai.ly"})) {
            std::string vid = (u.host == "dai.ly") ? u.path.substr(1) : (u.path.find("/video/") != std::string::npos ? u.path.substr(u.path.find("/video/") + 7) : "");
            if (auto sl = vid.find('/'); sl != std::string::npos) vid.resize(sl);
            if (!vid.empty()) {
                Json md = Json::parse(client.fetch("https://www.dailymotion.com/player/metadata/video/" + vid).text());
                std::string m3u8 = md["qualities"]["auto"].at(0)["url"].str();
                if (!m3u8.empty()) {
                    MediaInfo info; info.id = vid; info.title = md["title"].str(vid); info.site = "Dailymotion"; info.webpage_url = in; info.duration = md["duration"].dbl();
                    info.formats = HLSEngine::extract_formats(client, m3u8);
                    return info;
                }
            }
        }
        if (strutil::host_matches(u, {"archive.org"})) {
            for (const char* pfx : {"/details/", "/download/", "/embed/"}) {
                if (u.path.rfind(pfx, 0) == 0) {
                    std::string iid = u.path.substr(std::strlen(pfx));
                    if (auto sl = iid.find('/'); sl != std::string::npos) iid.resize(sl);
                    Json mr = Json::parse(client.fetch("https://archive.org/metadata/" + iid).text());
                    if (mr["files"].is_arr()) {
                        MediaInfo info; info.id = iid; info.title = mr["metadata"]["title"].str(iid); info.site = "Internet Archive"; info.webpage_url = in;
                        for (const auto& f : mr["files"].a) {
                            std::string fn = f["name"].str();
                            auto d = fn.rfind('.');
                            std::string e = d != std::string::npos ? strutil::to_lower(fn.substr(d + 1)) : "";
                            if (e == "mp4" || e == "m4a" || e == "mp3" || e == "webm" || e == "flac") {
                                MediaFormat mf; mf.id = fn; mf.url = "https://archive.org/download/" + iid + "/" + url_encode(fn);
                                mf.ext = e; mf.vcodec = (e == "mp4" || e == "webm") ? "avc1" : "none"; mf.acodec = e == "mp3" ? "mp3" : "mp4a";
                                mf.filesize = f["size"].i64();
                                info.formats.push_back(std::move(mf));
                            }
                        }
                        if (!info.formats.empty()) return info;
                    }
                }
            }
        }
        if (strutil::host_matches(u, {"bandcamp.com"})) {
            auto r = client.fetch(in);
            std::string html = r.text();
            auto dt = html.find("data-tralbum=\"");
            if (dt != std::string::npos) {
                auto eq = html.find('"', dt + 14);
                Json tr = Json::parse(strutil::decode_html(html.substr(dt + 14, eq - (dt + 14))));
                if (tr["trackinfo"].is_arr() && !tr["trackinfo"].a.empty()) {
                    const auto& t0 = tr["trackinfo"].at(0);
                    std::string mp3 = t0["file"]["mp3-128"].str();
                    if (!mp3.empty()) {
                        if (mp3.rfind("//", 0) == 0) mp3 = "https:" + mp3;
                        MediaInfo info; info.id = std::to_string(t0["id"].i64()); info.title = t0["title"].str("Bandcamp"); info.site = "Bandcamp";
                        info.webpage_url = in; info.author = tr["artist"].str(); info.duration = t0["duration"].dbl();
                        MediaFormat f; f.id = "mp3-128"; f.url = mp3; f.ext = "mp3"; f.vcodec = "none"; f.acodec = "mp3"; f.bitrate = 128000;
                        info.formats.push_back(f);
                        return info;
                    }
                }
            }
        }

        // All remaining named sites route through specialized headers + GenericExtractor
        if (BitChuteExtractor::matches(u)) {
            return BitChuteExtractor::extract(u, client);
        }
        if (SubstackExtractor::matches(u)) {
            return SubstackExtractor::extract(u, in, client);
        }
        if (strutil::host_matches(u, {"rumble.com"})) {
            return RumbleExtractor::extract(u, in, client);
        }
        std::string site_label;
        const std::pair<const char*, const char*> domain_map[] = {
            {"tiktok.com","TikTok"}, {"instagram.com","Instagram"}, {"facebook.com","Facebook"}, {"fb.watch","Facebook"},
            {"threads.net","Threads"}, {"threads.com","Threads"}, {"mixcloud.com","Mixcloud"},
            {"odysee.com","Odysee"}, {"imgur.com","Imgur"}, {"tumblr.com","Tumblr"}, {"pinterest.com","Pinterest"},
            {"loom.com","Loom"}, {"ted.com","TED"}, {"vk.com","VK"}, {"vkvideo.ru","VK"}, {"douyin.com","Douyin"},
            {"kuaishou.com","Kuaishou"}, {"weibo.com","Weibo"}, {"xiaohongshu.com","Xiaohongshu"}, {"xhslink.com","Xiaohongshu"},
            {"github.com","GitHub"}, {"coub.com","Coub"}, {"9gag.com","9GAG"}, {"twitch.tv","Twitch"}, {"kick.com","Kick"}
        };
        for (auto [dom, lbl] : domain_map) {
            if (strutil::host_matches(u, {dom})) { site_label = lbl; break; }
        }
        return GenericExtractor::extract(u, in, client, site_label);
    }
};

} // namespace ubit
