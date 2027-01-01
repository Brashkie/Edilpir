//! La simulación de una escena.
//!
//! El simulador es del núcleo (`crates/kernels/native/physics.zig`). Aquí se le da lo
//! que hay en la escena y se pone en ella lo que devuelve. El documento no cambia
//! nunca: lo simulado solo se ve, hasta que se fija en claves o en la malla.

use crate::store::Points;
use crate::{Object, ObjectId, Scene, Shared, Transform};
use edilpir_geometry::Mesh;
use edilpir_kernels::physics::{Settings, World, skin};
use edilpir_kernels::tasks::Pool;
pub use edilpir_kernels::physics::{Body as Physics, Kind as PhysicsKind};
use edilpir_math::{Affine, Vec3, nearest_turn, vec3};
use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

/// Pasos por segundo. Con menos, las telas finas se estiran.
const STEPS: u32 = 480;
/// Lo que pueden ocupar los fotogramas calculados.
const MEMORY: usize = 1 << 30;
/// Copias que se simulan, y triángulos entre todas.
const MOST_COPIES: usize = 4000;
const MOST_TRIANGLES: usize = 4_000_000;

impl Object {
    /// Puntos de la malla en reposo por los que está sujeta si es una tela.
    pub fn pins(&self) -> &[Vec3] {
        &self.pins
    }

    pub fn set_pins(&mut self, pins: &[Vec3]) {
        self.pins = Points::from(pins);
    }

    /// Los vértices sujetos. Si la malla ha cambiado, los que han quedado más cerca.
    pub fn pinned(&self) -> Vec<u32> {
        crate::hair::nearest(&self.pins, &self.base)
    }

    /// Si se simularían igual, estén en el fotograma que estén.
    fn moves_like(&self, o: &Object) -> bool {
        std::ptr::eq(self, o)
            || self.id == o.id
                && self.physics == o.physics
                && Arc::ptr_eq(&self.base, &o.base)
                && self.modifiers == o.modifiers
                && self.pins[..] == o.pins[..]
                && self.motion == o.motion
                && self.hangs_like(o)
                && (self.transform == o.transform || !self.motion.is_empty() || self.hangs_at(o))
                && self.bones() == o.bones()
                && self.painted.as_ref().map(Arc::as_ptr) == o.painted.as_ref().map(Arc::as_ptr)
                && self.is_crowd() == o.is_crowd()
                && (!self.is_crowd() || self.clones == o.clones)
    }
}

impl crate::World {
    pub fn wind_velocity(&self) -> Vec3 {
        let (s, c) = self.wind_azimuth.sin_cos();
        vec3(s, 0.0, c) * self.wind
    }
}

fn bodies(scene: &Scene) -> impl Iterator<Item = &Shared> {
    scene.objects.iter().filter(|o| o.physics.kind != PhysicsKind::None)
}

impl Scene {
    /// Si hay algo que se mueva solo.
    pub fn is_physical(&self) -> bool {
        bodies(self).any(|o| o.physics.kind != PhysicsKind::Wall)
    }

    /// Si dos objetos se simularían igual, contando con lo que hacen sus padres.
    fn moves_like(&self, a: &Object, other: &Scene, b: &Object) -> bool {
        if !a.moves_like(b) {
            return false;
        }
        let (mut a, mut b) = (a.parent(), b.parent());
        // Los que se muerden la cola ya los ha soltado `follow`; el tope es por si acaso.
        for _ in 0..self.objects.len() {
            let (Some(p), Some(q)) = (a.and_then(|a| self.get(a)), b.and_then(|b| other.get(b))) else { break };
            let still = p.transform == q.transform || p.hangs_at(q);
            if p.motion != q.motion || !p.hangs_like(q) || p.motion.is_empty() && !still {
                return false;
            }
            (a, b) = (p.parent(), q.parent());
        }
        true
    }

    /// Si la simulación de las dos sería la misma.
    pub fn simulates_like(&self, o: &Scene) -> bool {
        let forces = |s: &Scene| (s.world.gravity, s.world.wind, s.world.wind_azimuth, s.timeline.fps, s.timeline.end);
        forces(self) == forces(o)
            && bodies(self).count() == bodies(o).count()
            && bodies(self).zip(bodies(o)).all(|(a, b)| {
                self.moves_like(a, o, b)
                    && (!a.is_crowd()
                        || self.around(a).into_iter().zip(o.around(b)).all(|(x, y)| match (x, y) {
                            (Some(x), Some(y)) => self.moves_like(x, o, y) && x.curve() == y.curve(),
                            (x, y) => x.is_none() && y.is_none(),
                        }))
            })
    }
}

/// Lo que se ve de un objeto en un fotograma.
#[derive(Clone, Debug)]
enum Outcome {
    Place(Transform),
    /// Puntos en el mundo de una tela.
    Shape(Vec<[f32; 3]>),
    /// Dónde está cada copia.
    Crowd(Vec<Transform>),
    /// Gotas de un líquido en el mundo, y lo que miden.
    Drops(Vec<[f32; 3]>, f32),
}

type Frame = Vec<(ObjectId, Outcome)>;

struct Part {
    id: ObjectId,
    /// Su número en el simulador.
    index: usize,
    kind: PhysicsKind,
    /// Al empezar.
    start: Transform,
    turn: Vec3,
    /// Un obstáculo, o una tela sujeta, que tiene claves.
    led: bool,
    /// Qué copia es, y de cuál de los que se repiten.
    copy: Option<(usize, usize)>,
}

/// Un objeto que se repite.
struct Crowd {
    id: ObjectId,
    places: Vec<Transform>,
    mesh: Arc<Mesh>,
    /// Obstáculos que se mueven.
    led: bool,
}

/// Simulación que avanza de fotograma en fotograma, desde el 0.
pub struct Simulation {
    pool: Arc<Pool>,
    scene: Scene,
    world: World,
    parts: Vec<Part>,
    crowds: Vec<Crowd>,
    frame: u32,
}

fn set(mesh: &Mesh, place: &Transform) -> Vec<[f32; 3]> {
    let m = place.matrix();
    mesh.positions().iter().map(|&p| m.point(p).to_array()).collect()
}

/// Los puntos que se simulan de un objeto, en el mundo.
fn outline(o: &mut Object) -> (Arc<Mesh>, Vec<[f32; 3]>) {
    // La tela se simula antes de los modificadores, que se le aplican después.
    let mesh = if o.physics.kind == PhysicsKind::Cloth { o.posed(&o.base.clone()).0 } else { o.mesh.clone() };
    let m = o.transform.matrix();
    let points = mesh.positions().iter().map(|&p| m.point(p).to_array()).collect();
    (mesh, points)
}

impl Simulation {
    pub fn new(scene: &Scene, pool: Arc<Pool>) -> Result<Simulation, String> {
        let mut scene = scene.clone();
        scene.pose(0.0);
        let fps = scene.timeline.fps.max(1);
        let settings = Settings {
            gravity: [0.0, -scene.world.gravity, 0.0],
            wind: scene.world.wind_velocity().to_array(),
            frame: 1.0 / fps as f32,
            steps: STEPS.div_ceil(fps),
        };
        let mut world = World::new(&settings)?;
        let mut parts = Vec::new();
        let mut crowds: Vec<Crowd> = Vec::new();
        // A los que mueven las claves de un padre les pasa como a los que las tienen.
        let led: HashSet<ObjectId> = scene.objects.iter().filter(|o| scene.is_led(o)).map(|o| o.id).collect();
        let animated = |o: &Object| o.is_animated() || led.contains(&o.id);
        for o in scene.objects.iter().filter(|o| o.is_crowd()) {
            let (kind, places) = (o.physics.kind, scene.crowd(o, 0.0));
            let known: usize = crowds.iter().map(|c| c.places.len()).sum();
            if known + places.len() > MOST_COPIES || places.len() * o.mesh.triangles().len() > MOST_TRIANGLES {
                return Err(format!("«{}» tiene demasiadas copias para la física: caben {MOST_COPIES}, y 4 millones de triángulos", &*o.name));
            }
            let moves = animated(o)
                || o.clones().is_some_and(|c| edilpir_kernels::clones::Clones { from: 0.0, to: 0.0, ..*c }.is_alive())
                || scene.around(o).into_iter().flatten().any(&animated);
            for (i, start) in places.iter().enumerate() {
                let Some(index) = world.add(&o.physics, &set(&o.mesh, start), o.mesh.triangles(), &[])? else { continue };
                parts.push(Part { id: o.id, index, kind, start: *start, turn: start.rotation, led: false, copy: Some((crowds.len(), i)) });
            }
            crowds.push(Crowd { id: o.id, places, mesh: o.mesh.clone(), led: kind == PhysicsKind::Wall && moves });
        }
        for o in scene.objects.iter_mut().filter(|o| o.physics.kind != PhysicsKind::None && !o.is_crowd()) {
            let o = Shared::make_mut(o);
            let pins = if o.physics.kind == PhysicsKind::Cloth { o.pinned() } else { Vec::new() };
            let (mesh, points) = outline(o);
            let Some(index) = world.add(&o.physics, &points, mesh.triangles(), &pins)? else { continue };
            if o.physics.kind == PhysicsKind::Liquid {
                // Hacia abajo del objeto: girándolo se apunta.
                world.aim(index, o.transform.matrix().vector(vec3(0.0, -1.0, 0.0)).to_array());
            }
            let led = match o.physics.kind {
                PhysicsKind::Wall => animated(o),
                PhysicsKind::Liquid => animated(o) && o.physics.pressure > 0.0,
                PhysicsKind::Cloth => animated(o) && !pins.is_empty(),
                _ => false,
            };
            let (kind, start) = (o.physics.kind, o.transform);
            parts.push(Part { id: o.id, index, kind, start, turn: start.rotation, led, copy: None });
        }
        Ok(Simulation { pool, scene, world, parts, crowds, frame: 0 })
    }

    pub fn frame(&self) -> u32 {
        self.frame
    }

    /// Dónde estará un obstáculo al acabar el próximo fotograma, sin mirar sus claves.
    pub fn steer(&mut self, id: ObjectId, to: &Transform) {
        let Some(o) = self.scene.get(id) else { return };
        for part in self.parts.iter().filter(|p| p.id == id && p.kind == PhysicsKind::Wall) {
            self.world.move_to(part.index, &set(&o.mesh, to));
        }
    }

    /// El cuerpo rígido de un objeto, si lo es.
    fn body(&self, id: ObjectId) -> Option<&Part> {
        self.parts.iter().find(|p| p.id == id && p.copy.is_none() && p.kind.is_rigid())
    }

    /// Si a un objeto lo mueve la física entero.
    pub fn leads(&self, id: ObjectId) -> bool {
        self.body(id).is_some()
    }

    /// Lanza un cuerpo rígido. Devuelve si lo era.
    pub fn kick(&mut self, id: ObjectId, speed: Vec3) -> bool {
        let Some(index) = self.body(id).map(|p| p.index) else { return false };
        self.world.kick(index, speed.to_array());
        true
    }

    /// Le pone a un cuerpo rígido una velocidad y un giro en radianes por segundo, en los ejes
    /// en los que se dé. Devuelve si lo era.
    pub fn drive(&mut self, id: ObjectId, speed: [Option<f32>; 3], spin: [Option<f32>; 3]) -> bool {
        let Some(index) = self.body(id).map(|p| p.index) else { return false };
        self.world.drive(index, speed, spin);
        true
    }

    /// Lleva de golpe un cuerpo rígido a otro sitio y lo para. La escala no cambia. Devuelve si
    /// lo era.
    pub fn seat(&mut self, id: ObjectId, to: &Transform) -> bool {
        let Some(part) = self.parts.iter_mut().find(|p| p.id == id && p.copy.is_none() && p.kind.is_rigid()) else { return false };
        let turn = Affine::rotation(to.rotation) * Affine::rotation(part.start.rotation).inverse().unwrap_or(Affine::IDENTITY);
        let t = to.position - turn.vector(part.start.position);
        part.turn = to.rotation;
        let index = part.index;
        self.world.seat(index, &[turn.x, turn.y, turn.z, t].map(Vec3::to_array));
        true
    }

    /// Añade un objeto con todo en marcha, si es un cuerpo rígido o un obstáculo. Devuelve si
    /// ahora participa.
    pub fn join(&mut self, object: &Shared) -> bool {
        let (kind, start) = (object.physics.kind, object.transform);
        let fits = (kind.is_rigid() || kind == PhysicsKind::Wall) && !object.is_crowd();
        if !fits || self.parts.len() >= MOST_COPIES * 2 {
            return false;
        }
        let Ok(Some(index)) = self.world.add(&object.physics, &set(&object.mesh, &start), object.mesh.triangles(), &[]) else { return false };
        if kind == PhysicsKind::Wall {
            // Su malla hace falta para moverlo.
            self.scene.objects.push(object.clone());
        }
        self.parts.push(Part { id: object.id, index, kind, start, turn: start.rotation, led: false, copy: None });
        true
    }

    /// Saca de la simulación los cuerpos rígidos y los obstáculos de unos objetos.
    pub fn leave(&mut self, ids: &HashSet<ObjectId>) {
        let world = &mut self.world;
        self.parts.retain(|p| {
            let goes = p.copy.is_none() && ids.contains(&p.id) && (p.kind.is_rigid() || p.kind == PhysicsKind::Wall);
            !(goes && world.remove(p.index).is_ok())
        });
    }

    /// Qué parte de alguien de pie está dentro de algún líquido, y a qué velocidad va.
    pub fn wet(&self, feet: Vec3, radius: f32, height: f32) -> (f32, Vec3) {
        let (share, flow) = self.world.wet(feet.to_array(), radius, height);
        (share, Vec3::from_array(flow))
    }

    /// Calcula el siguiente fotograma.
    pub fn advance(&mut self) -> Result<(), String> {
        self.frame += 1;
        if self.parts.iter().any(|p| p.led) || self.crowds.iter().any(|c| c.led) {
            self.scene.pose(self.frame as f32);
            for crowd in self.crowds.iter_mut().filter(|c| c.led) {
                let Some(o) = self.scene.objects.iter().find(|o| o.id == crowd.id) else { continue };
                crowd.places = self.scene.crowd(o, self.frame as f32);
            }
            for part in &self.parts {
                let Some((crowd, i)) = part.copy.map(|(c, i)| (&self.crowds[c], i)).filter(|(c, _)| c.led) else { continue };
                if let Some(place) = crowd.places.get(i) {
                    self.world.move_to(part.index, &set(&crowd.mesh, place));
                }
            }
            for part in self.parts.iter().filter(|p| p.led) {
                let Some(o) = self.scene.get_mut(part.id) else { continue };
                if part.kind == PhysicsKind::Liquid {
                    let now = o.transform.matrix();
                    // Aplastado al empezar no tiene de dónde salir.
                    let Some(back) = part.start.matrix().inverse() else { continue };
                    let Affine { x, y, z, t } = now * back;
                    self.world.carry(part.index, &[x, y, z, t].map(Vec3::to_array));
                    self.world.aim(part.index, now.vector(vec3(0.0, -1.0, 0.0)).to_array());
                    continue;
                }
                self.world.move_to(part.index, &outline(o).1);
            }
        }
        self.world.run(&self.pool)
    }

    fn results(&mut self) -> Frame {
        let (world, crowds) = (&self.world, &mut self.crowds);
        let result = |p: &mut Part| match p.kind {
            PhysicsKind::Cloth => Some((p.id, Outcome::Shape(world.shape(p.index)))),
            PhysicsKind::Liquid if self.frame > 0 => {
                let (drops, size) = world.drops(p.index);
                Some((p.id, Outcome::Drops(drops, size)))
            }
            PhysicsKind::Solid | PhysicsKind::Held => {
                let [x, y, z, t] = world.place(p.index).map(Vec3::from_array);
                let moved = Affine { x, y, z, t };
                let own = Affine::rotation(p.start.rotation);
                let turned = Affine {
                    x: moved.vector(own.x),
                    y: moved.vector(own.y),
                    z: moved.vector(own.z),
                    t: Vec3::ZERO,
                };
                // Sin vueltas de más respecto al fotograma anterior.
                p.turn = nearest_turn(turned.euler(), p.turn);
                let place = Transform { position: moved.point(p.start.position), rotation: p.turn, ..p.start };
                if let Some((crowd, i)) = p.copy {
                    crowds[crowd].places[i] = place;
                    return None;
                }
                Some((p.id, Outcome::Place(place)))
            }
            _ => None,
        };
        let mut all: Frame = self.parts.iter_mut().filter_map(result).collect();
        // Las que hacen de obstáculo están donde dicen sus ajustes: no hay nada que apuntar.
        let falls = |id| self.parts.iter().any(|p| p.id == id && p.kind.is_rigid());
        all.extend(self.crowds.iter().filter(|c| falls(c.id)).map(|c| (c.id, Outcome::Crowd(c.places.clone()))));
        all
    }

    /// Pone lo simulado en una escena que ya está en el mismo fotograma.
    pub fn show(&mut self, scene: &mut Scene) {
        show(&self.results(), scene);
    }
}

fn show(frame: &Frame, scene: &mut Scene) {
    put(frame, scene);
    // Lo que cuelga de algo que se cae, cae con ello.
    scene.follow();
}

fn put(frame: &Frame, scene: &mut Scene) {
    for (id, result) in frame {
        if let Outcome::Crowd(places) = result {
            scene.put_placed(*id, places);
            continue;
        }
        let Some(o) = scene.get_mut(*id) else { continue };
        match result {
            Outcome::Place(t) => o.transform = *t,
            Outcome::Crowd(_) => {}
            Outcome::Shape(points) => {
                // Sin inversa está aplastado y no se ve.
                let Some(shape) = o.shaped(points) else { continue };
                let mesh = if o.modifiers.is_active() { shape.modified(&o.modifiers).ok().map(Arc::new) } else { Some(shape) };
                o.mesh = mesh.unwrap_or_else(|| o.mesh.clone());
            }
            Outcome::Drops(drops, size) => match o.wetted(drops, *size) {
                Some(mesh) => (o.mesh, o.smooth) = (Arc::new(mesh), true),
                // Se ha ido todo, o un grifo que aún no ha dado nada.
                None => o.hidden = true,
            },
        }
    }
}

impl Object {
    /// La piel de unas gotas del mundo, en los ejes del objeto.
    fn wetted(&self, drops: &[[f32; 3]], size: f32) -> Option<Mesh> {
        let back = self.transform.matrix().inverse()?;
        let (points, triangles) = skin(drops, size).ok()?;
        if triangles.is_empty() {
            return None;
        }
        Mesh::new(points.into_iter().map(|p| back.point(Vec3::from_array(p))).collect(), triangles).ok()
    }

    /// La malla de partida con sus vértices en otros sitios del mundo.
    fn shaped(&self, points: &[[f32; 3]]) -> Option<Arc<Mesh>> {
        let back = self.transform.matrix().inverse()?;
        if points.len() != self.base.positions().len() {
            return None;
        }
        let points = points.iter().map(|&p| back.point(Vec3::from_array(p))).collect();
        self.base.with_positions(points).ok().map(Arc::new)
    }
}

/// Solo se calcula una cada vez: al cambiar algo muchas veces seguidas, las que ya no
/// sirven no deben ocupar memoria ni procesador a la vez que la nueva.
static TURN: Mutex<()> = Mutex::new(());

#[derive(Default)]
struct Progress {
    frames: Mutex<Vec<Arc<Frame>>>,
    stop: AtomicBool,
    done: AtomicBool,
    error: Mutex<Option<String>>,
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Simulación que se calcula en segundo plano y guarda todos sus fotogramas.
pub struct Bake {
    /// De lo que se ha partido.
    scene: Scene,
    progress: Arc<Progress>,
}

impl Bake {
    /// Llama a `waker` cada vez que hay un fotograma más.
    pub fn new(scene: &Scene, pool: Arc<Pool>, waker: Option<Arc<dyn Fn() + Send + Sync>>) -> Bake {
        let progress = Arc::new(Progress::default());
        let (own, scene) = (progress.clone(), scene.clone());
        let start = scene.clone();
        let run = move || {
            if let Err(e) = Bake::run(&start, pool, &own, waker.as_deref()) {
                *lock(&own.error) = Some(e);
            }
            own.done.store(true, Relaxed);
            waker.inspect(|w| w());
        };
        if let Err(e) = std::thread::Builder::new().name("física".into()).spawn(run) {
            *lock(&progress.error) = Some(e.to_string());
            progress.done.store(true, Relaxed);
        }
        Bake { scene, progress }
    }

    fn run(scene: &Scene, pool: Arc<Pool>, progress: &Progress, waker: Option<&(dyn Fn() + Send + Sync)>) -> Result<(), String> {
        let _turn = lock(&TURN);
        if progress.stop.load(Relaxed) {
            return Ok(());
        }
        let mut own = Simulation::new(scene, pool)?;
        let mut size = 0;
        loop {
            let frame = own.results();
            for (_, result) in &frame {
                size += 64 + match result {
                    Outcome::Shape(points) | Outcome::Drops(points, _) => points.len() * 12,
                    Outcome::Crowd(places) => size_of_val(&places[..]),
                    Outcome::Place(_) => 0,
                };
            }
            lock(&progress.frames).push(Arc::new(frame));
            waker.inspect(|w| w());
            if own.frame >= scene.timeline.end || progress.stop.load(Relaxed) {
                return Ok(());
            }
            if size > MEMORY {
                return Err(format!("la simulación se ha quedado sin sitio en el fotograma {}", own.frame));
            }
            own.advance()?;
        }
    }

    /// Si sigue sirviendo para una escena.
    pub fn is_for(&self, scene: &Scene) -> bool {
        self.scene.simulates_like(scene)
    }

    /// Fotogramas que ya se pueden ver, desde el 0.
    pub fn ready(&self) -> u32 {
        lock(&self.progress.frames).len() as u32
    }

    pub fn is_done(&self) -> bool {
        self.progress.done.load(Relaxed)
    }

    pub fn error(&self) -> Option<String> {
        lock(&self.progress.error).clone()
    }

    fn frame(&self, frame: u32) -> Option<Arc<Frame>> {
        let frames = lock(&self.progress.frames);
        // Pasado el final, o si no se ha podido seguir, se queda como estaba.
        frames.get(frame as usize).or(if self.is_done() { frames.last() } else { None }).cloned()
    }

    /// Pone lo simulado en una escena que ya está en ese fotograma. Falso si aún no se
    /// ha calculado.
    pub fn show(&self, frame: u32, scene: &mut Scene) -> bool {
        self.frame(frame).map(|f| show(&f, scene)).is_some()
    }

    /// Convierte el movimiento de un cuerpo rígido, desde el principio, en claves, y
    /// deja de simularlo. Falso si no lo es o falta por calcular.
    pub fn keys(&self, object: &mut Object, frame: u32) -> bool {
        let frames = lock(&self.progress.frames).clone();
        let place = |f: &Arc<Frame>| f.iter().find_map(|(id, r)| match r {
            Outcome::Place(t) if *id == object.id => Some(*t),
            _ => None,
        });
        let places: Vec<Transform> = frames.iter().map_while(place).collect();
        if !self.is_done() || places.is_empty() {
            return false;
        }
        object.motion = Default::default();
        let last = places.len() - 1;
        for (i, t) in places.iter().enumerate() {
            // Sobran las de cuando está quieto.
            let still = |j: usize| places.get(j).is_none_or(|o| o == t);
            if i == 0 || i == last || !still(i - 1) || !still(i + 1) {
                object.transform = *t;
                object.set_key(i as u32);
                object.set_ease(i as u32, crate::Ease::Linear);
            }
        }
        object.transform = places[(frame as usize).min(last)];
        object.physics.kind = PhysicsKind::Wall;
        true
    }

    /// Deja una tela o un líquido como se ve en un fotograma, y deja de simularla.
    pub fn apply(&self, object: &mut Object, frame: u32) -> Result<(), String> {
        let frame = self.frame(frame).ok_or("todavía se está calculando")?;
        let shape = frame.iter().find_map(|(id, r)| match r {
            Outcome::Shape(points) if *id == object.id => Some(object.shaped(points)),
            Outcome::Drops(drops, size) if *id == object.id => Some(object.wetted(drops, *size).map(Arc::new)),
            _ => None,
        });
        let mesh = shape.flatten().ok_or("no hay nada que dejar")?;
        if !object.bones().is_empty() {
            return Err("quítale antes el esqueleto, que la volvería a deformar".into());
        }
        object.set_base(mesh)?;
        object.smooth |= object.physics.kind == PhysicsKind::Liquid;
        object.physics.kind = PhysicsKind::None;
        object.set_pins(&[]);
        Ok(())
    }
}

impl Drop for Bake {
    fn drop(&mut self) {
        // El hilo acaba solo tras el fotograma que esté calculando.
        self.progress.stop.store(true, Relaxed);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_geometry::{EditMesh, cube, plane};

    /// Un suelo, una caja en el aire y un trapo sujeto por un lado.
    fn sample() -> Scene {
        let mut scene = Scene::default();
        scene.timeline.end = 40;
        let floor = scene.add("Suelo", Arc::new(plane(10.0)), false);
        floor.physics = Physics::new(PhysicsKind::Wall);
        let falling = scene.add("Caja", Arc::new(cube(1.0)), false);
        falling.transform = Transform { position: vec3(0.0, 3.0, 0.0), rotation: vec3(0.3, 0.2, 0.0), scale: Vec3::ONE * 0.5 };
        falling.physics = Physics::new(PhysicsKind::Solid);
        let mut sheet = EditMesh::from(&plane(1.0)).to_mesh().unwrap();
        for _ in 0..3 {
            sheet = sheet.modified(&edilpir_geometry::Modifiers { smooth: 1, ..Default::default() }).unwrap();
        }
        let cloth = scene.add("Trapo", Arc::new(sheet), true);
        cloth.transform.position = vec3(4.0, 3.0, 0.0);
        cloth.transform.scale = Vec3::ONE * 2.0;
        cloth.physics = Physics::new(PhysicsKind::Cloth);
        let edge = cloth.base().bounds().unwrap().0.x + 0.01;
        let pins: Vec<Vec3> = cloth.base().positions().iter().copied().filter(|p| p.x < edge).collect();
        cloth.set_pins(&pins);
        scene
    }

    #[test]
    fn clones_fall_one_by_one_and_moving_ones_push() {
        use crate::{Clones, Linked};
        let mut scene = Scene::default();
        scene.timeline.end = 40;
        scene.add("Suelo", Arc::new(plane(30.0)), false).physics = Physics::new(PhysicsKind::Wall);
        let o = scene.add("Dado", Arc::new(cube(0.4)), false);
        o.transform.position = vec3(0.0, 2.0, 0.0);
        o.physics = Physics::new(PhysicsKind::Solid);
        // Con aparición, para comprobar que caen todas desde el principio.
        o.set_clones(Some(Clones { counts: [3, 2, 3], gap: [0.6; 3], from: 10.0, to: 60.0, tint: 1, ..Clones::default() }));
        let id = o.id;
        // Dos muros que van y vienen con la onda.
        let ram = scene.add("Ariete", Arc::new(cube(1.0)), false);
        ram.transform.position = vec3(8.0, 0.5, 0.0);
        ram.physics = Physics::new(PhysicsKind::Wall);
        ram.set_clones(Some(Clones { counts: [2, 1, 1], gap: [3.0; 3], wave: 1.0, pace: 0.5, ..Clones::default() }));
        let top = scene.add("Encima", Arc::new(cube(0.5)), false);
        top.transform.position = vec3(6.5, 2.3, 0.0);
        top.physics = Physics::new(PhysicsKind::Solid);
        let top = top.id;
        let bake = finished(&scene);
        let mut linked = Linked::default();
        let mut seen = |frame: u32| {
            let mut shown = scene.clone();
            shown.pose(frame as f32);
            if frame > 0 {
                assert!(bake.show(frame, &mut shown));
            }
            linked.go_to(frame as f32);
            linked.resolve(&mut shown, None);
            shown
        };
        let dice = |s: &Scene| s.objects.iter().filter(|o| o.id == id.copy()).map(|o| (o.transform, o.material.color)).collect::<Vec<_>>();
        let (first, last) = (dice(&seen(0)), dice(&seen(40)));
        assert_eq!((first.len(), last.len()), (18, 18));
        assert!(seen(40).get(id).unwrap().hidden && seen(40).get(top).unwrap().transform.position.y > 0.9);
        for ((a, tint), (b, same)) in first.iter().zip(&last) {
            assert!(a.position.y > 1.9 && b.position.y > 0.19 && b.position.y < 0.9 && tint == same, "{a:?} {b:?}");
        }
        // Cambiar cómo se reparten obliga a calcular otra vez; el color, no.
        let mut other = scene.clone();
        other.get_mut(id).unwrap().material.color = [1.0; 3];
        assert!(bake.is_for(&other));
        other.get_mut(id).unwrap().set_clones(Some(Clones { counts: [2; 3], ..Clones::default() }));
        assert!(!bake.is_for(&other));
        // Como objetos sueltos siguen siendo cuerpos, y salen del mismo sitio.
        let new = scene.clone().bake_clones(40.0, Some(id));
        let mut freed = scene.clone();
        assert_eq!(freed.bake_clones(40.0, Some(id)), new);
        let own = |i: usize| freed.get(new[i]).unwrap();
        assert!((0..18).all(|i| own(i).physics.kind == PhysicsKind::Solid && own(i).transform == first[i].0));
        // Demasiadas se avisa.
        scene.get_mut(id).unwrap().set_clones(Some(Clones { counts: [20, 20, 20], ..Clones::default() }));
        assert!(Simulation::new(&scene, Arc::new(Pool::new(2))).is_err());
    }

    #[test]
    fn a_block_of_water_spills_floats_a_box_and_can_be_kept() {
        let mut scene = Scene::default();
        scene.timeline.end = 30;
        scene.add("Suelo", Arc::new(plane(10.0)), false).physics = Physics::new(PhysicsKind::Wall);
        let water = scene.add("Agua", Arc::new(cube(1.0)), false);
        water.transform = Transform { position: vec3(0.0, 0.6, 0.0), scale: Vec3::ONE * 0.5, ..Transform::default() };
        water.physics = Physics { gap: 0.06, ..Physics::new(PhysicsKind::Liquid) };
        let id = water.id;
        let tap = scene.add("Grifo", Arc::new(cube(0.25)), false);
        tap.transform.position = vec3(3.0, 1.0, 0.0);
        tap.physics = Physics { pressure: 1.0, ..Physics::new(PhysicsKind::Liquid) };
        assert!(scene.is_physical());
        let bake = finished(&scene);
        let mut shown = scene.clone();
        assert!(bake.show(0, &mut shown) && Arc::ptr_eq(&shown.objects[1].mesh, &scene.objects[1].mesh));
        assert!(bake.show(30, &mut shown));
        let (water, tap) = (&shown.objects[1], &shown.objects[2]);
        let m = water.transform.matrix();
        let (mut low, mut high) = (Vec3::ONE * 9.0, Vec3::ONE * -9.0);
        for &p in water.mesh.positions() {
            let p = m.point(p);
            (low, high) = (low.min(p), high.max(p));
        }
        // Se ha extendido por el suelo, sin hundirse en él.
        assert!(low.y > -0.04 && high.y < 0.35 && high.x - low.x > 1.2, "{low:?} {high:?}");
        assert!(water.smooth && tap.mesh.triangles().len() > 100 && !tap.hidden);
        let mut after = scene.clone();
        let kept = after.get_mut(id).unwrap();
        bake.apply(kept, 30).unwrap();
        assert_eq!((kept.physics.kind, kept.base().positions().len()), (PhysicsKind::None, water.mesh.positions().len()));
    }

    fn finished(scene: &Scene) -> Bake {
        let bake = Bake::new(scene, Arc::new(Pool::new(4)), None);
        while !bake.is_done() {
            std::thread::yield_now();
        }
        assert_eq!((bake.error(), bake.ready()), (None, scene.timeline.end + 1));
        bake
    }

    #[test]
    fn a_box_falls_and_a_cloth_hangs_without_touching_the_document() {
        let scene = sample();
        let bake = finished(&scene);
        let mut shown = scene.clone();
        assert!(bake.show(0, &mut shown));
        let near = |a: Vec3, b: Vec3| (a - b).length() < 1e-4;
        assert!(near(shown.objects[1].transform.position, vec3(0.0, 3.0, 0.0)));
        assert!(near(shown.objects[1].transform.rotation, vec3(0.3, 0.2, 0.0)));
        assert!(bake.show(40, &mut shown));
        let (o, cloth) = (&shown.objects[1], &shown.objects[2]);
        assert!((o.transform.position.y - 0.26).abs() < 0.01 && o.transform.scale == Vec3::ONE * 0.5);
        let pinned = cloth.pinned();
        assert!(!pinned.is_empty() && pinned.len() == scene.objects[2].pins().len());
        for &i in &pinned {
            assert!(near(cloth.mesh.positions()[i as usize], cloth.base().positions()[i as usize]));
        }
        let lowest = |m: &Mesh| m.positions().iter().fold(9.0f32, |l, p| l.min(p.y));
        assert!(lowest(&cloth.mesh) < lowest(cloth.base()) - 0.5);
        // La síncrona da exactamente lo mismo.
        let (mut own, mut other) = (Simulation::new(&scene, Arc::new(Pool::new(1))).unwrap(), scene.clone());
        (0..40).for_each(|_| own.advance().unwrap());
        own.show(&mut other);
        assert!(other.objects[2].mesh.positions() == cloth.mesh.positions() && other.objects[1].transform == o.transform);
    }

    #[test]
    fn it_only_starts_again_if_something_that_matters_changes() {
        let mut scene = sample();
        let bake = finished(&scene);
        scene.objects.iter_mut().for_each(|o| Shared::make_mut(o).material.metallic = 1.0);
        scene.add("Otro", Arc::new(cube(1.0)), false);
        assert!(bake.is_for(&scene));
        let mut other = scene.clone();
        other.world.wind = 2.0;
        assert!(!bake.is_for(&other));
        Shared::make_mut(&mut scene.objects[1]).transform.position.x = 0.1;
        assert!(!bake.is_for(&scene));
        // Un obstáculo con claves es el mismo en cualquier fotograma.
        let floor = Shared::make_mut(&mut scene.objects[0]);
        floor.set_key(0);
        floor.transform.position.y = 1.0;
        floor.set_key(20);
        scene.pose(0.0);
        let bake = finished(&scene);
        scene.pose(13.0);
        assert!(bake.is_for(&scene));
        // Y sube a los demás.
        let mut shown = scene.clone();
        assert!(bake.show(40, &mut shown) && shown.objects[1].transform.position.y > 1.2);
    }

    #[test]
    fn results_become_keys_or_a_mesh() {
        let mut scene = sample();
        let bake = finished(&scene);
        let mut shown = scene.clone();
        assert!(bake.show(17, &mut shown));
        let [_, solid, cloth] = &mut scene.objects[..] else { panic!() };
        assert!(bake.keys(Shared::make_mut(solid), 17) && !bake.keys(Shared::make_mut(cloth), 17));
        bake.apply(Shared::make_mut(cloth), 40).unwrap();
        assert!(cloth.pins().is_empty() && cloth.physics.kind == PhysicsKind::None);
        scene.pose(17.0);
        let gap = scene.objects[1].transform.position - shown.objects[1].transform.position;
        assert!(gap.length() < 1e-5);
    }

    #[test]
    fn pins_follow_a_mesh_that_changes_a_little() {
        let mut scene = sample();
        let cloth = Shared::make_mut(&mut scene.objects[2]);
        let before = cloth.pinned();
        let moved = cloth.base().positions().iter().map(|&p| p + vec3(0.001, 0.0, 0.0)).collect();
        cloth.set_base(Arc::new(cloth.base().with_positions(moved).unwrap())).unwrap();
        assert_eq!(cloth.pinned(), before);
        cloth.set_base(Arc::new(cube(100.0))).unwrap();
        cloth.pinned();
    }
}
