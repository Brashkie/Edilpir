/* Reducción de ruido y conversión a pantalla. Trabaja por filas para que quien
 * llama las reparta entre hilos. No usa la biblioteca de C.
 * Las estructuras deben coincidir con las de src/lib.rs. */

#define JOIN2(a, b) a##b
#define JOIN(a, b) JOIN2(a, b)
#define EXPORT(name) JOIN(name, SUFFIX)

typedef struct {
    float color[3], count;
    float albedo[3], depth;
    float normal[3], hits;
    float square; /* suma de la luminosidad de cada muestra al cuadrado */
} Pixel;

/* Los datos intermedios van en 4 planos separados `plane` valores, para que
 * cada operación avance por memoria contigua y se vectorice.
 *   luz:  R, G, B, luminosidad. Sin el color de la superficie, para no
 *         emborronar texturas ni bordes.
 *   guía: normal X, Y, Z, profundidad y cuánto ruido queda en la luminosidad. */
typedef long long Index;

/* Con AVX2 los planos van en 16 bits: el límite es la memoria, y así pasa la mitad. Bastan
 * sus once cifras binarias, porque las sumas se hacen siempre en 32 bits. */
#ifdef VECTOR_TAPS
typedef _Float16 Cell;
#else
typedef float Cell;
#endif
/* Lo más que cabe, con margen. */
static const float brightest = 60000.0f;

#define VECTORIZE _Pragma("clang loop vectorize(enable)")

static inline float max_f(float a, float b) { return a > b ? a : b; }
static inline float min_f(float a, float b) { return a < b ? a : b; }

static inline float luma(const float *c) {
    return 0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2];
}

static inline float albedo_of(const Pixel *p, int c) {
    return max_f(p->albedo[c] / max_f(p->count, 1.0f), 0.02f);
}

/* `near` lleva las profundidades a menos de 1. */
void EXPORT(edilpir_prepare)(const Pixel *in, Cell *restrict light, Cell *restrict guide,
                             int width, int plane_size, int y0, int y1, float near) {
    Index plane = plane_size;
    for (Index i = (Index)y0 * width; i < (Index)y1 * width; i++) {
        const Pixel *p = &in[i];
        float inv = 1.0f / max_f(p->count, 1.0f), rgb[3];
        float len = p->normal[0] * p->normal[0] + p->normal[1] * p->normal[1] +
                    p->normal[2] * p->normal[2];
        float n = len > 0 ? 1.0f / __builtin_sqrtf(len) : 0.0f;
        for (int c = 0; c < 3; c++) {
            rgb[c] = min_f(p->color[c] * inv / albedo_of(p, c), brightest);
            light[c * plane + i] = (Cell)rgb[c];
            guide[c * plane + i] = (Cell)(p->normal[c] * n);
        }
        light[3 * plane + i] = (Cell)luma(rgb);
        guide[3 * plane + i] = (Cell)min_f(p->depth * inv * near, brightest);
        /* La desviación de la media, por lo que se apartan de ella las muestras. Con pocas no
         * se sabe bien: cuenta también lo que es corriente. */
        float all = luma(p->color) * inv, spread = max_f(p->square * inv - all * all, 0.0f) * inv;
        float own[3] = {albedo_of(p, 0), albedo_of(p, 1), albedo_of(p, 2)};
        float common = all * 0.7f * (1.0f + inv), sure = p->count / (p->count + 8.0f);
        float noise = __builtin_sqrtf(spread * sure + common * common * inv * (1.0f - sure));
        guide[4 * plane + i] = (Cell)min_f(noise / luma(own), brightest);
    }
}

enum {
    BLOCK = 256,
    REACH = 32, /* lo más lejos que llega un vecino: dos pasos de 16 */
    STRIDE = BLOCK + 2 * REACH + 16,
    ROW = STRIDE * 8, /* cuatro planos de luz y cuatro de guía */
    TAPS_PER_PIXEL = 25
};

/* Vecino: a cuántos valores está y cuánto pesa si todo coincide. */
typedef struct {
    Index offset;
    float base, pad;
} Tap;

/* Trabajo para `taps.S`, que lee estos campos en este orden. */
typedef struct {
    const float *light;  /* primer píxel; cada plano, STRIDE valores más allá */
    const float *center; /* luminosidad media y lo que resta cada diferencia */
    float *sums;         /* rojo, verde, azul y peso, de BLOCK en BLOCK */
    const Tap *taps;
    Index size; /* en píxeles, múltiplo de 8 */
} Taps;

#ifdef VECTOR_TAPS
void edilpir_taps(const Taps *t);
#else
static inline float abs_f(float a) { return a < 0 ? -a : a; }

static void edilpir_taps(const Taps *t) {
    const float *mean = t->center, *per_luma = mean + BLOCK, *per_depth = per_luma + BLOCK;
    const float *nx = t->light + 4 * STRIDE, *ny = nx + STRIDE, *nz = ny + STRIDE,
                *depth = nz + STRIDE;
    float *restrict r = t->sums, *restrict g = r + BLOCK, *restrict b = g + BLOCK,
                    *restrict total = b + BLOCK;
    VECTORIZE for (int i = 0; i < 4 * BLOCK; i++) t->sums[i] = 0;
    for (int k = 0; k < TAPS_PER_PIXEL; k++) {
        const float *q = t->light + t->taps[k].offset, base = t->taps[k].base;
        VECTORIZE for (int i = 0; i < t->size; i++) {
            float n = max_f(0.0f, nx[i] * q[i + 4 * STRIDE] + ny[i] * q[i + 5 * STRIDE] +
                                      nz[i] * q[i + 6 * STRIDE]);
            float fade = max_f(0.0f, 1.0f - abs_f(depth[i] - q[i + 7 * STRIDE]) * per_depth[i] -
                                         abs_f(mean[i] - q[i + 3 * STRIDE]) * per_luma[i]);
            /* La normal pesa elevada a 32, y lo demás, como exp(-8x) con x = 1 - fade. */
            n *= n; n *= n; n *= fade;
            n *= n; n *= n; n *= n;
            float w = base * n;
            r[i] += w * q[i];
            g[i] += w * q[i + STRIDE];
            b[i] += w * q[i + 2 * STRIDE];
            total[i] += w;
        }
    }
}
#endif

/* Trae [from, to) de los cuatro planos de una fila, con ceros donde no hay imagen: sin
 * normal, esos vecinos no pesan nada. */
static inline void fetch(const Cell *restrict in, float *restrict out, Index plane, Index at,
                         int from, int to, int last) {
    for (int p = 0; p < 4; p++, out += STRIDE) {
        const Cell *q = in + p * plane + at;
        for (int i = 0; i < from; i++) out[i] = 0;
        VECTORIZE for (int i = from; i < to; i++) out[i] = (float)q[i];
        for (int i = to; i < last; i++) out[i] = 0;
    }
}

/* La media de cada punto de un trozo de fila con los ocho que lo rodean, o la de sus
 * cuadrados. Se suman primero las columnas, con una de más a cada lado. */
static inline void average(const Cell *in, int width, int height, int x0, int y, int size,
                           int squared, float *restrict out) {
    float column[BLOCK + 2] = {0};
    int x1 = x0 + size, top = y > 0 ? -1 : 0, bottom = y + 1 < height ? 1 : 0;
    int left = x0 > 0 ? -1 : 0, right = x1 < width ? size + 1 : size;
    for (int dy = top; dy <= bottom; dy++) {
        const Cell *q = in + (Index)(y + dy) * width + x0;
        if (squared) {
            VECTORIZE for (int i = left; i < right; i++) column[i + 1] += (float)q[i] * (float)q[i];
        } else {
            VECTORIZE for (int i = left; i < right; i++) column[i + 1] += (float)q[i];
        }
    }
    float share = 1.0f / ((float)(bottom - top + 1) * 3.0f);
    VECTORIZE for (int i = 0; i < size; i++)
        out[i] = (column[i] + column[i + 1] + column[i + 2]) * share;
    /* En los bordes de la imagen falta una columna, o las dos. */
    if (left == 0) out[0] *= width > 1 ? 1.5f : 3.0f;
    if (right == size && width > 1) out[size - 1] *= size > 1 || x0 > 0 ? 1.5f : 1.0f;
}

/* Una pasada de filtro à-trous guiado por normal, profundidad y luminosidad. `tolerance` es
 * cuántas veces el ruido que se espera se pueden apartar dos puntos y ser lo mismo. */
void EXPORT(edilpir_filter)(const Cell *restrict in, const Cell *restrict guide,
                            Cell *restrict out, int width, int height, int plane_size,
                            int y0, int y1, int step, float tolerance) {
    static const float kernel[5] = {0.0625f, 0.25f, 0.375f, 0.25f, 0.0625f};
    Index plane = plane_size;
    int reach = 2 * step;
    Tap taps[TAPS_PER_PIXEL];
    for (int k = 0; k < TAPS_PER_PIXEL; k++) {
        int row = k / 5, dx = k % 5 - 2;
        taps[k] = (Tap){(Index)(row - 2) * ROW + dx * step, kernel[row] * kernel[dx + 2], 0};
    }
    /* Las cinco filas de vecinos de un bloque, ya en 32 bits y juntas en la caché. */
    _Alignas(64) float rows[5][ROW], center[3][BLOCK], sums[4][BLOCK];
    for (int y = y0; y < y1; y++) {
        for (int x0 = 0; x0 < width; x0 += BLOCK) {
            int x1 = x0 + BLOCK < width ? x0 + BLOCK : width, size = x1 - x0;
            int last = (size + 7) / 8 * 8;
            Index at = (Index)y * width + x0;
            /* Columnas de `rows` que caen dentro de la imagen. */
            int from = x0 < reach ? REACH - x0 : REACH - reach;
            int to = width - x1 < reach ? REACH + width - x0 : REACH + size + reach;
            for (int row = 0; row < 5; row++) {
                int qy = y + (row - 2) * step, inside = qy >= 0 && qy < height;
                Index q = (Index)(inside ? qy : 0) * width + x0 - REACH;
                fetch(in, rows[row], plane, q, inside ? from : 0, inside ? to : 0, REACH + last + reach);
                fetch(guide, rows[row] + 4 * STRIDE, plane, q, inside ? from : 0, inside ? to : 0,
                      REACH + last + reach);
            }

            /* Media de los vecinos: la referencia no depende de un píxel ruidoso. Lo mismo
             * con el ruido que se espera. */
            average(in + 3 * plane, width, height, x0, y, size, 0, center[0]);
            average(guide + 4 * plane, width, height, x0, y, size, 1, center[1]);
            const float *here = rows[2] + REACH, *depth = here + 7 * STRIDE;
            const float *own = here + 3 * STRIDE;
            VECTORIZE for (int i = 0; i < size; i++) {
                /* Más lejos de su valor de lo que explica el ruido, no es ruido. */
                float noise = __builtin_sqrtf(center[1][i]), most = tolerance * 0.3f * noise;
                center[0][i] = own[i] + max_f(-most, min_f(most, center[0][i] - own[i]));
                center[1][i] = 0.125f / (tolerance * noise + 1e-3f);
                center[2][i] = 0.125f / max_f(depth[i] * 0.01f * (float)step, 1e-20f);
            }
            for (int c = 0; c < 3; c++)
                for (int i = size; i < last; i++) center[c][i] = 0;

            Taps job = {here, center[0], sums[0], taps, last};
            edilpir_taps(&job);

            /* El cielo no tiene normal: su peso total es cero y se conserva. */
            const float *r = sums[0], *g = sums[1], *b = sums[2], *total = sums[3];
            const float *ir = here, *ig = ir + STRIDE, *ib = ig + STRIDE, *il = ib + STRIDE;
            Cell *or = out + at, *og = or + plane, *ob = og + plane, *ol = ob + plane;
            VECTORIZE for (int i = 0; i < size; i++) {
                float inv = 1.0f / max_f(total[i], 1e-6f);
                int keep = total[i] <= 1e-6f;
                float nr = r[i] * inv, ng = g[i] * inv, nb = b[i] * inv;
                or[i] = (Cell)(keep ? ir[i] : nr);
                og[i] = (Cell)(keep ? ig[i] : ng);
                ob[i] = (Cell)(keep ? ib[i] : nb);
                ol[i] = (Cell)(keep ? il[i] : 0.2126f * nr + 0.7152f * ng + 0.0722f * nb);
            }
        }
    }
}

/* Curva filmica (ajuste ACES de Narkowicz) y codificación sRGB aproximada. */
static inline unsigned encode(float x) {
    x = max_f(x, 0.0f) * 0.6f;
    x = min_f(x, 1e4f);
    x = x * (2.51f * x + 0.03f) / (x * (2.43f * x + 0.59f) + 0.14f);
    x = min_f(x, 1.0f);
    float a = __builtin_sqrtf(x), b = __builtin_sqrtf(a), c = __builtin_sqrtf(b);
    float s = 0.662002687f * a + 0.684122060f * b - 0.323583601f * c - 0.0225411470f * x;
    return (unsigned)(min_f(max_f(s, 0.0f), 1.0f) * 255.0f + 0.5f);
}

/* La luz de cada píxel, para seguir trabajando con ella. Como `resolve`, sin convertirla. */
void EXPORT(edilpir_develop)(const Pixel *in, const Cell *light, float (*restrict out)[4],
                             int width, int plane_size, int y0, int y1) {
    Index plane = plane_size;
    for (Index i = (Index)y0 * width; i < (Index)y1 * width; i++) {
        const Pixel *p = &in[i];
        float inv = 1.0f / max_f(p->count, 1.0f);
        for (int c = 0; c < 3; c++)
            out[i][c] = max_f(light ? light[c * plane + i] * albedo_of(p, c) : p->color[c] * inv, 0.0f);
        out[i][3] = 0;
    }
}

/* Si `light` es nulo se usa la media sin filtrar. */
void EXPORT(edilpir_resolve)(const Pixel *in, const Cell *light, unsigned *out,
                             int width, int plane_size, int y0, int y1, float exposure) {
    Index plane = plane_size;
    for (long long i = (long long)y0 * width; i < (long long)y1 * width; i++) {
        const Pixel *p = &in[i];
        float inv = 1.0f / max_f(p->count, 1.0f);
        unsigned rgb = 0;
        for (int c = 0; c < 3; c++) {
            float v = light ? light[c * plane + i] * albedo_of(p, c) : p->color[c] * inv;
            rgb = rgb << 8 | encode(v * exposure);
        }
        out[i] = rgb;
    }
}
