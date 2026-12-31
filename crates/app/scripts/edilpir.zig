//! Lo que puede hacer un script de Edilpir, en Zig. Metros, segundos y grados. El eje Y va
//! hacia arriba. Cada cosa está explicada en edilpir.h, donde se llama igual.
//!
//! Un script escribe las que le hagan falta de estas:
//!
//!     pub fn al_empezar(yo: e.Objeto) void
//!     pub fn al_actualizar(yo: e.Objeto, segundos: f32) void
//!     pub fn al_tocar(yo: e.Objeto, jugador: e.Objeto) void

const std = @import("std");

/// Un objeto de la escena. 0 es ninguno.
pub const Objeto = c_uint;
pub const Punto = extern struct { x: f32 = 0, y: f32 = 0, z: f32 = 0 };

pub extern fn posicion(o: Objeto) Punto;
pub extern fn giro(o: Objeto) Punto;
pub extern fn tamano(o: Objeto) Punto;
pub extern fn poner(o: Objeto, x: f32, y: f32, z: f32) void;
pub extern fn poner_giro(o: Objeto, x: f32, y: f32, z: f32) void;
pub extern fn poner_tamano(o: Objeto, x: f32, y: f32, z: f32) void;
pub extern fn mover(o: Objeto, x: f32, y: f32, z: f32) void;
pub extern fn girar(o: Objeto, x: f32, y: f32, z: f32) void;
pub extern fn avanzar(o: Objeto, metros: f32) void;
pub extern fn mirar_a(o: Objeto, p: Punto) void;

pub extern fn jugador() Objeto;
pub extern fn buscar(como: [*:0]const u8) Objeto;
pub extern fn existe(o: Objeto) bool;
pub extern fn visible(o: Objeto) bool;
pub extern fn mostrar(o: Objeto, si: bool) void;
pub extern fn colorear(o: Objeto, rojo: f32, verde: f32, azul: f32) void;
pub extern fn brillar(o: Objeto, cuanto: f32) void;
pub extern fn copiar(o: Objeto) Objeto;
pub extern fn borrar(o: Objeto) void;
/// Dieciséis números de cada objeto, que empiezan en 0.
pub extern fn memoria(o: Objeto) *[16]f32;

pub extern fn distancia(a: Objeto, b: Objeto) f32;
pub extern fn se_tocan(a: Objeto, b: Objeto) bool;
pub extern fn hay_paso(desde: Punto, hasta: Punto) bool;
pub extern fn tiempo() f32;
pub extern fn azar(desde: f32, hasta: f32) f32;

pub const ESPACIO = ' ';
pub const INTRO = 256;
pub const MAYUS = 257;
pub const ARRIBA = 258;
pub const ABAJO = 259;
pub const IZQUIERDA = 260;
pub const DERECHA = 261;
pub const BOTON = 262;
pub extern fn tecla(cual: c_int) bool;
pub extern fn tecla_pulsada(cual: c_int) bool;
pub extern fn raton_x() f32;
pub extern fn raton_y() f32;

pub extern fn saltar(metros: f32) void;
pub extern fn en_suelo() bool;
pub extern fn empujar(o: Objeto, x: f32, y: f32, z: f32) void;
pub extern fn puntos(cuantos: f32) void;
pub extern fn puntos_total() f32;
pub extern fn ganar() void;
pub extern fn perder() void;
pub extern fn sonar(hercios: f32, segundos: f32) void;

const dentro = struct {
    extern fn nombre(o: Objeto) [*:0]const u8;
    extern fn mensaje(formato: [*:0]const u8, ...) void;
    extern fn escribir(formato: [*:0]const u8, ...) void;
};

pub fn nombre(o: Objeto) []const u8 {
    return std.mem.span(dentro.nombre(o));
}

fn texto(espacio: []u8, comptime formato: []const u8, valores: anytype) [*:0]const u8 {
    return std.fmt.bufPrintZ(espacio, formato, valores) catch "(texto demasiado largo)";
}

/// En la pantalla: mensaje("Quedan {d}", .{3});
pub fn mensaje(comptime formato: []const u8, valores: anytype) void {
    var espacio: [240]u8 = undefined;
    dentro.mensaje("%s", texto(&espacio, formato, valores));
}

/// En el panel del código, para buscar errores.
pub fn escribir(comptime formato: []const u8, valores: anytype) void {
    var espacio: [240]u8 = undefined;
    dentro.escribir("%s", texto(&espacio, formato, valores));
}
