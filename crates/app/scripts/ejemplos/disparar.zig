const e = @import("edilpir.zig");

// El objeto es el molde y no se ve. Con el ratón o con la E sale una copia volando.
pub fn al_empezar(yo: e.Objeto) void {
    if (e.memoria(yo)[0] == 0) e.mostrar(yo, false);
}

pub fn al_actualizar(yo: e.Objeto, segundos: f32) void {
    const m = e.memoria(yo);
    if (m[0] == 0) {
        if (!e.tecla_pulsada(e.BOTON) and !e.tecla_pulsada('E')) return;
        const bala = e.copiar(yo);
        const p = e.posicion(e.jugador());
        e.memoria(bala)[0] = 1;
        e.poner(bala, p.x, p.y, p.z);
        e.poner_giro(bala, 0, e.giro(e.jugador()).y, 0);
        e.mostrar(bala, true);
        e.sonar(660, 0.08);
        return;
    }
    e.avanzar(yo, 12 * segundos);
    m[1] += segundos;
    if (m[1] > 2) e.borrar(yo);
}
