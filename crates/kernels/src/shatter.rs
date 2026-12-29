//! Entrada segura a las piezas en que se rompe un objeto (`native/shatter.zig`).

use std::ffi::c_void;

type Point = [f32; 3];

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u32)]
pub enum BreakKind {
    /// Trozos parecidos.
    #[default]
    Chunks,
    /// Pequeños alrededor de un golpe y grandes lejos.
    Hit,
    /// Alargados en vertical.
    Splinters,
    Bricks,
}

/// Cómo se rompe un objeto.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Breaking {
    pub kind: BreakKind,
    pub count: u32,
    pub seed: u32,
    /// Lo que se separan, en partes de lo que mide el objeto.
    pub gap: f32,
    /// Dónde se golpea, en los ejes del objeto.
    pub from: Point,
}

impl Default for Breaking {
    fn default() -> Self {
        Breaking { kind: BreakKind::Chunks, count: 30, seed: 0, gap: 0.0005, from: [0.0; 3] }
    }
}

/// Más piezas no se pueden pedir.
pub const MOST_PIECES: u32 = 500;

#[repr(C)]
struct Cells {
    positions: *const Point,
    position_count: usize,
    corners: *const u32,
    corner_count: usize,
    ends: *const u32,
    end_count: usize,
    cells: *const [u32; 3],
    cell_count: usize,
}

unsafe extern "C" {
    fn edilpir_shatter_open(
        positions: *const Point, count: usize, triangles: *const [u32; 3], triangle_count: usize, how: *const Breaking,
        out: *mut Cells,
    ) -> *mut c_void;
    fn edilpir_shatter_close(arena: *mut c_void);
}

/// Una celda convexa: puntos, esquinas de sus caras y dónde acaba cada una.
pub struct Cell {
    pub positions: Vec<Point>,
    pub corners: Vec<u32>,
    pub ends: Vec<u32>,
}

/// Las celdas con las que hay que cortar una malla. Ninguna si no mide nada.
pub fn cells(positions: &[Point], triangles: &[[u32; 3]], how: &Breaking) -> Vec<Cell> {
    assert!(triangles.as_flattened().iter().all(|&v| (v as usize) < positions.len()));
    let mut out = std::mem::MaybeUninit::<Cells>::uninit();
    // SAFETY: índices comprobados. El núcleo escribe `out`, y sus listas duran hasta que se cierra;
    // los finales de `cells` van en aumento y no pasan de lo que miden.
    unsafe {
        let arena =
            edilpir_shatter_open(positions.as_ptr(), positions.len(), triangles.as_ptr(), triangles.len(), how, out.as_mut_ptr());
        let out = out.assume_init();
        let list = |from: u32, to: u32| from as usize..to as usize;
        let mut last = [0; 3];
        let mut all = Vec::with_capacity(out.cell_count);
        if out.cell_count > 0 {
            let points = std::slice::from_raw_parts(out.positions, out.position_count);
            let corners = std::slice::from_raw_parts(out.corners, out.corner_count);
            let ends = std::slice::from_raw_parts(out.ends, out.end_count);
            for &cell in std::slice::from_raw_parts(out.cells, out.cell_count) {
                all.push(Cell {
                    positions: points[list(last[0], cell[0])].to_vec(),
                    corners: corners[list(last[1], cell[1])].to_vec(),
                    ends: ends[list(last[2], cell[2])].to_vec(),
                });
                last = cell;
            }
        }
        edilpir_shatter_close(arena);
        all
    }
}
