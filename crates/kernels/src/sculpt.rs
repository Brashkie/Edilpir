//! Malla que se esculpe (`native/sculpt.zig`).

use crate::view::Camera;
use std::ffi::c_void;
use std::marker::PhantomData;

/// Pinceles, en el orden de sus botones: inflar, suavizar, arrastrar, aplanar, pellizcar,
/// capas, surco, raspar y torcer.
pub const BRUSHES: u32 = 9;

/// Cómo es el pincel. Se recuerda de una vez para otra, y lo cambia también el núcleo
/// desde el panel.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Brush {
    /// Menor que `BRUSHES`.
    pub kind: u32,
    /// Radio en píxeles.
    pub size: f32,
    pub strength: f32,
    /// Repite la pincelada al otro lado del plano X = 0 del objeto.
    pub mirror: bool,
    /// Crea bajo el pincel los triángulos que falten.
    pub dynamic: bool,
    /// Largo que se busca para ellos, en píxeles.
    pub detail: f32,
    /// Además une los que sean mucho más pequeños.
    pub simplify: bool,
    /// Con qué se peina, en el orden de `hair::Comb`.
    pub comb: u32,
}

impl Default for Brush {
    fn default() -> Self {
        Brush { kind: 0, size: 60.0, strength: 0.5, mirror: true, dynamic: false, detail: 10.0, simplify: false, comb: 0 }
    }
}

impl Brush {
    pub fn resize(&mut self, steps: f32) {
        self.size = (self.size * 1.1f32.powf(steps)).clamp(5.0, 400.0);
    }
}

/// Desde dónde se mira y dónde está el objeto. Los sitios de la vista van en píxeles.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Pen {
    pub camera: Camera,
    pub size: [f32; 2],
    pub to_world: [[f32; 3]; 4],
    pub to_local: [[f32; 3]; 4],
}

impl Pen {
    /// Ojo y dirección, en el espacio del objeto, de lo que se ve en un sitio.
    pub fn ray(&self, at: [f32; 2]) -> ([f32; 3], [f32; 3]) {
        let (mut origin, mut way) = ([0.0; 3], [0.0; 3]);
        // SAFETY: todo son valores propios del tamaño que se espera.
        unsafe { edilpir_pen_ray(self, &at, &mut origin, &mut way) };
        (origin, way)
    }
}

/// Qué ha pasado al llevar el pincel de un sitio a otro.
#[derive(Clone, Copy, Debug, Default)]
#[repr(C)]
pub struct Report {
    pub moved: bool,
    /// Si han cambiado los triángulos.
    pub reshaped: bool,
    /// Si se ha llegado al máximo de triángulos.
    pub full: bool,
}

/// Recorrido de un pincel que no cambia la malla.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Path {
    pub start: [f32; 2],
    last: [f32; 2],
    begun: bool,
}

impl Path {
    pub fn new(start: [f32; 2]) -> Path {
        Path { start, last: start, begun: false }
    }
}

/// Un toque de ese pincel, en el espacio del objeto.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Touch {
    pub center: [f32; 3],
    pub radius: f32,
    /// Fuerza que le toca, para que dos pinceladas simétricas que se pisan valgan como una.
    pub share: f32,
}

/// Toques de una vez, como mucho: `most_dabs + 2` en `stroke.zig`.
const TOUCHES: usize = 66;

/// UV de las tres esquinas de un triángulo.
type Corners = [[f32; 2]; 3];

#[repr(C)]
struct Shown<'a> {
    positions: *const [f32; 3],
    vertex_count: usize,
    triangles: *const [u32; 3],
    triangle_count: usize,
    uvs: *const Corners,
    owner: PhantomData<&'a Sculpture>,
}

unsafe extern "C" {
    fn edilpir_clay_create(
        positions: *const [f32; 3], vertex_count: usize, triangles: *const [u32; 3], triangle_count: usize,
        uvs: *const Corners,
    ) -> *mut c_void;
    fn edilpir_clay_destroy(clay: *mut c_void);
    fn edilpir_clay_show(clay: *const c_void, out: *mut Shown);
    fn edilpir_stroke_start(
        clay: *mut c_void, pen: *const Pen, brush: *const Brush, at: *const [f32; 2], smooth: bool, down: bool,
    ) -> bool;
    fn edilpir_stroke_advance(
        clay: *mut c_void, pen: *const Pen, brush: *const Brush, mouse: *const [f32; 2], out: *mut Report,
    );
    fn edilpir_stroke_finish(clay: *mut c_void) -> bool;
    fn edilpir_stroke_touches(
        clay: *mut c_void, pen: *const Pen, path: *mut Path, mouse: *const [f32; 2], size: f32, mirror: bool,
        out: *mut Touch,
    ) -> usize;
    fn edilpir_pen_hits(clay: *mut c_void, pen: *const Pen, at: *const [f32; 2], size: f32) -> bool;
    fn edilpir_pen_ray(pen: *const Pen, at: *const [f32; 2], origin: *mut [f32; 3], way: *mut [f32; 3]);
}

/// Los pinceles mueven sus vértices; `adjust` cambia además sus triángulos.
pub struct Sculpture {
    clay: *mut c_void,
}

// SAFETY: solo se modifica con acceso exclusivo.
unsafe impl Send for Sculpture {}

/// Lista del núcleo. Las vacías pueden traer una dirección cualquiera.
///
/// # Safety
///
/// Si no está vacía, debe ser válida mientras dure `'a`.
unsafe fn list<'a, T>(start: *const T, count: usize) -> &'a [T] {
    // SAFETY: lo garantiza quien llama.
    if count == 0 { &[] } else { unsafe { std::slice::from_raw_parts(start, count) } }
}

impl Sculpture {
    /// `uvs` van por triángulo.
    pub fn new(positions: &[[f32; 3]], triangles: &[[u32; 3]], uvs: Option<&[Corners]>) -> Sculpture {
        assert!(triangles.as_flattened().iter().all(|&v| (v as usize) < positions.len()));
        assert!(triangles.len() < (u32::MAX / 8) as usize && positions.len() < (u32::MAX / 8) as usize);
        assert!(uvs.is_none_or(|uvs| uvs.len() == triangles.len()));
        let uvs = uvs.map_or(std::ptr::null(), <[Corners]>::as_ptr);
        // SAFETY: índices y longitudes comprobados.
        let clay = unsafe {
            edilpir_clay_create(positions.as_ptr(), positions.len(), triangles.as_ptr(), triangles.len(), uvs)
        };
        assert!(!clay.is_null(), "no hay memoria suficiente");
        Sculpture { clay }
    }

    fn show(&self) -> Shown<'_> {
        let mut shown = Shown {
            positions: std::ptr::null(),
            vertex_count: 0,
            triangles: std::ptr::null(),
            triangle_count: 0,
            uvs: std::ptr::null(),
            owner: PhantomData,
        };
        // SAFETY: `clay` es válido mientras exista `self`.
        unsafe { edilpir_clay_show(self.clay, &mut shown) };
        shown
    }

    pub fn positions(&self) -> &[[f32; 3]] {
        let s = self.show();
        // SAFETY: las listas no cambian mientras `self` esté prestado.
        unsafe { list(s.positions, s.vertex_count) }
    }

    pub fn triangles(&self) -> &[[u32; 3]] {
        let s = self.show();
        // SAFETY: como en `positions`.
        unsafe { list(s.triangles, s.triangle_count) }
    }

    pub fn uvs(&self) -> Option<&[Corners]> {
        let s = self.show();
        // SAFETY: como en `positions`; hay unas por triángulo.
        (!s.uvs.is_null()).then(|| unsafe { list(s.uvs, s.triangle_count) })
    }

    // En lo que sigue `clay` es válido mientras exista `self`, y lo demás son valores
    // propios del tamaño que se espera.

    /// Empieza un trazo si hay malla en ese sitio. Con `smooth` alisa, sea cual sea el
    /// pincel; con `down` hunde o separa.
    pub fn start(&mut self, pen: &Pen, brush: &Brush, at: [f32; 2], smooth: bool, down: bool) -> bool {
        // SAFETY: véase arriba; `self` está prestado en exclusiva.
        unsafe { edilpir_stroke_start(self.clay, pen, brush, &at, smooth, down) }
    }

    /// Lleva el pincel hasta donde está el ratón.
    pub fn advance(&mut self, pen: &Pen, brush: &Brush, mouse: [f32; 2]) -> Report {
        let mut report = Report::default();
        // SAFETY: como en `start`.
        unsafe { edilpir_stroke_advance(self.clay, pen, brush, &mouse, &mut report) };
        report
    }

    /// Termina el trazo. Devuelve si la forma ha cambiado desde que empezó.
    pub fn finish(&mut self) -> bool {
        // SAFETY: como en `start`.
        unsafe { edilpir_stroke_finish(self.clay) }
    }

    /// Toques desde el último del recorrido hasta el ratón.
    pub fn touches(&self, pen: &Pen, path: &mut Path, mouse: [f32; 2], size: f32, mirror: bool) -> Vec<Touch> {
        let mut out = Vec::with_capacity(TOUCHES);
        // SAFETY: véase arriba. Solo cambia las cajas con las que busca, que no se ven
        // desde aquí, y `Sculpture` no se puede usar desde dos hilos a la vez. Escribe en
        // `out`, que tiene sitio, los que dice.
        unsafe {
            let count = edilpir_stroke_touches(self.clay, pen, path, &mouse, size, mirror, out.as_mut_ptr());
            out.set_len(count);
        }
        out
    }

    /// Si un pincel de ese tamaño tocaría la malla en un sitio.
    pub fn is_under(&self, pen: &Pen, at: [f32; 2], size: f32) -> bool {
        // SAFETY: como en `touches`.
        unsafe { edilpir_pen_hits(self.clay, pen, &at, size) }
    }
}

impl Drop for Sculpture {
    fn drop(&mut self) {
        // SAFETY: lo creó `new` y nadie más lo tiene.
        unsafe { edilpir_clay_destroy(self.clay) };
    }
}
