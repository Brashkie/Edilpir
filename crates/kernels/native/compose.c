/* Las cuentas de los nodos de composición, por tramos de fila y en planos: todos los rojos
 * seguidos, después los verdes y los azules. No usa la biblioteca de C. `Span` debe
 * coincidir con la de compose.zig, y los números de cada cuenta también.
 * La versión con AVX2 da lo mismo que la otra en cualquier procesador. */

#pragma STDC FP_CONTRACT OFF

typedef struct {
    const float *in[4][3];
    float *out[3];
    /* Lo que hay hasta cada punto y qué parte de él lo tapa. */
    const float *depth, *cover;
    float v[16];
    int mode, x, y, seed;
} Span;

#define INLINE static inline __attribute__((always_inline))
#define LOOP _Pragma("clang loop vectorize(enable) interleave(disable)") for (int i = 0; i < n; i++)

INLINE float least(float a, float b) { return a < b ? a : b; }
INLINE float greatest(float a, float b) { return a > b ? a : b; }
/* Con las dos cosas ya hechas: así no hay saltos, y se hace para varios puntos a la vez. */
INLINE float choose(int yes, float a, float b) { return yes ? a : b; }
INLINE float size(float x) { return __builtin_fabsf(x); }
INLINE float within(float x) { return greatest(least(x, 1), 0); }
INLINE float luma(float r, float g, float b) { return r * 0.2126f + g * 0.7152f + b * 0.0722f; }
INLINE int bits(float x) { int i; __builtin_memcpy(&i, &x, 4); return i; }
INLINE float real(int i) { float x; __builtin_memcpy(&x, &i, 4); return x; }
INLINE float root(float x) { return __builtin_sqrtf(x); }

/* Logaritmo y potencia de dos, con seis cifras buenas. */
INLINE float log_two(float x) {
    int i = bits(x), e = (i - 0x3F3504F3) >> 23;
    float m = real(i - (int)((unsigned)e << 23)), s = (m - 1) / (m + 1), q = s * s;
    return (float)e + 2.885390082f * s * (1 + q * (0.333333333f + q * (0.2f + q * 0.142857143f)));
}
INLINE float two_to(float x) {
    x = greatest(least(x, 126), -126);
    int i = (int)(x + 127.5f) - 127;
    float y = (x - (float)i) * 0.693147181f;
    float p = 1 + y * (1 + y * (0.5f + y * (0.166666667f + y * (0.0416666667f + y * (0.00833333333f + y * 0.00138888889f)))));
    return p * real((i + 127) << 23);
}
INLINE float power(float x, float p) { return choose(x > 1e-30f, two_to(p * log_two(greatest(least(x, 1e30f), 1e-30f))), 0); }

/* Un número de 0 a 1 que parece al azar. */
INLINE float chance(unsigned x, unsigned y, unsigned z) {
    unsigned h = x * 0x8DA6B343u ^ y * 0xD8163841u ^ z * 0xCB1AB31Fu;
    h = (h ^ (h >> 15)) * 0x2C1B3C6Du;
    h = (h ^ (h >> 12)) * 0x297A2D39u;
    return (float)(int)((h ^ (h >> 15)) >> 8) * (1.0f / 16777216.0f);
}

#define A(k) in[0][k][i]
#define B(k) in[1][k][i]
#define PLANES for (int k = 0; k < 3; k++)

INLINE void step(int op, int n, const Span *restrict s) {
    const float *in[4][3], *v = s->v;
    for (int j = 0; j < 4; j++) PLANES in[j][k] = s->in[j][k];
    float *restrict r = s->out[0], *restrict g = s->out[1], *restrict b = s->out[2];
    const int mode = s->mode;
    switch (op) {
    case 0: { /* Resultado: cuánto de lo nuevo y cuánto de lo que había. */
        const float t = v[0];
        PLANES {
            float *restrict o = s->out[k];
            LOOP o[i] = greatest(B(k) + (A(k) - B(k)) * t, 0);
        }
        break;
    }
    case 2: { /* Distancia: desde y uno partido por el tramo. */
        const float *restrict depth = s->depth, *restrict cover = s->cover;
        const float from = v[0], per = v[1];
        LOOP {
            float t = (depth[i] - from) * per;
            t = choose(mode == 2, size(t), choose(mode == 1, 1 - two_to(-3 * greatest(t, 0)), t));
            /* Donde no hay nada, lo más lejos posible. */
            t = within(t) * cover[i] + 1 - cover[i];
            r[i] = t, g[i] = t, b[i] = t;
        }
        break;
    }
    case 4: { /* Forma: centro y uno partido por la mitad de cada lado, en píxeles. */
        const float x0 = (float)s->x + 0.5f - v[0], y = ((float)s->y + 0.5f - v[1]) * v[3], step_x = v[2], soft = v[4];
        const float away = size(y), high = y * y;
        LOOP {
            float x = size((x0 + (float)i) * step_x);
            float d = choose(mode == 0, root(x * x + high), choose(mode == 1, greatest(x, away), away));
            float t = within((1 - d) * soft + 0.5f);
            t = t * t * (3 - 2 * t);
            r[i] = t, g[i] = t, b[i] = t;
        }
        break;
    }
    case 5: { /* Tono: una matriz y el contraste. */
        const float power_ = v[9];
        const float *m = v;
        LOOP {
            float x = A(0), y = A(1), z = A(2);
            r[i] = greatest(m[0] * x + m[1] * y + m[2] * z, 0);
            g[i] = greatest(m[3] * x + m[4] * y + m[5] * z, 0);
            b[i] = greatest(m[6] * x + m[7] * y + m[8] * z, 0);
        }
        if (power_ != 1) PLANES {
            float *restrict o = s->out[k];
            LOOP o[i] = power(o[i] * 5.55555556f, power_) * 0.18f;
        }
        break;
    }
    case 6: /* Sombras y luces: lo que se suma, uno partido por gama, y lo que multiplica. */
        PLANES {
            float *restrict o = s->out[k];
            const float lift = v[k], bend = v[3 + k], gain = v[6 + k];
            LOOP {
                float x = A(k) * gain;
                o[i] = greatest(x + lift * (1 - least(x, 1)), 0);
            }
            if (bend != 1) LOOP o[i] = power(o[i], bend);
        }
        break;
    case 7: { /* Degradado: desde y uno partido por el tramo. */
        const float from = v[0], per = v[1];
        LOOP {
            float t = (luma(A(0), A(1), A(2)) - from) * per;
            t = choose(mode == 2, choose(t >= 0.5f, 1, 0), within(t));
            t = choose(mode == 0, t * t * (3 - 2 * t), t);
            r[i] = in[1][0][i] + (in[2][0][i] - in[1][0][i]) * t;
            g[i] = in[1][1][i] + (in[2][1][i] - in[1][1][i]) * t;
            b[i] = in[1][2][i] + (in[2][2][i] - in[1][2][i]) * t;
        }
        break;
    }
#define BLEND(what) \
    PLANES { \
        float *restrict o = s->out[k]; \
        LOOP { \
            float x = A(k), y = B(k), t = luma(in[2][0][i], in[2][1][i], in[2][2][i]); \
            o[i] = x + ((what) - x) * t; \
        } \
    } \
    break;
    case 8:
        switch (mode) {
        case 0: BLEND(y)
        case 1: BLEND(x * y)
        case 2: BLEND(x + y)
        case 3: BLEND(greatest(x - y, 0))
        case 4: BLEND(x + y * greatest(1 - x, 0))
        case 5: BLEND(choose(x < 0.5f, 2 * x * y, x + (2 * y - 1) * greatest(1 - x, 0)))
        default: BLEND(size(x - y))
        }
        break;
#define MATHS(what) \
    PLANES { \
        float *restrict o = s->out[k]; \
        LOOP { \
            float x = A(k), y = B(k); \
            o[i] = greatest(least(what, 1e6f), -1e6f); \
        } \
    } \
    break;
    case 9:
        switch (mode) {
        case 0: MATHS(x + y)
        case 1: MATHS(x - y)
        case 2: MATHS(x * y)
        case 3: MATHS(choose(y != 0, x / choose(y != 0, y, 1), 0))
        case 4: MATHS(power(x, y))
        case 5: MATHS(least(x, y))
        default: MATHS(greatest(x, y))
        }
        break;
    case 10: { /* Máscara de color: el tono buscado, lo que se admite y uno partido por el borde. */
        LOOP {
            float x = A(0), y = A(1), z = A(2), sum = x + y + z + 1e-4f;
            float d0 = x / sum - v[0], d1 = y / sum - v[1], d2 = z / sum - v[2];
            float t = within(1 - (root(d0 * d0 + d1 * d1 + d2 * d2) - v[3]) * v[4]);
            /* En lo casi negro el tono no significa nada. */
            t = t * within(sum * 50);
            r[i] = t, g[i] = t, b[i] = t;
        }
        break;
    }
    case 11: { /* Tonos planos: los pasos, y uno partido por ellos. */
        LOOP {
            float x = A(0), y = A(1), z = A(2), l = luma(x, y, z) + 1e-6f;
            float q = (float)(int)(least(root(l), 8) * v[0] + 0.5f) * v[1];
            float t = greatest(q * q, 0.0004f) / l;
            r[i] = x * t, g[i] = y * t, b[i] = z * t;
        }
        break;
    }
    case 12: { /* Grano. */
        LOOP {
            unsigned x = (unsigned)(s->x + i);
            float t = chance(x, (unsigned)s->y, (unsigned)s->seed) + chance(x, (unsigned)s->y, (unsigned)s->seed + 77u) - 1;
            t = greatest(1 + t * v[0], 0);
            r[i] = A(0) * t, g[i] = A(1) * t, b[i] = A(2) * t;
        }
        break;
    }
    case 20: { /* Lo que pasa de un umbral, teñido. */
        LOOP {
            float x = A(0), y = A(1), z = A(2), l = luma(x, y, z);
            float t = greatest(l - v[0], 0) / greatest(l, 1e-6f);
            /* Un punto suelto muy brillante no debe llenar la imagen. */
            r[i] = least(x * t, 64) * v[1], g[i] = least(y * t, 64) * v[2], b[i] = least(z * t, 64) * v[3];
        }
        break;
    }
    case 21: /* Lo claro que se ve. */
        LOOP r[i] = root(least(luma(A(0), A(1), A(2)), 4));
        break;
    case 22: { /* Cómo de cerca está: en una cara plana cambia siempre igual. */
        const float *restrict depth = s->depth, *restrict cover = s->cover;
        LOOP r[i] = cover[i] / greatest(depth[i], 1e-3f);
        break;
    }
    case 23: { /* Contorno: las filas de arriba, del centro y de abajo, a izquierda, centro y derecha. */
        const float from = v[0], per = v[1];
        LOOP {
            float a = in[0][0][i], c = in[0][1][i], e = in[0][2][i], d = in[1][0][i], o = in[1][1][i], f = in[1][2][i];
            float h = in[2][0][i], j = in[2][1][i], q = in[2][2][i], t;
            if (mode == 0) {
                float x = e + 2 * f + q - a - 2 * d - h, y = h + 2 * j + q - a - 2 * c - e;
                t = root(x * x + y * y) * 0.25f;
            } else {
                float x = d + f - 2 * o, y = c + j - 2 * o, z = a + q - 2 * o, w = e + h - 2 * o;
                t = greatest(greatest(size(x), size(y)), greatest(size(z), size(w))) / greatest(greatest(greatest(d, f), greatest(c, j)), greatest(o, 1e-6f));
            }
            t = within((t - from) * per);
            t = t * t * (3 - 2 * t);
            r[i] = t, g[i] = t, b[i] = t;
        }
        break;
    }
    }
}

/* Suma varias filas, cada una con su peso. Con ello se desenfoca, a lo alto y a lo ancho. */
INLINE void weigh(float *restrict out, const float *const *rows, const float *weights, int count, int n) {
    int k = 0;
    for (int i = 0; i < n; i++) out[i] = 0;
    for (; k + 4 <= count; k += 4) {
        const float *restrict a = rows[k], *restrict b = rows[k + 1], *restrict c = rows[k + 2], *restrict d = rows[k + 3];
        const float w0 = weights[k], w1 = weights[k + 1], w2 = weights[k + 2], w3 = weights[k + 3];
        LOOP out[i] += a[i] * w0 + b[i] * w1 + c[i] * w2 + d[i] * w3;
    }
    for (; k < count; k++) {
        const float *restrict a = rows[k];
        const float w = weights[k];
        LOOP out[i] += a[i] * w;
    }
}

/* La mitad de puntos. `in` tiene uno de más por delante y dos por detrás. */
INLINE void halve(float *restrict out, const float *restrict in, int n) {
    LOOP out[i] = (in[2 * i - 1] + in[2 * i + 2]) * 0.125f + (in[2 * i] + in[2 * i + 1]) * 0.375f;
}

/* El doble. `in` tiene uno de más por cada lado. */
INLINE void twice(float *restrict out, const float *restrict in, int n) {
    typedef float Four __attribute__((vector_size(16)));
    int i = 0;
    for (; i + 4 <= n; i += 4) {
        Four own, before, after;
        __builtin_memcpy(&own, in + i, 16), __builtin_memcpy(&before, in + i - 1, 16), __builtin_memcpy(&after, in + i + 1, 16);
        before = own * 0.75f + before * 0.25f, after = own * 0.75f + after * 0.25f;
        Four low = __builtin_shufflevector(before, after, 0, 4, 1, 5), high = __builtin_shufflevector(before, after, 2, 6, 3, 7);
        __builtin_memcpy(out + 2 * i, &low, 16), __builtin_memcpy(out + 2 * i + 4, &high, 16);
    }
    for (; i < n; i++) {
        out[2 * i] = in[i] * 0.75f + in[i - 1] * 0.25f;
        out[2 * i + 1] = in[i] * 0.75f + in[i + 1] * 0.25f;
    }
}

/* Lo que hay en unos sitios de un plano, contados desde el centro del primer punto. Fuera:
 * nada, la imagen otra vez, la imagen del revés, o el borde. */
INLINE void pick(float *restrict out, const float *restrict in, const float *restrict xs, const float *restrict ys, int w, int h, int mode, int n) {
    const float wide = (float)w, tall = (float)h;
    const int right = w - 1, bottom = h - 1;
    LOOP {
        float x = greatest(least(xs[i], 1e6f), -1e6f), y = greatest(least(ys[i], 1e6f), -1e6f), keep = 1;
        if (mode == 0) {
            keep = within(x + 1) * within(wide - x) * within(y + 1) * within(tall - y);
        } else if (mode < 3) {
            const float p = mode == 1 ? wide : 2 * wide, q = mode == 1 ? tall : 2 * tall;
            float a = (x + 0.5f) / p, b = (y + 0.5f) / q;
            a -= (float)((int)a - (a < 0)), b -= (float)((int)b - (b < 0));
            x = a * p - 0.5f, y = b * q - 0.5f;
            /* Con la imagen otra vez, no llega nunca a pasarse. */
            x = choose(x > wide - 0.5f, p - 1 - x, x), y = choose(y > tall - 0.5f, q - 1 - y, y);
        }
        x = greatest(least(x, wide - 1), 0), y = greatest(least(y, tall - 1), 0);
        int i0 = (int)x, j0 = (int)y, i1 = i0 < right ? i0 + 1 : right, j1 = j0 < bottom ? j0 + 1 : bottom;
        float fx = x - (float)i0, fy = y - (float)j0;
        float a = in[j0 * w + i0], b = in[j0 * w + i1], c = in[j1 * w + i0], d = in[j1 * w + i1];
        out[i] = ((a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy) * keep;
    }
}

#define VERSIONS(SUFFIX, TARGET) \
    TARGET void edilpir_compose_step_##SUFFIX(int op, int n, const Span *s) { step(op, n, s); } \
    TARGET void edilpir_compose_weigh_##SUFFIX(float *out, const float *const *rows, const float *weights, int count, int n) { weigh(out, rows, weights, count, n); } \
    TARGET void edilpir_compose_halve_##SUFFIX(float *out, const float *in, int n) { halve(out, in, n); } \
    TARGET void edilpir_compose_twice_##SUFFIX(float *out, const float *in, int n) { twice(out, in, n); } \
    TARGET void edilpir_compose_pick_##SUFFIX(float *out, const float *in, const float *xs, const float *ys, int w, int h, int mode, int n) { \
        switch (mode) { \
        case 0: pick(out, in, xs, ys, w, h, 0, n); break; \
        case 1: pick(out, in, xs, ys, w, h, 1, n); break; \
        case 2: pick(out, in, xs, ys, w, h, 2, n); break; \
        default: pick(out, in, xs, ys, w, h, 3, n); \
        } \
    }

VERSIONS(base, )
#ifdef __x86_64__
VERSIONS(wide, __attribute__((target("avx2"))))
#endif
