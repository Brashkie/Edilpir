//! Forma del árbol de cajas que usa el render: la crea `bvh.zig` y la recorre
//! `trace.zig`. Debe coincidir con `src/lib.rs`.

/// Hijos por nodo.
pub const width = 8;

pub const leaf_bit: u32 = 0x8000_0000;
pub const empty_child: u32 = 0xFFFF_FFFF;

/// Niveles que caben en la pila del recorrido.
pub const max_depth = 80;

/// Un hijo es otro nodo, una hoja (`leaf_bit | índice`) o `empty_child`. La raíz es
/// el nodo 0.
pub const Node = extern struct {
    lo: [3][width]f32,
    hi: [3][width]f32,
    child: [width]u32,
    pad: [width]u32,

    pub const empty: Node = .{ .lo = @splat(@splat(0)), .hi = @splat(@splat(0)), .child = @splat(empty_child), .pad = @splat(0) };
};

/// Hasta cuatro triángulos: una esquina y los dos lados que salen de ella. Los huecos
/// son triángulos sin superficie, con los que ningún rayo choca.
pub const Tri4 = extern struct {
    v0: [3][4]f32,
    e1: [3][4]f32,
    e2: [3][4]f32,
    id: [4]u32,

    pub const empty: Tri4 = .{ .v0 = @splat(@splat(0)), .e1 = @splat(@splat(0)), .e2 = @splat(@splat(0)), .id = @splat(0) };
};
