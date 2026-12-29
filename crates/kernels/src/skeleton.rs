//! Entrada segura a los esqueletos del núcleo (`native/skeleton.zig`).

use crate::tasks::Pool;
use std::sync::Arc;

type Point = [f32; 3];
type Affine = [[f32; 3]; 4];

/// Un hueso no puede tener un número mayor que este.
pub const MAX_BONES: usize = 255;
/// Hueso sin padre.
pub const NONE: u32 = u32::MAX;

/// Hueso en reposo y su giro alrededor de `head`.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Joint {
    /// Anterior a él en la lista, o `NONE`.
    pub parent: u32,
    pub head: Point,
    pub tail: Point,
    pub turn: Point,
}

/// Huesos que mueven un vértice y cuánto, de más a menos.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Weight {
    pub bones: [u8; 4],
    pub parts: [f32; 4],
}

/// Qué hace el pincel de pesos con la parte de un hueso.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum Paint {
    Add,
    Remove,
    /// La acerca a la media de lo que toca el pincel.
    Even,
}

/// Pesos por página. Un toque de pincel solo copia las páginas que toca.
const PAGE: usize = 128;

/// Reparto de una malla entre los huesos. Copiarlo casi no cuesta: las copias comparten
/// las páginas que no cambian.
#[derive(Clone, Debug)]
pub struct Weights {
    /// Todas llenas menos la última.
    pages: Vec<Arc<[Weight]>>,
    count: usize,
    /// Invariante: todos los huesos de `pages` son menores.
    bones: usize,
}

unsafe extern "C" {
    fn edilpir_bones_pose(joints: *const Joint, count: usize, out: *mut Affine);
    fn edilpir_skin(from: *const Point, weights: *const Weight, count: usize, bones: *const Affine, out: *mut Point);
    fn edilpir_bind(
        positions: *const Point,
        count: usize,
        triangles: *const [u32; 3],
        triangle_count: usize,
        joints: *const Joint,
        joint_count: usize,
        out: *mut Weight,
    ) -> bool;
    fn edilpir_through(
        positions: *const Point,
        triangles: *const [u32; 3],
        triangle_count: usize,
        origin: *const Point,
        direction: *const Point,
        out: *mut [f32; 2],
    ) -> bool;
    fn edilpir_paint(
        weights: *mut Weight,
        positions: *const Point,
        count: usize,
        center: *const Point,
        radius: f32,
        bone: u8,
        spare: u8,
        amount: f32,
        mode: u32,
    ) -> bool;
    fn edilpir_nearest(from: *const Point, from_count: usize, to: *const Point, to_count: usize, out: *mut u32) -> bool;
    fn edilpir_reach(joints: *mut Joint, count: usize, last: usize, length: usize, goal: *const Point);
}

fn check(joints: &[Joint]) {
    let ordered = joints.iter().enumerate().all(|(i, j)| j.parent == NONE || (j.parent as usize) < i);
    assert!(joints.len() <= MAX_BONES && ordered);
}

/// Transformación de cada hueso desde el reposo hasta su postura.
pub fn pose(joints: &[Joint]) -> Vec<Affine> {
    check(joints);
    let mut out = vec![[[0.0; 3]; 4]; joints.len()];
    // SAFETY: tamaños iguales y padres comprobados.
    unsafe { edilpir_bones_pose(joints.as_ptr(), joints.len(), out.as_mut_ptr()) };
    out
}

/// Gira el hueso `last` y los que lo preceden, `length` en total, para que su punta
/// llegue a `goal`, o lo más cerca que pueda.
pub fn reach(joints: &mut [Joint], last: usize, length: usize, goal: Point) {
    check(joints);
    assert!(last < joints.len() && length > 0);
    // SAFETY: índices comprobados.
    unsafe { edilpir_reach(joints.as_mut_ptr(), joints.len(), last, length, &goal) };
}

/// Dónde entra y dónde sale una recta de una malla, en veces `direction`.
pub fn through(positions: &[Point], triangles: &[[u32; 3]], origin: Point, direction: Point) -> Option<(f32, f32)> {
    assert!(triangles.as_flattened().iter().all(|&v| (v as usize) < positions.len()));
    let mut out = [0.0; 2];
    // SAFETY: índices comprobados.
    let hit = unsafe {
        edilpir_through(positions.as_ptr(), triangles.as_ptr(), triangles.len(), &origin, &direction, &mut out)
    };
    hit.then_some((out[0], out[1]))
}

/// Para cada punto de `to`, cuál de `from` tiene más cerca.
pub fn nearest(from: &[Point], to: &[Point]) -> Vec<u32> {
    assert!(!from.is_empty() && from.len() <= u32::MAX as usize);
    assert!(from.iter().chain(to).flatten().all(|c| c.is_finite()));
    let mut out = vec![0; to.len()];
    // SAFETY: tamaños iguales y puntos finitos.
    assert!(unsafe { edilpir_nearest(from.as_ptr(), from.len(), to.as_ptr(), to.len(), out.as_mut_ptr()) }, "sin memoria");
    out
}

impl Weights {
    fn paged(list: &[Weight], bones: usize) -> Weights {
        Weights { pages: list.chunks(PAGE).map(Arc::from).collect(), count: list.len(), bones }
    }

    /// El mismo reparto para un esqueleto con más huesos al final.
    pub fn with_bones(&self, bones: usize) -> Weights {
        assert!((self.bones..=MAX_BONES).contains(&bones));
        Weights { bones, ..self.clone() }
    }

    /// Lo que ocupa sin contar lo que comparte con otro.
    pub fn bytes(&self, other: Option<&Weights>) -> usize {
        let shared = |(i, page): &(usize, &Arc<[Weight]>)| {
            other.and_then(|o| o.pages.get(*i)).is_some_and(|p| Arc::ptr_eq(p, page))
        };
        self.pages.iter().enumerate().filter(|p| !shared(p)).map(|(_, p)| size_of_val(&**p)).sum()
    }

    /// Con un reparto ya hecho. Lo que no suma 1 se corrige; si un vértice no tiene
    /// ningún hueso válido, falla.
    pub fn from_list(mut list: Vec<Weight>, bones: usize) -> Option<Weights> {
        assert!(bones <= MAX_BONES);
        for w in &mut list {
            for (b, p) in w.bones.iter_mut().zip(&mut w.parts) {
                if !(*p > 0.0 && p.is_finite() && (*b as usize) < bones) {
                    (*b, *p) = (0, 0.0);
                }
            }
            let total: f32 = w.parts.iter().sum();
            // Lo que ya está bien no cambia ni en el último decimal.
            let total = if (total - 1.0).abs() < 1e-5 { 1.0 } else { total };
            if !(total > 1e-6 && total.is_finite()) {
                return None;
            }
            // El que más pesa, delante.
            let mut order = [0, 1, 2, 3];
            order.sort_by(|&a, &b| w.parts[b].total_cmp(&w.parts[a]));
            *w = Weight { bones: order.map(|i| w.bones[i]), parts: order.map(|i| w.parts[i] / total) };
        }
        (bones > 0).then(|| Weights::paged(&list, bones))
    }

    /// Un toque de pincel alrededor de un punto. `spare` es el hueso que recibe lo
    /// que se quita donde no hay otro. Devuelve si ha tocado algún vértice.
    #[allow(clippy::too_many_arguments)]
    pub fn paint(
        &mut self,
        positions: &[Point],
        center: Point,
        radius: f32,
        bone: usize,
        spare: usize,
        amount: f32,
        mode: Paint,
    ) -> bool {
        assert!(positions.len() == self.count && bone < self.bones && spare < self.bones);
        if !(radius > 0.0 && (radius * radius).recip().is_finite() && (0.0..=1.0).contains(&amount)) {
            return false;
        }
        // Solo las páginas con algún vértice cerca, juntas: así se ven a la vez.
        let near = |p: &Point| (0..3).map(|i| (p[i] - center[i]) * (p[i] - center[i])).sum::<f32>() < radius * radius;
        let touched: Vec<usize> =
            positions.chunks(PAGE).enumerate().filter(|(_, own)| own.iter().any(near)).map(|(i, _)| i).collect();
        let mut list: Vec<Weight> = Vec::with_capacity(touched.len() * PAGE);
        let mut points: Vec<Point> = Vec::with_capacity(touched.len() * PAGE);
        for &i in &touched {
            list.extend_from_slice(&self.pages[i]);
            points.extend_from_slice(&positions[i * PAGE..][..self.pages[i].len()]);
        }
        let (weights, count) = (list.as_mut_ptr(), points.len());
        let (bone, spare) = (bone as u8, spare as u8);
        // SAFETY: tamaños y huesos comprobados.
        let done =
            unsafe { edilpir_paint(weights, points.as_ptr(), count, &center, radius, bone, spare, amount, mode as u32) };
        if done {
            // Solo la última puede no estar llena, y va al final.
            touched.iter().zip(list.chunks(PAGE)).for_each(|(&i, own)| self.pages[i] = own.into());
        }
        done
    }

    /// Reparte una malla según lo cerca que está de cada hueso.
    pub fn new(positions: &[Point], triangles: &[[u32; 3]], joints: &[Joint]) -> Weights {
        check(joints);
        assert!(!joints.is_empty());
        assert!(triangles.as_flattened().iter().all(|&v| (v as usize) < positions.len()));
        let mut list = vec![Weight { bones: [0; 4], parts: [0.0; 4] }; positions.len()];
        // SAFETY: índices comprobados y un peso por vértice.
        let done = unsafe {
            edilpir_bind(
                positions.as_ptr(),
                positions.len(),
                triangles.as_ptr(),
                triangles.len(),
                joints.as_ptr(),
                joints.len(),
                list.as_mut_ptr(),
            )
        };
        assert!(done, "sin memoria");
        Weights::paged(&list, joints.len())
    }

    /// Uno por vértice.
    pub fn list(&self) -> Vec<Weight> {
        self.pages.concat()
    }

    /// Los vértices, movidos por sus huesos.
    pub fn deform(&self, positions: &[Point], bones: &[Affine]) -> Vec<Point> {
        assert!(positions.len() == self.count && bones.len() == self.bones);
        let mut out = vec![[0.0; 3]; positions.len()];
        // Páginas que hace cada tarea.
        const MANY: usize = 64;
        let mut parts: Vec<_> = out.chunks_mut(PAGE * MANY).collect();
        let work = |i: usize, part: &mut &mut [Point]| {
            let pages = &self.pages[i * MANY..];
            let from = &positions[i * MANY * PAGE..];
            for ((page, from), to) in pages.iter().zip(from.chunks(PAGE)).zip(part.chunks_mut(PAGE)) {
                // SAFETY: los tres miden lo mismo, y los huesos existen por la invariante.
                unsafe { edilpir_skin(from.as_ptr(), page.as_ptr(), page.len(), bones.as_ptr(), to.as_mut_ptr()) };
            }
        };
        if let [part] = &mut parts[..] {
            work(0, part);
        } else {
            Pool::with_all_cores().for_each_mut(&mut parts, work);
        }
        out
    }
}
