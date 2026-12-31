//! Entrada al render del núcleo (`native/render.zig`).

use crate::shader::Node;
use crate::tasks::{Pool, Raw};
use crate::{Instance, Pixel};
use std::ptr::NonNull;
use std::sync::Arc;
use std::time::Duration;

type P = [f32; 3];
/// Escena que recorre el trazador. Solo la conoce el núcleo.
#[repr(C)]
pub struct Scene {
    _private: [u8; 0],
}

type Trace = unsafe extern "C" fn(*const Scene, u32, u32, u32, u32, u32, *mut Pixel);
type Prepare = unsafe extern "C" fn(*const Pixel, *mut f32, *mut f32, i32, i32, i32, i32, f32);
type Filter =
    unsafe extern "C" fn(*const f32, *const f32, *mut f32, i32, i32, i32, i32, i32, i32, f32);
type Develop = unsafe extern "C" fn(*const Pixel, *const f32, *mut [f32; 4], i32, i32, i32, i32);
type Resolve = unsafe extern "C" fn(*const Pixel, *const f32, *mut u32, i32, i32, i32, i32, f32);

/// Los núcleos del render para un nivel de CPU.
#[repr(C)]
pub struct Table {
    /// (escena, x0, y0, x1, y1, muestra, píxeles)
    pub(crate) trace: Trace,
    /// (píxeles, luz, guía, ancho, separación, y0, y1, escala de la
    /// profundidad). Cada búfer son 4 planos
    /// que empiezan cada `separación` valores.
    pub(crate) prepare: Prepare,
    /// (luz, guía, luz filtrada, ancho, alto, separación, y0, y1, paso, tolerancia)
    pub(crate) filter: Filter,
    /// (píxeles, luz o nulo, salida, ancho, separación, y0, y1, exposición)
    pub(crate) resolve: Resolve,
    /// (píxeles, luz o nulo, salida, ancho, separación, y0, y1)
    pub(crate) develop: Develop,
}

/// El objetivo de la cámara y el acabado de la imagen: `Lens` de `native/lens.zig`. Con todo
/// a cero no cambia nada.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
#[repr(C)]
pub struct Lens {
    /// Radio de la abertura, en metros: a más, más se desenfoca lo que no está a `focus`.
    pub aperture: f32,
    /// Distancia a la que se enfoca, o 0 para enfocar lo que haya en el centro.
    pub focus: f32,
    /// En pasos: cada uno dobla la luz.
    pub exposure: f32,
    /// De -1 a 1.
    pub contrast: f32,
    pub saturation: f32,
    pub warmth: f32,
    /// De 0 a 1.
    pub bloom: f32,
    pub vignette: f32,
}

impl Lens {
    pub fn to_array(self) -> [f32; 8] {
        [self.aperture, self.focus, self.exposure, self.contrast, self.saturation, self.warmth, self.bloom, self.vignette]
    }

    pub fn from_array([aperture, focus, exposure, contrast, saturation, warmth, bloom, vignette]: [f32; 8]) -> Lens {
        Lens { aperture, focus, exposure, contrast, saturation, warmth, bloom, vignette }
    }
}

/// Lo que hace falta de cada objeto, además de su `Instance`.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Shape {
    pub position: P,
    pub rotation: P,
    pub scale: P,
    /// Caja de la malla, en sus ejes.
    pub lo: P,
    pub hi: P,
    /// Luz que da por unidad de área, o 0.
    pub brightness: f32,
    pub positions: *const P,
    pub triangles: *const [u32; 3],
    /// Triángulos, o 0 si no se ve.
    pub count: usize,
}

// SAFETY: solo señala datos que nadie cambia; leerlos es cosa de `Render::set_scene`.
unsafe impl Send for Shape {}

#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct World {
    pub sun_azimuth: f32,
    pub sun_elevation: f32,
    pub sun_strength: f32,
    pub sky_strength: f32,
    /// 1 si es una atmósfera; 0, un degradado.
    pub sky: u32,
    pub haze: f32,
    /// Gravedad y viento, que aquí no cuentan.
    pub rest: [f32; 3],
    pub lens: Lens,
}

#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Camera {
    pub eye: P,
    pub forward: P,
    pub right: P,
    pub up: P,
    pub tan_half_fov: f32,
}

#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Light {
    pub sun_direction: P,
    pub sun: P,
    pub zenith: P,
    pub horizon: P,
    pub ground: P,
}

#[repr(C)]
struct Shown {
    light: Light,
    width: u32,
    height: u32,
    passes: u32,
    lamp_count: u32,
    pixels: *mut Pixel,
}

/// Coincide con `View` de `native/render.zig`.
#[repr(C)]
struct View {
    nodes: *const Node,
    count: usize,
    z: *const f32,
    near: f32,
    tan_half_fov: f32,
    frame: u32,
    guests: *const RawGuest,
    guest_count: usize,
}

/// Coincide con `Guest` de `native/compose.zig`.
#[repr(C)]
struct RawGuest {
    op: u32,
    mode: u32,
    which: u32,
    width: u32,
    height: u32,
    pixels: *const u32,
}

/// Una imagen que usan los nodos de la composición, además de la escena: algo del montaje, o la
/// silueta de un objeto.
#[derive(Clone, Debug, PartialEq)]
pub struct Guest {
    /// Para quién es: lo que da `compose::wants`.
    pub of: (u32, u32, u32),
    /// Puede medir otra cosa que la escena.
    size: (u32, u32),
    /// `0xAARRGGBB`, con el color sin oscurecer.
    pixels: Vec<u32>,
}

impl Guest {
    pub fn new(of: (u32, u32, u32), (width, height): (usize, usize), pixels: Vec<u32>) -> Guest {
        assert!(pixels.len() == width * height && pixels.len() < 1 << 30);
        Guest { of, size: (width as u32, height as u32), pixels }
    }

    pub fn pixels(&self) -> &[u32] {
        &self.pixels
    }

    /// Vale mientras se preste la lista.
    fn raw(list: &[Guest]) -> Vec<RawGuest> {
        let one = |g: &Guest| RawGuest { op: g.of.0, mode: g.of.1, which: g.of.2, width: g.size.0, height: g.size.1, pixels: g.pixels.as_ptr() };
        list.iter().map(one).collect()
    }
}

unsafe extern "C" {
    fn edilpir_render_open(pool: *mut Raw, table: *const Table) -> *mut Shown;
    fn edilpir_render_close(render: *mut Shown);
    fn edilpir_render_scene(
        render: *mut Shown, instances: *mut Instance, shapes: *const Shape, count: usize, world: *const World,
    );
    fn edilpir_render_compose(render: *mut Shown, nodes: *const Node, count: usize, frame: u32, guests: *const RawGuest, guest_count: usize);
    fn edilpir_render_watch(render: *mut Shown, list: *const Outline, count: usize, marks: *const u64, objects: usize);
    fn edilpir_finish_view(pool: *mut Raw, lens: *const Lens, view: *const View, width: usize, height: usize, image: *mut u32);
    fn edilpir_render_finish(render: *mut Shown, lens: *const Lens);
    fn edilpir_render_view(render: *mut Shown, camera: *const Camera, width: u32, height: u32);
    fn edilpir_render_advance(render: *mut Shown, budget: u64) -> bool;
    fn edilpir_render_resolve(render: *mut Shown, denoise: bool, exposure: f32, out: *mut u32);
    fn edilpir_render_blend(sums: *mut [u16; 4], image: *mut u32, pixels: usize, count: u32);
    fn edilpir_render_polish(image: *const u32, out: *mut u32, width: usize, height: usize);
    fn edilpir_render_fit(small: *const u32, from: *const [usize; 2], out: *mut u32, size: *const [usize; 2]);
    fn edilpir_render_enlarge(small: *const u32, out: *mut u32, width: usize, height: usize);
}

/// La silueta de un objeto, que se mide al trazar: así sigue el desenfoque y lo que se ve a
/// través de un cristal.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
#[repr(C)]
pub struct Outline {
    /// 1 si se quiere entera, aunque algo la tape.
    pub mode: u32,
    /// Lo que eligen los nodos, desde 1.
    pub which: u32,
}

/// Las que se pueden medir a la vez.
pub const MOST_OUTLINES: usize = 64;

/// Los nodos de la composición, el fotograma, para lo que cambia en cada uno, y las imágenes que
/// usan. La que falte se ve negra.
#[derive(Clone, Copy, Debug, Default)]
pub struct Steps<'a> {
    pub nodes: &'a [Node],
    pub frame: u32,
    pub guests: &'a [Guest],
}

/// Lo lejos que está cada punto de una imagen.
#[derive(Clone, Copy, Debug)]
pub struct Depth<'a> {
    /// `near / z`, o 0 donde no hay nada.
    pub z: &'a [f32],
    pub near: f32,
    pub tan_half_fov: f32,
}

/// Hace la composición y pone el acabado, sin el desenfoque, a una imagen que ya está hecha.
pub fn finish_view(
    pool: &Pool, lens: &Lens, steps: Steps, depth: Option<Depth>, (width, height): (usize, usize), image: &mut [u32],
) {
    assert_eq!(image.len(), width * height);
    assert!(depth.is_none_or(|d| d.z.len() == image.len()));
    let guests = Guest::raw(steps.guests);
    let view = View {
        guests: guests.as_ptr(),
        guest_count: guests.len(),
        nodes: steps.nodes.as_ptr(),
        count: steps.nodes.len(),
        z: depth.map_or(std::ptr::null(), |d| d.z.as_ptr()),
        near: depth.map_or(1.0, |d| d.near),
        tan_half_fov: depth.map_or(1.0, |d| d.tan_half_fov),
        frame: steps.frame,
    };
    // SAFETY: la imagen, las distancias y las demás imágenes miden lo que se dice.
    unsafe { edilpir_finish_view(pool.raw(), lens, &view, width, height, image.as_mut_ptr()) };
}

pub struct Render {
    raw: NonNull<Shown>,
    /// El núcleo las señala.
    instances: Vec<Instance>,
    /// También; se suelta después de cerrar.
    _pool: Arc<Pool>,
}

// SAFETY: es el único dueño de lo que señala, y lo que señalan las instancias no cambia.
unsafe impl Send for Render {}

impl Render {
    pub fn new(pool: Arc<Pool>, table: &Table) -> Render {
        // SAFETY: el reparto sigue abierto mientras viva `_pool`; la tabla se copia.
        let raw = unsafe { edilpir_render_open(pool.raw(), table) };
        Render { raw: NonNull::new(raw).expect("memoria"), instances: Vec::new(), _pool: pool }
    }

    fn shown(&self) -> &Shown {
        // SAFETY: vive tanto como `self` y solo cambia con `&mut self`.
        unsafe { self.raw.as_ref() }
    }

    /// Una lista vacía con el sitio de la anterior. Hasta la próxima escena no hay ninguna.
    pub fn take_instances(&mut self) -> Vec<Instance> {
        let mut list = std::mem::take(&mut self.instances);
        // SAFETY: con cero elementos no se lee ninguna lista.
        unsafe { self.set_scene(Vec::new(), &[], &World { sun_azimuth: 0.0, sun_elevation: 0.0, sun_strength: 0.0, sky_strength: 0.0, sky: 0, haze: 0.0, rest: [0.0; 3], lens: Lens::default() }) };
        list.clear();
        list
    }

    /// Carga la escena y descarta lo acumulado. El núcleo completa las instancias.
    ///
    /// # Safety
    /// Todo lo que señalan `instances` y `shapes` tiene que ser válido y, lo de las
    /// primeras, seguir vivo y sin cambios hasta la siguiente llamada.
    pub unsafe fn set_scene(&mut self, instances: Vec<Instance>, shapes: &[Shape], world: &World) {
        assert_eq!(instances.len(), shapes.len());
        self.instances = instances;
        let (list, count) = (self.instances.as_mut_ptr(), shapes.len());
        // SAFETY: mismas longitudes; lo demás lo promete quien llama.
        unsafe { edilpir_render_scene(self.raw.as_ptr(), list, shapes.as_ptr(), count, world) };
    }

    /// Cambia el acabado sin descartar lo acumulado; la abertura y el enfoque, no.
    pub fn set_finish(&mut self, lens: &Lens) {
        // SAFETY: solo copia los valores.
        unsafe { edilpir_render_finish(self.raw.as_ptr(), lens) };
    }

    /// Cambia la composición sin descartar lo acumulado.
    pub fn set_steps(&mut self, steps: Steps) {
        let guests = Guest::raw(steps.guests);
        // SAFETY: el núcleo los comprueba y los copia, y las imágenes miden lo que dicen.
        unsafe { edilpir_render_compose(self.raw.as_ptr(), steps.nodes.as_ptr(), steps.nodes.len(), steps.frame, guests.as_ptr(), guests.len()) };
    }

    /// Qué siluetas hay que medir, y de cuáles es cada objeto: un bit por cada una. Si no son
    /// las de antes, descarta lo acumulado. Con otra escena hay que volver a decirlo.
    pub fn watch(&mut self, list: &[Outline], marks: &[u64]) {
        assert!(list.len() <= MOST_OUTLINES && (list.is_empty() || marks.len() == self.instances.len()));
        // SAFETY: medidas comprobadas; el núcleo las copia.
        unsafe { edilpir_render_watch(self.raw.as_ptr(), list.as_ptr(), list.len(), marks.as_ptr(), marks.len()) };
    }

    /// Cambia la vista y descarta lo acumulado.
    pub fn set_view(&mut self, camera: &Camera, width: usize, height: usize) {
        let [w, h] = [width, height].map(|n| u32::try_from(n).expect("imagen demasiado grande"));
        // Los planos del filtro se cuentan con 32 bits.
        assert!(width * height < 1 << 30, "imagen demasiado grande");
        // SAFETY: reserva lo que necesita.
        unsafe { edilpir_render_view(self.raw.as_ptr(), camera, w, h) };
    }

    /// Traza hasta acabar la pasada actual o agotar el tiempo. Devuelve si la pasada ha
    /// terminado.
    pub fn advance(&mut self, budget: Duration) -> bool {
        let budget = u64::try_from(budget.as_nanos()).unwrap_or(u64::MAX);
        // SAFETY: `set_scene` garantiza que la escena sigue viva.
        unsafe { edilpir_render_advance(self.raw.as_ptr(), budget) }
    }

    /// Convierte lo acumulado en imagen, con reducción de ruido opcional.
    pub fn resolve(&mut self, denoise: bool, exposure: f32, out: &mut [u32]) {
        assert_eq!(out.len(), self.size().0 * self.size().1);
        // SAFETY: sitio justo.
        unsafe { edilpir_render_resolve(self.raw.as_ptr(), denoise, exposure, out.as_mut_ptr()) };
    }

    pub fn size(&self) -> (usize, usize) {
        (self.shown().width as usize, self.shown().height as usize)
    }

    /// Muestras por píxel terminadas.
    pub fn passes(&self) -> u32 {
        self.shown().passes
    }

    /// Triángulos que se muestrean como lámparas.
    pub fn lamp_count(&self) -> usize {
        self.shown().lamp_count as usize
    }

    /// Lo acumulado; nada si aún no hay ninguna pasada.
    pub fn pixels(&self) -> &[Pixel] {
        let (width, height) = self.size();
        if self.passes() == 0 {
            return &[];
        }
        // SAFETY: con una pasada completa están escritos todos.
        unsafe { std::slice::from_raw_parts(self.shown().pixels, width * height) }
    }

    /// Para cambiar la luz que ha salido de la escena. Lo acumulado no se descarta.
    pub fn light_mut(&mut self) -> &mut Light {
        // SAFETY: como en `shown`, con acceso exclusivo.
        unsafe { &mut self.raw.as_mut().light }
    }

    /// Deja de muestrear las lámparas: solo iluminan cuando un rayo da con ellas.
    pub fn forget_lamps(&mut self) {
        // SAFETY: como en `light_mut`.
        unsafe { self.raw.as_mut().lamp_count = 0 };
        self.instances.iter_mut().for_each(|i| i.light_density = 0.0);
    }
}

impl Drop for Render {
    fn drop(&mut self) {
        // SAFETY: se cierra una vez.
        unsafe { edilpir_render_close(self.raw.as_ptr()) };
    }
}

/// Suma una imagen más de la misma vista y deja en `image` la media de todas. `count` es
/// cuántas van con esta, hasta 128.
pub fn blend(sums: &mut Vec<[u16; 4]>, image: &mut [u32], count: u32) {
    assert!((1..=128).contains(&count) && (count == 1 || sums.len() == image.len()));
    sums.resize(image.len(), [0; 4]);
    // SAFETY: las dos listas miden lo mismo.
    unsafe { edilpir_render_blend(sums.as_mut_ptr(), image.as_mut_ptr(), image.len(), count) };
}

/// Quita los dientes de sierra de una imagen de `width` × `height`. `room` guarda la de antes.
pub fn polish(image: &mut [u32], room: &mut Vec<u32>, (width, height): (usize, usize)) {
    assert!(image.len() == width * height);
    room.clear();
    room.extend_from_slice(image);
    // SAFETY: las dos miden lo mismo.
    unsafe { edilpir_render_polish(room.as_ptr(), image.as_mut_ptr(), width, height) };
}

/// Estira `small`, que mide `from`, hasta que mida `size`.
pub fn fit(small: &[u32], from: [usize; 2], out: &mut [u32], size: [usize; 2]) {
    assert!(small.len() == from[0] * from[1] && out.len() == size[0] * size[1]);
    // SAFETY: las medidas acaban de comprobarse.
    unsafe { edilpir_render_fit(small.as_ptr(), &from, out.as_mut_ptr(), &size) };
}

/// Amplía al doble `small`, que mide la mitad de `width` × `height` redondeada hacia arriba.
pub fn enlarge(small: &[u32], out: &mut [u32], (width, height): (usize, usize)) {
    assert!(small.len() == width.div_ceil(2) * height.div_ceil(2) && out.len() == width * height);
    // SAFETY: las medidas acaban de comprobarse.
    unsafe { edilpir_render_enlarge(small.as_ptr(), out.as_mut_ptr(), width, height) };
}
