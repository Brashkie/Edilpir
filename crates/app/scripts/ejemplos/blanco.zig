const e = @import("edilpir.zig");

// Una vez, al empezar a jugar.
pub fn al_empezar(yo: e.Objeto) void {
    _ = yo;
}

// En cada imagen. Segundos: lo que ha pasado desde la anterior.
pub fn al_actualizar(yo: e.Objeto, segundos: f32) void {
    _ = yo;
    _ = segundos;
}

// Cuando el jugador empieza a tocarlo.
pub fn al_tocar(yo: e.Objeto, quien: e.Objeto) void {
    _ = quien;
    e.mensaje("Has tocado {s}", .{e.nombre(yo)});
}
