#include "edilpir.h"

// Una vez, al empezar a jugar.
void al_empezar(Objeto yo) {
}

// En cada imagen. Segundos: lo que ha pasado desde la anterior.
void al_actualizar(Objeto yo, float segundos) {
}

// Cuando el jugador empieza a tocarlo.
void al_tocar(Objeto yo, Objeto quien) {
    mensaje("Has tocado %s", nombre(yo));
}
