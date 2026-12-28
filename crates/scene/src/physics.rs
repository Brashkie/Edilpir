//! La simulación de una escena.
//!
//! El simulador es del núcleo (`crates/kernels/native/physics.zig`). Aquí se le da lo
//! que hay en la escena y se pone en ella lo que devuelve. El documento no cambia
//! nunca: lo simulado solo se ve, hasta que se fija en claves o en la malla.

use crate::store::Points;
use crate::{Object, ObjectId, Scene, Shared, Transform};
use edilpir_geometry::Mesh;
use edilpir_kernels::physics::{Settings, World};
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
        if self.pins.is_empty() {
            return Vec::new();
        }
        // Sumar cero junta los dos ceros con signo.
        let key = |p: Vec3| (p + Vec3::ZERO).to_array().map(f32::to_bits);
        let mut left: HashSet<[u32; 3]> = self.pins.iter().map(|&p| key(p)).collect();
        let points = self.base.positions();
        let mut found: Vec<u32> = (0..points.len() as u32).filter(|&i| left.contains(&key(points[i as usize]))).collect();
        found.iter().for_each(|&i| _ = left.remove(&key(points[i as usize])));
        if !left.is_empty()
            && let Some((low, high)) = self.base.bounds()
        {
            let near = (high - low).length() * 0.05;
            // Buscarlos uno a uno: suelen ser pocos los que se han movido.
            for p in self.pins.iter().filter(|p| left.contains(&key(**p))).take(1000) {
                let distance = |i: u32| (points[i as usize] - *p).length();
                let best = (0..points.len() as u32).min_by(|&a, &b| distance(a).total_cmp(&distance(b)));
                found.extend(best.filter(|&i| distance(i) <= near));
            }
            found.sort_unstable();
            found.dedup();
        }
        found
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
                && (self.transform == o.transform || !self.motion.is_empty())
                && self.bones() == o.bones()
                && self.painted.as_ref().map(Arc::as_ptr) == o.painted.as_ref().map(Arc::as_ptr)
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

    /// Si la simulación de las dos sería la misma.
    pub fn simulates_like(&self, o: &Scene) -> bool {
        let forces = |s: &Scene| (s.world.gravity, s.world.wind, s.world.wind_azimuth, s.timeline.fps, s.timeline.end);
        forces(self) == forces(o)
            && bodies(self).count() == bodies(o).count()
            && bodies(self).zip(bodies(o)).all(|(a, b)| a.moves_like(b))
    }
}

/// Lo que se ve de un objeto en un fotograma.
#[derive(Clone, Debug)]
enum Outcome {
    Place(Transform),
    /// Puntos en el mundo de una tela.
    Shape(Vec<[f32; 3]>),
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
}

/// Simulación que avanza de fotograma en fotograma, desde el 0.
pub struct Simulation {
    pool: Arc<Pool>,
    scene: Scene,
    world: World,
    parts: Vec<Part>,
    frame: u32,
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
        for o in scene.objects.iter_mut().filter(|o| o.physics.kind != PhysicsKind::None) {
            let o = Shared::make_mut(o);
            let pins = if o.physics.kind == PhysicsKind::Cloth { o.pinned() } else { Vec::new() };
            let (mesh, points) = outline(o);
            let Some(index) = world.add(&o.physics, &points, mesh.triangles(), &pins)? else { continue };
            let led = match o.physics.kind {
                PhysicsKind::Wall => o.is_animated(),
                PhysicsKind::Cloth => o.is_animated() && !pins.is_empty(),
                _ => false,
            };
            let (kind, start) = (o.physics.kind, o.transform);
            parts.push(Part { id: o.id, index, kind, start, turn: start.rotation, led });
        }
        Ok(Simulation { pool, scene, world, parts, frame: 0 })
    }

    pub fn frame(&self) -> u32 {
        self.frame
    }

    /// Calcula el siguiente fotograma.
    pub fn advance(&mut self) -> Result<(), String> {
        self.frame += 1;
        if self.parts.iter().any(|p| p.led) {
            self.scene.pose(self.frame as f32);
            for part in self.parts.iter().filter(|p| p.led) {
                let Some(o) = self.scene.get_mut(part.id) else { continue };
                self.world.move_to(part.index, &outline(o).1);
            }
        }
        self.world.run(&self.pool)
    }

    fn results(&mut self) -> Frame {
        let world = &self.world;
        let result = |p: &mut Part| match p.kind {
            PhysicsKind::Cloth => Some((p.id, Outcome::Shape(world.shape(p.index)))),
            PhysicsKind::Solid => {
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
                Some((p.id, Outcome::Place(place)))
            }
            _ => None,
        };
        self.parts.iter_mut().filter_map(result).collect()
    }

    /// Pone lo simulado en una escena que ya está en el mismo fotograma.
    pub fn show(&mut self, scene: &mut Scene) {
        show(&self.results(), scene);
    }
}

fn show(frame: &Frame, scene: &mut Scene) {
    for (id, result) in frame {
        let Some(o) = scene.get_mut(*id) else { continue };
        match result {
            Outcome::Place(t) => o.transform = *t,
            Outcome::Shape(points) => {
                // Sin inversa está aplastado y no se ve.
                let Some(shape) = o.shaped(points) else { continue };
                let mesh = if o.modifiers.is_active() { shape.modified(&o.modifiers).ok().map(Arc::new) } else { Some(shape) };
                o.mesh = mesh.unwrap_or_else(|| o.mesh.clone());
            }
        }
    }
}

impl Object {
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
                size += 64 + if let Outcome::Shape(points) = result { points.len() * 12 } else { 0 };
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

    /// Deja una tela como se ve en un fotograma, y deja de simularla.
    pub fn apply(&self, object: &mut Object, frame: u32) -> Result<(), String> {
        let frame = self.frame(frame).ok_or("todavía se está calculando")?;
        let shape = frame.iter().find_map(|(id, r)| match r {
            Outcome::Shape(points) if *id == object.id => Some(points),
            _ => None,
        });
        let mesh = shape.and_then(|points| object.shaped(points)).ok_or("no es una tela simulada")?;
        if !object.bones().is_empty() {
            return Err("quítale antes el esqueleto, que la volvería a deformar".into());
        }
        object.set_base(mesh)?;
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
