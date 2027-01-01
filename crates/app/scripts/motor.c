/* El programa que ejecuta los scripts de un juego. Edilpir lo pone en marcha aparte, le dice
   en cada imagen cómo está la escena y recoge lo que hay que cambiar. Si un script falla o no
   acaba nunca, se cierra este programa y nada más. */
#include "edilpir.h"
#include <errno.h>
#include <math.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#include <process.h>
#define read _read
#define write _write
#define dup _dup
#define dup2 _dup2
#else
#include <unistd.h>
#endif

/* Coincide con `Seen` en script.rs. */
typedef struct {
    uint32_t id, flags;
    float pose[9], low[3], high[3];
} Visto;

typedef struct {
    Visto v;
    float memoria[16];
    char *nombre;
    int guion;
    bool vivo, empezado;
} Cosa;

struct Guion {
    void (*al_empezar)(Objeto);
    void (*al_actualizar)(Objeto, float);
    void (*al_tocar)(Objeto, Objeto);
};
extern const struct Guion edilpir_guiones[];

/* Lo que se pide. El orden es el de `Ask` en script.rs. */
enum { FIN, COLOCAR, MOSTRAR, COLOREAR, BRILLAR, COPIAR, BORRAR, SALTAR, EMPUJAR, PUNTOS, GANAR, PERDER, SONAR, MENSAJE, ESCRIBIR, PASO, LLEVAR };
enum { OCULTO = 1 };
#define TECLAS 512
#define GRADOS 57.29577951f

static int entrada, salida;
static Cosa *cosas;
static uint32_t *lugar; /* de número de objeto a posición en `cosas`, más uno */
static uint32_t cuantas, cabida, numeros;
static uint32_t siguiente, quien_juega;
static bool teclas[TECLAS], antes[TECLAS], pisa;
static float ahora, raton[2], total;
static unsigned char *cola;
static size_t lleno, hueco;

static void *pedir(void *p, size_t n) {
    p = realloc(p, n);
    if (!p) {
        fprintf(stderr, "no hay memoria\n");
        exit(3);
    }
    return p;
}

static void leer(void *a, size_t n) {
    unsigned char *p = a;
    while (n > 0) {
        int leido = (int)read(entrada, p, n > 1 << 20 ? 1 << 20 : (unsigned)n);
        if (leido < 0 && errno == EINTR) continue;
        /* Edilpir se ha cerrado. */
        if (leido <= 0) exit(0);
        p += leido;
        n -= (size_t)leido;
    }
}

static void echar(void) {
    size_t hecho = 0;
    while (hecho < lleno) {
        size_t falta = lleno - hecho;
        int escrito = (int)write(salida, cola + hecho, falta > 1 << 20 ? 1 << 20 : (unsigned)falta);
        if (escrito < 0 && errno == EINTR) continue;
        if (escrito <= 0) exit(0);
        hecho += (size_t)escrito;
    }
    lleno = 0;
}

static void apuntar(const void *p, size_t n) {
    if (lleno + n > hueco) {
        hueco = (lleno + n) * 2 + 256;
        cola = pedir(cola, hueco);
    }
    memcpy(cola + lleno, p, n);
    lleno += n;
    /* Un script que escribe sin parar no debe llenar la memoria. */
    if (lleno > 1 << 20) echar();
}

static void orden(uint32_t que) { apuntar(&que, 4); }

static Cosa *cosa(Objeto o) {
    if (o == 0 || o > numeros || lugar[o - 1] == 0) return NULL;
    Cosa *c = &cosas[lugar[o - 1] - 1];
    return c->vivo ? c : NULL;
}

static Cosa *nueva(uint32_t id) {
    if (id >= numeros) {
        uint32_t mas = (id + 1) * 2;
        lugar = pedir(lugar, mas * sizeof *lugar);
        memset(lugar + numeros, 0, (mas - numeros) * sizeof *lugar);
        numeros = mas;
    }
    if (lugar[id]) return &cosas[lugar[id] - 1];
    if (cuantas == cabida) {
        cabida = cabida ? cabida * 2 : 256;
        cosas = pedir(cosas, cabida * sizeof *cosas);
    }
    Cosa *c = &cosas[cuantas++];
    memset(c, 0, sizeof *c);
    c->guion = -1;
    c->v.id = id;
    lugar[id] = cuantas;
    return c;
}

static Punto punto(const float *v) { return (Punto){v[0], v[1], v[2]}; }

/* ---- cuando algo falla */

static const char *haciendo = "al empezar";
static Objeto quien_falla;

/* La primera línea es la que entiende script.rs: archivo, línea y qué ha pasado. */
static void fallo(const char *archivo, uint32_t linea, const char *que) {
    fprintf(stderr, "\nFALLO %s:%u: %s (en %s de «%s»)\n", archivo, (unsigned)linea, que, haciendo, nombre(quien_falla));
    _exit(4);
}

static volatile bool en_marcha;

/* Al cerrarse a medias, de qué objeto era: las comprobaciones de Fortran no lo saben. */
static void adios(void) {
    if (en_marcha) fprintf(stderr, "\nEN %s de «%s»\n", haciendo, nombre(quien_falla));
}

/* Un script que no acaba nunca no puede decirlo: lo mira otro hilo. */
#define PACIENCIA 2000
static volatile uint32_t vuelta;

#ifdef _WIN32
__declspec(dllimport) void __stdcall Sleep(unsigned long);
__declspec(dllimport) unsigned __stdcall SetErrorMode(unsigned);

static unsigned __stdcall vigilar(void *nada) {
    (void)nada;
    for (;;) {
        uint32_t antes_iba = vuelta;
        Sleep(PACIENCIA);
        if (en_marcha && vuelta == antes_iba) fallo("?", 0, "no acaba nunca");
    }
}
#else
static void vigilar(int nada) {
    static uint32_t antes_iba;
    (void)nada;
    if (en_marcha && vuelta == antes_iba) fallo("?", 0, "no acaba nunca");
    antes_iba = vuelta;
    alarm(PACIENCIA / 1000);
}
#endif

static void golpe(int cual) {
    signal(cual, SIG_DFL);
    fallo("?", 0, cual == SIGFPE ? "una división entre cero" : cual == SIGILL ? "algo que no se puede hacer" : "ha tocado memoria que no es suya");
}

/* El modo seguro llama a estas al encontrar un error. Todas reciben primero dónde está. */
typedef struct { const char *archivo; uint32_t linea, columna; } Sitio;
#define AVISO(cual, que) \
    void __ubsan_handle_##cual(const Sitio *s) { fallo(s->archivo, s->linea, que); } \
    void __ubsan_handle_##cual##_abort(const Sitio *s) { fallo(s->archivo, s->linea, que); }
AVISO(out_of_bounds, "se sale de la lista")
AVISO(add_overflow, "la suma no cabe en un entero")
AVISO(sub_overflow, "la resta no cabe en un entero")
AVISO(mul_overflow, "el producto no cabe en un entero")
AVISO(negate_overflow, "el número no cabe en un entero")
AVISO(divrem_overflow, "una división entre cero")
AVISO(shift_out_of_bounds, "mueve los bits más de lo que caben")
AVISO(type_mismatch_v1, "usa una dirección que no es de nadie")
AVISO(pointer_overflow, "la dirección se sale de la memoria")
AVISO(load_invalid_value, "usa un valor que no es posible")
AVISO(float_cast_overflow, "el número no cabe en un entero")
AVISO(vla_bound_not_positive, "una lista con un tamaño imposible")
AVISO(nonnull_arg, "pasa una dirección vacía")
AVISO(nonnull_return_v1, "devuelve una dirección vacía")
AVISO(nullability_arg, "pasa una dirección vacía")
AVISO(nullability_return_v1, "devuelve una dirección vacía")
AVISO(invalid_builtin, "un valor que esa función no admite")
AVISO(alignment_assumption, "una dirección mal alineada")
AVISO(function_type_mismatch, "llama a una función de otro tipo")
void __ubsan_handle_builtin_unreachable(const Sitio *s) { fallo(s->archivo, s->linea, "ha llegado a donde no debía"); }
void __ubsan_handle_missing_return(const Sitio *s) { fallo(s->archivo, s->linea, "la función acaba sin devolver nada"); }

/* ---- lo que usan los scripts */

Punto posicion(Objeto o) {
    Cosa *c = cosa(o);
    return c ? punto(c->v.pose) : (Punto){0, 0, 0};
}

Punto giro(Objeto o) {
    Cosa *c = cosa(o);
    return c ? (Punto){c->v.pose[3] * GRADOS, c->v.pose[4] * GRADOS, c->v.pose[5] * GRADOS} : (Punto){0, 0, 0};
}

Punto tamano(Objeto o) {
    Cosa *c = cosa(o);
    return c ? punto(c->v.pose + 6) : (Punto){1, 1, 1};
}

static void cambiar(Objeto o, int desde, float x, float y, float z, bool suma) {
    Cosa *c = cosa(o);
    if (!c) return;
    float *p = c->v.pose + desde, nuevo[3] = {x, y, z};
    for (int i = 0; i < 3; i++) {
        if (suma) nuevo[i] += p[i];
        /* Una división entre cero no debe hacer desaparecer el objeto. */
        if (!isfinite(nuevo[i]) || fabsf(nuevo[i]) > 1e6f) {
            fprintf(stderr, "un número imposible al colocar «%s»\n", nombre(o));
            return;
        }
    }
    for (int i = 0; i < 3; i++) {
        if (desde == 0) {
            c->v.low[i] += nuevo[i] - p[i];
            c->v.high[i] += nuevo[i] - p[i];
        }
        p[i] = nuevo[i];
    }
    /* A un cuerpo con física no se le cambia de sitio: se le da la velocidad que eso supone. */
    orden(suma ? LLEVAR : COLOCAR);
    apuntar(&c->v.id, 4);
    apuntar(c->v.pose, sizeof c->v.pose);
    if (suma) {
        float cuanto[6] = {0};
        cuanto[desde] = x;
        cuanto[desde + 1] = y;
        cuanto[desde + 2] = z;
        apuntar(cuanto, sizeof cuanto);
    }
}

void poner(Objeto o, float x, float y, float z) { cambiar(o, 0, x, y, z, false); }
void poner_giro(Objeto o, float x, float y, float z) { cambiar(o, 3, x / GRADOS, y / GRADOS, z / GRADOS, false); }
void poner_tamano(Objeto o, float x, float y, float z) { cambiar(o, 6, x, y, z, false); }
void mover(Objeto o, float x, float y, float z) { cambiar(o, 0, x, y, z, true); }
void girar(Objeto o, float x, float y, float z) { cambiar(o, 3, x / GRADOS, y / GRADOS, z / GRADOS, true); }

void mirar_a(Objeto o, Punto p) {
    Punto aqui = posicion(o);
    float x = p.x - aqui.x, z = p.z - aqui.z;
    if (x * x + z * z > 1e-10f) poner_giro(o, 0, atan2f(x, z) * GRADOS, 0);
}

void avanzar(Objeto o, float metros) {
    float vuelta_y = giro(o).y / GRADOS;
    mover(o, sinf(vuelta_y) * metros, 0, cosf(vuelta_y) * metros);
}

Objeto jugador(void) { return quien_juega; }

Objeto buscar(const char *como) {
    for (uint32_t i = 0; i < cuantas; i++)
        if (cosas[i].vivo && cosas[i].nombre && strcmp(cosas[i].nombre, como) == 0) return cosas[i].v.id + 1;
    return 0;
}

const char *nombre(Objeto o) {
    Cosa *c = cosa(o);
    return c && c->nombre ? c->nombre : "";
}

bool existe(Objeto o) { return cosa(o) != NULL; }

bool visible(Objeto o) {
    Cosa *c = cosa(o);
    return c && !(c->v.flags & OCULTO);
}

void mostrar(Objeto o, bool si) {
    Cosa *c = cosa(o);
    if (!c || visible(o) == si) return;
    c->v.flags ^= OCULTO;
    orden(MOSTRAR);
    apuntar(&c->v.id, 4);
    orden(si);
}

static float dentro(float v, float menos, float mas) { return v > menos ? (v < mas ? v : mas) : menos; }

void colorear(Objeto o, float rojo, float verde, float azul) {
    Cosa *c = cosa(o);
    if (!c) return;
    float v[3] = {dentro(rojo, 0, 1), dentro(verde, 0, 1), dentro(azul, 0, 1)};
    orden(COLOREAR);
    apuntar(&c->v.id, 4);
    apuntar(v, sizeof v);
}

void brillar(Objeto o, float cuanto) {
    Cosa *c = cosa(o);
    if (!c) return;
    cuanto = dentro(cuanto, 0, 100);
    orden(BRILLAR);
    apuntar(&c->v.id, 4);
    apuntar(&cuanto, 4);
}

Objeto copiar(Objeto o) {
    Cosa *c = cosa(o);
    if (!c || o == quien_juega) return 0;
    /* Edilpir las numera igual. Un bucle sin fin no debe acabar con la memoria. */
    if (cuantas > 200000) return 0;
    uint32_t de = c->v.id, id = siguiente++;
    Visto v = c->v;
    char *como = c->nombre;
    int guion = c->guion;
    c = nueva(id);
    c->v = v;
    c->v.id = id;
    c->nombre = como;
    c->guion = guion;
    c->vivo = true;
    orden(COPIAR);
    apuntar(&de, 4);
    apuntar(&id, 4);
    return id + 1;
}

void borrar(Objeto o) {
    Cosa *c = cosa(o);
    if (!c || o == quien_juega) return;
    c->vivo = false;
    orden(BORRAR);
    apuntar(&c->v.id, 4);
}

float *memoria(Objeto o) {
    static float nada[16];
    Cosa *c = cosa(o);
    if (c) return c->memoria;
    memset(nada, 0, sizeof nada);
    return nada;
}

float distancia(Objeto a, Objeto b) {
    Punto p = posicion(a), q = posicion(b);
    return hypotf(hypotf(p.x - q.x, p.y - q.y), p.z - q.z);
}

bool se_tocan(Objeto a, Objeto b) {
    Cosa *c = cosa(a), *d = cosa(b);
    if (!c || !d || c == d) return false;
    for (int i = 0; i < 3; i++)
        if (c->v.low[i] > d->v.high[i] || d->v.low[i] > c->v.high[i]) return false;
    return true;
}

bool hay_paso(Punto desde, Punto hasta) {
    orden(PASO);
    apuntar(&desde, sizeof desde);
    apuntar(&hasta, sizeof hasta);
    echar();
    uint32_t si;
    leer(&si, 4);
    return si != 0;
}

float tiempo(void) { return ahora; }

float azar(float desde, float hasta) {
    /* Xorshift, de Marsaglia. */
    static uint32_t semilla = 0;
    if (!semilla) semilla = (uint32_t)(uintptr_t)&semilla ^ 0x9E3779B9u ^ (uint32_t)(ahora * 1e6f);
    if (!semilla) semilla = 1;
    semilla ^= semilla << 13;
    semilla ^= semilla >> 17;
    semilla ^= semilla << 5;
    return desde + (hasta - desde) * ((float)(semilla >> 8) / 16777216.0f);
}

bool tecla(int cual) { return cual >= 0 && cual < TECLAS && teclas[cual]; }
bool tecla_pulsada(int cual) { return tecla(cual) && !antes[cual]; }
float raton_x(void) { return raton[0]; }
float raton_y(void) { return raton[1]; }
bool en_suelo(void) { return pisa; }

void saltar(float metros) {
    metros = dentro(metros, 0, 1000);
    orden(SALTAR);
    apuntar(&metros, 4);
}

void empujar(Objeto o, float x, float y, float z) {
    Cosa *c = cosa(o);
    if (!c) return;
    float v[3] = {dentro(x, -200, 200), dentro(y, -200, 200), dentro(z, -200, 200)};
    orden(EMPUJAR);
    apuntar(&c->v.id, 4);
    apuntar(v, sizeof v);
}

void puntos(float cuantos) {
    if (!isfinite(cuantos)) return;
    total += cuantos;
    orden(PUNTOS);
    apuntar(&cuantos, 4);
}

float puntos_total(void) { return total; }
void ganar(void) { orden(GANAR); }
void perder(void) { orden(PERDER); }

void sonar(float hercios, float segundos) {
    float v[2] = {dentro(hercios, 20, 20000), dentro(segundos, 0.01f, 5)};
    orden(SONAR);
    apuntar(v, sizeof v);
}

static void decir(uint32_t como, const char *formato, va_list valores) {
    char texto[240];
    int n = vsnprintf(texto, sizeof texto, formato, valores);
    if (n < 0) return;
    uint32_t largo = n < (int)sizeof texto ? (uint32_t)n : sizeof texto - 1;
    orden(como);
    orden(largo);
    apuntar(texto, largo);
}

void mensaje(const char *formato, ...) {
    va_list valores;
    va_start(valores, formato);
    decir(MENSAJE, formato, valores);
    va_end(valores);
}

void escribir(const char *formato, ...) {
    va_list valores;
    va_start(valores, formato);
    decir(ESCRIBIR, formato, valores);
    va_end(valores);
}

/* Para Fortran, que no tiene funciones con cuantos valores se quieran. Los números van donde
   haya un «%g», y si no lo hay, detrás. */
void edilpir_decir(int en_pantalla, const char *texto, int largo, int cuantos, float a, float b) {
    char junto[240];
    float v[2] = {a, b};
    size_t n = 0;
    int puestos = 0;
    for (int i = 0; i < largo && n < sizeof junto - 32; i++) {
        bool hueco_para = puestos < cuantos && i + 1 < largo && texto[i] == '%' && texto[i + 1] == 'g';
        if (!hueco_para) {
            junto[n++] = texto[i];
            continue;
        }
        n += (size_t)snprintf(junto + n, 32, "%g", v[puestos++]);
        i++;
    }
    while (n > 0 && junto[n - 1] == ' ') n--;
    for (; puestos < cuantos && n < sizeof junto - 32; puestos++) n += (size_t)snprintf(junto + n, 32, " %g", v[puestos]);
    junto[n] = 0;
    (en_pantalla ? mensaje : escribir)("%s", junto);
}

/* ---- lo que llega de Edilpir */

static uint32_t numero(void) {
    uint32_t n;
    leer(&n, 4);
    return n;
}

/* Quién es cada uno: todos al empezar, y después los que aparecen. */
static void presentar(void) {
    for (uint32_t n = numero(); n > 0; n--) {
        Cosa *c = nueva(numero());
        c->guion = (int)numero();
        uint32_t largo = numero();
        c->nombre = pedir(NULL, largo + 1);
        leer(c->nombre, largo);
        c->nombre[largo] = 0;
        c->vivo = true;
    }
}

static void mirar(void) {
    presentar();
    leer(&ahora, 4);
    siguiente = numero();
    quien_juega = numero();
    pisa = numero() != 0;
    leer(raton, sizeof raton);
    leer(&total, 4);
    memcpy(antes, teclas, sizeof teclas);
    memset(teclas, 0, sizeof teclas);
    for (uint32_t n = numero(); n > 0; n--) {
        uint32_t cual = numero();
        if (cual < TECLAS) teclas[cual] = true;
    }
    for (uint32_t n = numero(); n > 0; n--) {
        Visto v;
        leer(&v, sizeof v);
        nueva(v.id)->v = v;
    }
}

int edilpir_motor(void) {
    /* Lo que un script escriba por su cuenta no debe mezclarse con lo que se pide. */
#ifdef _WIN32
    _setmode(0, _O_BINARY);
    _setmode(1, _O_BINARY);
#endif
    entrada = dup(0);
    salida = dup(1);
#ifdef _WIN32
    _setmode(entrada, _O_BINARY);
    _setmode(salida, _O_BINARY);
#endif
    dup2(2, 1);
    setvbuf(stdout, NULL, _IONBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);
    signal(SIGSEGV, golpe);
    signal(SIGILL, golpe);
    signal(SIGFPE, golpe);
#ifdef _WIN32
    /* Sin ventanas de aviso del sistema: el fallo lo cuenta Edilpir. */
    SetErrorMode(3);
    _beginthreadex(NULL, 0, vigilar, NULL, 0, NULL);
#else
    signal(SIGALRM, vigilar);
    alarm(PACIENCIA / 1000);
#endif
    atexit(adios);
    presentar();
    for (;;) {
        float segundos;
        leer(&segundos, 4);
        mirar();
        uint32_t tocados = numero(), *cuales = pedir(NULL, (tocados + 1) * sizeof *cuales);
        leer(cuales, tocados * sizeof *cuales);
        vuelta++;
        en_marcha = true;
        /* Las copias que se hagan ahora empiezan en la imagen siguiente. */
        uint32_t fin = cuantas;
        for (uint32_t i = 0; i < fin; i++) {
            /* La lista puede cambiar de sitio al copiar. */
            const struct Guion *g = cosas[i].guion < 0 ? NULL : &edilpir_guiones[cosas[i].guion];
            uint32_t id = cosas[i].v.id;
            if (!g || !cosas[i].vivo) continue;
            quien_falla = id + 1;
            if (!cosas[i].empezado) {
                cosas[i].empezado = true;
                haciendo = "al_empezar";
                g->al_empezar(id + 1);
            }
            haciendo = "al_tocar";
            for (uint32_t k = 0; k < tocados && cosas[i].vivo; k++)
                if (cuales[k] == id) g->al_tocar(id + 1, quien_juega);
            haciendo = "al_actualizar";
            if (cosas[i].vivo) g->al_actualizar(id + 1, segundos);
        }
        en_marcha = false;
        free(cuales);
        orden(FIN);
        echar();
    }
}
