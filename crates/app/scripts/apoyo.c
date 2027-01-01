/* Lo que las funciones propias de Fortran (escribir, leer, el azar...) esperan encontrar y el
   enlazador de los scripts no trae. */
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

/* Para contar por dónde iba al fallar. Edilpir ya dice la línea. */
__attribute__((weak)) int _Unwind_Backtrace(void *cada, void *dato) {
    (void)cada, (void)dato;
    return 5;
}
__attribute__((weak)) size_t _Unwind_GetIPInfo(void *donde, int *antes) {
    (void)donde;
    *antes = 0;
    return 0;
}

#ifdef _WIN32
#undef stat64
#undef fstat64
__attribute__((weak)) int fstat64(int archivo, struct _stat64 *s) { return _fstat64(archivo, s); }
__attribute__((weak)) int stat64(const char *nombre, struct _stat64 *s) { return _stat64(nombre, s); }
__attribute__((weak)) char *strndup(const char *texto, size_t n) {
    size_t largo = strnlen(texto, n);
    char *copia = malloc(largo + 1);
    if (!copia) return NULL;
    memcpy(copia, texto, largo);
    copia[largo] = 0;
    return copia;
}
#endif
