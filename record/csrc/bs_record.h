// Shared declarations of the `record` package.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// The same layout as `RawOptions` in record.blood: 33 fields of 8 bytes.
typedef struct {
    int64_t kind, id; double x, y, w, h;
    int64_t fps, hevc, quality, retina, cursor;
    int64_t system_audio, microphone, hide_app, controls;
    int64_t cam_on, cam_corner, cam_shape; double cam_size, cam_margin;
    double cam_border; int64_t cam_border_color, cam_mirror, cam_preview;
    int64_t halo, halo_color; double halo_radius;
    int64_t clicks, left_color, right_color; double ripple_radius; int64_t ripple_ms, keys;
} BSRecordOpts;
_Static_assert(sizeof(BSRecordOpts) == 33 * 8, "RawOptions layout");

void bs_post(const char *kind, const char *payload);

// ---- bs_record_math.c: pure layout and timing ----
// Pauses are (from, to) pairs in seconds. An open pause has to = INFINITY.
double bs_record_video_time(double t, double start, const double *pauses, size_t count);
int bs_record_in_pause(double t, const double *pauses, size_t count);
void bs_record_cam_rect(double w, double h, double scale, const BSRecordOpts *o, double *out, size_t n);
int bs_record_nearest_corner(double cx, double cy, double w, double h);
void bs_record_ripple(double age_ms, double total_ms, double max_radius, double *out, size_t n);
void bs_record_fit(double w, double h, int hevc, double *out, size_t n);
int64_t bs_record_bitrate(double w, double h, int fps, int hevc, int quality);

// ---- bs_record_mix.c: sums audio sources on one timeline, 48 kHz stereo float ----
typedef struct { float *data; int64_t base; int64_t len, cap; } BSMix; // base: frame number of data[0]
void bs_record_mix_add(BSMix *m, int64_t at, const float *stereo, int64_t frames);
int64_t bs_record_mix_take(BSMix *m, int64_t until, float *out, int64_t max_frames);
void bs_record_mix_free(BSMix *m);

// ---- bs_record_gif.c: streaming GIF writer ----
typedef struct BSGif BSGif;
BSGif *bs_record_gif_open(const char *path, int w, int h, int loops);
int bs_record_gif_frame(BSGif *g, const uint8_t *rgba, int delay_cs); // 0 is success
int bs_record_gif_close(BSGif *g);                                     // 0 is success
