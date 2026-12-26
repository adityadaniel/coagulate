// Adds audio from more than one source on one timeline. A gap is silence.
#include "bs_record.h"
#include <stdlib.h>
#include <string.h>

void bs_record_mix_add(BSMix *m, int64_t at, const float *stereo, int64_t frames) {
    if (at < m->base) { // This part is already in the file.
        int64_t late = m->base - at;
        if (late >= frames) return;
        stereo += late * 2; frames -= late; at = m->base;
    }
    int64_t from = at - m->base, need = from + frames;
    if (need > m->cap) {
        int64_t cap = need + 48000;
        float *d = realloc(m->data, (size_t)cap * 2 * sizeof(float));
        if (!d) return;
        m->data = d; m->cap = cap;
    }
    if (need > m->len) {
        memset(m->data + m->len * 2, 0, (size_t)(need - m->len) * 2 * sizeof(float));
        m->len = need;
    }
    for (int64_t i = 0; i < frames * 2; i++) m->data[from * 2 + i] += stereo[i];
}

// Moves frames before `until` to out, with silence where there is no sound. Returns the count.
int64_t bs_record_mix_take(BSMix *m, int64_t until, float *out, int64_t max_frames) {
    int64_t n = until - m->base;
    if (n > max_frames) n = max_frames;
    if (n <= 0) return 0;
    int64_t have = n < m->len ? n : m->len;
    for (int64_t i = 0; i < have * 2; i++) {
        float v = m->data[i];
        out[i] = v > 1 ? 1 : v < -1 ? -1 : v;
    }
    memset(out + have * 2, 0, (size_t)(n - have) * 2 * sizeof(float));
    if (m->len > have) memmove(m->data, m->data + have * 2, (size_t)(m->len - have) * 2 * sizeof(float));
    m->len -= have;
    m->base += n;
    return n;
}

void bs_record_mix_free(BSMix *m) { free(m->data); memset(m, 0, sizeof *m); }
