//! Entrada segura al pelo del núcleo (`native/hair.zig` y `native/strands.zig`).

use crate::swarm::Place;

type Point = [f32; 3];

/// Cómo es el pelo de un objeto. Los valores imposibles se cambian por el más cercano que
/// se puede calcular.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Hair {
    /// Pelos en total y tramos de cada uno.
    pub count: u32,
    pub steps: u32,
    pub length: f32,
    /// Grosor en la raíz.
    pub width: f32,
    /// De 0 a 1: cuánto se separan unos de otros, y cuánto les puede su peso.
    pub mess: f32,
    pub fall: f32,
    /// Tamaño de los rizos y vueltas que dan.
    pub curl: f32,
    pub turns: f32,
    /// De 0 a 1: cuánto se juntan las puntas en mechones.
    pub clump: f32,
    /// Colores lineales de la raíz y de la punta.
    pub root: [f32; 3],
    pub tip: [f32; 3],
    /// De 0 a 1: cuánto cambia el tono de un pelo a otro, y rugosidad.
    pub vary: f32,
    pub rough: f32,
    /// De 0 a 1: cuánto se queda atrás cuando el objeto se mueve, y cuánto lo lleva el aire.
    pub sway: f32,
}

/// Por dónde ha ido el objeto y el aire que hace, para el vaivén.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Trail<'a> {
    /// Dónde está ahora, y antes dónde estaba cada `apart` segundos. Vacío si no se mueve
    /// ni le da el aire.
    pub places: &'a [Place],
    pub apart: f32,
    pub wind: Point,
    /// En segundos.
    pub time: f32,
}

impl Trail<'_> {
    pub const STILL: Trail<'static> = Trail { places: &[], apart: 1.0, wind: [0.0; 3], time: 0.0 };
}

/// Lo peinado a mano alrededor de un punto de la malla en reposo.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Guide {
    pub at: Point,
    pub normal: Point,
    /// Hacia dónde se inclina al salir, a ras de la superficie. Con 1 son 45 grados.
    pub lean: Point,
    /// Veces su largo.
    pub length: f32,
    reach: f32,
}

/// Lo que hace un toque del pincel de peinar.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum Comb {
    /// Lo tumba hacia donde se arrastra.
    Lean,
    Cut,
    Grow,
    /// Lo pone de pie.
    Lift,
    Smooth,
}

/// Un toque, en el espacio del objeto en reposo.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Dab {
    pub center: Point,
    pub radius: f32,
    /// Lo que se ha movido desde el anterior.
    pub way: Point,
    /// De 0 a 1.
    pub amount: f32,
    pub kind: Comb,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
struct Size {
    count: usize,
    cell: f32,
}

/// De qué triángulo sale cada pelo.
#[derive(Debug)]
pub struct Plan {
    starts: Vec<u32>,
    size: Size,
}

/// Una superficie: la que se ve, o la misma en reposo.
#[derive(Clone, Copy)]
pub struct Surface<'a> {
    pub positions: &'a [Point],
    pub triangles: &'a [[u32; 3]],
}

impl Surface<'_> {
    pub(crate) fn check(&self) {
        let top = self.triangles.as_flattened().iter().fold(0, |top, &v| top.max(v));
        assert!(self.triangles.is_empty() || (top as usize) < self.positions.len());
    }
}

#[repr(C)]
struct Ground {
    positions: *const Point,
    normals: *const Point,
    triangles: *const [u32; 3],
    rest_positions: *const Point,
    rest_triangles: *const [u32; 3],
    count: usize,
    starts: *const u32,
    strands: usize,
    stride: usize,
    cell: f32,
    down: Point,
    guides: *const Guide,
    guide_count: usize,
    trail: *const Place,
    trail_count: usize,
    apart: f32,
    wind: Point,
    time: f32,
}

unsafe extern "C" {
    fn edilpir_comb_plant(
        positions: *const Point,
        triangles: *const [u32; 3],
        starts: *const u32,
        count: usize,
        cell: f32,
        old: *const Guide,
        old_count: usize,
        out: *mut Guide,
    );
    fn edilpir_comb_dab(guides: *mut Guide, count: usize, dab: *const Dab) -> bool;
    fn edilpir_hair_clean(hair: *mut Hair);
    fn edilpir_hair_sizes(hair: *const Hair, out: *mut [usize; 2]);
    fn edilpir_hair_plan(
        hair: *const Hair,
        positions: *const Point,
        triangles: *const [u32; 3],
        count: usize,
        allowed: *const bool,
        starts: *mut u32,
        out: *mut Size,
    );
    fn edilpir_hair_grow(
        hair: *const Hair,
        ground: *const Ground,
        positions: *mut Point,
        triangles: *mut [u32; 3],
        uvs: *mut [[f32; 2]; 3],
    );
}

impl Hair {
    pub fn clean(mut self) -> Hair {
        // SAFETY: solo cambia estos valores.
        unsafe { edilpir_hair_clean(&mut self) };
        self
    }
}

impl Plan {
    /// Reparte las raíces por una malla en reposo; con `allowed`, solo por esos triángulos.
    pub fn new(hair: &Hair, rest: Surface, allowed: Option<&[bool]>) -> Plan {
        rest.check();
        let n = rest.triangles.len();
        assert!(allowed.is_none_or(|a| a.len() == n));
        let (mut starts, mut size) = (vec![0; n + 1], Size::default());
        let allowed = allowed.map_or(std::ptr::null(), <[_]>::as_ptr);
        // SAFETY: índices y longitudes comprobados.
        unsafe {
            let (p, t) = (rest.positions.as_ptr(), rest.triangles.as_ptr());
            edilpir_hair_plan(hair, p, t, n, allowed, starts.as_mut_ptr(), &mut size);
        }
        Plan { starts, size }
    }

    /// `count` sitios repartidos por igual, sean para lo que sean.
    pub fn even(rest: Surface, count: u32) -> Plan {
        let hair = Hair {
            count,
            steps: 1,
            length: 0.0,
            width: 0.0,
            mess: 0.0,
            fall: 0.0,
            curl: 0.0,
            turns: 0.0,
            clump: 0.0,
            root: [0.0; 3],
            tip: [0.0; 3],
            vary: 0.0,
            rough: 0.0,
            sway: 0.0,
        };
        Plan::new(&hair, rest, None)
    }

    /// Pelos que salen.
    pub fn count(&self) -> usize {
        self.size.count
    }

    /// Por triángulo, el primer pelo que sale de él, y al final cuántos hay.
    pub(crate) fn starts(&self) -> &[u32] {
        &self.starts
    }

    /// Una guía donde nacería cada pelo, peinadas como lo estaban las de antes. `rest` es
    /// la malla del plan.
    pub fn guides(&self, rest: Surface, old: &[Guide]) -> Vec<Guide> {
        rest.check();
        assert_eq!(rest.triangles.len() + 1, self.starts.len());
        let mut out = Vec::with_capacity(self.count());
        // SAFETY: índices y longitudes comprobados; escribe una por pelo.
        unsafe {
            let (p, t) = (rest.positions.as_ptr(), rest.triangles.as_ptr());
            let (starts, old_count) = (self.starts.as_ptr(), old.len());
            edilpir_comb_plant(p, t, starts, rest.triangles.len(), self.size.cell, old.as_ptr(), old_count, out.as_mut_ptr());
            out.set_len(self.count());
        }
        out
    }
}

impl Dab {
    /// Lo da en las guías. Devuelve si ha cambiado alguna.
    pub fn touch(&self, guides: &mut [Guide]) -> bool {
        // SAFETY: es una lista propia.
        unsafe { edilpir_comb_dab(guides.as_mut_ptr(), guides.len(), self) }
    }
}

/// Vértices, triángulos y UV del pelo.
pub type Strands<P> = (Vec<P>, Vec<[u32; 3]>, Vec<[[f32; 2]; 3]>);

/// Hace crecer el pelo de `plan`, o solo uno de cada `stride`, peinado como dicen las
/// guías. `seen` es la malla que se ve, con sus normales, y `rest` la del plan. `down` mide 1, o 0 si no pesa. En las UV,
/// U es un número al azar de cada pelo y V va de la raíz a la punta.
pub fn grow(
    (hair, guides): (&Hair, &[Guide]),
    (plan, stride): (&Plan, usize),
    seen: Surface,
    normals: &[Point],
    rest: Surface,
    down: Point,
    trail: &Trail,
) -> Strands<Point> {
    seen.check();
    rest.check();
    let n = seen.triangles.len();
    assert!(normals.len() == seen.positions.len() && rest.triangles.len() == n && plan.starts.len() == n + 1);
    let mut sizes = [0; 2];
    // SAFETY: solo escribe los dos tamaños.
    unsafe { edilpir_hair_sizes(hair, &mut sizes) };
    let (stride, strands) = (stride.max(1), plan.count().div_ceil(stride.max(1)));
    let [points, faces] = sizes.map(|s| s * strands);
    let ground = Ground {
        positions: seen.positions.as_ptr(),
        normals: normals.as_ptr(),
        triangles: seen.triangles.as_ptr(),
        rest_positions: rest.positions.as_ptr(),
        rest_triangles: rest.triangles.as_ptr(),
        count: n,
        starts: plan.starts.as_ptr(),
        strands,
        stride,
        cell: plan.size.cell,
        down,
        guides: guides.as_ptr(),
        guide_count: guides.len(),
        trail: trail.places.as_ptr(),
        trail_count: trail.places.len(),
        apart: trail.apart,
        wind: trail.wind,
        time: trail.time,
    };
    let (mut p, mut t, mut uv) = (Vec::with_capacity(points), Vec::with_capacity(faces), Vec::with_capacity(faces));
    // SAFETY: hay sitio para lo que dice `edilpir_hair_sizes`, y lo escribe todo.
    unsafe {
        edilpir_hair_grow(hair, &ground, p.as_mut_ptr(), t.as_mut_ptr(), uv.as_mut_ptr());
        p.set_len(points);
        t.set_len(faces);
        uv.set_len(faces);
    }
    (p, t, uv)
}
