#include "edilpir.h"

// Gira, y crece y mengua. Se enciende cuando el jugador está cerca.
void al_actualizar(Objeto yo, float segundos) {
    float *m = memoria(yo);
    m[0] += segundos;
    girar(yo, 0, 60 * segundos, 0);

    float parte = m[0] - (int)m[0];
    float grande = 1 + 0.2f * (parte < 0.5f ? parte : 1 - parte);
    poner_tamano(yo, grande, grande, grande);

    brillar(yo, distancia(yo, jugador()) < 3 ? 4 : 0);
}
