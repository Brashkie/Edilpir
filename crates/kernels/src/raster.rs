//! Entrada al rasterizador del núcleo (`native/raster.zig`).
//!
//! El núcleo parte cada imagen en trabajos independientes; aquí se reparten entre
//! los hilos que ofrece quien llama.

use crate::{Look, Span};
use std::ffi::c_void;


/// Imagen o una de sus reducciones: píxeles con bytes R, G, B y uno libre.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Level {
    pub texels: *const u32,
    pub width: u32,
    pub height: u32,
}

impl Level {
    /// De ancho, alto y píxeles, si no falta ninguno. Solo vale mientras vivan.
    pub fn new((width, height, pixels): &(usize, usize, Vec<u32>)) -> Option<Level> {
        let whole = !pixels.is_empty() && width.checked_mul(*height) == Some(pixels.len());
        whole.then_some(Level { texels: pixels.as_ptr(), width: *width as u32, height: *height as u32 })
    }
}

/// Objeto que se dibuja.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Shape {
    pub positions: *const [f32; 3],
    pub position_count: usize,
    pub triangles: *const [u32; 3],
    pub triangle_count: usize,
    /// Por triángulo, o nulo.
    pub uvs: *const [[f32; 2]; 3],
    /// Por triángulo, si se resalta; puede haber menos.
    pub highlighted: *const bool,
    pub highlighted_count: usize,
    pub levels: *const Level,
    pub level_count: usize,
    pub transform: [[f32; 3]; 4],
    /// Caja de la malla.
    pub low: [f32; 3],
    pub high: [f32; 3],
    /// Color sin dibujo.
    pub color: [f32; 3],
    /// Aspecto con la imagen entera, si `painted`. Con `PATTERN_IMAGE` tiene que haber
    /// algún nivel, y ninguno vacío.
    pub look: Look,
    pub average: [f32; 3],
    pub painted: bool,
    pub selected: bool,
}

// SAFETY: solo se siguen los punteros en `Raster::render`, que exige que sean
// válidos; hasta entonces son números.
unsafe impl Send for Shape {}
unsafe impl Sync for Shape {}
// SAFETY: como `Shape`.
unsafe impl Send for Level {}
unsafe impl Sync for Level {}

/// Línea o punto sobre la imagen, oculto por lo que tenga delante.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Mark {
    pub from: [f32; 3],
    pub to: [f32; 3],
    pub color: u32,
    /// Grosor en píxeles.
    pub width: u8,
}

/// Las aristas de la malla que se edita y, si se eligen vértices, también ellos, ocultos
/// por lo que tengan delante. Lo hace `select::Model::wires`.
pub struct Wires<'a> {
    pub(crate) positions: &'a [[f32; 3]],
    /// Sus vértices existen.
    pub(crate) edges: &'a [[u32; 2]],
    pub(crate) to_world: [[f32; 3]; 4],
    pub(crate) highlight: &'a Highlight,
}

/// Qué está elegido: por arista y, si se dibujan, por vértice.
pub struct Highlight {
    pub(crate) edges: Vec<bool>,
    pub(crate) points: Option<Vec<bool>>,
}

#[repr(C)]
struct RawWires {
    positions: *const [f32; 3],
    count: usize,
    edges: *const [u32; 2],
    edge_count: usize,
    edges_on: *const bool,
    points_on: *const bool,
    to_world: [[f32; 3]; 4],
}

impl Wires<'_> {
    fn raw(&self) -> RawWires {
        let Highlight { edges, points } = self.highlight;
        assert!(edges.len() == self.edges.len());
        assert!(points.as_ref().is_none_or(|on| on.len() == self.positions.len()));
        RawWires {
            positions: self.positions.as_ptr(),
            count: self.positions.len(),
            edges: self.edges.as_ptr(),
            edge_count: self.edges.len(),
            edges_on: edges.as_ptr(),
            points_on: points.as_ref().map_or(std::ptr::null(), |on| on.as_ptr()),
            to_world: self.to_world,
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub struct View {
    pub eye: [f32; 3],
    pub right: [f32; 3],
    pub up: [f32; 3],
    pub forward: [f32; 3],
    pub tan_half_fov: f32,
    pub near: f32,
    pub width: u32,
    pub height: u32,
    pub cull: bool,
    pub grid: bool,
    pub ids: bool,
}

#[repr(C)]
struct Frame {
    shapes: *const Shape,
    shape_count: usize,
    marks: *const Mark,
    mark_count: usize,
    seen: *mut bool,
    wires: *const RawWires,
    pixels: *mut u32,
    paint: unsafe extern "C" fn(*const Span, *const f32, u32, *mut u32),
    eye: [f32; 3],
    right: [f32; 3],
    up: [f32; 3],
    forward: [f32; 3],
    tan_half_fov: f32,
    near: f32,
    width: u32,
    height: u32,
    threads: u32,
    cull: u32,
    grid: u32,
    ids: u32,
    far: *mut f32,
}

#[derive(Default)]
#[repr(C)]
struct Plan {
    vertices: usize,
    triangles: usize,
    marks: usize,
    tiles: usize,
    spots: usize,
    /// Una por clase: aristas y vértices, sin elegir y elegidos.
    wires: [usize; 4],
    outline: usize,
}

type Step = unsafe extern "C" fn(*mut c_void, usize);

/// Funciones de un nivel de CPU.
#[repr(C)]
pub struct Table {
    create: unsafe extern "C" fn() -> *mut c_void,
    destroy: unsafe extern "C" fn(*mut c_void),
    begin: unsafe extern "C" fn(*mut c_void, *const Frame, *mut Plan) -> bool,
    vertices: Step,
    triangles: Step,
    marks: Step,
    tile: Step,
    spots: Step,
    wires: unsafe extern "C" fn(*mut c_void, usize, usize),
    find_outline: Step,
    draw_outline: Step,
    drawn: unsafe extern "C" fn(*const c_void) -> usize,
}

/// Fases, en orden, para medir cuánto tarda cada una.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Phase {
    Vertices,
    Triangles,
    Tiles,
}

/// Conserva sus búferes entre imágenes.
pub struct Raster {
    table: &'static Table,
    state: *mut c_void,
}

// SAFETY: el estado solo se toca durante `render`, que exige acceso exclusivo.
unsafe impl Send for Raster {}

/// El estado, compartido por los trabajos de una fase.
struct Shared(*mut c_void);
// SAFETY: los trabajos de una fase escriben en partes distintas.
unsafe impl Sync for Shared {}
impl Shared {
    fn get(&self) -> *mut c_void {
        self.0
    }
}

impl Default for Raster {
    fn default() -> Self {
        Raster::new(crate::best())
    }
}

impl Raster {
    pub fn new(level: &crate::Kernels) -> Raster {
        let table = level.raster;
        // SAFETY: sin requisitos.
        let state = unsafe { (table.create)() };
        assert!(!state.is_null(), "no hay memoria suficiente");
        Raster { table, state }
    }

    /// Dibuja en `pixels`, que tiene `width * height`. `seen` recibe qué marcas se
    /// ven. `run(n, tarea)` debe ejecutar la tarea una vez con cada número menor
    /// que `n`, en cualquier hilo, y volver al terminar. `done` se llama tras cada
    /// fase. `far`, si está, recibe lo cerca que está cada píxel: `near / z`, o 0 si no hay
    /// nada. Devuelve cuántos triángulos se han dibujado.
    ///
    /// # Safety
    ///
    /// Los punteros y longitudes de `shapes` deben ser válidos, y los índices de
    /// sus triángulos, menores que `position_count`.
    #[allow(clippy::too_many_arguments)]
    pub unsafe fn render(
        &mut self,
        view: &View,
        shapes: &[Shape],
        marks: &[Mark],
        seen: &mut [bool],
        wires: Option<&Wires>,
        pixels: &mut [u32],
        far: Option<&mut [f32]>,
        threads: usize,
        run: impl Fn(usize, &(dyn Fn(usize) + Sync)),
        mut done: impl FnMut(Phase),
    ) -> usize {
        assert_eq!(pixels.len(), view.width as usize * view.height as usize);
        assert_eq!(seen.len(), marks.len());
        assert!(far.as_ref().is_none_or(|far| far.len() == pixels.len()));
        assert!(view.width.max(view.height) <= 16384 && !pixels.is_empty());
        let wires = wires.map(Wires::raw);
        let frame = Frame {
            shapes: shapes.as_ptr(),
            shape_count: shapes.len(),
            marks: marks.as_ptr(),
            mark_count: marks.len(),
            seen: seen.as_mut_ptr(),
            wires: wires.as_ref().map_or(std::ptr::null(), |w| w),
            pixels: pixels.as_mut_ptr(),
            paint: crate::best().paint,
            eye: view.eye,
            right: view.right,
            up: view.up,
            forward: view.forward,
            tan_half_fov: view.tan_half_fov,
            near: view.near,
            width: view.width,
            height: view.height,
            threads: threads as u32,
            cull: view.cull as u32,
            grid: view.grid as u32,
            ids: view.ids as u32,
            far: far.map_or(std::ptr::null_mut(), <[f32]>::as_mut_ptr),
        };
        let mut plan = Plan::default();
        // SAFETY: todo lo que indica `frame` vive hasta el final de esta función.
        assert!(unsafe { (self.table.begin)(self.state, &frame, &mut plan) }, "no hay memoria suficiente");
        let state = Shared(self.state);
        let phase = |count: usize, step: Step| {
            // SAFETY: cada número se usa una vez y las fases van en orden.
            run(count, &|i| unsafe { step(state.get(), i) });
        };
        phase(plan.vertices, self.table.vertices);
        done(Phase::Vertices);
        phase(plan.triangles, self.table.triangles);
        phase(plan.marks, self.table.marks);
        done(Phase::Triangles);
        phase(plan.tiles, self.table.tile);
        phase(plan.spots, self.table.spots);
        for (kind, &count) in plan.wires.iter().enumerate() {
            // SAFETY: cada clase empieza cuando la anterior ha acabado; dentro de una, los
            // hilos solo comparten píxeles con escrituras atómicas del mismo valor.
            run(count, &|i| unsafe { (self.table.wires)(state.get(), kind, i) });
        }
        phase(plan.outline, self.table.find_outline);
        phase(plan.outline, self.table.draw_outline);
        done(Phase::Tiles);
        // SAFETY: ya no trabaja ningún hilo.
        unsafe { (self.table.drawn)(self.state) }
    }
}

impl Drop for Raster {
    fn drop(&mut self) {
        // SAFETY: lo creó `create` y nadie más lo tiene.
        unsafe { (self.table.destroy)(self.state) }
    }
}
