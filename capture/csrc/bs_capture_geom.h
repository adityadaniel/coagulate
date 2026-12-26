// Pure selection geometry. No AppKit, no global state: Blood tests call these functions directly.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Resize handles, clockwise from the top left corner. 9 means the inside of the selection.
enum { BS_HIT_NONE = 0, BS_HIT_TL, BS_HIT_T, BS_HIT_TR, BS_HIT_R, BS_HIT_BR, BS_HIT_B, BS_HIT_BL, BS_HIT_L, BS_HIT_INSIDE };

// Rectangles are 4 doubles: x, y, w, h. `cap` is the element count of the array.
int32_t bs_capture_geom_drag(double ax, double ay, double px, double py, int32_t square, int32_t center,
                             double bw, double bh, double *out, size_t cap);
int32_t bs_capture_geom_move(double *rect, size_t cap, double dx, double dy, double bw, double bh);
int32_t bs_capture_geom_resize(double *rect, size_t cap, int32_t handle, double px, double py, int32_t square,
                               double bw, double bh);
int32_t bs_capture_geom_hit(const double *rect, size_t cap, double px, double py, double tol);
int64_t bs_capture_geom_snap(const double *rects, size_t cap, double px, double py);
int32_t bs_capture_geom_pixels(const double *rect, size_t cap, double scale, int64_t iw, int64_t ih, int64_t *out, size_t out_cap);
int64_t bs_capture_geom_label(int64_t w, int64_t h, uint8_t *buf, size_t cap);
int32_t bs_capture_geom_place(const double *area, size_t cap, double w, double h, double bw, double bh, double gap,
                              double *out, size_t out_cap);
int64_t bs_capture_geom_changed(const uint8_t *a, size_t an, const uint8_t *b, size_t bn, int64_t w, int64_t h, int64_t skip_right);
