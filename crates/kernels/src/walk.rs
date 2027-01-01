//! Entrada segura al que camina (`native/walk.zig`).

use crate::geometry::Columns;

type Point = [f32; 3];

/// Un cuerpo con forma de cápsula. En metros y segundos.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Walker {
    /// Donde pisa.
    pub feet: Point,
    pub velocity: Point,
    pub radius: f32,
    pub height: f32,
    pub grounded: bool,
    /// Segundos desde que dejó el suelo.
    pub air: f32,
}

#[derive(Clone, Copy, Debug, Default)]
#[repr(C)]
pub struct Wish {
    /// Hacia dónde y a qué velocidad quiere ir, en el mundo.
    pub way: Point,
    /// Velocidad con la que salta, o cero.
    pub jump: f32,
    pub gravity: f32,
    pub seconds: f32,
    /// Qué parte de su cuerpo está en un líquido, y hacia dónde va ese líquido.
    pub wet: f32,
    pub flow: Point,
    /// Si nada hacia arriba.
    pub rise: bool,
}

/// Una malla con la que se choca.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Obstacle<'a> {
    positions: *const Point,
    triangles: *const [u32; 3],
    count: usize,
    transform: Columns,
    low: Point,
    high: Point,
    groups: *const [Point; 2],
    /// Una tela: sostiene a quien la pisa y se aparta si le da de lado.
    pub soft: bool,
    owner: std::marker::PhantomData<&'a ()>,
}

impl<'a> Obstacle<'a> {
    /// `bounds` es la caja de sus puntos, que la malla ya sabe, y `groups`, lo que da
    /// [`groups`] con ella, o nada.
    ///
    /// # Safety
    /// Los triángulos tienen que usar solo puntos que existan.
    pub unsafe fn new(positions: &'a [Point], triangles: &'a [[u32; 3]], (low, high): (Point, Point), groups: &'a [[Point; 2]], transform: Columns) -> Obstacle<'a> {
        let (count, owner) = (triangles.len(), std::marker::PhantomData);
        let groups = if groups.len() == count.div_ceil(GROUP) { groups.as_ptr() } else { std::ptr::null() };
        Obstacle { positions: positions.as_ptr(), triangles: triangles.as_ptr(), count, transform, low, high, groups, soft: false, owner }
    }
}

/// Triángulos de cada grupo; debe coincidir con `group` en `walk.zig`.
const GROUP: usize = 32;

/// Las cajas de cada grupo de triángulos seguidos. Ninguna si son pocos.
///
/// # Safety
/// Los triángulos tienen que usar solo puntos que existan.
pub unsafe fn groups(positions: &[Point], triangles: &[[u32; 3]]) -> Vec<[Point; 2]> {
    if triangles.len() < GROUP * 8 {
        return Vec::new();
    }
    let mut out = vec![[[0.0; 3]; 2]; triangles.len().div_ceil(GROUP)];
    // SAFETY: hay sitio para todos los grupos, y los índices son válidos.
    unsafe { edilpir_walk_groups(positions.as_ptr(), triangles.as_ptr(), triangles.len(), out.as_mut_ptr()) };
    out
}

unsafe extern "C" {
    fn edilpir_walk_groups(positions: *const Point, triangles: *const [u32; 3], count: usize, out: *mut [Point; 2]);
    fn edilpir_walk(walker: *mut Walker, wish: *const Wish, obstacles: *const Obstacle, count: usize);
    fn edilpir_walk_touches(walker: *const Walker, obstacles: *const Obstacle, count: usize, margin: f32) -> bool;
    fn edilpir_walk_level(feet: *const Point, radius: f32, cloths: *const Obstacle, count: usize) -> f32;
    fn edilpir_walk_clear(from: *const Point, to: *const Point, obstacles: *const Obstacle, count: usize) -> f32;
}

impl Walker {
    /// Avanza un instante, sin atravesar nada.
    pub fn step(&mut self, wish: &Wish, obstacles: &[Obstacle]) {
        // SAFETY: son las mismas estructuras en los dos lados, y cada obstáculo es válido.
        unsafe { edilpir_walk(self, wish, obstacles.as_ptr(), obstacles.len()) }
    }

    /// Si toca algo, o le falta menos de `margin`.
    pub fn touches(&self, obstacles: &[Obstacle], margin: f32) -> bool {
        // SAFETY: véase `step`.
        unsafe { edilpir_walk_touches(self, obstacles.as_ptr(), obstacles.len(), margin) }
    }
}

/// A qué altura está una tela alrededor de unos pies, si la hay.
pub fn level(feet: Point, radius: f32, cloths: &[Obstacle]) -> Option<f32> {
    // SAFETY: véase `step`.
    let y = unsafe { edilpir_walk_level(&feet, radius, cloths.as_ptr(), cloths.len()) };
    y.is_finite().then_some(y)
}

/// Qué parte del camino entre dos puntos está libre, de 0 a 1.
pub fn clear(from: Point, to: Point, obstacles: &[Obstacle]) -> f32 {
    // SAFETY: véase `step`.
    unsafe { edilpir_walk_clear(&from, &to, obstacles.as_ptr(), obstacles.len()) }
}
