const e = @import("edilpir.zig");

const deprisa = 2.0;
const vista = 9.0;

// Va hacia el jugador si lo ve, y le hace volver al principio si lo alcanza.
pub fn al_actualizar(yo: e.Objeto, segundos: f32) void {
    const aqui = e.posicion(yo);
    const alla = e.posicion(e.jugador());
    const lejos = e.distancia(yo, e.jugador());
    if (lejos > vista or lejos < 0.1 or !e.hay_paso(aqui, alla)) return;

    e.mirar_a(yo, alla);
    const paso = deprisa * segundos / lejos;
    e.mover(yo, (alla.x - aqui.x) * paso, 0, (alla.z - aqui.z) * paso);
}

pub fn al_tocar(_: e.Objeto, _: e.Objeto) void {
    e.mensaje("¡Te ha pillado!", .{});
    e.perder();
}
