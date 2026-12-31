/* Lo que puede hacer un script de Edilpir, en C y en ensamblador. Para Zig, edilpir.zig.
   Metros, segundos y grados. El eje Y va hacia arriba. */
#pragma once
#include <stdbool.h>

#ifndef __ASSEMBLER__
#ifdef __cplusplus
#error "Los scripts son de C, no de C++"
#endif

/* Un objeto de la escena. 0 es ninguno. */
typedef unsigned int Objeto;
typedef struct { float x, y, z; } Punto;

/* ---- Lo que escribe cada script. Basta con las que hagan falta. */

/* Una vez, al empezar a jugar o al crear una copia. */
void al_empezar(Objeto yo);
/* En cada imagen. `segundos` es lo que ha pasado desde la anterior. */
void al_actualizar(Objeto yo, float segundos);
/* Cuando el jugador empieza a tocarlo. */
void al_tocar(Objeto yo, Objeto jugador);

/* ---- Dónde está todo */

Punto posicion(Objeto o);
Punto giro(Objeto o);
Punto tamano(Objeto o);
void poner(Objeto o, float x, float y, float z);
void poner_giro(Objeto o, float x, float y, float z);
void poner_tamano(Objeto o, float x, float y, float z);
/* Cuánto cambia, no adónde va. Para una velocidad, multiplica por `segundos`. */
void mover(Objeto o, float x, float y, float z);
void girar(Objeto o, float x, float y, float z);
/* Hacia donde mira, según su giro. */
void avanzar(Objeto o, float metros);
/* Lo pone de cara a un punto, sin inclinarlo. */
void mirar_a(Objeto o, Punto p);

/* ---- Objetos */

Objeto jugador(void);
/* Por su nombre en la lista, o 0 si no está. */
Objeto buscar(const char *nombre);
const char *nombre(Objeto o);
bool existe(Objeto o);
bool visible(Objeto o);
void mostrar(Objeto o, bool si);
/* De 0 a 1 cada uno. */
void colorear(Objeto o, float rojo, float verde, float azul);
void brillar(Objeto o, float cuanto);
/* Otro igual, con el mismo script. */
Objeto copiar(Objeto o);
void borrar(Objeto o);
/* Dieciséis números de cada objeto, que empiezan en 0. */
float *memoria(Objeto o);

/* ---- Medir */

float distancia(Objeto a, Objeto b);
/* Si se tocan las cajas que los encierran. */
bool se_tocan(Objeto a, Objeto b);
/* Si no hay nada entre dos puntos. */
bool hay_paso(Punto desde, Punto hasta);
float tiempo(void);
float azar(float desde, float hasta);

/* ---- Teclado y ratón. Una letra se escribe entre comillas simples: 'W'. */

enum { ESPACIO = ' ', INTRO = 256, MAYUS, ARRIBA, ABAJO, IZQUIERDA, DERECHA, BOTON };
/* Mientras está pulsada, y solo en el momento de pulsarla. */
bool tecla(int cual);
bool tecla_pulsada(int cual);
/* Lo que se ha movido desde la imagen anterior, en píxeles. */
float raton_x(void);
float raton_y(void);

/* ---- La partida */

/* Metros que sube el jugador. */
void saltar(float metros);
bool en_suelo(void);
/* Cambia la velocidad del jugador o de un cuerpo con física, en metros por segundo. */
void empujar(Objeto o, float x, float y, float z);
void puntos(float cuantos);
float puntos_total(void);
void ganar(void);
/* El jugador vuelve al principio. */
void perder(void);
void sonar(float hercios, float segundos);
/* En la pantalla, durante unos segundos. Se escribe como en printf. */
void mensaje(const char *formato, ...) __attribute__((format(printf, 1, 2)));
/* En el panel del código, para buscar errores. */
void escribir(const char *formato, ...) __attribute__((format(printf, 1, 2)));
#endif
