#include "edilpir.h"

#define ALTO 2.2f
#define CERCA 3.0f

// Sube cuando el jugador se acerca y baja cuando se va.
void al_actualizar(Objeto yo, float segundos) {
    float *subida = &memoria(yo)[0];
    float quiere = distancia(yo, jugador()) < CERCA + *subida ? ALTO : 0;
    float paso = 3 * segundos;
    if (quiere < *subida) paso = -paso;
    if ((*subida + paso - quiere) * paso > 0) paso = quiere - *subida;
    *subida += paso;
    mover(yo, 0, paso, 0);
}
