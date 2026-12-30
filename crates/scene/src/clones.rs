//! Copias de un objeto que no están en el documento: solo se guarda cómo se reparten. En
//! cada fotograma se ven como objetos sueltos que comparten la malla, así que mil copias
//! ocupan casi lo mismo que una.

use crate::link::Same;
use crate::store::Copies;
use crate::swarm::place;
use crate::{Material, Object, ObjectId, PhysicsKind, Scene, Shared, Transform};
use edilpir_kernels::clones::{self, Ground};
pub use edilpir_kernels::clones::Clones;
use edilpir_math::Vec3;
use std::collections::HashMap;

impl Object {
    pub fn clones(&self) -> Option<&Clones> {
        self.clones.first()
    }

    pub fn set_clones(&mut self, clones: Option<Clones>) {
        self.clones = clones.map_or_else(Copies::default, |c| Copies::from(&[c.clean()][..]));
    }
}

/// Todo lo que determina las copias.
#[derive(PartialEq)]
struct Recipe {
    object: Shared,
    mesh: Same,
    clones: Clones,
    /// Solo cuenta si cambian solas.
    frame: f32,
    fps: u32,
    field: Option<Vec3>,
    ground: Option<(Same, Transform)>,
    /// Dónde está cada una si van por una curva, y hacia dónde sigue.
    path: Vec<Vec3>,
    /// Dónde las ha dejado la física, si las mueve ella.
    placed: Vec<Transform>,
}

/// Las ya hechas, que sirven mientras no cambie nada de lo que dependen.
#[derive(Default)]
pub(crate) struct Crowds {
    pub frame: f32,
    made: HashMap<ObjectId, (Recipe, Vec<Shared>)>,
}

impl Crowds {
    /// Cambia por sus copias los objetos que se repiten y se ven, salvo el de `shaping`.
    pub fn grow(&mut self, scene: &mut Scene, shaping: Option<ObjectId>) {
        let mut old = std::mem::take(&mut self.made);
        let mut placed = scene.take_placed();
        let (mut added, mut gone) = (Vec::new(), Vec::new());
        for (i, object) in scene.objects.iter().enumerate() {
            let Some(clones) = object.clones().filter(|_| !object.hidden && shaping != Some(object.id)) else { continue };
            let mut recipe = Recipe::new(scene, object, clones, self.frame);
            recipe.placed = placed.remove(&object.id).unwrap_or_default();
            let entry = match old.remove(&object.id) {
                Some(known) if known.0 == recipe => known,
                _ => {
                    let copies = recipe.make();
                    (recipe, copies)
                }
            };
            added.extend(entry.1.iter().cloned());
            gone.push(i);
            self.made.insert(object.id, entry);
        }
        for i in gone {
            Shared::make_mut(&mut scene.objects[i]).hidden = true;
        }
        added.into_iter().for_each(|o| scene.objects.push(o));
    }
}

impl Recipe {
    fn new(scene: &Scene, object: &Shared, clones: &Clones, frame: f32) -> Recipe {
        // Las que caen salen de donde están al empezar, y todas a la vez.
        let clones = &if object.is_crowd() { Clones { from: 0.0, to: 0.0, ..*clones } } else { *clones };
        // De sí mismo no puede ser ni suelo ni campo.
        let other = |id: Option<u32>| id.and_then(|id| scene.get(ObjectId(id))).filter(|o| o.id != object.id);
        let path = other(clones.ground().filter(|_| clones.way == Clones::ALONG)).map_or(Vec::new(), |line| {
            let (count, loops) = (clones.total(), line.curve().is_some_and(|(c, _)| c.loops()));
            let ahead = clones.laps * frame / scene.timeline.fps.max(1) as f32;
            // Si avanzan, al salir por un extremo vuelven a entrar por el otro.
            let parts = if loops || clones.laps != 0.0 { count } else { count.max(2) - 1 } as f32;
            let share = |i: usize, long: f32| {
                let at = i as f32 / parts + ahead / long;
                if clones.laps != 0.0 { at.rem_euclid(1.0) } else { at }
            };
            line.along(count, share).iter().flat_map(|s| [s.at, s.way]).collect()
        });
        Recipe {
            path,
            placed: Vec::new(),
            object: object.clone(),
            mesh: Same(object.mesh.clone()),
            clones: *clones,
            frame: if clones.is_alive() { frame } else { 0.0 },
            fps: scene.timeline.fps.max(1),
            field: other(clones.field()).map(|o| o.transform.position),
            ground: other(clones.ground()).map(|o| (Same(o.mesh.clone()), o.transform)),
        }
    }

    fn copies(&self) -> Vec<clones::Copy> {
        let along = self.clones.way == Clones::ALONG;
        let ground = self.ground.as_ref().map(|(mesh, at)| Ground {
            points: if along { Vec3::arrays(&self.path) } else { Vec3::arrays(mesh.0.positions()) },
            triangles: if along { &[] } else { mesh.0.triangles() },
            place: place(at),
        });
        let (object, now) = (&*self.object, (self.frame, self.fps as f32));
        let mut copies = clones::place(&self.clones, object.transform.to_values(), now, self.field.map(Vec3::to_array), ground);
        for (copy, t) in copies.iter_mut().zip(&self.placed) {
            copy.place = t.to_values();
        }
        copies
    }

    fn make(&self) -> Vec<Shared> {
        let (object, copies) = (&*self.object, self.copies());
        let mut plain = Object::new(object.mesh.clone(), object.smooth);
        plain.id = object.id.copy();
        plain.name = object.name.clone();
        plain.material = object.material;
        plain.texture = object.texture.clone();
        plain.maps = object.maps.clone();
        plain.nodes = object.nodes.clone();
        // Las que aún no han aparecido no se dibujan.
        let seen = copies.iter().filter(|c| c.place[6..].iter().any(|s| *s != 0.0));
        let tinted = self.clones.is_tinted();
        let plain = Shared::new(plain);
        seen.map(|c| {
            let mut one = plain.clone();
            let own = Shared::make_mut(&mut one);
            own.transform = Transform::from_values(c.place);
            if tinted {
                own.material = Material { color: c.color, ..own.material };
            }
            one
        })
        .collect()
    }
}

impl Object {
    /// Si la física trata cada copia como un cuerpo suelto.
    pub(crate) fn is_crowd(&self) -> bool {
        !self.clones.is_empty() && (self.physics.kind.is_rigid() || self.physics.kind == PhysicsKind::Wall)
    }
}

impl Scene {
    /// Dónde está cada copia de un objeto en un fotograma.
    pub(crate) fn crowd(&self, object: &Shared, frame: f32) -> Vec<Transform> {
        let Some(clones) = object.clones() else { return Vec::new() };
        Recipe::new(self, object, clones, frame).copies().iter().map(|c| Transform::from_values(c.place)).collect()
    }

    /// Los objetos de los que depende dónde están las copias de otro.
    pub(crate) fn around(&self, object: &Object) -> [Option<&Object>; 2] {
        let find = |id: Option<u32>| id.and_then(|id| self.get(ObjectId(id)));
        object.clones().map_or([None; 2], |c| [find(c.ground()), find(c.field())])
    }

    /// Deja apuntado dónde están ahora las copias de un objeto, para cuando se hagan.
    pub(crate) fn put_placed(&mut self, id: ObjectId, places: &[Transform]) {
        let Some(mut plain) = self.get(id).map(|o| Object::new(o.mesh.clone(), o.smooth)) else { return };
        plain.id = id.copy();
        let plain = Shared::new(plain);
        self.objects.retain(|o| o.id != id.copy());
        for t in places {
            let mut one = plain.clone();
            Shared::make_mut(&mut one).transform = *t;
            self.objects.push(one);
        }
    }

    fn take_placed(&mut self) -> HashMap<ObjectId, Vec<Transform>> {
        let is_copy = |o: &Object| o.id != o.id.owner() && o.id == o.id.owner().copy();
        let mut placed: HashMap<ObjectId, Vec<Transform>> = HashMap::new();
        for o in self.objects.iter().filter(|o| is_copy(o)) {
            placed.entry(o.id.owner()).or_default().push(o.transform);
        }
        if !placed.is_empty() {
            self.objects.retain(|o| !is_copy(o));
        }
        placed
    }

    /// Convierte las copias en objetos normales, como se ven en el fotograma `frame`. Con
    /// `only`, solo las de ese. Devuelve los números de los nuevos.
    pub fn bake_clones(&mut self, frame: f32, only: Option<ObjectId>) -> Vec<ObjectId> {
        let wanted = |o: &Object| !o.clones.is_empty() && only.is_none_or(|id| id == o.id);
        let mut shown = self.clone();
        for object in shown.objects.iter_mut().filter(|o| !o.clones.is_empty() && !wanted(o)) {
            Shared::make_mut(object).set_clones(None);
        }
        let from = shown.objects.len();
        let mut crowds = Crowds { frame, ..Crowds::default() };
        crowds.grow(&mut shown, None);
        let bodies: HashMap<ObjectId, _> = self.objects.iter().filter(|o| o.is_crowd()).map(|o| (o.id, o.physics)).collect();
        self.objects.retain(|o| !crowds.made.contains_key(&o.id));
        let mut new = Vec::new();
        for object in shown.objects.iter().skip(from) {
            let mut object = object.clone();
            let own = Shared::make_mut(&mut object);
            if let Some(physics) = bodies.get(&own.id.owner()) {
                own.physics = *physics;
            }
            own.id = ObjectId(self.next_id);
            self.next_id += 1;
            new.push(own.id);
            self.objects.push(object);
        }
        new
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn they_follow_a_curve_and_travel_along_it() {
        use crate::{Curve, Knot};
        let mut scene = Scene::default();
        let id = scene.add("Vagón", Arc::new(edilpir_geometry::cube(0.2)), false).id;
        let square = [(0.0, 0.0), (4.0, 0.0), (4.0, 4.0), (0.0, 4.0)];
        let knots = square.map(|(x, z)| Knot { sharp: 1, ..Knot::new(x, 0.0, z) }).to_vec();
        let way = scene.add_curve("Vía", Curve { closed: 1, ..Curve::default() }, knots).unwrap();
        let on = Clones { way: Clones::ALONG, onto: way.0, counts: [8, 1, 1], gap: [0.0, 0.5, 0.0], laps: 0.0, ..Clones::default() };
        let mut places = |laps: f32, frame: f32| {
            scene.get_mut(id).unwrap().set_clones(Some(Clones { laps, ..on }));
            let mut shown = scene.clone();
            let mut crowds = Crowds { frame, ..Crowds::default() };
            crowds.grow(&mut shown, None);
            shown.objects.iter().filter(|o| o.id == id.copy()).map(|o| o.transform).collect::<Vec<_>>()
        };
        let still = places(0.0, 0.0);
        assert_eq!(still.len(), 8);
        // Una cada dos metros, encima de la línea y de cara a donde sigue.
        assert!((still[1].position - vec3(2.0, 0.5, 0.0)).length() < 1e-4, "{:?}", still[1]);
        assert!((still[1].matrix().z - vec3(1.0, 0.0, 0.0)).length() < 1e-4);
        assert!((still[3].matrix().z - vec3(0.0, 0.0, 1.0)).length() < 1e-4);
        // A dos metros por segundo, en uno cada una ocupa el sitio de la siguiente.
        let later = places(2.0, 24.0);
        assert!((0..8).all(|i| (later[i].position - still[(i + 1) % 8].position).length() < 1e-3), "{later:?}");
    }
    use crate::{Linked, load, save};
    use edilpir_geometry::{Solid, cube, plane};
    use edilpir_math::vec3;
    use std::sync::Arc;

    fn scene(clones: Clones) -> (Scene, ObjectId) {
        let mut scene = Scene::default();
        let o = scene.add("Pieza", Arc::new(cube(1.0)), false);
        o.material.color = [0.3, 0.2, 0.1];
        o.set_clones(Some(clones));
        let id = o.id;
        (scene, id)
    }

    fn seen(scene: &Scene, linked: &mut Linked, frame: f32) -> Scene {
        let mut shown = scene.clone();
        shown.place(frame);
        linked.go_to(frame);
        linked.resolve(&mut shown, None);
        shown
    }

    #[test]
    fn copies_share_the_mesh_and_are_never_in_the_document() {
        let (mut scene, id) = scene(Clones { counts: [10, 2, 10], ..Clones::default() });
        let mut linked = Linked::default();
        let shown = seen(&scene, &mut linked, 0.0);
        assert!(scene.objects.len() == 1 && shown.objects.len() == 201 && shown.objects[0].hidden);
        let own = |o: &Object| Arc::ptr_eq(&o.mesh, &scene.objects[0].mesh) && o.id.owner() == id && o.id != id;
        assert!(shown.objects[1..].iter().all(|o| own(o) && o.material == scene.objects[0].material));
        // Quietas, sirven las mismas en otro fotograma.
        let again = seen(&scene, &mut linked, 30.0);
        assert!(shown.objects[1..] == again.objects[1..]);
        let wave = Clones { wave: 1.0, tint: 1, ..Clones::default() };
        scene.get_mut(id).unwrap().set_clones(Some(wave));
        let (a, b) = (seen(&scene, &mut linked, 0.0), seen(&scene, &mut linked, 7.0));
        assert!(a.objects[1] != b.objects[1] && a.objects[1].material.color == wave.start);
        // El que se modela se ve solo.
        let mut shaping = scene.clone();
        linked.resolve(&mut shaping, Some(id));
        assert!(shaping == scene);
    }

    #[test]
    fn they_stand_on_other_objects_and_follow_a_field() {
        let on = Clones { way: Clones::SURFACE, counts: [50, 1, 1], gap: [0.0; 3], ..Clones::default() };
        let (mut scene, id) = scene(on);
        assert_eq!(seen(&scene, &mut Linked::default(), 0.0).objects.len(), 1);
        let ground = scene.add("Suelo", Arc::new(plane(4.0)), false);
        ground.transform.position.y = 2.0;
        let ground = ground.id.0;
        // Sobre sí mismo no hay dónde.
        scene.get_mut(id).unwrap().set_clones(Some(Clones { onto: id.0, ..on }));
        assert_eq!(seen(&scene, &mut Linked::default(), 0.0).objects.len(), 2);
        scene.get_mut(id).unwrap().set_clones(Some(Clones { onto: ground, ..on }));
        let shown = seen(&scene, &mut Linked::default(), 0.0);
        assert!(shown.objects.len() == 52 && shown.objects[2..].iter().all(|o| (o.transform.position.y - 2.0).abs() < 1e-5));
        let field = Clones { field: ground, size: 0.0, reach: 1000.0, ..Clones::default() };
        scene.get_mut(id).unwrap().set_clones(Some(field));
        let shown = seen(&scene, &mut Linked::default(), 0.0);
        assert!(shown.objects[2..].iter().all(|o| o.transform.scale.x < 0.1));
    }

    #[test]
    fn they_become_objects_are_exported_and_saved() {
        let (mut scene, id) = scene(Clones { counts: [4, 1, 1], ..Clones::default() });
        let path = std::env::temp_dir().join(format!("edilpir-copias-{}.edil", std::process::id()));
        save(&scene, &path).unwrap();
        let back = load(&path).unwrap();
        std::fs::remove_file(&path).unwrap();
        assert!(back.objects[0].clones() == scene.objects[0].clones() && back.objects[0].clones().is_some());
        // Un agujero en el original sale en todas.
        let hole = scene.add("Agujero", Arc::new(cube(0.5)), false);
        hole.transform.position = vec3(0.5, 0.0, 0.0);
        hole.set_link(Some((id, Solid::Subtract)));
        let flat = scene.flattened().unwrap();
        assert_eq!(flat.objects.len(), 4);
        assert!(flat.objects.iter().all(|o| o.base().face_count() > 6 && o.clones().is_none()));
        let mut ids: Vec<_> = flat.objects.iter().map(|o| o.id).collect();
        ids.dedup();
        assert!(ids.len() == 4 && ids.iter().all(|i| i.0 < flat.next_id));
        let made = scene.bake_clones(0.0, Some(id));
        assert!(made.len() == 4 && scene.objects.len() == 5 && scene.get(id).is_none());
    }
}
