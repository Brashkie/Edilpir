const e = @import("edilpir.zig");

const alto = 2.2;
const cerca = 3.0;

// Sube cuando el jugador se acerca y baja cuando se va.
pub fn al_actualizar(yo: e.Objeto, segundos: f32) void {
    const subida = &e.memoria(yo)[0];
    const quiere: f32 = if (e.distancia(yo, e.jugador()) < cerca + subida.*) alto else 0;
    const paso = @max(-3 * segundos, @min(3 * segundos, quiere - subida.*));
    subida.* += paso;
    e.mover(yo, 0, paso, 0);
}
