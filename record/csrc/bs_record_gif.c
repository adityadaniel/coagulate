// A streaming GIF89a writer. Each frame has its own palette (median cut, up to 255 colors), and holds
// only the pixels that changed since the last frame. An ordered dither hides steps in gradients, and
// does not move between frames. GIF has 256 colors for a frame and no partial alpha: that is its limit.
#include "bs_record.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { BINS = 32768, CLEAR = 255, SAME = 3 };

typedef struct { uint32_t n; uint64_t r, g, b; } Bin;
typedef struct { int from, to; uint32_t n; int axis, span; } Box;

struct BSGif {
    FILE *f;
    int w, h, first;
    uint8_t *shown;   // the source color of each pixel when it was last written
    uint8_t *index;
    Bin *bins;
    int *used;
    int16_t *near;    // palette index for a 15-bit color, or -1
    uint8_t pal[256][3];
    int colors, exact;
    uint8_t block[256]; int fill; uint32_t acc; int bits; // LZW output
};

static void put16(FILE *f, int v) { fputc(v & 255, f); fputc((v >> 8) & 255, f); }

BSGif *bs_record_gif_open(const char *path, int w, int h, int loops) {
    if (w < 1 || h < 1 || w > 65535 || h > 65535) return NULL;
    BSGif *g = calloc(1, sizeof *g);
    if (!g) return NULL;
    size_t n = (size_t)w * h;
    g->w = w; g->h = h; g->first = 1;
    g->shown = malloc(n * 3); g->index = malloc(n);
    g->bins = malloc(BINS * sizeof(Bin)); g->used = malloc(BINS * sizeof(int)); g->near = malloc(BINS * sizeof(int16_t));
    g->f = g->shown && g->index && g->bins && g->used && g->near ? fopen(path, "wb") : NULL;
    if (!g->f) { bs_record_gif_close(g); return NULL; }
    fwrite("GIF89a", 1, 6, g->f);
    put16(g->f, w); put16(g->f, h);
    fputc(0x70, g->f); fputc(0, g->f); fputc(0, g->f); // no global palette
    if (loops != 1) { // the file holds the number of repeats after the first play
        fwrite("\x21\xFF\x0BNETSCAPE2.0\x03\x01", 1, 16, g->f);
        put16(g->f, loops > 0 ? loops - 1 : 0); fputc(0, g->f);
    }
    return g;
}

static int bin_of(int r, int g, int b) { return (r >> 3) << 10 | (g >> 3) << 5 | (b >> 3); }

static const Bin *g_bins; static int g_axis; // qsort has no context; one export runs at a time
static int bin_channel(int bin, int axis) { return bin >> (10 - axis * 5) & 31; }
static int by_axis(const void *a, const void *b) {
    return bin_channel(*(const int *)a, g_axis) - bin_channel(*(const int *)b, g_axis);
}

static void measure(BSGif *g, Box *b) {
    int lo[3] = {31, 31, 31}, hi[3] = {0, 0, 0};
    b->n = 0;
    for (int i = b->from; i < b->to; i++) {
        b->n += g->bins[g->used[i]].n;
        for (int a = 0; a < 3; a++) {
            int v = bin_channel(g->used[i], a);
            if (v < lo[a]) lo[a] = v;
            if (v > hi[a]) hi[a] = v;
        }
    }
    b->axis = 0; b->span = -1;
    static const int weight[3] = {3, 4, 2};
    for (int a = 0; a < 3; a++) {
        int s = (hi[a] - lo[a]) * weight[a];
        if (s > b->span) { b->span = s; b->axis = a; }
    }
}

static void median_cut(BSGif *g, int count) {
    Box box[CLEAR];
    int n = 1;
    box[0] = (Box){0, count, 0, 0, 0};
    measure(g, &box[0]);
    while (n < CLEAR) {
        int best = -1; double score = 0;
        for (int i = 0; i < n; i++) {
            if (box[i].to - box[i].from < 2) continue;
            double s = box[i].span * sqrt((double)box[i].n);
            if (s > score) { score = s; best = i; }
        }
        if (best < 0) break;
        Box b = box[best];
        g_bins = g->bins; g_axis = b.axis;
        qsort(g->used + b.from, (size_t)(b.to - b.from), sizeof(int), by_axis);
        uint32_t half = 0; int cut = b.from;
        while (cut < b.to - 1 && half < b.n / 2) half += g->bins[g->used[cut++]].n;
        if (cut == b.from) cut++;
        box[best] = (Box){b.from, cut, 0, 0, 0};
        box[n] = (Box){cut, b.to, 0, 0, 0};
        measure(g, &box[best]); measure(g, &box[n]);
        n++;
    }
    for (int i = 0; i < n; i++) {
        uint64_t r = 0, gr = 0, b = 0, c = 0;
        for (int k = box[i].from; k < box[i].to; k++) {
            Bin *q = &g->bins[g->used[k]];
            r += q->r; gr += q->g; b += q->b; c += q->n;
        }
        if (!c) c = 1;
        g->pal[i][0] = (uint8_t)((r + c / 2) / c); g->pal[i][1] = (uint8_t)((gr + c / 2) / c); g->pal[i][2] = (uint8_t)((b + c / 2) / c);
    }
    g->colors = n;
}

static int nearest(BSGif *g, int r, int gr, int b) {
    int best = 0, dist = 1 << 30;
    for (int i = 0; i < g->colors; i++) {
        int dr = r - g->pal[i][0], dg = gr - g->pal[i][1], db = b - g->pal[i][2];
        int d = 3 * dr * dr + 4 * dg * dg + 2 * db * db;
        if (d < dist) { dist = d; best = i; }
    }
    return best;
}

static void flush_block(BSGif *g) {
    if (!g->fill) return;
    fputc(g->fill, g->f); fwrite(g->block, 1, (size_t)g->fill, g->f); g->fill = 0;
}
static void put_code(BSGif *g, int code, int size) {
    g->acc |= (uint32_t)code << g->bits; g->bits += size;
    while (g->bits >= 8) {
        g->block[g->fill++] = g->acc & 255;
        g->acc >>= 8; g->bits -= 8;
        if (g->fill == 255) flush_block(g);
    }
}

static void lzw(BSGif *g, int x0, int y0, int w, int h) {
    enum { HASH = 9001 };
    static int32_t key[HASH]; static int16_t val[HASH];
    int size = 9, next = 258, prefix = -1;
    fputc(8, g->f);
    memset(key, 0xFF, sizeof key);
    put_code(g, 256, size);
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
        int c = g->index[(size_t)(y0 + y) * g->w + x0 + x];
        if (prefix < 0) { prefix = c; continue; }
        int32_t k = prefix << 8 | c;
        int at = (int)((uint32_t)k * 2654435761u % HASH);
        while (key[at] >= 0 && key[at] != k) at = at + 1 == HASH ? 0 : at + 1;
        if (key[at] == k) { prefix = val[at]; continue; }
        put_code(g, prefix, size);
        prefix = c;
        if (next < 4096) {
            key[at] = k; val[at] = (int16_t)next;
            if (next == 1 << size) size++;
            next++;
        } else {
            put_code(g, 256, size);
            memset(key, 0xFF, sizeof key);
            size = 9; next = 258;
        }
    }
    put_code(g, prefix, size);
    if (next == 1 << size && size < 12) size++; // the decoder adds one more entry before the end code
    put_code(g, 257, size);
    if (g->bits) { g->block[g->fill++] = g->acc & 255; g->acc = 0; g->bits = 0; }
    flush_block(g);
    fputc(0, g->f);
}

int bs_record_gif_frame(BSGif *g, const uint8_t *rgba, int delay_cs) {
    static const int bayer[16] = {0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5};
    int x0 = g->w, y0 = g->h, x1 = -1, y1 = -1;
    memset(g->bins, 0, BINS * sizeof(Bin));
    // 1. Find the changed pixels and count their colors.
    for (int y = 0; y < g->h; y++) for (int x = 0; x < g->w; x++) {
        size_t i = (size_t)y * g->w + x;
        const uint8_t *p = rgba + i * 4; uint8_t *s = g->shown + i * 3;
        if (!g->first && abs(p[0] - s[0]) <= SAME && abs(p[1] - s[1]) <= SAME && abs(p[2] - s[2]) <= SAME) { g->index[i] = CLEAR; continue; }
        g->index[i] = 0;
        s[0] = p[0]; s[1] = p[1]; s[2] = p[2];
        Bin *b = &g->bins[bin_of(p[0], p[1], p[2])];
        b->n++; b->r += p[0]; b->g += p[1]; b->b += p[2];
        if (x < x0) x0 = x;
        if (x > x1) x1 = x;
        if (y < y0) y0 = y;
        if (y > y1) y1 = y;
    }
    if (x1 < 0) { x0 = y0 = x1 = y1 = 0; } // no change: one clear pixel keeps the timing
    int count = 0;
    for (int i = 0; i < BINS; i++) if (g->bins[i].n) g->used[count++] = i;
    memset(g->pal, 0, sizeof g->pal);
    g->colors = 0;
    if (count) median_cut(g, count);
    memset(g->near, 0xFF, BINS * sizeof(int16_t));
    int step = count > CLEAR ? 6 : 0; // no dither when each color bin has its own entry
    // 2. Give each changed pixel a palette entry.
    for (int y = y0; count && y <= y1; y++) for (int x = x0; x <= x1; x++) {
        size_t i = (size_t)y * g->w + x;
        if (g->index[i] == CLEAR) continue;
        const uint8_t *p = rgba + i * 4;
        int d = step * (2 * bayer[(y & 3) * 4 + (x & 3)] - 15) / 15, c[3];
        for (int a = 0; a < 3; a++) { c[a] = p[a] + d; if (c[a] < 0) c[a] = 0; if (c[a] > 255) c[a] = 255; }
        int b = bin_of(c[0], c[1], c[2]);
        if (g->near[b] < 0) g->near[b] = (int16_t)(step ? nearest(g, (c[0] & 248) + 4, (c[1] & 248) + 4, (c[2] & 248) + 4) : nearest(g, c[0], c[1], c[2]));
        g->index[i] = (uint8_t)g->near[b];
    }
    // 3. Write the changed rectangle.
    fwrite("\x21\xF9\x04\x05", 1, 4, g->f); // keep the picture; index 255 is clear
    put16(g->f, delay_cs); fputc(CLEAR, g->f); fputc(0, g->f);
    fputc(0x2C, g->f);
    put16(g->f, x0); put16(g->f, y0); put16(g->f, x1 - x0 + 1); put16(g->f, y1 - y0 + 1);
    fputc(0x87, g->f);
    fwrite(g->pal, 3, 256, g->f);
    lzw(g, x0, y0, x1 - x0 + 1, y1 - y0 + 1);
    g->first = 0;
    return ferror(g->f) ? -1 : 0;
}

int bs_record_gif_close(BSGif *g) {
    int bad = 0;
    if (g->f) { fputc(0x3B, g->f); bad = ferror(g->f); if (fclose(g->f) != 0) bad = 1; }
    free(g->shown); free(g->index); free(g->bins); free(g->used); free(g->near); free(g);
    return bad ? -1 : 0;
}
