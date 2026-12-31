//! Partículas que echa un objeto. Como con el pelo, el documento solo guarda cómo son: en
//! cada fotograma se hace la malla de las que se ven, en el mundo, como un objeto más.

use crate::link::Same;
use crate::store::{NONE, Swarms};
use crate::{Material, Object, ObjectId, PhysicsKind, Scene, Shared, Transform};
use edilpir_geometry::{Mesh, sphere};
use edilpir_kernels::hair::Plan;
use edilpir_kernels::shader::Node;
use edilpir_kernels::swarm::{Barrier, Forces, Place};
pub use edilpir_kernels::swarm::{Shape as SwarmShape, Swarm};
use edilpir_math::{Vec3, vec3};
use std::collections::HashMap;
use std::sync::{Arc, LazyLock};

/// Triángulos de todas las de un objeto, como mucho: con más, se ven menos partículas.
const MOST: usize = 4_000_000;

/// La bola, el copo y la chispa.
static SHAPES: LazyLock<[Arc<Mesh>; 3]> = LazyLock::new(|| {
    let make = |points: &[[f32; 3]], faces: &[[u32; 3]]| {
        let points = points.iter().map(|&p| Vec3::from_array(p) * 0.5).collect();
        Arc::new(Mesh::new(points, faces.to_vec()).expect("una forma bien escrita"))
    };
    let ball = sphere(0.5, 8, 6);
    let ball = Mesh::new(ball.positions().to_vec(), ball.triangles().to_vec()).expect("era una malla");
    let flake = make(&[[-1.0, 0.0, -0.8], [1.0, 0.0, -0.8], [1.0, 0.0, 0.8], [-1.0, 0.0, 0.8]], &[[0, 2, 1], [0, 3, 2]]);
    let spark = make(
        &[[0.0, 1.0, 0.0], [0.0, -1.0, 0.0], [1.0, 0.0, 0.0], [0.0, 0.0, 1.0], [-1.0, 0.0, 0.0], [0.0, 0.0, -1.0]],
        &[[0, 3, 2], [0, 4, 3], [0, 5, 4], [0, 2, 5], [1, 2, 3], [1, 3, 4], [1, 4, 5], [1, 5, 2]],
    );
    [Arc::new(ball), flake, spark]
});

impl Object {
    pub fn swarm(&self) -> Option<&Swarm> {
        self.swarm.first()
    }

    pub fn set_swarm(&mut self, swarm: Option<Swarm>) {
        self.swarm = swarm.map_or_else(Swarms::default, |s| Swarms::from(&[s.clean()][..]));
    }
}

pub(crate) fn place(t: &Transform) -> Place {
    let m = t.matrix();
    [m.x, m.y, m.z, m.t].map(Vec3::to_array)
}

/// La malla de otro objeto, centrada y con un tamaño de 1.
fn unit(mesh: &Mesh) -> Option<Mesh> {
    let (low, high) = mesh.bounds()?;
    let size = high - low;
    let most = size.x.max(size.y).max(size.z);
    let by = 1.0 / most;
    if !(most > 0.0 && by.is_finite()) || mesh.triangles().is_empty() {
        return None;
    }
    let middle = (low + high) * 0.5;
    // Sin caras de varios lados, que para verla no hacen falta.
    mesh.as_triangles().with_positions(mesh.positions().iter().map(|&p| (p - middle) * by).collect()).ok()
}

/// El color de cada una, según la parte de su vida que lleva.
fn nodes(swarm: &Swarm) -> [Node; 3] {
    let node = |op, mode, link: u32, values: &[f32]| {
        let mut node = Node { op, mode, links: [NONE; 6], values: [0.0; 12], at: [0.0; 2] };
        node.links[0] = link;
        node.values[..values.len()].copy_from_slice(values);
        node
    };
    let (a, b) = (swarm.start, swarm.end);
    [
        // Un número es la luminancia de los tres: se deja solo V con su peso.
        node(3, 0, NONE, &[0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0 / 0.7152, 0.0]),
        node(9, 1, 0, &[0.0, 0.0, 1.0, a[0], a[1], a[2], b[0], b[1], b[2]]),
        node(0, 0, 1, &[]),
    ]
}

/// Todo lo que determina dónde está cada partícula.
#[derive(PartialEq)]
struct Recipe {
    body: Same,
    swarm: Swarm,
    frame: f32,
    fps: u32,
    gravity: f32,
    wind: Vec3,
    /// Dónde ha estado el objeto desde que nació la más vieja.
    places: Vec<Place>,
    /// Lo que se repite, si es otro objeto.
    piece: Option<Same>,
    /// Con lo que chocan, y dónde ha estado.
    walls: Vec<(Same, Vec<Place>)>,
}

struct Cloud {
    recipe: Recipe,
    plan: Plan,
    /// La forma ya centrada, si es otro objeto.
    unit: Option<Arc<Mesh>>,
    result: Option<Arc<Mesh>>,
}

/// Las partículas ya hechas, que sirven mientras no cambie nada de lo que dependen.
#[derive(Default)]
pub(crate) struct Clouds {
    /// El que se ve.
    pub frame: f32,
    made: HashMap<ObjectId, Cloud>,
    /// Distancias a los obstáculos, que solo cambian con su malla.
    barriers: Vec<(Same, Option<Barrier>)>,
}

impl Clouds {
    /// Añade a la escena las partículas de los objetos que se ven, salvo el de `shaping`.
    pub fn grow(&mut self, scene: &mut Scene, shaping: Option<ObjectId>) {
        let mut old = std::mem::take(&mut self.made);
        let (mut made, mut alone) = (Vec::new(), Vec::new());
        if scene.objects.iter().any(|o| o.swarm().is_some()) {
            self.raise(scene);
        } else {
            self.barriers.clear();
        }
        for (i, object) in scene.objects.iter().enumerate() {
            let Some(swarm) = object.swarm().filter(|_| !object.hidden && shaping != Some(object.id)) else { continue };
            if swarm.is_alone() {
                alone.push(i);
            }
            let piece = swarm.piece().and_then(|id| scene.get(ObjectId(id)));
            let recipe = Recipe::new(scene, object, swarm, piece, self.frame);
            let cloud = Cloud::new(recipe, old.remove(&object.id), &self.barriers);
            if let Some(mesh) = &cloud.result {
                made.push(dress(object, swarm, mesh, piece));
            }
            self.made.insert(object.id, cloud);
        }
        for i in alone {
            Shared::make_mut(&mut scene.objects[i]).hidden = true;
        }
        made.into_iter().for_each(|o| scene.objects.push(o));
    }

    /// Calcula las distancias a los obstáculos que hay, y olvida las de los que ya no están.
    fn raise(&mut self, scene: &Scene) {
        let mut old = std::mem::take(&mut self.barriers);
        for (_, mesh) in walls(scene) {
            if self.barriers.iter().any(|(m, _)| m.is(&mesh)) {
                continue;
            }
            let known = old.iter().position(|(m, _)| m.is(&mesh)).map(|i| old.swap_remove(i));
            self.barriers.push(known.unwrap_or_else(|| {
                let barrier = mesh.barrier();
                (Same(mesh), barrier)
            }));
        }
    }
}

/// Los obstáculos de la física. Uno con huesos cuenta como en reposo.
fn walls(scene: &Scene) -> impl Iterator<Item = (&Object, Arc<Mesh>)> {
    let kind = |o: &&Shared| o.physics.kind == PhysicsKind::Wall;
    scene.objects.iter().filter(kind).map(|o| (&**o, if o.shown.is_empty() { o.mesh.clone() } else { o.rest() }))
}

impl Recipe {
    fn new(scene: &Scene, object: &Object, swarm: &Swarm, piece: Option<&Object>, frame: f32) -> Recipe {
        let fps = scene.timeline.fps.max(1);
        let places = |object: &Object| {
            let first = first(swarm, frame, fps);
            let count = (frame.ceil() - first).max(0.0) as usize + 1;
            if let Some(path) = scene.path(object, first, 1.0, count) {
                return path.iter().map(place).collect();
            }
            if object.motion.is_empty() || object.parent().is_some() {
                return vec![place(&object.transform)];
            }
            let at = |i| object.motion.at(first + i as f32).map_or(object.transform, Transform::from_values);
            (0..count).map(|i| place(&at(i))).collect()
        };
        Recipe {
            // Con huesos, nacen de la malla en reposo: siguiendo la postura, todas las que
            // ya han salido se moverían con el cuerpo.
            body: Same(if object.shown.is_empty() { object.mesh.clone() } else { object.rest() }),
            swarm: *swarm,
            frame,
            fps,
            gravity: scene.world.gravity,
            wind: scene.world.wind_velocity(),
            places: places(object),
            // De sí mismo no: nacen en él.
            walls: walls(scene).filter(|(o, _)| o.id != object.id).map(|(o, m)| (Same(m), places(o))).collect(),
            piece: piece.map(|p| Same(p.mesh.clone())),
        }
    }
}

/// Fotograma en el que pudo nacer la más vieja de las que se ven.
fn first(swarm: &Swarm, frame: f32, fps: u32) -> f32 {
    // Antes de la primera clave está en el mismo sitio que en ella.
    (frame - swarm.life * fps as f32 - 1.0).floor().max(0.0)
}

impl Cloud {
    fn new(recipe: Recipe, known: Option<Cloud>, barriers: &[(Same, Option<Barrier>)]) -> Cloud {
        let known = match known {
            Some(k) if k.recipe == recipe => return k,
            // El reparto y la forma no dependen del momento.
            Some(k) if k.recipe.body == recipe.body && k.recipe.swarm.count == recipe.swarm.count => Some(k),
            _ => None,
        };
        let (plan, unit) = match known {
            Some(k) if k.recipe.piece == recipe.piece => (k.plan, k.unit),
            Some(k) => (k.plan, recipe.unit()),
            None => (recipe.plan(), recipe.unit()),
        };
        // Falla solo si algo se va al infinito, y entonces no se ve.
        let result = recipe.show(&plan, unit.as_ref(), barriers);
        Cloud { recipe, plan, unit, result }
    }
}

impl Recipe {
    fn plan(&self) -> Plan {
        // Cada una nace en un sitio de estos.
        self.body.0.plan_places(self.swarm.count)
    }

    fn unit(&self) -> Option<Arc<Mesh>> {
        unit(&self.piece.as_ref()?.0).map(Arc::new)
    }

    fn show(&self, plan: &Plan, own: Option<&Arc<Mesh>>, barriers: &[(Same, Option<Barrier>)]) -> Option<Arc<Mesh>> {
        let s = &self.swarm;
        let shape = match s.shape() {
            SwarmShape::Ball => &SHAPES[0],
            SwarmShape::Flake => &SHAPES[1],
            SwarmShape::Spark => &SHAPES[2],
            SwarmShape::Piece => own?,
        };
        let stride = (s.count as usize * shape.triangles().len()).div_ceil(MOST).max(1);
        let alive = s.alive(self.frame, self.fps as f32, stride as u32);
        if alive.is_empty() || plan.count() == 0 {
            return None;
        }
        let gravity = vec3(0.0, -self.gravity, 0.0).to_array();
        let forces = Forces { now: self.frame, fps: self.fps as f32, gravity, wind: self.wind.to_array() };
        let places = (&self.places[..], first(s, self.frame, self.fps));
        let barrier = |m: &Same| barriers.iter().find(|(b, _)| b == m).and_then(|(_, b)| b.as_ref());
        let walls: Vec<_> = self.walls.iter().filter_map(|(m, p)| Some((barrier(m)?, &p[..]))).collect();
        self.body.0.swarm(s, &alive, plan, places, &forces, shape, &walls).ok().map(Arc::new)
    }
}

/// El objeto que se ve como partículas de otro. Ya está en el mundo.
fn dress(owner: &Object, swarm: &Swarm, mesh: &Arc<Mesh>, piece: Option<&Object>) -> Shared {
    let mut object = Object::new(mesh.clone(), piece.map_or(swarm.shape() == SwarmShape::Ball, |p| p.smooth));
    object.id = owner.id.cloud();
    object.name = owner.name.clone();
    if let Some(piece) = piece {
        (object.material, object.texture, object.maps) = (piece.material, piece.texture.clone(), piece.maps.clone());
        object.nodes = piece.nodes.clone();
    } else {
        let mean = [0, 1, 2].map(|i| (swarm.start[i] + swarm.end[i]) * 0.5);
        object.material =
            Material { color: mean, roughness: swarm.rough, emission: swarm.glow, mapped: true, ..Material::default() };
        object.nodes = nodes(swarm)[..].into();
    }
    Shared::new(object)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Linked, load, save};
    use edilpir_geometry::{cube, plane};

    fn scene(swarm: Swarm) -> Scene {
        let mut scene = Scene::default();
        let o = scene.add("Fuente", Arc::new(plane(2.0)), false);
        o.set_swarm(Some(swarm));
        scene
    }

    fn seen(scene: &Scene, linked: &mut Linked, frame: f32) -> Scene {
        let mut shown = scene.clone();
        shown.place(frame);
        linked.go_to(frame);
        linked.resolve(&mut shown, None);
        shown
    }

    #[test]
    fn particles_are_shown_reused_and_never_in_the_document() {
        let spray = Swarm { from: 0.0, to: 100.0, life: 1.0, ..Swarm::default() };
        let (mut scene, mut linked) = (scene(spray), Linked::default());
        // Al principio aún no ha nacido ninguna.
        assert_eq!(seen(&scene, &mut linked, -1.0).objects.len(), 1);
        let shown = seen(&scene, &mut linked, 50.0);
        assert!(scene.objects.len() == 1 && shown.objects.len() == 2);
        assert!(shown.objects[1].id != shown.objects[0].id && shown.objects[1].id.owner() == scene.objects[0].id);
        let mesh = |s: &Scene| s.objects[1].mesh.clone();
        let again = seen(&scene, &mut linked, 50.0);
        assert!(Arc::ptr_eq(&mesh(&shown), &mesh(&again)));
        // Un fotograma visto de golpe es igual que llegando a él.
        assert_eq!(mesh(&shown).positions(), mesh(&seen(&scene, &mut Linked::default(), 50.0)).positions());
        let later = seen(&scene, &mut linked, 51.0);
        assert!(!Arc::ptr_eq(&mesh(&shown), &mesh(&later)));
        assert_eq!(seen(&scene, &mut linked, 200.0).objects.len(), 1);
        // El que las echa se puede esconder; escondido por el usuario, no echa nada.
        let id = scene.objects[0].id;
        scene.get_mut(id).unwrap().set_swarm(Some(spray.with_alone(true)));
        let alone = seen(&scene, &mut linked, 50.0);
        assert!(alone.objects[0].hidden && alone.objects.len() == 2);
        let mut shaping = scene.clone();
        linked.resolve(&mut shaping, Some(id));
        assert!(shaping.objects.len() == 1 && !shaping.objects[0].hidden);
        scene.get_mut(id).unwrap().hidden = true;
        assert_eq!(seen(&scene, &mut linked, 50.0).objects.len(), 1);
    }

    #[test]
    fn they_stay_where_they_were_born_and_can_be_other_objects() {
        let trail = Swarm { from: 0.0, to: 100.0, life: 4.0, speed: 0.0, weight: 0.0, vary: 0.0, count: 400, ..Swarm::default() };
        let mut scene = scene(trail.with_floor(false));
        let id = scene.objects[0].id;
        let key = |x: f32| Transform { position: vec3(x, 0.0, 0.0), ..Transform::default() }.to_values();
        let o = scene.get_mut(id).unwrap();
        o.motion.set(0, key(0.0));
        o.motion.set(100, key(100.0));
        o.motion.set_ease(0, crate::Ease::Linear);
        let shown = seen(&scene, &mut Linked::default(), 60.0);
        let (low, high) = shown.objects[1].mesh.bounds().unwrap();
        assert!(low.x < 5.0 && high.x > 55.0 && high.x < 62.0, "{low:?} {high:?}");
        assert_eq!(shown.objects[1].transform, Transform::default());

        let cube_id = {
            let o = scene.add("Dado", Arc::new(cube(3.0)), false);
            o.material.color = [0.1, 0.2, 0.3];
            o.hidden = true;
            o.id
        };
        let dice = trail.with_shape(SwarmShape::Piece, cube_id.0);
        scene.get_mut(id).unwrap().set_swarm(Some(Swarm { size: 0.5, shrink: 0.0, ..dice }));
        let shown = seen(&scene, &mut Linked::default(), 60.0);
        let cloud = shown.objects.last().unwrap();
        let faces = cube(1.0).triangles().len();
        assert!(cloud.mesh.triangles().len().is_multiple_of(faces) && cloud.material.color == [0.1, 0.2, 0.3]);
        let first = &cloud.mesh.positions()[..cube(1.0).positions().len()];
        let wide = first.iter().map(|p| (*p - first[0]).length()).fold(0.0, f32::max);
        assert!((wide - 0.5 * 3f32.sqrt()).abs() < 1e-3, "{wide}");
        // Si el objeto que se repite ya no está, no se ve ninguna.
        scene.objects.retain(|o| o.id != cube_id);
        assert_eq!(seen(&scene, &mut Linked::default(), 60.0).objects.len(), 1);
    }

    #[test]
    fn they_hit_the_obstacles_wherever_these_have_been() {
        // Sin suelo, para que solo los pare lo que tienen debajo.
        let rain = Swarm { from: 0.0, to: 100.0, life: 3.0, speed: 0.0, bounce: 0.0, size: 0.04, shrink: 0.0, ..Swarm::default() };
        let mut scene = scene(rain.with_floor(false));
        let id = scene.objects[0].id;
        scene.get_mut(id).unwrap().transform.position.y = 4.0;
        let wall = scene.add("Mesa", Arc::new(cube(3.0)), false);
        wall.physics.kind = PhysicsKind::Wall;
        let wall = wall.id;
        let low = |s: &Scene, l: &mut Linked, at| seen(s, l, at).objects.last().unwrap().mesh.bounds().unwrap().0.y;
        let mut linked = Linked::default();
        let stopped = low(&scene, &mut linked, 90.0);
        assert!((stopped - 1.5).abs() < 0.02, "{stopped}");
        // Al subirla, suben; al quitarla de obstáculo, pasan.
        let key = |y: f32| Transform { position: vec3(0.0, y, 0.0), ..Transform::default() }.to_values();
        let o = scene.get_mut(wall).unwrap();
        o.motion.set(0, key(0.0));
        o.motion.set(90, key(1.0));
        let raised = low(&scene, &mut linked, 90.0);
        assert!((raised - 2.5).abs() < 0.05, "{raised}");
        assert_eq!(raised, low(&scene, &mut Linked::default(), 90.0));
        scene.get_mut(wall).unwrap().physics.kind = PhysicsKind::None;
        assert!(low(&scene, &mut linked, 90.0) < 0.0);
    }

    #[test]
    fn they_are_saved_and_bad_values_are_fixed() {
        let mut scene = scene(Swarm { glow: 3.0, ..Swarm::default() }.with_shape(SwarmShape::Spark, 0));
        let path = std::env::temp_dir().join(format!("edilpir-chispas-{}.edil", std::process::id()));
        save(&scene, &path).unwrap();
        let back = load(&path).unwrap();
        std::fs::remove_file(&path).unwrap();
        assert!(back.objects[0].swarm() == scene.objects[0].swarm() && back.objects[0].swarm().is_some());
        let bad = Swarm { count: u32::MAX, life: f32::NAN, speed: f32::INFINITY, ..Swarm::default() };
        let id = scene.objects[0].id;
        scene.get_mut(id).unwrap().set_swarm(Some(bad));
        let good = scene.objects[0].swarm().unwrap();
        assert!(good.count <= 100_000 && good.life > 0.0 && good.speed == 1000.0);
        seen(&scene, &mut Linked::default(), 10.0);
    }
}
