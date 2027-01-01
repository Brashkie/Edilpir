//! Entrada segura al simulador del núcleo (`native/physics.zig`).

use crate::tasks::{self, Pool};

type Point = [f32; 3];

/// Qué es un objeto en la simulación.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u32)]
pub enum Kind {
    #[default]
    None,
    /// Cada vértice va por su cuenta, unido a sus vecinos.
    Cloth,
    /// Se mueve entero, sin deformarse.
    Solid,
    /// Los demás chocan con él y a él no lo mueve nadie.
    Wall,
    /// Rígido, pero no se mueve hasta que algo le da o se queda sin apoyo.
    Held,
    /// Su malla se llena de gotas. `weight` son kilos por litro; `bend`, lo espeso que es;
    /// `gap`, lo que mide una gota, o 0 para que lo decida él; y `pressure`, la velocidad a
    /// la que mana sin parar, o 0 para que salga todo de golpe.
    Liquid,
}

impl Kind {
    /// Si se mueve entero.
    pub fn is_rigid(self) -> bool {
        matches!(self, Kind::Solid | Kind::Held)
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Body {
    pub kind: Kind,
    /// Kilos de un cuerpo; en una tela, los de cada metro cuadrado.
    pub weight: f32,
    pub friction: f32,
    /// De 0, no rebota, a 1.
    pub bounce: f32,
    /// De la tela, de 0 a 1.
    pub stretch: f32,
    pub bend: f32,
    /// Cuánto la empuja el aire.
    pub air: f32,
    /// Distancia que guarda con los demás.
    pub gap: f32,
    /// Volumen que conserva una tela cerrada, respecto al inicial. 0 si está hueca.
    pub pressure: f32,
}

impl Default for Body {
    fn default() -> Self {
        Body {
            kind: Kind::None,
            weight: 1.0,
            friction: 0.5,
            bounce: 0.0,
            stretch: 0.0,
            bend: 0.2,
            air: 1.0,
            gap: 0.005,
            pressure: 0.0,
        }
    }
}

impl Body {
    /// Con valores normales para lo que es.
    pub fn new(kind: Kind) -> Body {
        let body = Body { kind, ..Body::default() };
        match kind {
            Kind::Cloth => Body { weight: 0.3, ..body },
            Kind::Liquid => Body { friction: 0.1, bend: 0.0, gap: 0.0, ..body },
            _ => body,
        }
    }
}

#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Settings {
    pub gravity: Point,
    pub wind: Point,
    /// Duración de un fotograma, en segundos.
    pub frame: f32,
    /// Pasos por fotograma.
    pub steps: u32,
}

#[repr(C)]
struct Raw {
    _private: [u8; 0],
}

#[repr(C)]
struct Skin {
    _private: [u8; 0],
}

unsafe extern "C" {
    fn edilpir_world_open(settings: *const Settings) -> *mut Raw;
    fn edilpir_world_close(world: *mut Raw);
    fn edilpir_world_add(
        world: *mut Raw,
        body: *const Body,
        positions: *const Point,
        count: usize,
        triangles: *const [u32; 3],
        triangle_count: usize,
        pins: *const u32,
        pin_count: usize,
    ) -> i32;
    fn edilpir_world_move(world: *mut Raw, index: usize, positions: *const Point);
    fn edilpir_world_run(world: *mut Raw, pool: *mut tasks::Raw) -> bool;
    fn edilpir_world_shape(world: *const Raw, index: usize, out: *mut Point);
    fn edilpir_world_aim(world: *mut Raw, index: usize, way: *const Point);
    fn edilpir_world_carry(world: *mut Raw, index: usize, place: *const [Point; 4]);
    fn edilpir_world_drops(world: *const Raw, index: usize, out: *mut Point, room: usize, size: *mut f32) -> usize;
    fn edilpir_skin_open(drops: *const Point, count: usize, size: f32, pool: *mut tasks::Raw, sizes: *mut [usize; 2]) -> *const Skin;
    fn edilpir_skin_read(skin: *const Skin, points: *mut Point, triangles: *mut [u32; 3]);
    fn edilpir_skin_close(skin: *const Skin);
    fn edilpir_world_place(world: *const Raw, index: usize, out: *mut [Point; 4]);
    fn edilpir_world_wet(world: *const Raw, feet: *const Point, radius: f32, height: f32, flow: *mut Point) -> f32;
    fn edilpir_world_kick(world: *mut Raw, index: usize, speed: *const Point);
    fn edilpir_world_drive(world: *mut Raw, index: usize, speed: *const Point, spin: *const Point);
    fn edilpir_world_seat(world: *mut Raw, index: usize, place: *const [Point; 4]);
    fn edilpir_world_remove(world: *mut Raw, index: usize) -> bool;
}

/// Una simulación en marcha. Todo está en el mundo, en metros, kilos y segundos.
pub struct World {
    raw: *mut Raw,
    /// Clase y número de puntos de cada uno.
    bodies: Vec<(Kind, usize)>,
}

const MEMORY: &str = "no hay memoria para la simulación";

impl World {
    pub fn new(settings: &Settings) -> Result<World, String> {
        // SAFETY: los ajustes se copian y se corrigen si no sirven.
        let raw = unsafe { edilpir_world_open(settings) };
        if raw.is_null() { Err(MEMORY.into()) } else { Ok(World { raw, bodies: Vec::new() }) }
    }

    /// Añade algo, y devuelve su número o `None` si su malla no sirve.
    pub fn add(
        &mut self,
        body: &Body,
        positions: &[Point],
        triangles: &[[u32; 3]],
        pins: &[u32],
    ) -> Result<Option<usize>, String> {
        assert!(triangles.as_flattened().iter().all(|&v| (v as usize) < positions.len()));
        if !positions.as_flattened().iter().all(|v| v.is_finite()) {
            return Ok(None);
        }
        // SAFETY: índices comprobados. Se copia todo.
        let added = unsafe {
            let (points, faces) = (positions.as_ptr(), triangles.as_ptr());
            edilpir_world_add(self.raw, body, points, positions.len(), faces, triangles.len(), pins.as_ptr(), pins.len())
        };
        match added {
            1 => {
                self.bodies.push((body.kind, positions.len()));
                Ok(Some(self.bodies.len() - 1))
            }
            0 => Ok(None),
            _ => Err(MEMORY.into()),
        }
    }

    /// Dónde estarán los puntos de un obstáculo, o los fijos de una tela, al acabar el
    /// próximo fotograma.
    pub fn move_to(&mut self, index: usize, positions: &[Point]) {
        assert_eq!(self.bodies[index].1, positions.len());
        if positions.as_flattened().iter().all(|v| v.is_finite()) {
            // SAFETY: existe y tiene esos puntos.
            unsafe { edilpir_world_move(self.raw, index, positions.as_ptr()) };
        }
    }

    /// Avanza un fotograma. El resultado no depende de cuántos hilos haya.
    pub fn run(&mut self, pool: &Pool) -> Result<(), String> {
        // SAFETY: es un mundo vivo y solo nuestro.
        if unsafe { edilpir_world_run(self.raw, pool.raw()) } { Ok(()) } else { Err(MEMORY.into()) }
    }

    /// Los puntos de una tela.
    pub fn shape(&self, index: usize) -> Vec<Point> {
        let (kind, count) = self.bodies[index];
        assert_eq!(kind, Kind::Cloth);
        let mut out = vec![[0.0; 3]; count];
        // SAFETY: es una tela y tiene esos puntos.
        unsafe { edilpir_world_shape(self.raw, index, out.as_mut_ptr()) };
        out
    }

    /// Hacia dónde sale un líquido que mana.
    pub fn aim(&mut self, index: usize, way: Point) {
        assert_eq!(self.bodies[index].0, Kind::Liquid);
        // SAFETY: es un líquido.
        unsafe { edilpir_world_aim(self.raw, index, &way) };
    }

    /// Lo que se habrá movido desde el comienzo un líquido que mana, al acabar el próximo
    /// fotograma: tres ejes y un sitio.
    pub fn carry(&mut self, index: usize, place: &[Point; 4]) {
        assert_eq!(self.bodies[index].0, Kind::Liquid);
        // SAFETY: es un líquido.
        unsafe { edilpir_world_carry(self.raw, index, place) };
    }

    /// Las gotas de un líquido y lo que mide cada una.
    pub fn drops(&self, index: usize) -> (Vec<Point>, f32) {
        assert_eq!(self.bodies[index].0, Kind::Liquid);
        let mut size = 0.0;
        // SAFETY: es un líquido, y no se copia nada.
        let count = unsafe { edilpir_world_drops(self.raw, index, std::ptr::NonNull::dangling().as_ptr(), 0, &mut size) };
        let mut out = vec![[0.0; 3]; count];
        // SAFETY: caben todas.
        unsafe { edilpir_world_drops(self.raw, index, out.as_mut_ptr(), count, &mut size) };
        (out, size)
    }

    /// Qué parte de alguien de pie está dentro de algún líquido, y a qué velocidad va.
    pub fn wet(&self, feet: Point, radius: f32, height: f32) -> (f32, Point) {
        let mut flow = [0.0; 3];
        // SAFETY: solo lee el mundo, y escribe tres números en `flow`.
        let share = unsafe { edilpir_world_wet(self.raw, &feet, radius, height, &mut flow) };
        (share, flow)
    }

    /// Suma una velocidad a un cuerpo rígido.
    pub fn kick(&mut self, index: usize, speed: Point) {
        assert!(self.bodies[index].0.is_rigid());
        if speed.iter().all(|v| v.is_finite()) {
            // SAFETY: es un cuerpo rígido.
            unsafe { edilpir_world_kick(self.raw, index, &speed) };
        }
    }

    /// Le pone a un cuerpo rígido la velocidad y el giro que se den, en cada eje.
    pub fn drive(&mut self, index: usize, speed: [Option<f32>; 3], spin: [Option<f32>; 3]) {
        assert!(self.bodies[index].0.is_rigid());
        let [speed, spin] = [speed, spin].map(|all| all.map(|v| v.unwrap_or(f32::NAN)));
        // SAFETY: es un cuerpo rígido. Lo que no es un número no cambia nada.
        unsafe { edilpir_world_drive(self.raw, index, &speed, &spin) };
    }

    /// Lleva de golpe un cuerpo rígido a otro sitio, contado como en `place`, y lo para.
    pub fn seat(&mut self, index: usize, place: &[Point; 4]) {
        assert!(self.bodies[index].0.is_rigid());
        if place.as_flattened().iter().all(|v| v.is_finite()) {
            // SAFETY: es un cuerpo rígido.
            unsafe { edilpir_world_seat(self.raw, index, place) };
        }
    }

    /// Quita un cuerpo rígido o un obstáculo.
    pub fn remove(&mut self, index: usize) -> Result<(), String> {
        assert!(self.bodies[index].0.is_rigid() || self.bodies[index].0 == Kind::Wall);
        // SAFETY: está en el mundo y es de los que se pueden quitar.
        if unsafe { edilpir_world_remove(self.raw, index) } { Ok(()) } else { Err(MEMORY.into()) }
    }

    /// Lo que se ha movido un cuerpo rígido desde el comienzo: tres ejes y un sitio.
    pub fn place(&self, index: usize) -> [Point; 4] {
        assert!(self.bodies[index].0.is_rigid());
        let mut out = [[0.0; 3]; 4];
        // SAFETY: es un cuerpo rígido.
        unsafe { edilpir_world_place(self.raw, index, &mut out) };
        out
    }
}

/// Puntos y triángulos de la piel de un líquido.
pub type Surface = (Vec<Point>, Vec<[u32; 3]>);

/// La piel de unas gotas que miden `size`.
pub fn skin(drops: &[Point], size: f32) -> Result<Surface, String> {
    if !drops.as_flattened().iter().all(|v| v.is_finite()) {
        return Err("hay gotas en ninguna parte".into());
    }
    let mut sizes = [0; 2];
    // SAFETY: las gotas viven hasta que se cierra, y los dos bloques miden lo que se dice.
    unsafe {
        let raw = edilpir_skin_open(drops.as_ptr(), drops.len(), size, Pool::with_all_cores().raw(), &mut sizes);
        if raw.is_null() {
            return Err(MEMORY.into());
        }
        let (mut points, mut triangles) = (vec![[0.0; 3]; sizes[0]], vec![[0; 3]; sizes[1]]);
        edilpir_skin_read(raw, points.as_mut_ptr(), triangles.as_mut_ptr());
        edilpir_skin_close(raw);
        Ok((points, triangles))
    }
}

impl Drop for World {
    fn drop(&mut self) {
        // SAFETY: se cierra una vez.
        unsafe { edilpir_world_close(self.raw) };
    }
}

// SAFETY: el simulador no usa nada de fuera ni del hilo en el que se creó.
unsafe impl Send for World {}
