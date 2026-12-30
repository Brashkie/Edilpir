/* Pone una fila de una imagen sobre otra: la amplía o reduce, y la mezcla. No usa la
 * biblioteca de C. `Span` debe coincidir con la de montage.zig.
 * La versión con AVX2 da lo mismo que la otra en cualquier procesador. */

#pragma STDC FP_CONTRACT OFF

typedef struct {
    /* Las dos filas de la imagen entre las que cae, con B, G, R y opacidad, y el color ya
     * multiplicado por ella. */
    const unsigned *above, *below;
    /* Lo que cuenta la de abajo. */
    float lower;
    /* En qué punto de la fila cae el primer píxel, y lo que avanza cada uno. */
    float start, step;
    int width;
    /* Lo que se suma del color; lo que se quita de lo que había según la opacidad y según
     * el color. Con esto salen todas las mezclas. */
    float add, cover, burn;
} Span;

static inline __attribute__((always_inline)) void lay(unsigned *restrict out, int count, const Span *restrict s) {
    const unsigned *restrict above = s->above, *restrict below = s->below;
    const float start = s->start, step = s->step, lower = s->lower, end = (float)(s->width - 1);
    const float add = s->add, cover = s->cover * (1.0f / 255), burn = s->burn * (1.0f / 255);
    const int last = s->width - 1;
    _Pragma("clang loop vectorize(enable) interleave(disable)") for (int i = 0; i < count; i++) {
        float x = start + (float)i * step;
        x = x > 0 ? x : 0;
        x = x < end ? x : end;
        int a = (int)x, b = a < last ? a + 1 : last;
        float f = x - (float)a;
        float w3 = f * lower, w2 = lower - w3, w1 = f - w3, w0 = 1 - f - w2;
        unsigned p = above[a], q = above[b], r = below[a], t = below[b], old = out[i], new = 0;
#define MIX(shift) \
    ((float)(int)(p >> shift & 255) * w0 + (float)(int)(q >> shift & 255) * w1 + (float)(int)(r >> shift & 255) * w2 + \
     (float)(int)(t >> shift & 255) * w3)
        float keep = 1 - MIX(24) * cover;
#define CHANNEL(shift) \
    { \
        float c = MIX(shift); \
        float d = c * add + (float)(int)(old >> shift & 255) * (keep - c * burn) + 0.5f; \
        d = d < 255 ? d : 255; \
        new |= (unsigned)(int)d << shift; \
    }
        CHANNEL(0)
        CHANNEL(8)
        CHANNEL(16)
        out[i] = new;
    }
}

void edilpir_lay_base(unsigned *out, int count, const Span *s) { lay(out, count, s); }

#ifdef __x86_64__
__attribute__((target("avx2"))) void edilpir_lay_wide(unsigned *out, int count, const Span *s) { lay(out, count, s); }
#endif
