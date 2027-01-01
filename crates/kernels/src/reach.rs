//! Entrada segura a lo que pone un objeto sobre otros (`native/reach.zig`).

use crate::geometry::Columns;
use std::marker::PhantomData;

type Point = [f32; 3];

/// Un objeto tal como está puesto.
#[derive(Clone, Copy)]
#[repr(C)]
pub struct Piece<'a> {
    positions: *const Point,
    count: usize,
    triangles: *const [u32; 3],
    triangle_count: usize,
    to_world: Columns,
    owner: PhantomData<&'a ()>,
}

impl<'a> Piece<'a> {
    /// # Safety
    /// Los triángulos tienen que usar solo puntos que existan.
    pub unsafe fn new(positions: &'a [Point], triangles: &'a [[u32; 3]], to_world: Columns) -> Piece<'a> {
        let (count, triangle_count) = (positions.len(), triangles.len());
        Piece { positions: positions.as_ptr(), count, triangles: triangles.as_ptr(), triangle_count, to_world, owner: PhantomData }
    }
}

unsafe extern "C" {
    fn edilpir_reach_fit(own: *const Piece, to_local: *const Columns, other: *const Piece, gap: f32, out: *mut Point) -> bool;
    fn edilpir_reach_drop(own: *const Piece, count: usize, others: *const Piece, other_count: usize) -> f32;
}

/// Los puntos de `own` llevados a la superficie de `other`, y a `gap` de ella. `to_local`
/// es lo inverso de donde está `own`. Nada si `other` no tiene superficie.
pub fn fit(own: &Piece, to_local: &Columns, other: &Piece, gap: f32) -> Option<Vec<Point>> {
    let mut out = vec![[0.0; 3]; own.count];
    // SAFETY: las piezas son válidas, y hay sitio para todos los puntos.
    unsafe { edilpir_reach_fit(own, to_local, other, gap, out.as_mut_ptr()) }.then_some(out)
}

/// Cuánto pueden bajar juntas unas piezas hasta tocar otras o el suelo; negativo si hay que
/// subirlas hasta él.
pub fn drop(own: &[Piece], others: &[Piece]) -> f32 {
    // SAFETY: las piezas son válidas.
    unsafe { edilpir_reach_drop(own.as_ptr(), own.len(), others.as_ptr(), others.len()) }
}
