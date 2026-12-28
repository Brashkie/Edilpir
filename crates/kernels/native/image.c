/* Reducción de ruido y conversión a pantalla. Trabaja por filas para que quien
 * llama las reparta entre hilos. No usa la biblioteca de C.
 * Las estructuras deben coincidir con las de src/lib.rs. */

#define JOIN2(a, b) a##b
#define JOIN(a, b) JOIN2(a, b)
#define EXPORT(name) JOIN(name, SUFFIX)

typedef struct {
    float color[3], count;
    float albedo[3], depth;
    float normal[3], pad;
} Pixel;

/* Los datos intermedios van en 4 planos separados `plane` valores, para que
 * cada operación avance por memoria contigua y se vectorice.
 *   luz:  R, G, B, luminosidad. Sin el color de la superficie, para no
 *         emborronar texturas ni bordes.
 *   guía: normal X, Y, Z, profundidad. */
typedef long long Index;
#define VECTORIZE _Pragma("clang loop vectorize(enable)")

static inline float max_f(float a, float b) { return a > b ? a : b; }
static inline float min_f(float a, float b) { return a < b ? a : b; }
static inline float abs_f(float a) { return a < 0 ? -a : a; }

static inline float luma(const float *c) {
    return 0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2];
}

/* Aproxima exp(-x) para x >= 0 y vale 0 desde x = 8. */
static inline float falloff(float x) {
    float m = max_f(0.0f, 1.0f - x * 0.125f);
    m *= m;
    m *= m;
    return m * m;
}

static inline float albedo_of(const Pixel *p, int c) {
    return max_f(p->albedo[c] / max_f(p->count, 1.0f), 0.02f);
}

void EXPORT(edilpir_prepare)(const Pixel *in, float *restrict light, float *restrict guide,
                             int width, int plane_size, int y0, int y1) {
    Index plane = plane_size;
    for (Index i = (Index)y0 * width; i < (Index)y1 * width; i++) {
        const Pixel *p = &in[i];
        float inv = 1.0f / max_f(p->count, 1.0f), rgb[3];
        float len = p->normal[0] * p->normal[0] + p->normal[1] * p->normal[1] +
                    p->normal[2] * p->normal[2];
        float n = len > 0 ? 1.0f / __builtin_sqrtf(len) : 0.0f;
        for (int c = 0; c < 3; c++) {
            rgb[c] = p->color[c] * inv / albedo_of(p, c);
            light[c * plane + i] = rgb[c];
            guide[c * plane + i] = p->normal[c] * n;
        }
        light[3 * plane + i] = luma(rgb);
        guide[3 * plane + i] = p->depth * inv;
    }
}

enum { BLOCK = 256 };

/* Recorta el tramo [x0, x1) para que x + shift caiga dentro de la fila. */
static inline void clip(int x0, int x1, int shift, int width, int *from, int *to) {
    int low = shift < 0 ? -shift : 0, high = shift > 0 ? width - shift : width;
    *from = (x0 > low ? x0 : low) - x0;
    *to = (x1 < high ? x1 : high) - x0;
}

/* Una pasada de filtro à-trous guiado por normal, profundidad y luminosidad.
 * Va vecino a vecino: cada uno se suma de golpe a un bloque de píxeles. */
void EXPORT(edilpir_filter)(const float *restrict in, const float *restrict guide,
                            float *restrict out, int width, int height, int plane_size,
                            int y0, int y1, int step, float tolerance) {
    static const float kernel[3] = {0.375f, 0.25f, 0.0625f};
    Index plane = plane_size;
    for (int y = y0; y < y1; y++) {
        for (int x0 = 0; x0 < width; x0 += BLOCK) {
            int x1 = x0 + BLOCK < width ? x0 + BLOCK : width, size = x1 - x0, from, to;
            Index at = (Index)y * width + x0;
            const float *nx = guide + at, *ny = nx + plane, *nz = ny + plane, *depth = nz + plane;

            /* Media de los vecinos: la referencia no depende de un píxel ruidoso. */
            float mean[BLOCK] = {0}, count[BLOCK] = {0};
            for (int dy = -1; dy <= 1; dy++) {
                if (y + dy < 0 || y + dy >= height) continue;
                for (int dx = -1; dx <= 1; dx++) {
                    const float *q = in + 3 * plane + at + (Index)dy * width + dx;
                    clip(x0, x1, dx, width, &from, &to);
                    VECTORIZE for (int i = from; i < to; i++) {
                        mean[i] += q[i];
                        count[i] += 1.0f;
                    }
                }
            }
            float inv_luma[BLOCK], inv_depth[BLOCK];
            VECTORIZE for (int i = 0; i < size; i++) {
                mean[i] /= count[i];
                inv_luma[i] = 1.0f / (tolerance * mean[i] + 1e-3f);
                inv_depth[i] = 1.0f / max_f(depth[i] * 0.01f * (float)step, 1e-20f);
            }

            float r[BLOCK] = {0}, g[BLOCK] = {0}, b[BLOCK] = {0}, total[BLOCK] = {0};
            for (int dy = -2; dy <= 2; dy++) {
                int qy = y + dy * step;
                if (qy < 0 || qy >= height) continue;
                for (int dx = -2; dx <= 2; dx++) {
                    Index q = (Index)qy * width + x0 + (Index)dx * step;
                    const float *qr = in + q, *qg = qr + plane, *qb = qg + plane, *ql = qb + plane;
                    const float *qx = guide + q, *qn = qx + plane, *qz = qn + plane,
                                *qd = qz + plane;
                    float base = kernel[dx < 0 ? -dx : dx] * kernel[dy < 0 ? -dy : dy];
                    clip(x0, x1, dx * step, width, &from, &to);
                    VECTORIZE for (int i = from; i < to; i++) {
                        float n = max_f(0.0f, nx[i] * qx[i] + ny[i] * qn[i] + nz[i] * qz[i]);
                        n *= n; n *= n; n *= n; n *= n; n *= n; /* potencia 32 */
                        float w = base * n * falloff(abs_f(depth[i] - qd[i]) * inv_depth[i] +
                                                     abs_f(mean[i] - ql[i]) * inv_luma[i]);
                        r[i] += w * qr[i];
                        g[i] += w * qg[i];
                        b[i] += w * qb[i];
                        total[i] += w;
                    }
                }
            }
            /* El cielo no tiene normal: su peso total es cero y se conserva. */
            const float *ir = in + at, *ig = ir + plane, *ib = ig + plane, *il = ib + plane;
            float *or = out + at, *og = or + plane, *ob = og + plane, *ol = ob + plane;
            VECTORIZE for (int i = 0; i < size; i++) {
                float inv = 1.0f / max_f(total[i], 1e-6f);
                int keep = total[i] <= 1e-6f;
                float nr = r[i] * inv, ng = g[i] * inv, nb = b[i] * inv;
                or[i] = keep ? ir[i] : nr;
                og[i] = keep ? ig[i] : ng;
                ob[i] = keep ? ib[i] : nb;
                ol[i] = keep ? il[i] : 0.2126f * nr + 0.7152f * ng + 0.0722f * nb;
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

/* Si `light` es nulo se usa la media sin filtrar. */
void EXPORT(edilpir_resolve)(const Pixel *in, const float *light, unsigned *out,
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
