//! Nodos de los materiales (`native/shader.zig`).

use crate::Look;

/// Los que puede tener un material.
pub const MOST: usize = 48;

/// Un paso del cálculo de un material. Lo que significa cada número lo sabe el núcleo.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Node {
    pub op: u32,
    pub mode: u32,
    /// De qué nodo anterior sale cada entrada, o `u32::MAX`.
    pub links: [u32; 6],
    pub values: [f32; 12],
    /// Sitio en el panel, en alturas de letra.
    pub at: [f32; 2],
}

/// Nodos que hacen falta para cada cosa, uno por bit.
#[derive(Clone, Copy, Debug, Default)]
#[repr(C)]
pub struct Masks {
    pub color: u64,
    pub shade: u64,
    pub relief: u64,
}

/// Aspecto medio de un material.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Average {
    pub color: [f32; 3],
    pub roughness: f32,
    pub metallic: f32,
    pub glass: f32,
    /// Multiplica la emisión.
    pub glow: f32,
}

unsafe extern "C" {
    fn edilpir_shader_attach(look: *mut Look, nodes: *const Node, count: usize);
    fn edilpir_shader_check(nodes: *const Node, count: usize) -> bool;
    fn edilpir_shader_average(look: *const Look, low: *const [f32; 3], high: *const [f32; 3], out: *mut Average);
}

/// Si se pueden calcular: cada uno usa solo los anteriores y el último es el resultado.
pub fn check(nodes: &[Node]) -> bool {
    // SAFETY: solo lee la lista.
    unsafe { edilpir_shader_check(nodes.as_ptr(), nodes.len()) }
}

/// Le pone unos nodos a un aspecto, que solo vale mientras vivan. Si no se pueden
/// calcular se queda sin ellos.
pub fn attach(look: &mut Look, nodes: &[Node]) {
    if check(nodes) {
        // SAFETY: están comprobados.
        unsafe { edilpir_shader_attach(look, nodes.as_ptr(), nodes.len()) }
    }
}

/// Media del material en una caja. `plain` es lo que vale sin nodos.
///
/// # Safety
/// La imagen y los nodos de `look` tienen que seguir vivos.
pub unsafe fn average(look: &Look, low: [f32; 3], high: [f32; 3], plain: Average) -> Average {
    let mut out = plain;
    // SAFETY: lo garantiza quien llama.
    unsafe { edilpir_shader_average(look, &low, &high, &mut out) };
    out
}
