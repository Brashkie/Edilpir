//! Nodos de la composición, que cambian la imagen entera (`native/compose.zig`).

use crate::shader::Node;

/// Los nodos que muestran algo de fuera: algo del montaje y un objeto. Lo que eligen está en su
/// primer valor, desde 1.
pub const CLIP: u32 = 19;
pub const OBJECT: u32 = 20;

/// Qué usa un nodo que muestra algo de fuera, si ha elegido algo: `CLIP` u `OBJECT`, su modo y
/// lo que ha elegido.
pub fn wants(node: &Node) -> Option<(u32, u32, u32)> {
    let which = node.values[0];
    let refers = node.op == CLIP || node.op == OBJECT;
    (refers && which >= 1.0).then_some((node.op, if node.op == CLIP { 0 } else { node.mode }, which as u32))
}

unsafe extern "C" {
    fn edilpir_compose_check(nodes: *const Node, count: usize) -> bool;
    fn edilpir_compose_needs_depth(nodes: *const Node, count: usize) -> bool;
}

/// Si se pueden hacer: cada uno usa solo los anteriores y el último es el resultado.
pub fn check(nodes: &[Node]) -> bool {
    // SAFETY: solo lee la lista.
    unsafe { edilpir_compose_check(nodes.as_ptr(), nodes.len()) }
}

/// Si alguno mira la distancia de cada punto.
pub fn needs_depth(nodes: &[Node]) -> bool {
    // SAFETY: solo lee la lista.
    unsafe { edilpir_compose_needs_depth(nodes.as_ptr(), nodes.len()) }
}
