// Pure layout and timing for the recorder. No state, no frameworks.
#include "bs_record.h"
#include <math.h>

// Seconds of video at time t: the time since start, less all pauses before t.
double bs_record_video_time(double t, double start, const double *pauses, size_t count) {
    double lost = 0;
    for (size_t i = 0; i + 1 < count; i += 2) {
        double from = fmax(pauses[i], start), to = fmin(pauses[i + 1], t);
        if (to > from) lost += to - from;
    }
    return fmax(t - start - lost, 0);
}

int bs_record_in_pause(double t, const double *pauses, size_t count) {
    for (size_t i = 0; i + 1 < count; i += 2)
        if (t >= pauses[i] && t < pauses[i + 1]) return 1;
    return 0;
}

// The camera picture in a w by h box, top-left origin: x, y, width, height.
void bs_record_cam_rect(double w, double h, double scale, const BSRecordOpts *o, double *out, size_t n) {
    if (n < 4) return;
    double side = fmin(w, h), high = round(side * o->cam_size);
    double wide = o->cam_shape == 1 ? round(high * 4 / 3) : high;
    double margin = fmin(o->cam_margin * scale, (side - high) / 2);
    if (wide > w - 2 * margin) wide = fmax(w - 2 * margin, 1);
    out[0] = round(o->cam_corner % 2 ? w - margin - wide : margin);
    out[1] = round(o->cam_corner >= 2 ? h - margin - high : margin);
    out[2] = wide;
    out[3] = high;
}

// The corner code for a point in a w by h box: 0 TL, 1 TR, 2 BL, 3 BR.
int bs_record_nearest_corner(double cx, double cy, double w, double h) {
    return (cx > w / 2 ? 1 : 0) + (cy > h / 2 ? 2 : 0);
}

// Radius and alpha of a click ripple. The radius slows down as it grows, and the alpha goes to 0.
void bs_record_ripple(double age_ms, double total_ms, double max_radius, double *out, size_t n) {
    if (n < 2) return;
    out[0] = out[1] = 0;
    if (age_ms < 0 || age_ms >= total_ms) return;
    double p = age_ms / total_ms, ease = 1 - pow(1 - p, 3);
    out[0] = max_radius * (0.25 + 0.75 * ease);
    out[1] = 0.9 * (1 - p);
}

// An even video size that the hardware encoder accepts, with the same shape.
void bs_record_fit(double w, double h, int hevc, double *out, size_t n) {
    if (n < 2) return;
    double most = hevc ? 8192 : 4096, area = hevc ? 8192.0 * 4320 : 4096.0 * 2304;
    double k = fmin(1, fmin(most / fmax(w, h), sqrt(area / (w * h))));
    out[0] = fmax(floor(w * k / 2 + 1e-6) * 2, 16);
    out[1] = fmax(floor(h * k / 2 + 1e-6) * 2, 16);
}

int64_t bs_record_bitrate(double w, double h, int fps, int hevc, int quality) {
    double bits = 0.02 + 0.16 * quality / 100.0; // for each pixel of each frame
    double rate = w * h * fmin(fps, 60) * bits * (hevc ? 0.6 : 1);
    return (int64_t)fmin(fmax(rate, 400e3), 120e6);
}
