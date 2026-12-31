#include "edilpir.h"

#define DEPRISA 2.0f
#define VISTA 9.0f

// Va hacia el jugador si lo ve, y le hace volver al principio si lo alcanza.
void al_actualizar(Objeto yo, float segundos) {
    Objeto quien = jugador();
    Punto aqui = posicion(yo), alla = posicion(quien);
    float lejos = distancia(yo, quien);
    if (lejos > VISTA || lejos < 0.1f || !hay_paso(aqui, alla)) return;

    mirar_a(yo, alla);
    float paso = DEPRISA * segundos / lejos;
    mover(yo, (alla.x - aqui.x) * paso, 0, (alla.z - aqui.z) * paso);
}

void al_tocar(Objeto yo, Objeto quien) {
    mensaje("¡Te ha pillado!");
    perder();
}
