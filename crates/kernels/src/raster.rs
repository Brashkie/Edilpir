//! Entrada al rasterizador del núcleo (`native/raster.zig`).
//!
//! El núcleo parte cada imagen en trabajos independientes; aquí se reparten entre
//! los hilos que ofrece quien llama.

use crate::render::World;
use crate::tasks::Pool;
use crate::{Look, Span};
use std::ffi::c_void;
use std::sync::Arc;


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
    /// Lo que solo cuenta para la vista con luz: la normal de cada vértice, o nulo si no se
    /// ve suave, y de qué está hecho.
    pub normals: *const [f32; 3],
    pub metallic: f32,
    pub roughness: f32,
    pub emission: f32,
    pub glass: f32,
    pub ior: f32,
    /// Normales, rugosidad y metal en imágenes, si las hay.
    pub maps: [crate::Map; 3],
    pub relief_strength: f32,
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

/// Cómo se ilumina la vista.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
#[repr(u32)]
pub enum Style {
    /// Con luces de estudio que siguen a la cámara.
    #[default]
    Solid,
    /// Como en el render: sol, cielo, sombras, reflejos y cristal.
    Material,
    /// Sus aristas sobre una silueta oscura.
    Wire,
}

/// Con ella, la vista se ilumina después de saber qué hay en cada píxel: `Lit` de
/// `native/look.zig`.
#[derive(Clone, Copy)]
#[repr(C)]
pub struct Lit<'a> {
    draw: Draw,
    glow: Option<&'a RawGlow>,
    style: Style,
    pass: u32,
    shift: [f32; 2],
    creases: bool,
}

impl<'a> Lit<'a> {
    /// `pass` es cuántas veces se ha dibujado ya la misma vista. Con `Style::Material` hace
    /// falta `glow`.
    pub fn new(style: Style, glow: Option<&'a Glow>, pass: u32, creases: bool) -> Lit<'a> {
        let glow = glow.filter(|_| style == Style::Material).map(|g| {
            // SAFETY: lo creó `Glow::new` y vive lo mismo que él.
            unsafe { &*g.raw }
        });
        let style = if style == Style::Material && glow.is_none() { Style::Solid } else { style };
        // La primera, en el centro; las demás, repartidas por el píxel (sucesión R2).
        let part = |step: f64| ((0.5 + pass as f64 * step).fract() - 0.5) as f32;
        Lit { draw: crate::best().lit, glow, style, pass, shift: [part(0.7548776662466927), part(0.5698402909980532)], creases }
    }
}

pub(crate) type Draw = unsafe extern "C" fn(*const c_void, u32, u32, u32, u32);

/// La luz de la vista de materiales. Solo la conoce el núcleo.
#[repr(C)]
struct RawGlow {
    _private: [u8; 0],
}

/// Desde dónde se hace el mapa de sombras.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Sun {
    pub eye: [f32; 3],
    pub right: [f32; 3],
    pub up: [f32; 3],
    pub forward: [f32; 3],
    pub tan_half_fov: f32,
    pub near: f32,
}

unsafe extern "C" {
    fn edilpir_glow_open(pool: *mut crate::tasks::Raw) -> *mut RawGlow;
    fn edilpir_glow_close(glow: *mut RawGlow);
    fn edilpir_glow_update(
        glow: *mut RawGlow, world: *const World, shapes: *const Shape, count: usize, eye: *const [f32; 3], size: u32, sun: *mut Sun,
    ) -> bool;
    fn edilpir_glow_stale(
        sun: *const Sun, size: u32, old: *const Shape, old_count: usize, new: *const Shape, count: usize, tiles: *mut bool, keep: *mut bool,
    ) -> bool;
    fn edilpir_glow_shade(glow: *mut RawGlow, shades: *const f32, size: u32);
}

/// Resume el cielo, los objetos que dan luz y las sombras del sol.
pub struct Glow {
    raw: *mut RawGlow,
    pool: Arc<Pool>,
    /// El mapa de sombras, y para qué se hizo.
    shades: Vec<f32>,
    raster: Raster,
    known: Vec<Shape>,
    sun: Sun,
    /// Qué cuadros del mapa han cambiado, y qué objetos dan en ellos.
    stale: Vec<bool>,
    near: Vec<bool>,
}

// SAFETY: solo se cambia con acceso exclusivo.
unsafe impl Send for Glow {}

impl Glow {
    pub fn new(pool: Arc<Pool>) -> Glow {
        // SAFETY: el reparto entre hilos vive lo mismo que esto.
        let raw = unsafe { edilpir_glow_open(pool.raw()) };
        Glow { raw, pool, shades: Vec::new(), raster: Raster::default(), known: Vec::new(), sun: Sun::default(), stale: Vec::new(), near: Vec::new() }
    }

    /// Pone al día la luz para dibujar `shapes` desde `eye`. Del mapa de sombras solo se
    /// rehace lo que toca algo que se ha movido.
    ///
    /// # Safety
    ///
    /// Como en `Raster::render`.
    pub unsafe fn update(&mut self, world: &World, shapes: &[Shape], eye: [f32; 3]) {
        const SIZE: u32 = 2048;
        let mut sun = Sun::default();
        // SAFETY: `shapes` es válido, como pide esta función.
        let wanted = unsafe { edilpir_glow_update(self.raw, world, shapes.as_ptr(), shapes.len(), &eye, SIZE, &mut sun) };
        if !wanted {
            return;
        }
        // El cristal casi no hace sombra.
        let solid: Vec<Shape> = shapes.iter().filter(|s| s.glass < 0.5 && s.triangle_count > 0).copied().collect();
        let whole = self.shades.is_empty() || sun != self.sun;
        self.stale.resize((SIZE / TILE).pow(2) as usize, false);
        self.near.clear();
        self.near.resize(solid.len(), true);
        // SAFETY: las listas miden eso, y de los objetos de antes solo se miran los números.
        let moved = whole || unsafe {
            edilpir_glow_stale(&sun, SIZE, self.known.as_ptr(), self.known.len(), solid.as_ptr(), solid.len(), self.stale.as_mut_ptr(), self.near.as_mut_ptr())
        };
        if moved {
            self.sun = sun;
            let close: Vec<Shape> = solid.iter().zip(&self.near).filter(|(_, near)| **near).map(|(s, _)| *s).collect();
            self.known = solid;
            // Detrás van los cuadros, que dicen dónde no cambia la sombra sin mirar el mapa.
            self.shades.resize((SIZE * SIZE + (SIZE / BLOCK).pow(2) * 3) as usize, 0.0);
            let view = View {
                eye: sun.eye,
                right: sun.right,
                up: sun.up,
                forward: sun.forward,
                tan_half_fov: sun.tan_half_fov,
                near: sun.near,
                width: SIZE,
                height: SIZE,
                cull: false,
                grid: false,
                ids: false,
            };
            let pool = &self.pool;
            // SAFETY: como arriba.
            unsafe { self.raster.depth(&view, &close, (!whole).then_some(&self.stale), &mut self.shades, pool.threads(), |n, task| pool.run(n, task)) };
        }
        // SAFETY: el mapa mide eso, y no se cambia hasta la próxima llamada.
        unsafe { edilpir_glow_shade(self.raw, self.shades.as_ptr(), SIZE) };
    }
}

impl Drop for Glow {
    fn drop(&mut self) {
        // SAFETY: lo abrió `new`, y se cierra una sola vez.
        unsafe { edilpir_glow_close(self.raw) }
    }
}

/// Lado de los cuadros en que se reparte una imagen (`tile_size` en `native/look.zig`).
const TILE: u32 = 64;
/// Píxeles por lado de los cuadros del mapa de sombras (`block` en `native/look.zig`).
const BLOCK: u32 = 32;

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
    lit: *const c_void,
    stale: *const bool,
}

#[derive(Default)]
#[repr(C)]
struct Plan {
    vertices: usize,
    triangles: usize,
    marks: usize,
    tiles: usize,
    lights: usize,
    spots: usize,
    /// Uno por paso: aristas sin elegir, fundirlas, aristas elegidas, y vértices sin elegir y elegidos.
    wires: [usize; 5],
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
    light: Step,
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
        lit: Option<&Lit>,
        threads: usize,
        run: impl Fn(usize, &(dyn Fn(usize) + Sync)),
        done: impl FnMut(Phase),
    ) -> usize {
        assert_eq!(pixels.len(), view.width as usize * view.height as usize);
        let far = far.map_or(std::ptr::null_mut(), |far| {
            assert_eq!(far.len(), pixels.len());
            far.as_mut_ptr()
        });
        // SAFETY: los búferes miden lo que hace falta, y lo demás lo asegura quien llama.
        unsafe { self.draw(view, shapes, (marks, seen), wires, pixels.as_mut_ptr(), far, lit, (view.ids as u32, std::ptr::null()), threads, run, done) }
    }

    /// Solo lo cerca que está cada píxel, como `far` en `render`. Con `stale`, solo en los
    /// cuadros que dice.
    ///
    /// # Safety
    ///
    /// Como en `render`.
    unsafe fn depth(&mut self, view: &View, shapes: &[Shape], stale: Option<&Vec<bool>>, far: &mut [f32], threads: usize, run: impl Fn(usize, &(dyn Fn(usize) + Sync))) {
        let peaks = view.width.div_ceil(BLOCK) as usize * view.height.div_ceil(BLOCK) as usize * 3;
        assert_eq!(far.len(), view.width as usize * view.height as usize + peaks);
        let stale = stale.map_or(std::ptr::null(), |s| {
            assert_eq!(s.len(), view.width.div_ceil(TILE) as usize * view.height.div_ceil(TILE) as usize);
            s.as_ptr()
        });
        // SAFETY: con 2, el núcleo no toca los píxeles; lo demás, como en `render`.
        unsafe { self.draw(view, shapes, (&[], &mut []), None, std::ptr::null_mut(), far.as_mut_ptr(), None, (2, stale), threads, run, |_| {}) };
    }

    #[allow(clippy::too_many_arguments)]
    unsafe fn draw(
        &mut self,
        view: &View,
        shapes: &[Shape],
        (marks, seen): (&[Mark], &mut [bool]),
        wires: Option<&Wires>,
        pixels: *mut u32,
        far: *mut f32,
        lit: Option<&Lit>,
        (ids, stale): (u32, *const bool),
        threads: usize,
        run: impl Fn(usize, &(dyn Fn(usize) + Sync)),
        mut done: impl FnMut(Phase),
    ) -> usize {
        assert_eq!(seen.len(), marks.len());
        assert!(view.width.max(view.height) <= 16384 && view.width.min(view.height) > 0);
        let wires = wires.map(Wires::raw);
        let frame = Frame {
            shapes: shapes.as_ptr(),
            shape_count: shapes.len(),
            marks: marks.as_ptr(),
            mark_count: marks.len(),
            seen: seen.as_mut_ptr(),
            wires: wires.as_ref().map_or(std::ptr::null(), |w| w),
            pixels,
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
            ids,
            far,
            lit: lit.map_or(std::ptr::null(), |lit| std::ptr::from_ref(lit).cast()),
            stale,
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
        phase(plan.lights, self.table.light);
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
