#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <optional>
#include <string>
#include <unistd.h>
#include <vector>

#include "../src/mux.hpp"

using namespace ubit;

namespace {

std::vector<uint8_t> hex_bytes(const std::string& hex) {
    std::vector<uint8_t> out;
    out.reserve(hex.size() / 2);
    for (size_t i = 0; i + 1 < hex.size(); i += 2) {
        out.push_back((uint8_t)std::stoul(hex.substr(i, 2), nullptr, 16));
    }
    return out;
}

const std::vector<uint8_t> kSPS = hex_bytes("6764000aacd9447b0110000003001000000303c0f1225960");
const std::vector<uint8_t> kPPS = hex_bytes("68ebe3cb22c0");
const std::vector<uint8_t> kAUD = {0x09, 0xf0};

std::vector<uint8_t> make_slice(bool is_idr, bool first_mb_zero, uint8_t tag, size_t body_len) {
    std::vector<uint8_t> out;
    out.reserve(2 + body_len);
    out.push_back(is_idr ? 0x65 : 0x41);
    out.push_back(first_mb_zero ? 0x88 : 0x48);
    for (size_t i = 0; i < body_len; ++i) {
        out.push_back((uint8_t)(0x11 + (((size_t)tag * 17 + i * 7) % 0xe0)));
    }
    return out;
}

std::vector<uint8_t> annexb4(const std::vector<uint8_t>& nalu) {
    std::vector<uint8_t> out = {0x00, 0x00, 0x00, 0x01};
    out.insert(out.end(), nalu.begin(), nalu.end());
    return out;
}

std::vector<uint8_t> annexb3(const std::vector<uint8_t>& nalu) {
    std::vector<uint8_t> out = {0x00, 0x00, 0x01};
    out.insert(out.end(), nalu.begin(), nalu.end());
    return out;
}

std::vector<uint8_t> concat(std::initializer_list<std::vector<uint8_t>> parts) {
    std::vector<uint8_t> out;
    for (const auto& p : parts) out.insert(out.end(), p.begin(), p.end());
    return out;
}

std::vector<uint8_t> slice_vec(const std::vector<uint8_t>& v, size_t a, size_t b) {
    return std::vector<uint8_t>(v.begin() + (ptrdiff_t)a, v.begin() + (ptrdiff_t)b);
}

std::vector<uint8_t> avcc(const std::vector<std::vector<uint8_t>>& nalus) {
    BinBuf buf;
    for (const auto& n : nalus) {
        buf.u32((uint32_t)n.size());
        buf.bytes(n);
    }
    return buf.d;
}

void append_pts(std::vector<uint8_t>& out, int64_t t, uint8_t prefix) {
    out.push_back((uint8_t)(prefix | (((t >> 30) & 0x07) << 1) | 0x01));
    out.push_back((uint8_t)((t >> 22) & 0xff));
    out.push_back((uint8_t)((((t >> 15) & 0x7f) << 1) | 0x01));
    out.push_back((uint8_t)((t >> 7) & 0xff));
    out.push_back((uint8_t)(((t & 0x7f) << 1) | 0x01));
}

std::vector<uint8_t> make_pes(const std::vector<uint8_t>& es, std::optional<int64_t> pts, std::optional<int64_t> dts) {
    std::vector<uint8_t> out = {0x00, 0x00, 0x01, 0xe0, 0x00, 0x00, 0x80};
    if (pts.has_value()) {
        if (dts.has_value() && *dts != *pts) {
            out.push_back(0xc0);
            out.push_back(0x0a);
            append_pts(out, *pts, 0x30);
            append_pts(out, *dts, 0x10);
        } else {
            out.push_back(0x80);
            out.push_back(0x05);
            append_pts(out, *pts, 0x20);
        }
    } else {
        out.push_back(0x00);
        out.push_back(0x00);
    }
    out.insert(out.end(), es.begin(), es.end());
    return out;
}

std::vector<uint8_t> make_pat_packet() {
    std::vector<uint8_t> pkt = {
        0x47, 0x40, 0x00, 0x10,
        0x00,
        0x00, 0xb0, 0x0d,
        0x00, 0x01, 0xc1, 0x00, 0x00,
        0x00, 0x01, 0xf0, 0x00, // program 1 -> PMT PID 0x1000
        0x00, 0x00, 0x00, 0x00,
    };
    pkt.resize(188, 0xff);
    return pkt;
}

std::vector<uint8_t> make_pmt_packet() {
    std::vector<uint8_t> pkt = {
        0x47, 0x50, 0x00, 0x10, // PUSI=1, PID=0x1000
        0x00,
        0x02, 0xb0, 0x12,
        0x00, 0x01, 0xc1, 0x00, 0x00,
        0xe1, 0x00,             // PCR PID 0x100
        0xf0, 0x00,
        0x1b, 0xe1, 0x00, 0xf0, 0x00, // H.264 on PID 0x100
        0x00, 0x00, 0x00, 0x00,
    };
    pkt.resize(188, 0xff);
    return pkt;
}

std::vector<uint8_t> build_ts(const std::vector<std::vector<uint8_t>>& pes_list) {
    std::vector<uint8_t> ts;
    auto pat = make_pat_packet();
    auto pmt = make_pmt_packet();
    ts.insert(ts.end(), pat.begin(), pat.end());
    ts.insert(ts.end(), pmt.begin(), pmt.end());
    uint8_t cc = 0;
    for (const auto& pes : pes_list) {
        size_t off = 0;
        bool first = true;
        while (off < pes.size()) {
            size_t rem = pes.size() - off;
            std::vector<uint8_t> pkt;
            pkt.reserve(188);
            uint8_t b1 = (uint8_t)((first ? 0x40 : 0x00) | 0x01); // PID 0x100 high
            uint8_t b2 = 0x00;
            if (rem >= 184) {
                pkt.push_back(0x47); pkt.push_back(b1); pkt.push_back(b2); pkt.push_back((uint8_t)(0x10 | (cc & 0x0f)));
                pkt.insert(pkt.end(), pes.begin() + (ptrdiff_t)off, pes.begin() + (ptrdiff_t)(off + 184));
                off += 184;
            } else {
                size_t pad = 184 - rem;
                size_t af_len = pad - 1;
                pkt.push_back(0x47); pkt.push_back(b1); pkt.push_back(b2); pkt.push_back((uint8_t)(0x30 | (cc & 0x0f)));
                pkt.push_back((uint8_t)af_len);
                if (af_len >= 1) {
                    pkt.push_back(0x00);
                    for (size_t k = 1; k < af_len; ++k) pkt.push_back(0xff);
                }
                pkt.insert(pkt.end(), pes.begin() + (ptrdiff_t)off, pes.end());
                off = pes.size();
            }
            ts.insert(ts.end(), pkt.begin(), pkt.end());
            cc = (uint8_t)((cc + 1) & 0x0f);
            first = false;
        }
    }
    return ts;
}

std::vector<MP4Track> demux_temp_ts(const std::vector<uint8_t>& ts, const std::string& name) {
    fs::path p = fs::temp_directory_path() / ("ubit-ts-cpp-" + name + "-" + std::to_string(::getpid()) + ".ts");
    {
        std::ofstream out(p, std::ios::binary);
        out.write((const char*)ts.data(), (std::streamsize)ts.size());
    }
    auto tracks = TSDemuxer::demux(p);
    std::error_code ec;
    fs::remove(p, ec);
    return tracks;
}

const MP4Track* find_video(const std::vector<MP4Track>& tracks) {
    for (const auto& t : tracks) if (t.kind == "vide") return &t;
    return nullptr;
}

std::string check_dims(const MP4Track& vt) {
    if (vt.width != 64 || vt.height != 48) {
        return "expected dimensions 64x48, got " + std::to_string(vt.width) + "x" + std::to_string(vt.height);
    }
    return "";
}

std::string test_case_a() {
    auto s1 = make_slice(true, true, 1, 220);
    auto s2 = make_slice(false, true, 2, 120);
    auto s3 = make_slice(false, true, 3, 130);
    auto s4 = make_slice(false, true, 4, 140);
    auto s5 = make_slice(false, true, 5, 150);

    auto au1 = concat({annexb4(kAUD), annexb4(kSPS), annexb4(kPPS), annexb3(s1)});
    auto au2 = concat({annexb4(kAUD), annexb3(s2)});
    auto au3 = concat({annexb4(kAUD), annexb3(s3)});
    auto au4 = concat({annexb4(kAUD), annexb3(s4)});
    auto au5 = concat({annexb4(kAUD), annexb3(s5)});

    size_t cut1a = au1.size() - 170;
    size_t cut1b = au1.size() - 80;
    size_t cut2 = au2.size() - 60;
    size_t cut3 = au3.size() - 65;
    size_t cut4 = au4.size() - 70;

    auto pes1 = make_pes(slice_vec(au1, 0, cut1a), 96000, 90000);
    auto pes2 = make_pes(slice_vec(au1, cut1a, cut1b), std::nullopt, std::nullopt);
    auto pes3 = make_pes(concat({slice_vec(au1, cut1b, au1.size()), slice_vec(au2, 0, cut2)}), 105000, 93000);
    auto pes4 = make_pes(concat({slice_vec(au2, cut2, au2.size()), slice_vec(au3, 0, cut3)}), 99000, 96000);
    auto pes5 = make_pes(concat({slice_vec(au3, cut3, au3.size()), slice_vec(au4, 0, cut4)}), 102000, 99000);
    auto pes6 = make_pes(concat({slice_vec(au4, cut4, au4.size()), au5}), 108000, 102000);

    auto tracks = demux_temp_ts(build_ts({pes1, pes2, pes3, pes4, pes5, pes6}), "caseA");
    const MP4Track* vt = find_video(tracks);
    if (!vt) return "no video track";
    if (vt->samples.size() != 5) return "expected 5 samples, got " + std::to_string(vt->samples.size());

    std::vector<std::vector<uint8_t>> expected_slices = {s1, s2, s3, s4, s5};
    int32_t expected_cts[5] = {6000, 12000, 3000, 3000, 6000};
    uint32_t expected_dur[5] = {3000, 3000, 3000, 3000, 3000};
    bool expected_sync[5] = {true, false, false, false, false};

    for (size_t i = 0; i < 5; ++i) {
        auto exp_data = avcc({expected_slices[i]});
        const auto& got = vt->samples[i];
        if (got.inline_data != exp_data) {
            return "sample " + std::to_string(i) + " payload mismatch: expected " +
                   std::to_string(exp_data.size()) + "B, got " + std::to_string(got.inline_data.size()) + "B";
        }
        if (got.size != exp_data.size()) return "sample " + std::to_string(i) + " size mismatch";
        if (got.is_sync != expected_sync[i]) return "sample " + std::to_string(i) + " sync mismatch";
        if (got.duration != expected_dur[i]) return "sample " + std::to_string(i) + " duration mismatch";
        if (got.cts_offset != expected_cts[i]) return "sample " + std::to_string(i) + " cts mismatch";
    }
    if (auto e = check_dims(*vt); !e.empty()) return e;
    return "";
}

std::string test_case_b() {
    auto s1 = make_slice(true, true, 11, 90);
    auto s2 = make_slice(false, true, 12, 80);
    auto s3 = make_slice(false, true, 13, 70);

    auto pes1 = make_pes(concat({annexb4(kSPS), annexb4(kPPS), annexb4(s1)}), 90000, 90000);
    auto pes2 = make_pes(annexb4(s2), 93000, 93000);
    auto pes3 = make_pes(annexb4(s3), 96000, 96000);

    auto tracks = demux_temp_ts(build_ts({pes1, pes2, pes3}), "caseB");
    const MP4Track* vt = find_video(tracks);
    if (!vt) return "no video track";
    if (vt->samples.size() != 3) return "expected 3 samples, got " + std::to_string(vt->samples.size());

    std::vector<std::vector<uint8_t>> expected_slices = {s1, s2, s3};
    for (size_t i = 0; i < 3; ++i) {
        auto exp_data = avcc({expected_slices[i]});
        const auto& got = vt->samples[i];
        if (got.inline_data != exp_data) return "sample " + std::to_string(i) + " payload mismatch";
        if (got.is_sync != (i == 0)) return "sample " + std::to_string(i) + " sync mismatch";
        if (got.duration != 3000) return "sample " + std::to_string(i) + " duration mismatch";
        if (got.cts_offset != 0) return "sample " + std::to_string(i) + " cts mismatch";
    }
    if (auto e = check_dims(*vt); !e.empty()) return e;
    return "";
}

std::string test_case_c() {
    auto s1a = make_slice(true, true, 21, 60);
    auto s1b = make_slice(true, false, 22, 55);
    auto s2a = make_slice(false, true, 23, 50);
    auto s2b = make_slice(false, false, 24, 45);

    auto pes1 = make_pes(concat({annexb4(kSPS), annexb4(kPPS), annexb4(s1a), annexb3(s1b)}), 90000, 90000);
    auto pes2 = make_pes(concat({annexb4(s2a), annexb3(s2b)}), 93000, 93000);

    auto tracks = demux_temp_ts(build_ts({pes1, pes2}), "caseC");
    const MP4Track* vt = find_video(tracks);
    if (!vt) return "no video track";
    if (vt->samples.size() != 2) return "expected 2 samples, got " + std::to_string(vt->samples.size());

    if (vt->samples[0].inline_data != avcc({s1a, s1b})) return "sample 0 payload mismatch";
    if (!vt->samples[0].is_sync) return "sample 0 should be sync";
    if (vt->samples[0].duration != 3000) return "sample 0 duration mismatch";
    if (vt->samples[1].inline_data != avcc({s2a, s2b})) return "sample 1 payload mismatch";
    if (vt->samples[1].is_sync) return "sample 1 should not be sync";
    if (vt->samples[1].duration != 3000) return "sample 1 duration mismatch";
    if (auto e = check_dims(*vt); !e.empty()) return e;
    return "";
}

std::string test_case_d() {
    auto s1 = make_slice(true, true, 31, 70);
    auto s2 = make_slice(false, true, 32, 65);
    auto pes = make_pes(
        concat({annexb4(kAUD), annexb4(kSPS), annexb4(kPPS), annexb3(s1), annexb4(kAUD), annexb3(s2)}),
        96000, 90000
    );
    auto tracks1 = demux_temp_ts(build_ts({pes}), "caseD1");
    const MP4Track* vt1 = find_video(tracks1);
    if (!vt1) return "D1: no video track";
    if (vt1->samples.size() != 2) return "D1: expected 2 samples, got " + std::to_string(vt1->samples.size());
    if (vt1->samples[0].inline_data != avcc({s1})) return "D1: sample 0 payload mismatch";
    if (vt1->samples[1].inline_data != avcc({s2})) return "D1: sample 1 payload mismatch";
    if (!vt1->samples[0].is_sync || vt1->samples[1].is_sync) return "D1: sync flags mismatch";
    if (vt1->samples[0].duration != 3003) return "D1: sample 0 duration expected 3003, got " + std::to_string(vt1->samples[0].duration);
    if (vt1->samples[1].duration != 3000) return "D1: sample 1 duration expected 3000, got " + std::to_string(vt1->samples[1].duration);
    if (vt1->samples[0].cts_offset != 6000 || vt1->samples[1].cts_offset != 6000) return "D1: cts mismatch";
    if (auto e = check_dims(*vt1); !e.empty()) return "D1: " + e;

    auto s3 = make_slice(false, true, 33, 60);
    auto pes_a = make_pes(concat({annexb4(kSPS), annexb4(kPPS), annexb4(s1)}), 90000, 90000);
    auto pes_b = make_pes(concat({annexb4(s2), annexb4(s3)}), 96000, 93000);
    auto tracks2 = demux_temp_ts(build_ts({pes_a, pes_b}), "caseD2");
    const MP4Track* vt2 = find_video(tracks2);
    if (!vt2) return "D2: no video track";
    if (vt2->samples.size() != 3) return "D2: expected 3 samples, got " + std::to_string(vt2->samples.size());
    if (vt2->samples[0].inline_data != avcc({s1})) return "D2: sample 0 payload mismatch";
    if (vt2->samples[1].inline_data != avcc({s2})) return "D2: sample 1 payload mismatch";
    if (vt2->samples[2].inline_data != avcc({s3})) return "D2: sample 2 payload mismatch";
    if (vt2->samples[0].duration != 3000 || vt2->samples[1].duration != 3000 || vt2->samples[2].duration != 3000)
        return "D2: durations mismatch";
    if (vt2->samples[0].cts_offset != 0 || vt2->samples[1].cts_offset != 3000 || vt2->samples[2].cts_offset != 3000)
        return "D2: cts mismatch";
    if (auto e = check_dims(*vt2); !e.empty()) return "D2: " + e;
    return "";
}

} // namespace

int main() {
    int failures = 0;
    auto run = [&](const char* name, std::string (*fn)()) {
        std::string err = fn();
        if (!err.empty()) {
            std::cerr << "FAIL [" << name << "]: " << err << "\n";
            ++failures;
        } else {
            std::cout << "PASS [" << name << "]\n";
        }
    };
    run("Case A (misaligned like Mux)", test_case_a);
    run("Case B (aligned without AUD)", test_case_b);
    run("Case C (two slices in one picture)", test_case_c);
    run("Case D (two AUs in one PES)", test_case_d);
    if (failures > 0) {
        std::cerr << "ts demux cpp tests: " << failures << " FAILED\n";
        return 1;
    }
    std::cout << "ts demux cpp tests: PASS\n";
    return 0;
}
