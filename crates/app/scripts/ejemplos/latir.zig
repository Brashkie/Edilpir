const std = @import("std");
const e = @import("edilpir.zig");

// Gira, y crece y mengua. Se enciende cuando el jugador está cerca.
pub fn al_actualizar(yo: e.Objeto, segundos: f32) void {
    const m = e.memoria(yo);
    m[0] += segundos;
    e.girar(yo, 0, 60 * segundos, 0);

    const grande = 1 + 0.1 * @sin(m[0] * 6);
    e.poner_tamano(yo, grande, grande, grande);

    e.brillar(yo, if (e.distancia(yo, e.jugador()) < 3) 4 else 0);
}
