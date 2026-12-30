/* A cuál de unos triángulos está más cerca cada uno de ocho puntos. Es lo que más tarda al
 * buscar choques. No usa la biblioteca de C.
 * La versión con AVX2 no junta productos y sumas, así que da lo mismo que la otra en
 * cualquier procesador. `Face` debe coincidir con la de collide.zig. */

#pragma STDC FP_CONTRACT OFF

typedef struct {
    /* Una esquina, las dos aristas que salen de ella y la normal. */
    float corner[3], ab[3], ac[3], normal[3];
    /* Largo de esas aristas al cuadrado, y su producto. */
    float ab2, ac2, both;
    /* Inversas del largo al cuadrado de las tres aristas. */
    float one, two, three;
} Face;

/* Va con el número del triángulo si lo más cercano cae dentro, y no en una arista. */
#define FLAT 0x80000000u

static inline __attribute__((always_inline)) float clamp01(float x) {
    x = x > 0 ? x : 0;
    return x < 1 ? x : 1;
}

static inline __attribute__((always_inline)) void look(const Face *restrict faces, unsigned count, unsigned first,
                                                       const float (*restrict p)[8], float *restrict best,
                                                       unsigned *restrict which) {
    for (unsigned f = 0; f < count; f++) {
        const Face t = faces[f];
        const unsigned own = first + f;
        const float bc[3] = {t.ac[0] - t.ab[0], t.ac[1] - t.ab[1], t.ac[2] - t.ab[2]};
        _Pragma("clang loop vectorize(enable) interleave(disable)") for (int i = 0; i < 8; i++) {
            float x = p[0][i] - t.corner[0], y = p[1][i] - t.corner[1], z = p[2][i] - t.corner[2];
            float d1 = x * t.ab[0] + y * t.ab[1] + z * t.ab[2];
            float d2 = x * t.ac[0] + y * t.ac[1] + z * t.ac[2];
            float d3 = d1 - t.ab2, d4 = d2 - t.both, d5 = d1 - t.both, d6 = d2 - t.ac2;
            /* Lo que pesa cada esquina: si todas son positivas, cae dentro. */
            float vc = d1 * d4 - d3 * d2, vb = d5 * d2 - d1 * d6, va = d3 * d6 - d5 * d4;
            float height = x * t.normal[0] + y * t.normal[1] + z * t.normal[2];
            /* Si no, lo más cercano está en una de las tres aristas. */
            float u = clamp01(d1 * t.one), v = clamp01(d2 * t.two), w = clamp01((d4 - d3) * t.three);
            float ax = x - u * t.ab[0], ay = y - u * t.ab[1], az = z - u * t.ab[2];
            float bx = x - v * t.ac[0], by = y - v * t.ac[1], bz = z - v * t.ac[2];
            float cx = x - t.ab[0] - w * bc[0], cy = y - t.ab[1] - w * bc[1], cz = z - t.ab[2] - w * bc[2];
            float a = ax * ax + ay * ay + az * az;
            float b = bx * bx + by * by + bz * bz;
            float c = cx * cx + cy * cy + cz * cz;
            float edge = a < b ? a : b;
            edge = c < edge ? c : edge;
            float low = va < vb ? va : vb;
            low = vc < low ? vc : low;
            float d = low > 0 ? height * height : edge;
            unsigned found = low > 0 ? own | FLAT : own;
            which[i] = d < best[i] ? found : which[i];
            best[i] = d < best[i] ? d : best[i];
        }
    }
}

void edilpir_closest_base(const Face *faces, unsigned count, unsigned first, const float (*p)[8], float *best,
                          unsigned *which) {
    look(faces, count, first, p, best, which);
}

#ifdef __x86_64__
__attribute__((target("avx2"))) void edilpir_closest_wide(const Face *faces, unsigned count, unsigned first,
                                                          const float (*p)[8], float *best, unsigned *which) {
    look(faces, count, first, p, best, which);
}
#endif
