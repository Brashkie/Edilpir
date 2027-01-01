//! Entrada segura a la cámara y las herramientas del ratón (`native/view.zig`).

type Point = [f32; 3];

#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Camera {
    pub eye: Point,
    pub right: Point,
    pub up: Point,
    pub forward: Point,
    pub tan_half_fov: f32,
    pub near: f32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum Lens {
    Perspective,
    /// Ortográfica hasta que se gire la vista.
    Aligned,
    Flat,
}

/// Cámara que gira alrededor de un punto.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Orbit {
    pub target: Point,
    pub distance: f32,
    pub yaw: f32,
    pub pitch: f32,
    radius: f32,
    pub lens: Lens,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum Tool {
    Move,
    Rotate,
    Scale,
    Inset,
    Bevel,
}

/// Transformación que se está haciendo con el ratón o escribiendo un valor.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Drag {
    pub tool: Tool,
    /// 0, 1 y 2 son los del mundo; 3, ninguno, y 4, `direction`.
    pub axis: u32,
    pub direction: Point,
    /// Centro, en el mundo.
    pub pivot: Point,
    pub camera: Camera,
    /// Tamaño de la vista, y el ratón en ella al empezar y ahora.
    pub size: [f32; 2],
    pub start: [f32; 2],
    pub now: [f32; 2],
    /// Distancia, grados o factor escritos, que mandan sobre el ratón.
    pub typed: f32,
    pub has_typed: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum MotionKind {
    Move,
    Rotate,
    Scale,
    Amount,
}

/// Lo que indica el ratón, ya en unidades del mundo.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Motion {
    pub kind: MotionKind,
    /// Desplazamiento, eje o factores.
    pub vector: Point,
    /// Radianes o distancia.
    pub amount: f32,
}

unsafe extern "C" {
    fn edilpir_orbit_frame(o: *mut Orbit, low: *const Point, high: *const Point);
    fn edilpir_orbit_rotate(o: *mut Orbit, dx: f32, dy: f32);
    fn edilpir_orbit_pan(o: *mut Orbit, dx: f32, dy: f32, view_height: f32);
    fn edilpir_orbit_zoom(o: *mut Orbit, steps: f32);
    fn edilpir_orbit_follow(o: *mut Orbit, values: *const [f32; 6]);
    fn edilpir_orbit_camera(o: *const Orbit, out: *mut Camera);
    fn edilpir_project(c: *const Camera, p: *const Point, size: *const [f32; 2], out: *mut [f32; 2]) -> bool;
    fn edilpir_drag(d: *const Drag, out: *mut Motion) -> bool;
    fn edilpir_drag_object(o: *const Motion, pivot: *const Point, from: *const [f32; 9], out: *mut [f32; 9]) -> bool;
    fn edilpir_drag_points(
        o: *const Motion,
        pivot: *const Point,
        to_world: *const [Point; 4],
        to_local: *const [Point; 4],
        positions: *const Point,
        chosen: *const u32,
        weights: *const f32,
        count: usize,
        out: *mut Point,
    ) -> bool;
    fn edilpir_center(to_world: *const [Point; 4], positions: *const Point, chosen: *const u32, count: usize, out: *mut Point);
}

// En todas estas llamadas los punteros son a valores propios del tamaño que se espera.
impl Orbit {
    /// Encuadra una caja con la orientación de costumbre.
    pub fn new(low: Point, high: Point) -> Orbit {
        let mut o = Orbit { target: [0.0; 3], distance: 1.0, yaw: 0.7, pitch: 0.5, radius: 1.0, lens: Lens::Perspective };
        o.frame(low, high);
        o
    }

    /// Encuadra otra caja sin cambiar la orientación.
    pub fn frame(&mut self, low: Point, high: Point) {
        // SAFETY: véase arriba.
        unsafe { edilpir_orbit_frame(self, &low, &high) };
    }

    pub fn rotate(&mut self, dx: f32, dy: f32) {
        // SAFETY: véase arriba.
        unsafe { edilpir_orbit_rotate(self, dx, dy) };
    }

    pub fn pan(&mut self, dx: f32, dy: f32, view_height: f32) {
        // SAFETY: véase arriba.
        unsafe { edilpir_orbit_pan(self, dx, dy, view_height) };
    }

    pub fn zoom(&mut self, steps: f32) {
        // SAFETY: véase arriba.
        unsafe { edilpir_orbit_zoom(self, steps) };
    }

    pub fn follow(&mut self, values: &[f32; 6]) {
        // SAFETY: véase arriba.
        unsafe { edilpir_orbit_follow(self, values) };
    }

    pub fn camera(&self) -> Camera {
        let zero = [0.0; 3];
        let mut out = Camera { eye: zero, right: zero, up: zero, forward: zero, tan_half_fov: 0.0, near: 0.0 };
        // SAFETY: véase arriba.
        unsafe { edilpir_orbit_camera(self, &mut out) };
        out
    }
}

/// Posición en píxeles de un punto del mundo, o `None` si queda detrás.
pub fn project(camera: &Camera, p: Point, size: [f32; 2]) -> Option<[f32; 2]> {
    let mut out = [0.0; 2];
    // SAFETY: véase arriba.
    unsafe { edilpir_project(camera, &p, &size, &mut out) }.then_some(out)
}

impl Drag {
    /// `None` si desde aquí no se puede saber lo que indica el ratón.
    pub fn motion(&self) -> Option<Motion> {
        let mut out = Motion { kind: MotionKind::Amount, vector: [0.0; 3], amount: 0.0 };
        // SAFETY: véase arriba.
        unsafe { edilpir_drag(self, &mut out) }.then_some(out)
    }
}

impl Motion {
    /// Mueve un objeto: posición, giro y escala. `None` si el resultado no es válido.
    pub fn object(&self, pivot: Point, from: &[f32; 9]) -> Option<[f32; 9]> {
        let mut out = [0.0; 9];
        // SAFETY: véase arriba.
        unsafe { edilpir_drag_object(self, &pivot, from, &mut out) }.then_some(out)
    }

    /// Mueve algunos vértices de un objeto, en orden y sin repetir, desde `positions` hasta
    /// `out`, que tiene los mismos. Con `weights`, cada uno solo esa parte. Falso si alguno
    /// se va al infinito.
    #[allow(clippy::too_many_arguments)]
    pub fn points(
        &self,
        pivot: Point,
        [to_world, to_local]: [&[Point; 4]; 2],
        positions: &[Point],
        chosen: &[u32],
        weights: Option<&[f32]>,
        out: &mut [Point],
    ) -> bool {
        assert!(weights.is_none_or(|w| w.len() == chosen.len()));
        assert!(positions.len() == out.len() && chosen.is_sorted_by(|a, b| a < b));
        assert!(chosen.last().is_none_or(|&v| (v as usize) < positions.len()));
        let (from, to, count) = (positions.as_ptr(), out.as_mut_ptr(), chosen.len());
        // SAFETY: índices comprobados, y como no se repiten cada sitio lo escribe un hilo.
        unsafe { edilpir_drag_points(self, &pivot, to_world, to_local, from, chosen.as_ptr(), weights.map_or(std::ptr::null(), <[f32]>::as_ptr), count, to) }
    }
}

/// Centro en el mundo de algunos vértices de un objeto, si hay alguno.
pub fn center(to_world: &[Point; 4], positions: &[Point], chosen: &[u32]) -> Option<Point> {
    assert!(chosen.iter().all(|&v| (v as usize) < positions.len()));
    let mut out = [0.0; 3];
    if chosen.is_empty() {
        return None;
    }
    // SAFETY: índices comprobados.
    unsafe { edilpir_center(to_world, positions.as_ptr(), chosen.as_ptr(), chosen.len(), &mut out) };
    Some(out)
}
