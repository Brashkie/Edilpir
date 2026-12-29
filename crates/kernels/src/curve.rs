//! Entrada segura a las curvas y a sus mallas (`native/curve.zig`).

use crate::files::{Arena, list};
use std::ffi::c_void;
use std::ptr::null;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u32)]
pub enum CurveKind {
    #[default]
    Tube,
    /// Un corte plano que recorre la línea.
    Ribbon,
    /// La línea gira alrededor del eje vertical.
    Lathe,
    /// Lo que encierra, con grosor.
    Solid,
}

/// Qué malla sale de una línea. Los valores imposibles se cambian por el más cercano que se
/// puede calcular.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Curve {
    /// Uno de `CurveKind`.
    pub kind: u32,
    pub closed: u32,
    /// Del tubo, o media cinta.
    pub radius: f32,
    pub depth: f32,
    pub bevel: f32,
    /// Vueltas que da el corte de punta a punta.
    pub twist: f32,
    /// Lo que gira el torno, en grados.
    pub angle: f32,
    pub sides: u32,
    pub steps: u32,
}

/// Punto por el que pasa.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Knot {
    pub at: [f32; 3],
    /// Por cuánto se multiplica ahí el radio.
    pub width: f32,
    /// Si hace esquina.
    pub sharp: u32,
}

/// Sitio de la línea ya dividida en tramos rectos.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Row {
    pub at: [f32; 3],
    pub width: f32,
    /// Lo recorrido hasta aquí.
    pub run: f32,
    /// Punto del que se viene.
    pub knot: u32,
}

#[repr(C)]
struct Built {
    positions: *const [f32; 3],
    position_count: usize,
    corners: *const u32,
    corner_count: usize,
    ends: *const u32,
    end_count: usize,
    uvs: *const [f32; 2],
}

#[repr(C)]
struct Path {
    rows: *const Row,
    count: usize,
}

/// Malla de una curva; `uvs` va por esquina, o está vacía.
pub struct Shape {
    pub positions: Vec<[f32; 3]>,
    pub corners: Vec<u32>,
    pub ends: Vec<u32>,
    pub uvs: Vec<[f32; 2]>,
}

unsafe extern "C" {
    fn edilpir_curve_clean(curve: *mut Curve);
    fn edilpir_knots_clean(knots: *mut Knot, count: usize);
    fn edilpir_curve_build(curve: *const Curve, knots: *const Knot, count: usize, out: *mut Built) -> *mut c_void;
    fn edilpir_curve_trail(curve: *const Curve, knots: *const Knot, count: usize, out: *mut Path) -> *mut c_void;
}

impl Default for Curve {
    fn default() -> Self {
        Curve { kind: 0, closed: 0, radius: 0.1, depth: 0.02, bevel: 0.0, twist: 0.0, angle: 360.0, sides: 16, steps: 8 }
    }
}

impl Curve {
    pub fn clean(mut self) -> Curve {
        // SAFETY: solo cambia estos valores.
        unsafe { edilpir_curve_clean(&mut self) };
        self
    }

    /// Las que solo miran a lo ancho y a lo alto de sus puntos.
    pub fn is_flat(&self) -> bool {
        self.kind >= CurveKind::Lathe as u32
    }

    /// Si la línea vuelve al principio.
    pub fn loops(&self) -> bool {
        self.closed != 0 || self.kind == CurveKind::Solid as u32
    }

    /// La malla. `None` si los puntos no dan para una.
    pub fn build(&self, knots: &[Knot]) -> Option<Shape> {
        let mut out = Built {
            positions: null(),
            position_count: 0,
            corners: null(),
            corner_count: 0,
            ends: null(),
            end_count: 0,
            uvs: null(),
        };
        // SAFETY: `knots` tiene los que se dicen; las listas duran lo que la respuesta.
        unsafe {
            let arena = edilpir_curve_build(self, knots.as_ptr(), knots.len(), &mut out);
            if arena.is_null() {
                return None;
            }
            let _arena = Arena::new(arena);
            Some(Shape {
                positions: list(out.positions, out.position_count).to_vec(),
                corners: list(out.corners, out.corner_count).to_vec(),
                ends: list(out.ends, out.end_count).to_vec(),
                uvs: list(out.uvs, if out.uvs.is_null() { 0 } else { out.corner_count }).to_vec(),
            })
        }
    }

    /// La línea en tramos rectos; vacía si no hay. Una cerrada no repite el principio.
    pub fn trail(&self, knots: &[Knot]) -> Vec<Row> {
        let mut out = Path { rows: null(), count: 0 };
        // SAFETY: como en `build`.
        unsafe {
            let arena = edilpir_curve_trail(self, knots.as_ptr(), knots.len(), &mut out);
            if arena.is_null() {
                return Vec::new();
            }
            let _arena = Arena::new(arena);
            list(out.rows, out.count).to_vec()
        }
    }
}

impl Knot {
    pub fn new(x: f32, y: f32, z: f32) -> Knot {
        Knot { at: [x, y, z], width: 1.0, sharp: 0 }
    }

    pub fn clean(list: &mut [Knot]) {
        // SAFETY: se dan los que hay.
        unsafe { edilpir_knots_clean(list.as_mut_ptr(), list.len()) };
    }
}
