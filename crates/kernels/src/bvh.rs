//! Árbol de cajas del render, construido por el núcleo (`native/bvh.zig`).

use crate::tasks::{Pool, Raw};
use crate::{Node, Tri4};

type Point = [f32; 3];

#[repr(C)]
struct Tree {
    nodes: *mut Node,
    node_count: usize,
    packets: *mut Tri4,
    packet_count: usize,
}

unsafe extern "C" {
    fn edilpir_bvh_mesh(
        positions: *const Point,
        position_count: usize,
        triangles: *const [u32; 3],
        count: usize,
        pool: *mut Raw,
        out: *mut Tree,
    );
    fn edilpir_bvh_boxes(boxes: *const [Point; 2], count: usize, pool: *mut Raw, out: *mut Tree);
    fn edilpir_bvh_free(tree: *mut Tree);
}

/// Nodos y, si es de una malla, sus triángulos en paquetes de cuatro. No cambia.
pub struct Bvh(Tree);

// SAFETY: tiene su propia memoria, que nadie modifica.
unsafe impl Send for Bvh {}
unsafe impl Sync for Bvh {}

impl Bvh {
    fn make(fill: impl FnOnce(*mut Tree)) -> Bvh {
        let none = std::ptr::null_mut();
        let mut tree = Tree { nodes: none, node_count: 0, packets: std::ptr::null_mut(), packet_count: 0 };
        fill(&mut tree);
        assert!(!tree.nodes.is_null(), "índices válidos");
        Bvh(tree)
    }

    pub fn of_mesh(positions: &[Point], triangles: &[[u32; 3]], pool: &Pool) -> Bvh {
        let (p, t) = (positions.as_ptr(), triangles.as_ptr());
        // SAFETY: longitudes exactas; el núcleo comprueba los índices.
        Bvh::make(|out| unsafe {
            edilpir_bvh_mesh(p, positions.len(), t, triangles.len(), pool.raw(), out);
        })
    }

    /// Las hojas son directamente los índices de `boxes`: esquina menor y mayor.
    pub fn of_boxes(boxes: &[[Point; 2]], pool: &Pool) -> Bvh {
        // SAFETY: longitud exacta.
        Bvh::make(|out| unsafe { edilpir_bvh_boxes(boxes.as_ptr(), boxes.len(), pool.raw(), out) })
    }

    pub fn nodes(&self) -> *const Node {
        self.0.nodes
    }

    pub fn packets(&self) -> *const Tri4 {
        self.0.packets
    }
}

impl Drop for Bvh {
    fn drop(&mut self) {
        // SAFETY: lo reservó el núcleo y no se usa más.
        unsafe { edilpir_bvh_free(&mut self.0) };
    }
}
