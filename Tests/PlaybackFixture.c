/* Exercise the exact libmpv built for Mavlo without requiring a display or AVR. */
#include <mpv/client.h>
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

int main(int argc, char **argv) {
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
