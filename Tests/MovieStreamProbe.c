#include <math.h>
#include <mpv/client.h>
#include <stdio.h>
#include <time.h>

static double number(mpv_handle *player, const char *property) {
    double result = NAN;
    mpv_get_property(player, property, MPV_FORMAT_DOUBLE, &result);
    return result;
}

static double now(void) {
    struct timespec time;
    clock_gettime(CLOCK_MONOTONIC, &time);
    return time.tv_sec + time.tv_nsec / 1e9;
}

static int seek_and_check(mpv_handle *player, const char *target, double expected) {
    if (mpv_command(player, (const char *[]){"seek", target, "absolute+exact", NULL}) < 0) return 0;
    double deadline = now() + 10;
    do {
        mpv_wait_event(player, 0.05);
        if (fabs(number(player, "time-pos") - expected) < 0.1) return 1;
    } while (now() < deadline);
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    mpv_handle *player = mpv_create();
    if (!player) return 1;
    int success = 0;
    if (mpv_set_option_string(player, "config", "no") < 0 ||
        mpv_set_option_string(player, "vo", "null") < 0 ||
        mpv_set_option_string(player, "ao", "null") < 0 ||
        mpv_set_option_string(player, "ytdl", "no") < 0 ||
        mpv_set_option_string(player, "access-references", "no") < 0 ||
        mpv_set_option_string(player, "autoload-files", "no") < 0 ||
        mpv_set_option_string(player, "force-seekable", "yes") < 0 ||
        mpv_set_option_string(player, "demuxer-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_delay_max=5") < 0 ||
        mpv_set_option_string(player, "start", "3") < 0 ||
        mpv_set_option_string(player, "pause", "yes") < 0 ||
        mpv_set_option_string(player, "cache", "no") < 0 ||
        mpv_set_option_string(player, "network-timeout", "6") < 0 ||
        mpv_initialize(player) < 0 ||
        mpv_command(player, (const char *[]){"loadfile", argv[1], NULL}) < 0) goto done;

    double deadline = now() + 10;
    while (now() < deadline) {
        const mpv_event *event = mpv_wait_event(player, 0.05);
        if (event->event_id == MPV_EVENT_END_FILE) break;
        if (number(player, "video-params/w") != 320 || number(player, "audio-params/samplerate") != 48000) continue;
        success = seek_and_check(player, "9", 9) && seek_and_check(player, "1", 1);
        break;
    }
done:
    mpv_destroy(player);
    if (success) puts("PASS: libmpv decodes video and audio and seeks forward and back over the movie share");
    else fputs("FAIL: libmpv could not open or seek the movie share\n", stderr);
    return success ? 0 : 1;
}
