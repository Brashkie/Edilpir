//! Entrada segura a las partículas del núcleo (`native/swarm.zig` y `native/sparks.zig`).

use crate::hair::{Plan, Strands, Surface};

type Point = [f32; 3];

/// Qué se ve de cada partícula.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum Shape {
    Ball,
    /// Plana, y da vueltas.
    Flake,
    /// Estirada hacia donde se mueve.
    Spark,
    /// Otro objeto de la escena.
    Piece,
}

/// Cómo son las partículas que echa un objeto. Los valores imposibles se cambian por el
/// más cercano que se puede calcular.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Swarm {
    /// Las que nacen en total, entre un fotograma y otro. Pueden empezar antes del 0.
    pub count: u32,
    /// Estos cuatro vienen de archivos y pueden valer cualquier cosa: se leen con `shape()`,
    /// `piece()` e `is_alone()`.
    pub shape: u32,
    pub piece: u32,
    pub floor: u32,
    pub alone: u32,
    pub from: f32,
    pub to: f32,
    /// En segundos.
    pub life: f32,
    pub size: f32,
    /// De 0 a 1: cuánto cambian de una a otra la vida, el tamaño y la velocidad.
    pub vary: f32,
    /// Al nacer, hacia fuera, en metros por segundo, y de 0 a 1 cuánto se abren.
    pub speed: f32,
    pub spread: f32,
    /// Parte de la gravedad que notan; negativo, suben.
    pub weight: f32,
    /// Cuánto las lleva el aire, y cuánto se arremolina.
    pub drag: f32,
    pub swirl: f32,
    /// De 0 a 1: lo que rebotan, y lo que han menguado al morir.
    pub bounce: f32,
    pub shrink: f32,
    pub glow: f32,
    pub rough: f32,
    /// Colores lineales al nacer y al morir.
    pub start: [f32; 3],
    pub end: [f32; 3],
}

impl Default for Swarm {
    fn default() -> Self {
        Swarm {
            count: 2000,
            shape: 0,
            piece: u32::MAX,
            floor: 1,
            alone: 0,
            from: -50.0,
            to: 250.0,
            life: 2.0,
            size: 0.05,
            vary: 0.5,
            speed: 2.0,
            spread: 0.3,
            weight: 1.0,
            drag: 0.2,
            swirl: 0.0,
            bounce: 0.4,
            shrink: 0.5,
            glow: 0.0,
            rough: 0.5,
            start: [0.8, 0.45, 0.1],
            end: [0.4, 0.05, 0.02],
        }
    }
}

impl Swarm {
    pub fn clean(mut self) -> Swarm {
        // SAFETY: solo cambia estos valores.
        unsafe { edilpir_swarm_clean(&mut self) };
        self
    }

    pub fn shape(&self) -> Shape {
        [Shape::Ball, Shape::Flake, Shape::Spark, Shape::Piece].get(self.shape as usize).copied().unwrap_or(Shape::Ball)
    }

    /// `piece` es el número del objeto que se repite; solo cuenta con `Shape::Piece`.
    pub fn with_shape(self, shape: Shape, piece: u32) -> Swarm {
        Swarm { shape: shape as u32, piece, ..self }.clean()
    }

    pub fn piece(&self) -> Option<u32> {
        (self.shape() == Shape::Piece && self.piece != u32::MAX).then_some(self.piece)
    }

    /// Si el suelo las para.
    pub fn with_floor(self, floor: bool) -> Swarm {
        Swarm { floor: floor as u32, ..self }
    }

    /// Si el objeto que las echa no se ve.
    pub fn is_alone(&self) -> bool {
        self.alone != 0
    }

    pub fn with_alone(self, alone: bool) -> Swarm {
        Swarm { alone: alone as u32, ..self }
    }

    /// Las que se ven en un fotograma, una de cada `stride`.
    pub fn alive(&self, now: f32, fps: f32, stride: u32) -> Vec<u32> {
        let stride = stride.max(1);
        let count = self.clean().count.div_ceil(stride) as usize;
        let mut out = Vec::with_capacity(count);
        // SAFETY: hay sitio para todas, y escribe las que dice.
        unsafe {
            let n = edilpir_swarm_alive(self, now, fps, stride, out.as_mut_ptr());
            out.set_len(n);
        }
        out
    }
}

/// Cuatro columnas: los tres ejes y el sitio.
pub type Place = [Point; 4];

/// Qué mueve a las partículas, y cuándo.
#[derive(Clone, Copy, Debug)]
pub struct Forces {
    pub now: f32,
    pub fps: f32,
    pub gravity: Point,
    pub wind: Point,
}

/// Dónde están los nudos de una reja. La mide el núcleo.
#[derive(Clone, Copy, Debug, Default)]
#[repr(C)]
struct Grid {
    size: [u32; 3],
    low: Point,
    cell: f32,
}

/// Distancia a una malla en los nudos de una reja, para chocar con ella.
#[derive(Debug)]
pub struct Barrier {
    grid: Grid,
    values: Vec<f32>,
}

impl Barrier {
    /// Tarda: conviene guardarla. `None` si la malla no tiene tamaño o falta memoria.
    pub fn new(mesh: Surface) -> Option<Barrier> {
        mesh.check();
        if mesh.triangles.is_empty() {
            return None;
        }
        let (points, count) = (mesh.positions.as_ptr(), mesh.positions.len());
        let mut grid = Grid::default();
        // SAFETY: índices comprobados; llena los nudos que ha dicho, salvo que devuelva falso.
        unsafe {
            let n = edilpir_grid_fit(points, count, &mut grid);
            let mut values = Vec::with_capacity(n);
            let done = n > 0
                && edilpir_grid_bake(points, count, mesh.triangles.as_ptr(), mesh.triangles.len(), &grid, values.as_mut_ptr());
            if !done {
                return None;
            }
            values.set_len(n);
            Some(Barrier { grid, values })
        }
    }
}

#[repr(C)]
struct Wall {
    grid: Grid,
    values: *const f32,
    places: *const Place,
    place_count: usize,
}

#[repr(C)]
struct Source {
    positions: *const Point,
    triangles: *const [u32; 3],
    count: usize,
    starts: *const u32,
    places: *const Place,
    place_count: usize,
    first: f32,
    now: f32,
    fps: f32,
    gravity: Point,
    wind: Point,
    shape: *const Point,
    faces: *const [u32; 3],
    uvs: *const [[f32; 2]; 3],
    vertex_count: usize,
    face_count: usize,
    walls: *const Wall,
    wall_count: usize,
}

unsafe extern "C" {
    fn edilpir_grid_fit(positions: *const Point, count: usize, out: *mut Grid) -> usize;
    fn edilpir_grid_bake(
        positions: *const Point,
        count: usize,
        triangles: *const [u32; 3],
        triangle_count: usize,
        grid: *const Grid,
        out: *mut f32,
    ) -> bool;
    fn edilpir_swarm_clean(swarm: *mut Swarm);
    fn edilpir_swarm_alive(swarm: *const Swarm, now: f32, fps: f32, stride: u32, out: *mut u32) -> usize;
    fn edilpir_swarm_show(
        swarm: *const Swarm,
        source: *const Source,
        alive: *const u32,
        count: usize,
        positions: *mut Point,
        triangles: *mut [u32; 3],
        uvs: *mut [[f32; 2]; 3],
    );
}

/// Las partículas de `alive`, en el mundo. Salen de los sitios de `plan`, que se ha
/// repartido por `body`. `places` dice dónde estaba el objeto en cada fotograma desde
/// `first`. De cada una se ve `shape`, que mide 1 y está centrado, con sus UV; si no tiene,
/// U es un número al azar y V la parte de la vida que lleva. Chocan con `walls`, cada uno
/// con dónde ha estado, también desde `first`.
pub fn show(
    swarm: &Swarm,
    alive: &[u32],
    (body, plan): (Surface, &Plan),
    (places, first): (&[Place], f32),
    forces: &Forces,
    (shape, uvs): (Surface, Option<&[[[f32; 2]; 3]]>),
    walls: &[(&Barrier, &[Place])],
) -> Strands<Point> {
    body.check();
    shape.check();
    let faces = shape.triangles.len();
    assert!(plan.starts().len() == body.triangles.len() + 1 && !places.is_empty());
    assert!(uvs.is_none_or(|u| u.len() == faces));
    if plan.count() == 0 {
        return Default::default();
    }
    assert!(walls.iter().all(|(_, places)| !places.is_empty()));
    let wall = |&(b, places): &(&Barrier, &[Place])| Wall {
        grid: b.grid,
        values: b.values.as_ptr(),
        places: places.as_ptr(),
        place_count: places.len(),
    };
    let walls: Vec<Wall> = walls.iter().map(wall).collect();
    let source = Source {
        positions: body.positions.as_ptr(),
        triangles: body.triangles.as_ptr(),
        count: body.triangles.len(),
        starts: plan.starts().as_ptr(),
        places: places.as_ptr(),
        place_count: places.len(),
        first,
        now: forces.now,
        fps: forces.fps,
        gravity: forces.gravity,
        wind: forces.wind,
        shape: shape.positions.as_ptr(),
        faces: shape.triangles.as_ptr(),
        uvs: uvs.map_or(std::ptr::null(), <[_]>::as_ptr),
        vertex_count: shape.positions.len(),
        face_count: faces,
        walls: walls.as_ptr(),
        wall_count: walls.len(),
    };
    let [points, faces] = [source.vertex_count, faces].map(|n| n * alive.len());
    assert!(points < u32::MAX as usize);
    let (mut p, mut t, mut uv) = (Vec::with_capacity(points), Vec::with_capacity(faces), Vec::with_capacity(faces));
    // SAFETY: índices y longitudes comprobados; hay sitio para la forma repetida una vez
    // por partícula, y lo escribe todo.
    unsafe {
        edilpir_swarm_show(swarm, &source, alive.as_ptr(), alive.len(), p.as_mut_ptr(), t.as_mut_ptr(), uv.as_mut_ptr());
        p.set_len(points);
        t.set_len(faces);
        uv.set_len(faces);
    }
    (p, t, uv)
}
