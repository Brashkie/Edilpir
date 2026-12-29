//! Entrada segura a la selección del modo edición (`native/select.zig`).

pub use crate::raster::Highlight;
use crate::raster::{Mark, Wires};
use crate::view::Camera;

type Point = [f32; 3];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum Mode {
    Vertex,
    Edge,
    Face,
}

/// La malla que se edita. Los índices tienen que estar dentro de ella.
#[derive(Clone, Copy)]
pub struct Model<'a> {
    pub positions: &'a [Point],
    pub corners: &'a [u32],
    pub ends: &'a [u32],
    /// En orden.
    pub edges: &'a [[u32; 2]],
    pub triangles: &'a [[u32; 3]],
    pub to_world: [Point; 4],
}

/// Lo elegido, en orden: vértices, aristas (dos números cada una) o caras.
#[derive(Clone, Copy)]
pub struct Chosen<'a> {
    pub mode: Mode,
    pub items: &'a [u32],
}

/// Desde dónde se señala, en píxeles.
#[derive(Clone, Copy)]
#[repr(C)]
pub struct Pointer {
    pub camera: Camera,
    pub size: [f32; 2],
    pub mouse: [f32; 2],
}

#[repr(C)]
struct RawModel {
    positions: *const Point,
    count: usize,
    corners: *const u32,
    ends: *const u32,
    face_count: usize,
    edges: *const [u32; 2],
    edge_count: usize,
    triangles: *const [u32; 3],
    triangle_count: usize,
    to_world: [Point; 4],
}

#[repr(C)]
struct RawChosen {
    mode: Mode,
    items: *const u32,
    count: usize,
}

unsafe extern "C" {
    fn edilpir_select_as(s: *const RawModel, c: *const RawChosen, want: Mode, out: *mut u32) -> usize;
    fn edilpir_select_pick(s: *const RawModel, p: *const Pointer, mode: Mode, out: *mut u32) -> bool;
    fn edilpir_select_probes(s: *const RawModel, mode: Mode, out: *mut Mark);
    fn edilpir_select_inside(
        mode: Mode,
        probes: *const Mark,
        seen: *const bool,
        count: usize,
        camera: *const Camera,
        size: *const [f32; 2],
        area: *const [f32; 4],
        out: *mut u32,
    ) -> usize;
    fn edilpir_select_lit(s: *const RawModel, c: *const RawChosen, out: *mut bool);
    fn edilpir_select_on(s: *const RawModel, c: *const RawChosen, want: Mode, out: *mut bool);
}

/// Lista de `room` elementos como mucho.
///
/// # Safety
/// `fill` escribe los primeros, sin pasar de `room`, y devuelve cuántos son.
unsafe fn filled<T: Copy>(room: usize, fill: impl FnOnce(*mut T) -> usize) -> Vec<T> {
    let mut out = Vec::new();
    // SAFETY: lo garantiza quien llama.
    unsafe { refill(&mut out, room, fill) };
    out
}

/// Como `filled`, en una lista que puede tener ya el sitio.
///
/// # Safety
/// Como `filled`.
unsafe fn refill<T: Copy>(out: &mut Vec<T>, room: usize, fill: impl FnOnce(*mut T) -> usize) {
    out.clear();
    out.reserve(room);
    let count = fill(out.as_mut_ptr());
    assert!(count <= room);
    // SAFETY: lo garantiza quien llama.
    unsafe { out.set_len(count) };
}

impl Chosen<'_> {
    fn raw(&self) -> RawChosen {
        let each = if self.mode == Mode::Edge { 2 } else { 1 };
        RawChosen { mode: self.mode, items: self.items.as_ptr(), count: self.items.len() / each }
    }
}

impl<'a> Model<'a> {
    fn raw(&self) -> RawModel {
        // Lo barato se comprueba siempre; que los índices sean de la malla lo garantiza
        // quien la ha hecho, y recorrerlos en cada llamada costaría lo mismo que ella.
        assert!(self.ends.last().map_or(0, |&e| e as usize) == self.corners.len());
        assert!(self.triangles.len() + self.ends.len() * 2 == self.corners.len());
        debug_assert!(self.corners.iter().chain(self.edges.as_flattened()).all(|&v| (v as usize) < self.positions.len()));
        RawModel {
            positions: self.positions.as_ptr(),
            count: self.positions.len(),
            corners: self.corners.as_ptr(),
            ends: self.ends.as_ptr(),
            face_count: self.ends.len(),
            edges: self.edges.as_ptr(),
            edge_count: self.edges.len(),
            triangles: self.triangles.as_ptr(),
            triangle_count: self.triangles.len(),
            to_world: self.to_world,
        }
    }

    fn count(&self, mode: Mode) -> usize {
        match mode {
            Mode::Vertex => self.positions.len(),
            Mode::Edge => self.edges.len(),
            Mode::Face => self.ends.len(),
        }
    }

    /// Números de los elementos de otro modo que corresponden a lo elegido, en orden.
    pub fn select_as(&self, chosen: &Chosen, want: Mode) -> Vec<u32> {
        // SAFETY: la malla está comprobada y hay sitio para todos sus elementos.
        unsafe { filled(self.count(want), |out| edilpir_select_as(&self.raw(), &chosen.raw(), want, out)) }
    }

    /// Lo que se ve bajo el ratón.
    pub fn pick(&self, pointer: &Pointer, mode: Mode) -> Option<u32> {
        let mut out = 0;
        // SAFETY: la malla está comprobada.
        unsafe { edilpir_select_pick(&self.raw(), pointer, mode, &mut out) }.then_some(out)
    }

    /// Marcas para saber qué elementos se ven: una por cada uno, o dos si son caras.
    pub fn probes(&self, mode: Mode, list: &mut Vec<Mark>) {
        let room = self.count(mode) * if mode == Mode::Face { 2 } else { 1 };
        // SAFETY: como en `select_as`; las escribe todas.
        unsafe {
            refill(list, room, |out| {
                edilpir_select_probes(&self.raw(), mode, out);
                room
            })
        }
    }

    /// Por triángulo, si es de una cara elegida.
    pub fn lit(&self, chosen: &Chosen) -> Vec<bool> {
        // SAFETY: como en `select_as`; hay tantos triángulos como suman las caras, y los
        // escribe todos.
        unsafe {
            filled(self.triangles.len(), |out| {
                edilpir_select_lit(&self.raw(), &chosen.raw(), out);
                self.triangles.len()
            })
        }
    }

    /// Qué se resalta de lo que se dibuja encima de la malla.
    pub fn highlight(&self, chosen: &Chosen) -> Highlight {
        let on = |want| {
            let count = self.count(want);
            // SAFETY: como en `select_as`; los escribe todos.
            unsafe {
                filled(count, |out| {
                    edilpir_select_on(&self.raw(), &chosen.raw(), want, out);
                    count
                })
            }
        };
        Highlight { edges: on(Mode::Edge), points: (chosen.mode == Mode::Vertex).then(|| on(Mode::Vertex)) }
    }

    /// Lo que se dibuja encima de la malla.
    pub fn wires(&self, highlight: &'a Highlight) -> Wires<'a> {
        Wires { positions: self.positions, edges: self.edges, to_world: self.to_world, highlight }
    }
}

/// Números de los elementos cuyas marcas se ven y están enteras en un recuadro de la
/// vista: izquierda, arriba, derecha y abajo.
pub fn inside(mode: Mode, probes: &[Mark], seen: &[bool], camera: &Camera, size: [f32; 2], area: [f32; 4]) -> Vec<u32> {
    let count = probes.len().min(seen.len());
    // SAFETY: hay `count` marcas y sitio para todas.
    unsafe {
        filled(count, |out| {
            edilpir_select_inside(mode, probes.as_ptr(), seen.as_ptr(), count, camera, &size, &area, out)
        })
    }
}
