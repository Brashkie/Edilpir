//! Entrada segura a los archivos del núcleo: imágenes (`native/picture.zig`) y
//! proyectos (`native/project.zig`). Comprueban lo que leen; aquí solo se pasa la
//! memoria de un lado a otro.

use std::ffi::c_void;
use std::marker::PhantomData;

/// Memoria de una respuesta del núcleo.
pub(crate) struct Arena(*mut c_void);

impl Arena {
    pub(crate) fn new(arena: *mut c_void) -> Arena {
        assert!(!arena.is_null(), "sin memoria");
        Arena(arena)
    }
}

impl Drop for Arena {
    fn drop(&mut self) {
        // SAFETY: es una respuesta del núcleo y se libera una sola vez.
        unsafe { edilpir_files_release(self.0) }
    }
}

#[derive(Clone, Copy)]
#[repr(C)]
pub(crate) struct Level {
    pub pixels: *const u32,
    pub width: u32,
    pub height: u32,
}

#[repr(C)]
pub(crate) struct Opened {
    pub levels: [Level; 26],
    pub count: usize,
    mean: [f32; 3],
    pub message: *const u8,
    pub message_size: usize,
}

impl Opened {
    pub fn empty() -> Opened {
        let empty = Level { pixels: std::ptr::null(), width: 0, height: 0 };
        Opened { levels: [empty; 26], count: 0, mean: [0.0; 3], message: std::ptr::null(), message_size: 0 }
    }
}

#[repr(C)]
struct Drawn {
    widths: [u32; 224],
    coverage: *const u8,
    size: usize,
}

unsafe extern "C" {
    fn edilpir_files_release(arena: *mut c_void);
    fn edilpir_picture_open(data: *const u8, size: usize, out: *mut Opened) -> *mut c_void;
    fn edilpir_picture_relief(pixels: *const u32, width: usize, height: usize, out: *mut Opened) -> *mut c_void;
    fn edilpir_picture_write(
        pixels: *const u32,
        raw: *const u8,
        width: usize,
        height: usize,
        out: *mut *const u8,
        size: *mut usize,
    ) -> *mut c_void;
    fn edilpir_font_draw(data: *const u8, size: usize, height: usize, out: *mut Drawn) -> *mut c_void;
    fn edilpir_letters_clean(letters: *mut Letters);
    fn edilpir_letters_build(
        data: *const u8,
        size: usize,
        letters: *const Letters,
        text: *const u8,
        len: usize,
        out: *mut Built,
    ) -> *mut c_void;
    fn edilpir_gif_frame(
        pixels: *const u32,
        last: *mut u32,
        width: usize,
        height: usize,
        first: bool,
        delay: u16,
        out: *mut *const u8,
        size: *mut usize,
    ) -> *mut c_void;
    fn edilpir_jpeg_write(
        pixels: *const u32,
        width: usize,
        height: usize,
        quality: u32,
        out: *mut *const u8,
        size: *mut usize,
    ) -> *mut c_void;
    fn edilpir_project_write(project: *const Project, out: *mut *const u8, size: *mut usize) -> *mut c_void;
    fn edilpir_project_read(
        data: *const u8,
        size: usize,
        out: *mut Project,
        message: *mut *const u8,
        message_size: *mut usize,
    ) -> *mut c_void;
}

/// Lista que viene del núcleo; el puntero de una vacía no sirve.
///
/// # Safety
/// Como `std::slice::from_raw_parts` si `count` no es 0.
pub(crate) unsafe fn list<'a, T>(items: *const T, count: usize) -> &'a [T] {
    // SAFETY: lo garantiza quien llama.
    if count == 0 { &[] } else { unsafe { std::slice::from_raw_parts(items, count) } }
}

/// Imagen con sus reducciones a la mitad, hasta 1x1.
pub struct Picture {
    /// Ancho, alto y píxeles R, G, B y 255, con la fila superior primero.
    pub levels: Vec<(usize, usize, Vec<u32>)>,
    /// Color medio lineal.
    pub mean: [f32; 3],
}

/// Llama al núcleo y copia la imagen, o el mensaje si no la hay.
fn picture(call: impl FnOnce(*mut Opened) -> *mut c_void) -> Result<Picture, String> {
    let mut out = Opened::empty();
    let _arena = Arena::new(call(&mut out));
    if out.count == 0 {
        // SAFETY: el texto dura lo que la respuesta.
        return Err(String::from_utf8_lossy(unsafe { list(out.message, out.message_size) }).into_owned());
    }
    let copy = |l: &Level| {
        let (w, h) = (l.width as usize, l.height as usize);
        // SAFETY: cada nivel tiene ese tamaño y dura lo que la respuesta.
        (w, h, unsafe { list(l.pixels, w * h) }.to_vec())
    };
    Ok(Picture { levels: out.levels[..out.count].iter().map(copy).collect(), mean: out.mean })
}

/// Dibuja los caracteres 32 a 255 de una fuente TrueType a una altura de línea: la anchura
/// de cada uno y la opacidad de sus píxeles, seguidos. `None` si la fuente no sirve.
pub fn draw_font(data: &[u8], height: usize) -> Option<(Vec<u32>, Vec<u8>)> {
    let mut out = Drawn { widths: [0; 224], coverage: std::ptr::null(), size: 0 };
    // SAFETY: solo se leen `data.len()` bytes.
    let arena = unsafe { edilpir_font_draw(data.as_ptr(), data.len(), height, &mut out) };
    if arena.is_null() {
        return None;
    }
    let _arena = Arena::new(arena);
    // SAFETY: dura lo que la respuesta.
    Some((out.widths.to_vec(), unsafe { list(out.coverage, out.size) }.to_vec()))
}

/// Cómo son las letras de un texto con volumen. Los valores imposibles se cambian por el más
/// cercano que se puede calcular.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Letters {
    pub size: f32,
    pub depth: f32,
    /// Lo que se separan de más, en tamaños.
    pub gap: f32,
    /// Ancho del canto biselado.
    pub bevel: f32,
    /// Tramos de cada curva.
    pub steps: u32,
}

impl Default for Letters {
    fn default() -> Self {
        Letters { size: 1.0, depth: 0.25, gap: 0.0, bevel: 0.01, steps: 6 }
    }
}

impl Letters {
    pub fn clean(mut self) -> Letters {
        // SAFETY: solo cambia estos valores.
        unsafe { edilpir_letters_clean(&mut self) };
        self
    }
}

#[repr(C)]
struct Built {
    positions: *const [f32; 3],
    position_count: usize,
    corners: *const u32,
    corner_count: usize,
    ends: *const u32,
    end_count: usize,
}

/// La malla de un texto: puntos, vértices de las caras y dónde acaba cada una. `None` si la
/// fuente no sirve.
#[allow(clippy::type_complexity)]
pub fn build_letters(font: &[u8], letters: &Letters, text: &str) -> Option<(Vec<[f32; 3]>, Vec<u32>, Vec<u32>)> {
    let null: *const u32 = std::ptr::null();
    let mut out =
        Built { positions: null.cast(), position_count: 0, corners: null, corner_count: 0, ends: null, end_count: 0 };
    // SAFETY: solo se lee lo que miden `font` y `text`.
    let arena = unsafe { edilpir_letters_build(font.as_ptr(), font.len(), letters, text.as_ptr(), text.len(), &mut out) };
    if arena.is_null() {
        return None;
    }
    let _arena = Arena::new(arena);
    // SAFETY: las listas duran lo que la respuesta.
    unsafe {
        Some((
            list(out.positions, out.position_count).to_vec(),
            list(out.corners, out.corner_count).to_vec(),
            list(out.ends, out.end_count).to_vec(),
        ))
    }
}

/// Fotograma de un GIF animado que dura `delay` centésimas, con la cabecera si es el primero;
/// al final del archivo va un `;`. `last` es de uso interno: hay que dar siempre la misma lista,
/// del tamaño de la imagen.
pub fn gif_frame(pixels: &[u32], last: &mut [u32], (w, h): (usize, usize), first: bool, delay: u16) -> Vec<u8> {
    assert!(w > 0 && h > 0 && w.max(h) < 65536 && w * h == pixels.len() && last.len() == pixels.len());
    let (mut out, mut size) = (std::ptr::null(), 0);
    // SAFETY: tamaños comprobados; el resultado dura lo que la respuesta.
    unsafe {
        let _arena =
            Arena::new(edilpir_gif_frame(pixels.as_ptr(), last.as_mut_ptr(), w, h, first, delay, &mut out, &mut size));
        list(out, size).to_vec()
    }
}

/// JPEG de una imagen `0x00RRGGBB`, con calidad de 1 a 100.
pub fn write_jpeg(pixels: &[u32], (w, h): (usize, usize), quality: u32) -> Vec<u8> {
    assert!(w > 0 && h > 0 && w.max(h) < 65536 && w * h == pixels.len());
    let (mut out, mut size) = (std::ptr::null(), 0);
    // SAFETY: como en `gif_frame`.
    unsafe {
        let _arena = Arena::new(edilpir_jpeg_write(pixels.as_ptr(), w, h, quality, &mut out, &mut size));
        list(out, size).to_vec()
    }
}

/// Lee un PNG o un JPEG, según su contenido.
pub fn open_picture(data: &[u8]) -> Result<Picture, String> {
    // SAFETY: solo se leen `data.len()` bytes.
    picture(|out| unsafe { edilpir_picture_open(data.as_ptr(), data.len(), out) })
}

/// Mapa de normales de una imagen de alturas, o `None` si no es gris.
pub fn relief(width: usize, height: usize, pixels: &[u32]) -> Option<Picture> {
    assert!(!pixels.is_empty() && width.checked_mul(height) == Some(pixels.len()));
    // SAFETY: tamaño comprobado.
    picture(|out| unsafe { edilpir_picture_relief(pixels.as_ptr(), width, height, out) }).ok()
}

/// PNG RGB comprimido, a partir de píxeles 0x00RRGGBB.
pub fn encode_png(width: usize, height: usize, pixels: &[u32]) -> Vec<u8> {
    assert!(width.checked_mul(height) == Some(pixels.len()));
    write_png(pixels.as_ptr(), std::ptr::null(), width, height)
}

/// PNG RGB de 8 bits sin comprimir. Cada fila de `raw` empieza por su filtro.
pub fn stored_png(width: usize, height: usize, raw: &[u8]) -> Vec<u8> {
    assert_eq!(raw.len(), (width * 3 + 1) * height);
    write_png(std::ptr::null(), raw.as_ptr(), width, height)
}

/// Uno de los dos punteros es nulo y el otro tiene el tamaño comprobado.
fn write_png(pixels: *const u32, raw: *const u8, width: usize, height: usize) -> Vec<u8> {
    assert!(width.max(height) <= u32::MAX as usize && (width * 3 + 1) * height < u32::MAX as usize / 2);
    let (mut out, mut size) = (std::ptr::null(), 0);
    // SAFETY: ver arriba. El archivo dura lo que la respuesta.
    unsafe {
        let _arena = Arena::new(edilpir_picture_write(pixels, raw, width, height, &mut out, &mut size));
        list(out, size).to_vec()
    }
}

/// `&[T]` con la forma que espera el núcleo.
#[repr(C)]
pub struct List<'a, T> {
    items: *const T,
    count: usize,
    life: PhantomData<&'a [T]>,
}

impl<T> Clone for List<'_, T> {
    fn clone(&self) -> Self {
        *self
    }
}

impl<T> Copy for List<'_, T> {}

impl<T> Default for List<'_, T> {
    fn default() -> Self {
        List::from(&[][..])
    }
}

impl<'a, T> From<&'a [T]> for List<'a, T> {
    fn from(items: &'a [T]) -> Self {
        List { items: items.as_ptr(), count: items.len(), life: PhantomData }
    }
}

impl<'a, T> std::ops::Deref for List<'a, T> {
    type Target = [T];
    fn deref(&self) -> &[T] {
        // SAFETY: viene de un `&'a [T]` o del núcleo, que promete lo mismo.
        unsafe { list(self.items, self.count) }
    }
}

/// Sin imagen, o hueso sin padre.
pub const NONE: u32 = u32::MAX;

/// Pendiente fijada a mano en una clave. `side` es 0 al llegar y 1 al salir.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Slope {
    pub frame: u32,
    pub value: u32,
    pub side: u32,
    pub slope: f32,
}

/// Claves de una animación. Los valores van seguidos.
#[derive(Clone, Copy, Default)]
#[repr(C)]
pub struct Track<'a> {
    pub frames: List<'a, u32>,
    pub eases: List<'a, u32>,
    pub values: List<'a, f32>,
    pub slopes: List<'a, Slope>,
}

#[derive(Clone, Copy, Default)]
#[repr(C)]
pub struct Mesh<'a> {
    pub positions: List<'a, [f32; 3]>,
    pub triangles: List<'a, [u32; 3]>,
    /// Lados de cada polígono y sus vértices seguidos.
    pub sizes: List<'a, u32>,
    pub corners: List<'a, u32>,
    pub uvs: List<'a, [[f32; 2]; 3]>,
    pub has_polygons: u32,
    pub has_uvs: u32,
}

#[derive(Clone, Copy)]
#[repr(C)]
pub struct Image<'a> {
    pub name: List<'a, u8>,
    pub file: List<'a, u8>,
}

#[derive(Clone, Copy)]
#[repr(C)]
pub struct Bone<'a> {
    pub name: List<'a, u8>,
    /// Anterior a él en la lista, o `NONE`.
    pub parent: u32,
    pub head: [f32; 3],
    pub tail: [f32; 3],
    pub turn: [f32; 3],
    pub track: Track<'a>,
}

#[derive(Clone, Copy)]
#[repr(C)]
pub struct Object<'a> {
    pub name: List<'a, u8>,
    pub motion: Track<'a>,
    pub bones: List<'a, Bone<'a>>,
    /// Pesos hechos a mano, uno por vértice de la malla, o ninguno.
    pub weights: List<'a, crate::skeleton::Weight>,
    pub id: u32,
    pub mesh: u32,
    pub smooth: u32,
    pub transform: [f32; 9],
    pub color: [f32; 3],
    /// Metal, rugosidad y emisión.
    pub surface: [f32; 3],
    /// Cristal, índice de refracción y escala del dibujo.
    pub look: [f32; 3],
    pub second: [f32; 3],
    pub pattern: u32,
    pub image: u32,
    /// Un bit por eje.
    pub mirror: u32,
    pub smoothing: u32,
    pub count: u32,
    pub offset: [f32; 3],
    pub round: f32,
    pub steps: u32,
    pub thick: f32,
    pub axis: u32,
    pub twist: f32,
    pub taper: f32,
    pub ring: u32,
    pub radius: f32,
    pub bend: f32,
    pub lean: f32,
    pub bumps: f32,
    pub grain: f32,
    pub mapped: u32,
    /// Relieve, rugosidad y metal.
    pub maps: [u32; 3],
    pub relief: f32,
    pub physics: crate::physics::Body,
    /// Por dónde está sujeta una tela.
    pub pins: List<'a, [f32; 3]>,
    /// A qué objeto corta, o `u32::MAX`, y cómo: unir, restar o lo común.
    pub link: [u32; 2],
    /// De quién depende, o `u32::MAX`, y dónde estaba al emparentarlo.
    pub parent: u32,
    pub hold: [f32; 9],
    /// Lo que hace cuando se juega, en qué eje, cuánto y a qué velocidad.
    pub role: u32,
    pub role_axis: u32,
    pub role_values: [f32; 2],
    /// Su script: la letra del lenguaje y el texto.
    pub script: List<'a, u8>,
    /// Los del material.
    pub nodes: List<'a, crate::shader::Node>,
    /// Los de lo que hace al jugar.
    pub acts: List<'a, crate::shader::Node>,
    /// Cómo es el pelo, si lo tiene, y entre qué puntos crece.
    pub hair: List<'a, crate::hair::Hair>,
    pub scalp: List<'a, [f32; 3]>,
    /// Lo peinado a mano.
    pub combed: List<'a, crate::hair::Guide>,
    /// Cómo son las partículas que echa, si las echa.
    pub swarm: List<'a, crate::swarm::Swarm>,
    /// Cómo se repite, si se repite.
    pub clones: List<'a, crate::clones::Clones>,
    /// Cómo son las letras, si es un texto.
    pub letters: List<'a, Letters>,
    /// Qué sale de su línea y por dónde pasa, si es una curva.
    pub curve: List<'a, crate::curve::Curve>,
    pub knots: List<'a, crate::curve::Knot>,
    /// Claves del material.
    pub tints: Track<'a>,
}

/// Todo lo que se guarda, en listas planas. Al leer ya están comprobados los
/// tamaños, los índices y que los números sean finitos.
#[derive(Clone, Copy)]
#[repr(C)]
pub struct Project<'a> {
    pub meshes: List<'a, Mesh<'a>>,
    /// En orden de primer uso: las de color y después las demás.
    pub images: List<'a, Image<'a>>,
    pub objects: List<'a, Object<'a>>,
    pub camera: Track<'a>,
    pub weather: Track<'a>,
    pub next_id: u32,
    pub end: u32,
    pub fps: u32,
    /// Si el cielo es el de la atmósfera, y cuánto polvo tiene.
    pub air: u32,
    pub haze: f32,
    /// Giro, altura y fuerza del sol, y fuerza del cielo.
    pub world: [f32; 4],
    /// Gravedad, fuerza del viento y hacia dónde sopla.
    pub forces: [f32; 3],
    /// Objetivo y acabado, en el orden de `render::Lens`.
    pub lens: [f32; 8],
    pub sounds: List<'a, Sound<'a>>,
    pub clips: List<'a, Clip<'a>>,
    /// La composición.
    pub steps: List<'a, crate::shader::Node>,
    /// Las claves de los valores de cada nodo, o ninguna.
    pub moves: List<'a, Track<'a>>,
}

/// Algo del montaje.
#[derive(Clone, Copy)]
#[repr(C)]
pub struct Clip<'a> {
    /// De un título, lo que dice.
    pub name: List<'a, u8>,
    pub data: List<'a, u8>,
    /// Imagen, vídeo, título o color, desde 1.
    pub kind: u32,
    pub start: u32,
    pub length: u32,
    pub blend: u32,
    /// Lo que se salta, lo que tarda en aparecer y en irse, lo que dura entero, opacidad,
    /// centro, tamaño, lo que crece, lo que se quita del fondo y color.
    pub values: [f32; 13],
    /// Opacidad, centro, tamaño, fondo que se quita y color.
    pub keys: Track<'a>,
}

#[derive(Clone, Copy)]
#[repr(C)]
pub struct Sound<'a> {
    pub name: List<'a, u8>,
    pub samples: List<'a, i16>,
    pub channels: u32,
    pub rate: u32,
    pub start: u32,
    pub volume: f32,
    /// Lo que se salta, lo que suena, lo que tarda en subir y en apagarse, en segundos.
    pub cut: [f32; 4],
}

/// Archivo completo de un proyecto.
pub fn write_project(project: &Project) -> Vec<u8> {
    let (mut out, mut size) = (std::ptr::null(), 0);
    // SAFETY: las listas son válidas por construcción y el núcleo comprueba los
    // índices. El archivo dura lo que la respuesta.
    unsafe {
        let _arena = Arena::new(edilpir_project_write(project, &mut out, &mut size));
        list(out, size).to_vec()
    }
}

/// Lee un proyecto y se lo pasa a `use_it`.
pub fn read_project<R>(data: &[u8], use_it: impl FnOnce(&Project) -> R) -> Result<R, String> {
    let mut project = Project {
        meshes: List::default(),
        images: List::default(),
        objects: List::default(),
        camera: Track::default(),
        weather: Track::default(),
        next_id: 0,
        end: 0,
        fps: 0,
        air: 0,
        haze: 0.0,
        world: [0.0; 4],
        forces: [0.0; 3],
        lens: [0.0; 8],
        sounds: List::default(),
        clips: List::default(),
        steps: List::default(),
        moves: List::default(),
    };
    let (mut message, mut size) = (std::ptr::null(), 0);
    // SAFETY: lo leído dura lo que la respuesta y `data`, y `use_it` no puede
    // quedárselo porque sirve para cualquier duración.
    let _arena = Arena::new(unsafe {
        edilpir_project_read(data.as_ptr(), data.len(), &mut project, &mut message, &mut size)
    });
    if size > 0 {
        // SAFETY: como lo anterior.
        return Err(String::from_utf8_lossy(unsafe { list(message, size) }).into_owned());
    }
    Ok(use_it(&project))
}
