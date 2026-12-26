// Pure selection geometry for the overlay. See bs_capture_geom.h.
#include "bs_capture_geom.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static double clampd(double v, double lo, double hi) { return v < lo ? lo : (v > hi ? hi : v); }
static double mind(double a, double b) { return a < b ? a : b; }

// The selection from anchor (ax, ay) to pointer (px, py), kept inside a display of bw x bh.
// `square` makes the sides equal. `center` makes the anchor the middle of the selection.
int32_t bs_capture_geom_drag(double ax, double ay, double px, double py, int32_t square, int32_t center,
                             double bw, double bh, double *out, size_t cap) {
    if (cap < 4) return -1;
    ax = clampd(ax, 0, bw); ay = clampd(ay, 0, bh);
    px = clampd(px, 0, bw); py = clampd(py, 0, bh);
    double w = fabs(px - ax), h = fabs(py - ay);
    bool left = px < ax, up = py < ay;
    double room_w = center ? mind(ax, bw - ax) : (left ? ax : bw - ax);
    double room_h = center ? mind(ay, bh - ay) : (up ? ay : bh - ay);
    if (square) {
        double side = w > h ? w : h;
        w = h = mind(side, mind(room_w, room_h));
    } else {
        w = mind(w, room_w); h = mind(h, room_h);
    }
    if (center) {
        out[0] = ax - w; out[1] = ay - h; out[2] = w * 2; out[3] = h * 2;
    } else {
        out[0] = left ? ax - w : ax; out[1] = up ? ay - h : ay; out[2] = w; out[3] = h;
    }
    return 0;
}

// Moves the selection. It stops at the display edges and keeps its size.
int32_t bs_capture_geom_move(double *r, size_t cap, double dx, double dy, double bw, double bh) {
    if (cap < 4) return -1;
    r[0] = clampd(r[0] + dx, 0, bw - r[2] > 0 ? bw - r[2] : 0);
    r[1] = clampd(r[1] + dy, 0, bh - r[3] > 0 ? bh - r[3] : 0);
    return 0;
}

// Drags one handle to (px, py). Returns the handle that is now under the pointer: a drag across the
// opposite side swaps left with right, or top with bottom.
int32_t bs_capture_geom_resize(double *r, size_t cap, int32_t handle, double px, double py, int32_t square,
                               double bw, double bh) {
    if (cap < 4 || handle < BS_HIT_TL || handle > BS_HIT_L) return -1;
    bool l = handle == BS_HIT_TL || handle == BS_HIT_L || handle == BS_HIT_BL;
    bool rt = handle == BS_HIT_TR || handle == BS_HIT_R || handle == BS_HIT_BR;
    bool t = handle == BS_HIT_TL || handle == BS_HIT_T || handle == BS_HIT_TR;
    bool b = handle == BS_HIT_BL || handle == BS_HIT_B || handle == BS_HIT_BR;
    double x0 = r[0], y0 = r[1], x1 = r[0] + r[2], y1 = r[1] + r[3];
    px = clampd(px, 0, bw); py = clampd(py, 0, bh);
    if ((l || rt) && (t || b)) {
        double ax = l ? x1 : x0, ay = t ? y1 : y0;
        bs_capture_geom_drag(ax, ay, px, py, square, 0, bw, bh, r, cap);
        bool left = px < ax, up = py < ay;
        return up ? (left ? BS_HIT_TL : BS_HIT_TR) : (left ? BS_HIT_BL : BS_HIT_BR);
    }
    if (l || rt) {
        double ax = l ? x1 : x0;
        r[0] = px < ax ? px : ax; r[2] = fabs(px - ax);
        return px < ax ? BS_HIT_L : BS_HIT_R;
    }
    double ay = t ? y1 : y0;
    r[1] = py < ay ? py : ay; r[3] = fabs(py - ay);
    return py < ay ? BS_HIT_T : BS_HIT_B;
}

// The handle at a point, BS_HIT_INSIDE, or BS_HIT_NONE. `tol` is the grab distance.
int32_t bs_capture_geom_hit(const double *r, size_t cap, double px, double py, double tol) {
    if (cap < 4 || r[2] <= 0 || r[3] <= 0) return BS_HIT_NONE;
    double x[3] = {r[0], r[0] + r[2] / 2, r[0] + r[2]};
    double y[3] = {r[1], r[1] + r[3] / 2, r[1] + r[3]};
    static const int col[9] = {0, 0, 1, 2, 2, 2, 1, 0, 0}, row[9] = {0, 0, 0, 0, 1, 2, 2, 2, 1};
    static const int order[8] = {BS_HIT_TL, BS_HIT_TR, BS_HIT_BR, BS_HIT_BL, BS_HIT_T, BS_HIT_R, BS_HIT_B, BS_HIT_L};
    for (int i = 0; i < 8; i++) {
        int k = order[i];
        if (fabs(px - x[col[k]]) <= tol && fabs(py - y[row[k]]) <= tol) return k;
    }
    if (px >= x[0] && px <= x[2] && py >= y[0] && py <= y[2]) return BS_HIT_INSIDE;
    return BS_HIT_NONE;
}

// The first rectangle that contains the point. `rects` is front to back. Returns -1 for none.
int64_t bs_capture_geom_snap(const double *r, size_t cap, double px, double py) {
    for (size_t i = 0; i + 3 < cap; i += 4)
        if (px >= r[i] && py >= r[i + 1] && px < r[i] + r[i + 2] && py < r[i + 1] + r[i + 3]) return (int64_t)(i / 4);
    return -1;
}

// Points to whole pixels, kept inside an image of iw x ih. Returns -1 when nothing is left.
int32_t bs_capture_geom_pixels(const double *r, size_t cap, double scale, int64_t iw, int64_t ih, int64_t *out, size_t oc) {
    if (cap < 4 || oc < 4) return -1;
    double x0 = clampd(round(r[0] * scale), 0, (double)iw), y0 = clampd(round(r[1] * scale), 0, (double)ih);
    double x1 = clampd(round((r[0] + r[2]) * scale), 0, (double)iw), y1 = clampd(round((r[1] + r[3]) * scale), 0, (double)ih);
    out[0] = (int64_t)x0; out[1] = (int64_t)y0; out[2] = (int64_t)(x1 - x0); out[3] = (int64_t)(y1 - y0);
    return out[2] > 0 && out[3] > 0 ? 0 : -1;
}

// Writes "W × H". Returns the byte count, or -1 when buf is too small.
int64_t bs_capture_geom_label(int64_t w, int64_t h, uint8_t *buf, size_t cap) {
    char t[64];
    int n = snprintf(t, sizeof t, "%lld \xC3\x97 %lld", (long long)w, (long long)h);
    if (n < 0 || (size_t)n > cap) return -1;
    memcpy(buf, t, (size_t)n);
    return n;
}

// Puts a w x h box below the area, or above it, or inside its lower edge. Always inside the display.
int32_t bs_capture_geom_place(const double *a, size_t cap, double w, double h, double bw, double bh, double gap,
                              double *out, size_t oc) {
    if (cap < 4 || oc < 4) return -1;
    double y = a[1] + a[3] + gap;
    if (y + h > bh) y = a[1] - gap - h;
    if (y < 0) y = a[1] + a[3] - gap - h;
    out[0] = clampd(a[0] + (a[2] - w) / 2, 0, bw - w > 0 ? bw - w : 0);
    out[1] = clampd(y, 0, bh - h > 0 ? bh - h : 0);
    out[2] = w; out[3] = h;
    return 0;
}

// Counts pixels that differ by more than a small noise level. RGBA8 rows of w * 4 bytes.
// `skip_right` columns at the right edge are ignored, because a scroll bar fades there.
int64_t bs_capture_geom_changed(const uint8_t *a, size_t an, const uint8_t *b, size_t bn, int64_t w, int64_t h, int64_t skip) {
    if (w <= 0 || h <= 0 || an < (size_t)(w * h * 4) || bn < (size_t)(w * h * 4)) return -1;
    int64_t n = 0, cols = skip < w ? w - skip : w;
    for (int64_t y = 0; y < h; y++) {
        const uint8_t *p = a + y * w * 4, *q = b + y * w * 4;
        if (memcmp(p, q, (size_t)cols * 4) == 0) continue;
        for (int64_t x = 0; x < cols; x++, p += 4, q += 4)
            if (abs(p[0] - q[0]) > 6 || abs(p[1] - q[1]) > 6 || abs(p[2] - q[2]) > 6) n++;
    }
    return n;
}
