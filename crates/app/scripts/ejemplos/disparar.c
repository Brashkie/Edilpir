#include "edilpir.h"

// El objeto es el molde y no se ve. Con el ratón o con la E sale una copia volando.
void al_empezar(Objeto yo) {
    if (memoria(yo)[0] == 0) mostrar(yo, false);
}

void al_actualizar(Objeto yo, float segundos) {
    float *m = memoria(yo);
    if (m[0] == 0) {
        if (!tecla_pulsada(BOTON) && !tecla_pulsada('E')) return;
        Objeto bala = copiar(yo);
        Punto p = posicion(jugador());
        memoria(bala)[0] = 1;
        poner(bala, p.x, p.y, p.z);
        poner_giro(bala, 0, giro(jugador()).y, 0);
        mostrar(bala, true);
        sonar(660, 0.08f);
        return;
    }
    avanzar(yo, 12 * segundos);
    m[1] += segundos;
    if (m[1] > 2) borrar(yo);
}
