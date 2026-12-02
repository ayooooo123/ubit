#include <cassert>
#include <iostream>
#include <vector>

#include "../src/engine.hpp"

int main() {
    using namespace ubit;

    MediaFormat dubbed;
    dubbed.id = "140";
    dubbed.url = "https://cdn.example/es-dub.m4a";
    dubbed.ext = "m4a";
    dubbed.vcodec = "none";
    dubbed.acodec = "mp4a.40.2";
    dubbed.bitrate = 160000;
    dubbed.language = "es";
    dubbed.audio_track_id = "es.3";
    dubbed.audio_track_name = "Spanish (auto-dubbed)";
    dubbed.audio_is_default = false;
    dubbed.is_original = false;

    MediaFormat orig;
    orig.id = "140";
    orig.url = "https://cdn.example/en-orig.m4a";
    orig.ext = "m4a";
    orig.vcodec = "none";
    orig.acodec = "mp4a.40.2";
    orig.bitrate = 128000;
    orig.language = "en";
    orig.audio_track_id = "en.4";
    orig.audio_track_name = "English original";
    orig.audio_is_default = true;
    orig.is_original = true;
    orig.index_range = {100, 900};

    MediaFormat video;
    video.id = "137";
    video.url = "https://cdn.example/1080p.mp4";
    video.ext = "mp4";
    video.vcodec = "avc1.640028";
    video.acodec = "none";
    video.height = 1080;
    video.bitrate = 3000000;

    // 1. JSON serialization exposes audioIsDefault, isOriginal, audioTrack, language, indexRange.
    Json j_orig = orig.to_json();
    assert(j_orig["audioIsDefault"].boolean() == true);
    assert(j_orig["isOriginal"].boolean() == true);
    assert(j_orig["language"].str() == "en");
    assert(j_orig["audioTrack"]["id"].str() == "en.4");
    assert(j_orig["audioTrack"]["displayName"].str() == "English original");
    assert(j_orig["audioTrack"]["audioIsDefault"].boolean() == true);
    assert(j_orig["indexRange"]["start"].i64() == 100);
    assert(j_orig["indexRange"]["end"].i64() == 900);

    Json j_dub = dubbed.to_json();
    assert(j_dub["audioIsDefault"].boolean() == false);
    assert(!j_dub.has("isOriginal"));

    // 2. pick_best_audio prefers default/original over higher-bitrate auto-dubbed.
    std::vector<MediaFormat> fmts = {video, dubbed, orig};
    const MediaFormat* best = pick_best_audio(fmts, true, false);
    assert(best != nullptr);
    assert(best->url == orig.url);

    // 3. Explicit `-f 137+140` also picks original track when multiple itag 140 tracks exist.
    DownloadOpts opts;
    opts.format_selector = "137+140";
    SelectedPair sel = select_formats(fmts, opts);
    assert(sel.video && sel.video->id == "137");
    assert(sel.audio && sel.audio->url == orig.url);

    // Reverse order check (dubbed after orig).
    std::vector<MediaFormat> fmts_rev = {video, orig, dubbed};
    SelectedPair sel_rev = select_formats(fmts_rev, opts);
    assert(sel_rev.audio && sel_rev.audio->url == orig.url);

    std::cout << "audio_select_test: PASS\n";
    return 0;
}
