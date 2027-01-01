//! Lo que tienen en común los nodos de un material y los de la composición: filas,
//! conexiones y valores. Lo que hace cada uno está en `shader.zig` y en `compose.zig`.

const std = @import("std");

/// Sin conectar.
pub const none = std.math.maxInt(u32);
/// Los que caben en una lista.
pub const most = 48;
pub const link_count = 6;
pub const value_count = 12;

/// Una fila de un nodo.
pub const Input = struct {
    name: []const u8,
    /// Dónde está su valor. Sin él, depende de otra cosa si no se conecta.
    slot: ?u8 = null,
    /// Tres números en vez de uno, y si son un color.
    wide: bool = false,
    tint: bool = false,
    /// Solo se escribe: no se le puede conectar nada.
    fixed: bool = false,
    range: ?[2]f32 = null,
    speed: f32 = 0.02,
    start: [3]f32 = @splat(0),
};

pub const Kind = struct { name: []const u8, modes: []const []const u8 = &.{}, inputs: []const Input = &.{} };

/// Un paso del cálculo. Da tres números. Lo que recibe va antes que él en la lista, y el
/// último es el resultado, si `ends`. Debe coincidir con `Node` en `src/shader.rs`.
pub fn Node(comptime Op: type, comptime kinds: []const Kind, comptime ends: bool) type {
    return extern struct {
        op: Op,
        mode: u32 = 0,
        /// De qué nodo sale cada entrada, o `none`.
        links: [link_count]u32 = @splat(none),
        /// Lo que vale cada entrada sin conectar.
        values: [value_count]f32 = @splat(0),
        /// Sitio en el panel, en alturas de letra.
        at: [2]f32 = .{ 0, 0 },

        const Self = @This();

        /// Con sus valores de partida.
        pub fn init(op: Op, mode: u32, at: [2]f32) Self {
            var node: Self = .{ .op = op, .mode = mode, .at = at };
            for (kinds[@intFromEnum(op)].inputs) |i| if (i.slot) |s| {
                for (node.values[s..][0..if (i.wide) 3 else 1], 0..) |*v, k| v.* = i.start[k];
            };
            return node;
        }

        pub fn known(node: *const Self, k: usize) bool {
            return node.links[k] != none;
        }

        /// Si una lista leída de un archivo se puede usar.
        pub fn check(nodes: []const Self) bool {
            if (nodes.len == 0) return true;
            if (nodes.len > most) return false;
            for (nodes, 0..) |*node, i| {
                if (@intFromEnum(node.op) >= kinds.len or (node.op == .output) != (ends and i + 1 == nodes.len)) return false;
                const kind = &kinds[@intFromEnum(node.op)];
                if (node.mode >= @max(kind.modes.len, 1)) return false;
                for (node.links, 0..) |from, k| if (from != none and (from >= i or k >= kind.inputs.len or kind.inputs[k].fixed)) return false;
                for (node.values ++ node.at) |v| if (!(@abs(v) <= 1e9)) return false;
            }
            return true;
        }
    };
}
