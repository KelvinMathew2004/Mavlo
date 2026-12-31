#include <stdbool.h>
/* Exercise the exact libmpv built for Mavlo without requiring a display or AVR. */
#include <mpv/client.h>
#include <mpv/render.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static void check(int condition, const char *message) {
    if (!condition) { fprintf(stderr, "FAIL: %s\n", message); exit(1); }
}

static void ok(int result, const char *operation) {
    if (result < 0) {
        fprintf(stderr, "%s: %s\n", operation, mpv_error_string(result));
        exit(1);
    }
}

static double now(void) {
    struct timespec time;
    clock_gettime(CLOCK_MONOTONIC, &time);
    return time.tv_sec + time.tv_nsec / 1e9;
}

static double number(mpv_handle *player, const char *name) {
    double value = NAN;
    mpv_get_property(player, name, MPV_FORMAT_DOUBLE, &value);
    return value;
}

static int text_is(mpv_handle *player, const char *name, const char *expected) {
    char *value = mpv_get_property_string(player, name);
    int matches = value && !strcmp(value, expected);
    mpv_free(value);
    return matches;
}

static void command(mpv_handle *player, const char **args) {
    ok(mpv_command(player, args), args[0]);
}

static void wait_until(mpv_handle *player, const char *name, double expected, double tolerance) {
    double deadline = now() + 5;
    while (now() < deadline) {
        if (fabs(number(player, name) - expected) <= tolerance) return;
        mpv_wait_event(player, 0.02);
    }
    fprintf(stderr, "%s expected %.3f, got %.3f\n", name, expected, number(player, name));
    exit(1);
}

static void wait_text(mpv_handle *player, const char *name, const char *expected) {
    double deadline = now() + 5;
    while (now() < deadline) {
        if (text_is(player, name, expected)) return;
        mpv_wait_event(player, 0.02);
    }
    char *actual = mpv_get_property_string(player, name);
    fprintf(stderr, "%s expected %s, got %s\n", name, expected, actual ?: "unavailable");
    mpv_free(actual);
    exit(1);
}

static void load(mpv_handle *player, const char *path) {
    command(player, (const char *[]){"loadfile", path, "replace", NULL});
    double deadline = now() + 10;
    while (now() < deadline) {
        mpv_event *event = mpv_wait_event(player, 0.05);
        if (event->event_id == MPV_EVENT_FILE_LOADED) return;
        if (event->event_id == MPV_EVENT_END_FILE) {
            mpv_event_end_file *end = event->data;
            if (end->reason == MPV_END_FILE_REASON_ERROR) ok(end->error, "load fixture");
        }
    }
    check(0, "file loaded event");
}

static void test_scene_crop(const char *path, const char *map)
{
    mpv_handle *player = mpv_create();
    check(player != NULL, "mpv allocation");
    ok(mpv_set_option_string(player, "config", "no"), "disable config");
    ok(mpv_set_option_string(player, "vo", "null"), "null video output");
    ok(mpv_set_option_string(player, "audio", "no"), "disable audio");
    ok(mpv_set_option_string(player, "pause", "yes"), "pause");
    ok(mpv_set_option_string(player, "keep-open", "yes"), "keep file open");
    ok(mpv_set_option_string(player, "mavlo-auto-crop", "yes"), "enable scene crop");
    if (map) {
        ok(mpv_set_option_string(player, "mavlo-crop-map", map), "load scene crop map");
    } else {
        ok(mpv_set_option_string(player, "vf",
            "@mavlo-letterbox:lavfi=[cropdetect@mavlo=limit=0.094:round=2:skip=0:reset=1]"),
            "enable per-frame crop detection");
    }
    ok(mpv_initialize(player), "init");
    load(player, path);

    const double starts[] = {0, 1, 2, 0, 1, 0.958};
    const int widths[] = {480, 640, 640, 480, 640, 480};
    const int heights[] = {360, 272, 360, 360, 272, 360};
    for (int i = 0; i < 6; i++) {
        char time[32];
        snprintf(time, sizeof(time), "%.3f", starts[i]);
        command(player, (const char *[]){"seek", time, "absolute+exact", NULL});
        wait_until(player, "time-pos", starts[i], 0.004);
        wait_until(player, "video-out-params/crop-w", widths[i], 0.01);
        wait_until(player, "video-out-params/crop-h", heights[i], 0.01);
    }
    command(player, (const char *[]){"frame-step", NULL});
    wait_until(player, "time-pos", 1, 0.004);
    wait_until(player, "video-out-params/crop-w", 640, 0.01);
    wait_until(player, "video-out-params/crop-h", 272, 0.01);
    if (map) {
        // Ignore noisy edges during playback, but honor the exact crop on seek.
        for (int i = 1; i <= 9; i++) {
            command(player, (const char *[]){"frame-step", NULL});
            wait_until(player, "time-pos", 1 + i / 24.0, 0.004);
            wait_until(player, "video-out-params/crop-h", 272, 0.01);
        }
        command(player, (const char *[]){"seek", "1.25", "absolute+exact", NULL});
        wait_until(player, "time-pos", 1.25, 0.004);
        wait_until(player, "video-out-params/crop-h", 274, 0.01);
        printf("PASS: thick matte edge noise suppressed during playback and reset on seek\n");
    }
    printf("PASS: %s crop changes on the first frame after a cut or seek\n", map ? "cached" : "live");
    mpv_terminate_destroy(player);
}

static void verify_ramp_frame(mpv_handle *player, mpv_render_context *render,
                              mpv_render_param *target, const unsigned char *pixels, int frame)
{
    double deadline = now() + 5;
    double pts = frame / 25.0;
    while (now() < deadline) {
        if (mpv_render_context_update(render) & MPV_RENDER_UPDATE_FRAME) {
            mpv_render_frame_info info;
            ok(mpv_render_context_get_info(render, (mpv_render_param){MPV_RENDER_PARAM_NEXT_FRAME_INFO, &info}),
               "read next frame flags");
            ok(mpv_render_context_render(render, target), "render crop ramp frame");
            if ((info.flags & MPV_RENDER_FRAME_INFO_PRESENT) &&
                !(info.flags & (MPV_RENDER_FRAME_INFO_REDRAW | MPV_RENDER_FRAME_INFO_REPEAT)) &&
                fabs(number(player, "time-pos") - pts) < 0.001)
                break;
        }
        usleep(2000);
    }
    check(now() < deadline, "rendered expected crop ramp timestamp");
    int x = frame < 12 ? 16 - 2 * (frame > 3 ? frame - 3 : 0) : 0;
    int y = frame >= 12 ? 112 - 8 * (frame > 15 ? frame - 15 : 0) : 0;
    if (frame == 11) x = 1;
    if (frame == 31) y = 1;
    if (frame >= 34) {
        y = frame < 44 ? 12 + frame - 34 : 18 - (frame - 44);
        if (y > 18) y = 18;
        if (y < 12) y = 12;
    }
    if (y < 0) y = 0;
    int width = 640 - 2 * x;
    int height = 360 - 2 * y;
    wait_until(player, "video-out-params/crop-w", width, 0.01);
    wait_until(player, "video-out-params/crop-h", height, 0.01);
    // A square target distinguishes the actual fitted crop from a coded
    // frame with baked-in bars. The scaler can round by a pixel or two.
    int expectedTop = (640 - (int)(640.0 * height / width)) / 2;
    if (frame == 51) expectedTop += 60 - y; // Dark picture remains inside the crop.
    int left = 0, top = 0;
    while (left < 320 && pixels[(320 * 640 + left) * 4] < 100) left++;
    while (top < 320 && pixels[(top * 640 + 320) * 4] < 100) top++;
    if (left > 2 || abs(top - expectedTop) > 2) {
        fprintf(stderr, "frame %d margins expected (0,%d), got (%d,%d)\n",
                frame, expectedTop, left, top);
        exit(1);
    }
}

static void test_crop_ramp(const char *path, const char *map)
{
    mpv_handle *player = mpv_create();
    check(player != NULL, "mpv allocation");
    ok(mpv_set_option_string(player, "config", "no"), "disable config");
    ok(mpv_set_option_string(player, "vo", "libmpv"), "embedded video output");
    ok(mpv_set_option_string(player, "audio", "no"), "disable audio");
    ok(mpv_set_option_string(player, "pause", "yes"), "pause");
    ok(mpv_set_option_string(player, "keep-open", "yes"), "keep file open");
    ok(mpv_set_option_string(player, "osd-level", "0"), "hide OSD");
    ok(mpv_set_option_string(player, "mavlo-auto-crop", "yes"), "enable scene crop");
    ok(mpv_set_option_string(player, "mavlo-verify-crop", "yes"), "verify displayed edges");
    if (map) {
        ok(mpv_set_option_string(player, "mavlo-crop-map", map), "load crop ramp map");
    } else {
        ok(mpv_set_option_string(player, "vf",
            "@mavlo-letterbox:lavfi=[cropdetect@mavlo=limit=0.094:round=2:skip=0:reset=1]"),
            "enable per-frame crop detection");
    }
    ok(mpv_initialize(player), "init");
    ok(mpv_request_log_messages(player, "info"), "track video output configuration");
    mpv_render_context *render;
    ok(mpv_render_context_create(&render, player, (mpv_render_param[]){
        {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_SW}, {0}
    }), "create offscreen renderer");
    int size[] = {640, 640};
    size_t stride = 640 * 4;
    unsigned char *pixels = aligned_alloc(64, stride * 640);
    check(pixels != NULL, "allocate framebuffer");
    mpv_render_param target[] = {
        {MPV_RENDER_PARAM_SW_SIZE, size}, {MPV_RENDER_PARAM_SW_FORMAT, "rgb0"},
        {MPV_RENDER_PARAM_SW_STRIDE, &stride}, {MPV_RENDER_PARAM_SW_POINTER, pixels}, {0}
    };
    load(player, path);
    for (int frame = 0; frame < 56; frame++) {
        if (frame > 0) command(player, (const char *[]){"frame-step", NULL});
        verify_ramp_frame(player, render, target, pixels, frame);
    }
    command(player, (const char *[]){"seek", "1.48", "absolute+exact", NULL});
    verify_ramp_frame(player, render, target, pixels, 37);
    command(player, (const char *[]){"seek", "0.80", "absolute+exact", NULL});
    verify_ramp_frame(player, render, target, pixels, 20);
    command(player, (const char *[]){"seek", "0.44", "absolute+exact", NULL});
    verify_ramp_frame(player, render, target, pixels, 11);

    int reconfigs = 0;
    for (mpv_event *event = mpv_wait_event(player, 0); event->event_id != MPV_EVENT_NONE;
         event = mpv_wait_event(player, 0)) {
        if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *message = event->data;
            if (strncmp(message->text, "VO: [libmpv]", 12) == 0) reconfigs++;
        }
    }
    if (reconfigs != 1) {
        fprintf(stderr, "expected one embedded video output configuration, got %d\n", reconfigs);
        exit(1);
    }
    free(pixels);
    mpv_render_context_free(render);
    mpv_terminate_destroy(player);
    printf("PASS: %s framing on every rendered ramp frame, hard cut, and seek\n", map ? "cached" : "live");
}

static void test_dark_fade(const char *path, bool cached, bool curtain)
{
    mpv_handle *player = mpv_create();
    check(player != NULL, "allocate fade player");
    ok(mpv_set_option_string(player, "config", "no"), "disable config");
    ok(mpv_set_option_string(player, "vo", "null"), "headless video");
    ok(mpv_set_option_string(player, "pause", "yes"), "pause");
    ok(mpv_set_option_string(player, "mavlo-auto-crop", "yes"), "auto crop");
    ok(mpv_set_option_string(player, "mavlo-verify-crop", "yes"), "verify edges");
    if (cached)
        ok(mpv_set_option_string(player, "mavlo-crop-map",
            curtain ? "640,360,1;0,0,21,0,21;0.1,0,0,0,0" : "640,360,1;0,50,130,50,130;0.25,50,40,50,40;0.5,50,0,50,0"), "stale map");
    else
        ok(mpv_set_option_string(player, "vf",
            "@mavlo-letterbox:lavfi=[cropdetect@mavlo=limit=0.094:round=2:skip=0:reset=1]"), "live");
    ok(mpv_initialize(player), "init");
    load(player, path);
    for (int i = 0; i < 25; i++) {
        if (i == 24)
            command(player, (const char *[]){"seek", "0.76", "absolute+exact", NULL});
        else if (i)
            command(player, (const char *[]){"frame-step", NULL});
        wait_until(player, "time-pos", i == 24 ? 0.76 : i / 25.0, 0.004);
        wait_until(player, "video-out-params/crop-w", curtain ? 640 : 540, 0.01);
        wait_until(player, "video-out-params/crop-h", curtain ? 318 : 360, 0.01);
    }
    mpv_terminate_destroy(player);
    printf("PASS: %s %s keeps its matte during playback and on seek\n", curtain ? "curtain" : "dark fade",
           cached ? "cached" : "live");
}

static void test_credits(const char *path, bool cached)
{
    mpv_handle *player = mpv_create();
    check(player != NULL, "allocate credits player");
    ok(mpv_set_option_string(player, "untimed", "yes"), "step credits without real-time delay");
    ok(mpv_set_option_string(player, "config", "no"), "disable config");
    ok(mpv_set_option_string(player, "vo", "null"), "headless video");
    ok(mpv_set_option_string(player, "pause", "yes"), "pause");
    ok(mpv_set_option_string(player, "mavlo-auto-crop", "yes"), "auto crop");
    ok(mpv_set_option_string(player, "mavlo-verify-crop", "yes"), "verify credits");
    if (cached)
        ok(mpv_set_option_string(player, "mavlo-crop-map",
            "640,360,140;0,0,46,0,46;1,100,80,100,80;5,90,0,90,0"), "misleading text boundaries");
    ok(mpv_initialize(player), "init");
    load(player, path);
    for (int i = 0; i < 132; i++) {
        if (i) command(player, (const char *[]){"frame-step", NULL});
        wait_until(player, "time-pos", i, 0.004);
        wait_until(player, "video-out-params/crop-w", i == 130 ? 480 : 640, 0.01);
        wait_until(player, "video-out-params/crop-h", i < 6 || i == 128 || i == 131 ? 268 : 360, 0.01);
    }
    command(player, (const char *[]){"seek", "3", "absolute+exact", NULL});
    wait_until(player, "time-pos", 3, 0.004);
    wait_until(player, "video-out-params/crop-w", 640, 0.01);
    wait_until(player, "video-out-params/crop-h", 360, 0.01);
    mpv_terminate_destroy(player);
    printf("PASS: %s confined cards, rolling credits, cold seek and post-credit cuts\n", cached ? "cached" : "live");
}

static void test_fade_preview(const char *path, int mode)
{
    mpv_handle *p = mpv_create();
    check(p != NULL, "fade preview player");
    ok(mpv_set_option_string(p, "config", "no"), "disable config");
    ok(mpv_set_option_string(p, "vo", "null"), "headless video");
    ok(mpv_set_option_string(p, "pause", "yes"), "pause");
    ok(mpv_set_option_string(p, "mavlo-auto-crop", "yes"), "auto crop");
    ok(mpv_set_option_string(p, "mavlo-verify-crop", "yes"), "verify");
    const char *maps[] = {"640,360,2;0,0,20,0,20;1,50,0,50,0",
                          "640,360,2;1,50,0,50,0",
                          "640,360,2;0,0,20,0,20;0.25,-1,-1,-1,-1;1,50,0,50,0"};
    if (mode < 3) {
        ok(mpv_set_option_string(p, "mavlo-crop-map", maps[mode]), "fade map");
    } else {
        ok(mpv_set_option_string(p, "mavlo-fade-hint", "0.25,640,360,50,0"), "keyframe hint");
    }
    ok(mpv_initialize(p), "init");
    load(p, path);
    for (int i = 0; i < 30; i++) {
        if (i) command(p, (const char *[]){"frame-step", NULL});
        wait_until(p, "time-pos", i / 20.0, 0.004);
        bool changed = i >= (mode == 2 ? 20 : 5);
        wait_until(p, "video-out-params/crop-w", changed ? 540 : 640, 0.01);
        wait_until(p, "video-out-params/crop-h", changed ? 360 : 320, 0.01);
    }
    mpv_terminate_destroy(p);
}

int main(int argc, char **argv) {
    if (argc == 3 && !strcmp(argv[1], "--fade-preview")) {
        for (int mode = 0; mode < 4; mode++) test_fade_preview(argv[2], mode);
        puts("PASS: fade predicts incoming shot during black from map or keyframes, respects map gaps");
        return 0;
    }
    if (argc == 3 && !strcmp(argv[1], "--credits")) {
        test_credits(argv[2], false);
        test_credits(argv[2], true);
        return 0;
    }
    if (argc == 3 && (!strcmp(argv[1], "--dark-fade") || !strcmp(argv[1], "--curtain"))) {
        test_dark_fade(argv[2], false, !strcmp(argv[1], "--curtain"));
        test_dark_fade(argv[2], true, !strcmp(argv[1], "--curtain"));
        return 0;
    }
    if (argc == 4 && strcmp(argv[1], "--crop-ramp") == 0) {
        test_crop_ramp(argv[2], NULL);
        test_crop_ramp(argv[2], argv[3]);
        return 0;
    }
    if (argc == 3 && strcmp(argv[1], "--scene-crop") == 0) {
        test_scene_crop(argv[2], NULL);
        test_scene_crop(argv[2], "640,360,2.958;0,80,0,80,0;1,0,44,0,44;1.041,0,43,0,43;1.5,0,44,0,44;2,0,0,0,0");
        return 0;
    }
    check(argc == 7 || argc == 10, "Six generated paths and optionally DV profiles 5, 7, and 8 required");
    mpv_handle *player = mpv_create();
    check(player != NULL, "create player");
    ok(mpv_set_option_string(player, "config", "no"), "disable user config");
    ok(mpv_set_option_string(player, "vo", "null"), "headless video");
    ok(mpv_set_option_string(player, "ao", "null"), "headless audio");
    ok(mpv_set_option_string(player, "audio-channels", "auto"), "preserve source channel count");
    ok(mpv_set_option_string(player, "pause", "yes"), "start paused");
    ok(mpv_set_option_string(player, "keep-open", "yes"), "keep final frame");
    ok(mpv_initialize(player), "initialize");

    load(player, argv[1]);
    wait_until(player, "video-params/aspect", 16.0/9, 0.01);
    ok(mpv_set_property_string(player, "sid", "1"), "select embedded subtitles");
    wait_text(player, "sid", "1");
    wait_text(player, "video-params/primaries", "bt.709");
    wait_text(player, "video-params/gamma", "bt.1886");
    wait_text(player, "pause", "yes");
    command(player, (const char *[]){"seek", "2.5", "absolute+exact", NULL});
    wait_until(player, "time-pos", 2.5, 0.08);
    wait_text(player, "sub-text", "Embedded fixture");
    command(player, (const char *[]){"sub-add", argv[2], "select", "English", "eng", NULL});
    wait_text(player, "sub-text", "External fixture");
    wait_text(player, "current-tracks/sub/lang", "eng");
    wait_text(player, "current-tracks/sub/title", "English");
    ok(mpv_set_property_string(player, "sid", "no"), "disable subtitles");
    wait_text(player, "sid", "no");
    double paused_position = number(player, "time-pos");
    usleep(300000);
    check(fabs(number(player, "time-pos") - paused_position) < 0.05, "paused time stable");
    ok(mpv_set_property_string(player, "pause", "no"), "resume playback");
    wait_until(player, "time-pos", paused_position + 0.45, 0.12);
    ok(mpv_set_property_string(player, "pause", "yes"), "pause playback again");
    wait_text(player, "pause", "yes");
    command(player, (const char *[]){"seek", "0.5", "absolute+exact", NULL});
    wait_until(player, "time-pos", 0.5, 0.08);
    puts("PASS: pause, seek, resume and embedded/external subtitles");

    load(player, argv[3]);
    wait_until(player, "video-params/aspect", 4.0/3, 0.02);
    puts("PASS: sequential source aspect ratio changes");
    load(player, argv[4]);
    wait_text(player, "video-params/primaries", "bt.2020");
    wait_text(player, "video-params/gamma", "pq");
    puts("PASS: HDR10 transfer and primaries");
    load(player, argv[5]);
    wait_text(player, "video-params/primaries", "bt.2020");
    wait_text(player, "video-params/gamma", "hlg");
    puts("PASS: HLG transfer and primaries");
    load(player, argv[6]);
    const char *codecs[] = {"ac3", "eac3", "truehd", "dts", "flac"};
    const int channels[] = {6, 6, 6, 6, 8};
    for (int i = 0; i < 5; ++i) {
        char id[8];
        snprintf(id, sizeof(id), "%d", i + 1);
        ok(mpv_set_property_string(player, "aid", id), "switch surround track");
        wait_text(player, "current-tracks/audio/codec", codecs[i]);
        wait_until(player, "audio-params/channel-count", channels[i], 0);
        wait_until(player, "audio-out-params/channel-count", channels[i], 0);
        wait_until(player, "audio-out-params/samplerate", 48000, 0);
        double position = 0.15 + i * 0.3;
        command(player, (const char *[]){ "seek", "0", "absolute+exact", NULL });
        ok(mpv_set_property_string(player, "pause", "no"), "decode surround audio");
        wait_until(player, "time-pos", position, 0.08);
        ok(mpv_set_property_string(player, "pause", "yes"), "pause surround audio");
        printf("PASS: %s decoded to %d-channel 48 kHz PCM\n", codecs[i], channels[i]);
    }
    if (argc == 10) {
        const int profiles[] = {5, 7, 8};
        for (int i = 0; i < 3; ++i) {
            load(player, argv[i + 7]);
            wait_until(player, "current-tracks/video/dolby-vision-profile", profiles[i], 0);
            double deadline = now() + 5;
            while (now() < deadline && !(number(player, "video-params/w") > 0))
                mpv_wait_event(player, 0.02);
            check(number(player, "video-params/w") > 0, "Dolby Vision decoded video parameters");
            printf("PASS: Dolby Vision profile %d track and decoder parameters\n", profiles[i]);
        }
    }
    mpv_terminate_destroy(player);
    return 0;
}
