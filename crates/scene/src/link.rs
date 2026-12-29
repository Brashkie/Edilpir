//! Piezas que cortan a otros objetos sin aplicarse: el resultado se recalcula al moverlas y
//! ningún objeto pierde su malla.
//!
//! Cada pieza guarda a quién corta. Quién corta a quién lo resuelve el núcleo (`scene.zig`).

use crate::hair::{Locks, Sight};
use crate::clones::Crowds;
use crate::swarm::Clouds;
use crate::{Object, ObjectId, Scene, Shared};
use edilpir_geometry::{Mesh, Solid};
use edilpir_math::Affine;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

const NONE: u32 = u32::MAX;
const WAYS: [Solid; 3] = [Solid::Join, Solid::Subtract, Solid::Intersect];

/// A quién corta un objeto, si es una pieza, y cómo.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Link {
    with: u32,
    how: u32,
}

impl Default for Link {
    fn default() -> Self {
        Link { with: NONE, how: 0 }
    }
}

impl Link {
    pub(crate) fn to_values(self) -> [u32; 2] {
        [self.with, self.how]
    }

    /// `how` tiene que ser menor que 3.
    pub(crate) fn from_values([with, how]: [u32; 2]) -> Link {
        Link { with, how }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
struct Chain {
    target: u32,
    depth: u32,
}

#[allow(improper_ctypes)] // `Scene` es la misma estructura en los dos lados
unsafe extern "C" {
    fn edilpir_scene_links(scene: *const Scene, out: *mut Chain) -> usize;
}

impl Object {
    /// A quién corta. Puede que ya no exista.
    pub fn link(&self) -> Option<(ObjectId, Solid)> {
        (self.link.with != NONE).then(|| (ObjectId(self.link.with), WAYS[self.link.how as usize]))
    }

    pub fn set_link(&mut self, link: Option<(ObjectId, Solid)>) {
        self.link = link.map_or(Link::default(), |(with, how)| Link { with: with.0, how: how as u32 });
    }
}

impl Scene {
    /// Por objeto, a cuál de la lista corta y cuántos hay hasta el último. Vacío si no hay
    /// ninguna pieza.
    fn chains(&self) -> Vec<Chain> {
        let mut out = vec![Chain { target: NONE, depth: 0 }; self.objects.len()];
        // SAFETY: hay un sitio por objeto.
        let count = unsafe { edilpir_scene_links(self, out.as_mut_ptr()) };
        if count == 0 { Vec::new() } else { out }
    }

    /// Piezas que cortan a un objeto, y las que las cortan a ellas.
    pub fn cutters(&self, id: ObjectId) -> HashSet<ObjectId> {
        let chains = self.chains();
        let mut found = HashSet::new();
        for (o, start) in self.objects.iter().zip(&chains) {
            let mut at = start.target;
            while let Some(target) = self.objects.get(at as usize) {
                if target.id == id {
                    found.insert(o.id);
                    break;
                }
                at = chains[at as usize].target;
            }
        }
        found
    }

    /// La malla de un objeto con las piezas que lo cortan aplicadas.
    pub fn solved(&self, id: ObjectId) -> Result<Arc<Mesh>, String> {
        let mut needed = self.cutters(id);
        needed.insert(id);
        let mut scene = self.clone();
        scene.objects.retain(|o| needed.contains(&o.id));
        if let Some(object) = scene.get_mut(id) {
            object.hidden = false;
        }
        // Aquí solo importa la malla.
        let mut linked = Linked::default();
        linked.cut(&mut scene, None);
        if let Some(error) = linked.problem() {
            return Err(error.to_owned());
        }
        scene.get(id).map(|o| o.mesh.clone()).ok_or_else(|| "El objeto ya no está".into())
    }

    /// La misma escena con las piezas aplicadas, el pelo como objetos y sin nodos en los
    /// materiales, para programas que no conocen nada de eso.
    pub fn flattened(&self) -> Result<Scene, String> {
        let mut scene = self.clone();
        let chains = self.chains();
        let targets: HashSet<u32> = chains.iter().map(|c| c.target).collect();
        let mut gone: HashSet<ObjectId> = HashSet::new();
        for (i, c) in (0..).zip(&chains) {
            let id = self.objects[i as usize].id;
            if c.target != NONE {
                gone.insert(id);
            } else if targets.contains(&i) {
                let mesh = self.solved(id)?;
                if mesh.face_count() == 0 {
                    gone.insert(id);
                } else if let Some(object) = scene.get_mut(id) {
                    // La postura ya está en la malla.
                    object.set_bones(Vec::new())?;
                    object.replace_mesh(mesh)?;
                }
            }
        }
        scene.objects.retain(|o| !gone.contains(&o.id));
        scene.bake_clones(0.0, None);
        scene.bake_hair();
        for object in scene.objects.iter_mut().filter(|o| !o.nodes().is_empty()) {
            Shared::make_mut(object).bake_nodes();
        }
        Ok(scene)
    }
}

/// Todo lo que determina el resultado de un objeto.
#[derive(PartialEq)]
struct Recipe {
    mesh: Same,
    parts: Vec<(Same, Affine, Solid)>,
}

/// Una malla, que solo es igual a sí misma.
pub(crate) struct Same(pub Arc<Mesh>);

impl Same {
    pub fn is(&self, mesh: &Arc<Mesh>) -> bool {
        Arc::ptr_eq(&self.0, mesh)
    }
}

impl PartialEq for Same {
    fn eq(&self, o: &Same) -> bool {
        self.is(&o.0)
    }
}

impl Recipe {
    fn make(&self) -> Result<Arc<Mesh>, String> {
        let mut mesh = self.mesh.0.clone();
        for (part, place, how) in &self.parts {
            mesh = Arc::new(mesh.combined(&part.0, place, *how)?.0);
        }
        Ok(mesh)
    }
}

/// Lo que se ve y no está en el documento: resultados que siguen valiendo mientras no se
/// mueva nada.
#[derive(Default)]
pub struct Linked {
    locks: Locks,
    crowds: Crowds,
    clouds: Clouds,
    done: HashMap<ObjectId, (Recipe, Result<Arc<Mesh>, String>)>,
}

impl Linked {
    /// Deja la escena como se ve: cada objeto cortado con su resultado, y las piezas,
    /// ocultas; y los que se repiten, con sus copias. `shaping` es el que se está modelando: se ve entero, aunque corte a otro.
    /// Las partículas y el pelo se añaden detrás, como objetos con el número
    /// `ObjectId::cloud` y `ObjectId::hair` de su dueño.
    pub fn resolve(&mut self, scene: &mut Scene, shaping: Option<ObjectId>) {
        self.cut(scene, shaping);
        self.crowds.grow(scene, shaping);
        self.clouds.grow(scene, shaping);
        self.locks.grow(scene, shaping);
    }

    /// El pelo se hará para verse desde aquí, o entero.
    pub fn look_from(&mut self, sight: Option<Sight>) {
        self.locks.sight = sight;
    }

    /// El fotograma del que se verán las partículas y el pelo.
    pub fn go_to(&mut self, frame: f32) {
        (self.crowds.frame, self.clouds.frame, self.locks.frame) = (frame, frame, frame);
    }

    fn cut(&mut self, scene: &mut Scene, shaping: Option<ObjectId>) {
        let chains = scene.chains();
        if chains.is_empty() {
            return self.done.clear();
        }
        let mut parts: HashMap<usize, Vec<usize>> = HashMap::new();
        for (i, c) in chains.iter().enumerate().filter(|(_, c)| c.target != NONE) {
            parts.entry(c.target as usize).or_default().push(i);
        }
        // Una pieza cortada por otra se resuelve antes que aquel al que corta.
        let mut order: Vec<usize> = parts.keys().copied().collect();
        order.sort_unstable_by_key(|&i| (std::cmp::Reverse(chains[i].depth), i));
        let mut old = std::mem::take(&mut self.done);
        for i in order {
            let object = &scene.objects[i];
            let id = object.id;
            // Oculto no se ve, salvo que corte a otro.
            if shaping == Some(id) || object.hidden && chains[i].target == NONE {
                continue;
            }
            let Some(to_local) = object.transform.matrix().inverse() else {
                let recipe = Recipe { mesh: Same(object.mesh.clone()), parts: Vec::new() };
                self.done.insert(id, (recipe, Err("El objeto está aplastado: tiene escala cero".into())));
                continue;
            };
            let part = |&k: &usize| {
                let own = &scene.objects[k];
                let how = own.link().map_or(Solid::Join, |l| l.1);
                (Same(own.mesh.clone()), to_local * own.transform.matrix(), how)
            };
            let recipe = Recipe { mesh: Same(object.mesh.clone()), parts: parts[&i].iter().map(part).collect() };
            let entry = match old.remove(&id) {
                Some(known) if known.0 == recipe && !recipe.parts.is_empty() => known,
                _ => {
                    let result = recipe.make();
                    (recipe, result)
                }
            };
            if let Ok(mesh) = &entry.1 {
                let object = Shared::make_mut(&mut scene.objects[i]);
                object.mesh = mesh.clone();
                // Si no queda nada, no hay nada que ver.
                object.hidden |= mesh.face_count() == 0;
            }
            self.done.insert(id, entry);
        }
        for (object, _) in scene.objects.iter_mut().zip(&chains).filter(|(_, c)| c.target != NONE) {
            if shaping != Some(object.id) && !object.hidden {
                Shared::make_mut(object).hidden = true;
            }
        }
    }

    /// Qué ha impedido calcular alguno.
    pub fn problem(&self) -> Option<&str> {
        self.done.values().find_map(|(_, r)| r.as_ref().err()).map(String::as_str)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_geometry::cube;
    use edilpir_math::{Vec3, vec3};

    fn volume(mesh: &Mesh) -> f32 {
        let p = mesh.positions();
        let six = |t: &[u32; 3]| p[t[0] as usize].dot(p[t[1] as usize].cross(p[t[2] as usize]));
        mesh.triangles().iter().map(six).sum::<f32>() / 6.0
    }

    fn put(scene: &mut Scene, size: f32, x: f32, link: Option<(ObjectId, Solid)>) -> ObjectId {
        let o = scene.add("Cubo", Arc::new(cube(size)), false);
        o.transform.position = vec3(x, 0.0, 0.0);
        o.set_link(link);
        o.id
    }

    fn seen(scene: &Scene, linked: &mut Linked, id: ObjectId) -> f32 {
        let mut shown = scene.clone();
        linked.resolve(&mut shown, None);
        assert_eq!(linked.problem(), None);
        volume(&shown.get(id).unwrap().mesh)
    }

    #[test]
    fn cutters_follow_their_place_and_leave_no_trace() {
        let (mut scene, mut linked) = (Scene::default(), Linked::default());
        let body = put(&mut scene, 2.0, 0.0, None);
        let hole = put(&mut scene, 1.0, 0.0, Some((body, Solid::Subtract)));
        assert!((seen(&scene, &mut linked, body) - 7.0).abs() < 1e-4);
        // A medias fuera, y del todo.
        scene.get_mut(hole).unwrap().transform.position = vec3(1.0, 0.2, 0.0);
        assert!((seen(&scene, &mut linked, body) - 7.5).abs() < 1e-4);
        scene.get_mut(hole).unwrap().transform.position = vec3(9.0, 0.0, 0.0);
        assert!((seen(&scene, &mut linked, body) - 8.0).abs() < 1e-4);
        // Sin cambios se reutiliza, y el documento no cambia.
        let (mut a, mut b) = (scene.clone(), scene.clone());
        linked.resolve(&mut a, None);
        linked.resolve(&mut b, None);
        assert!(Arc::ptr_eq(&a.objects[0].mesh, &b.objects[0].mesh) && a.objects[1].hidden && !scene.objects[1].hidden);
        assert_eq!(volume(&scene.objects[0].mesh), 8.0);
        // El que se modela se ve entero.
        linked.resolve(&mut a, Some(body));
        // Si desaparece el cuerpo, la pieza vuelve a ser un objeto normal.
        scene.objects.retain(|o| o.id != body);
        linked.resolve(&mut scene, None);
        assert!(!scene.objects[0].hidden);
    }

    #[test]
    fn chains_are_solved_from_the_end_and_loops_are_ignored() {
        let (mut scene, mut linked) = (Scene::default(), Linked::default());
        let body = put(&mut scene, 3.0, 0.0, None);
        let hole = put(&mut scene, 2.0, 0.0, Some((body, Solid::Subtract)));
        // Un corazón dentro del agujero: al agujero le quita sitio.
        let core = put(&mut scene, 1.0, 0.0, Some((hole, Solid::Subtract)));
        let bump = put(&mut scene, 1.0, 1.5, Some((body, Solid::Join)));
        assert!((seen(&scene, &mut linked, body) - (27.0 - 7.0 + 0.5)).abs() < 1e-3);
        assert_eq!(scene.cutters(body), [hole, core, bump].into());
        assert_eq!(scene.cutters(hole), [core].into());
        let flat = scene.flattened().unwrap();
        assert!(flat.objects.len() == 1 && (volume(flat.objects[0].base()) - 20.5).abs() < 1e-3);
        // En círculo no se corta nada, ni se cuelga.
        scene.get_mut(body).unwrap().set_link(Some((core, Solid::Join)));
        scene.get_mut(bump).unwrap().set_link(None);
        let before = scene.clone();
        linked.resolve(&mut scene, None);
        assert!(scene == before && scene.cutters(body).is_empty());
        // Aplastado no se puede calcular, y se queda como estaba.
        scene.get_mut(body).unwrap().set_link(None);
        scene.get_mut(body).unwrap().transform.scale = Vec3::ZERO;
        linked.resolve(&mut scene, None);
        assert_eq!(volume(&scene.objects[0].mesh), 27.0);
        assert!(linked.problem().is_some() && scene.flattened().is_err());
    }

    #[test]
    fn nothing_may_be_left_and_empty_pieces_do_nothing() {
        let (mut scene, mut linked) = (Scene::default(), Linked::default());
        let body = put(&mut scene, 1.0, 0.0, None);
        let hole = put(&mut scene, 2.0, 0.0, Some((body, Solid::Subtract)));
        let mut shown = scene.clone();
        linked.resolve(&mut shown, None);
        assert!(shown.objects[0].hidden && scene.solved(body).unwrap().face_count() == 0);
        assert!(scene.flattened().unwrap().objects.is_empty());
        // Si otra pieza se come el agujero, el cuerpo queda entero.
        put(&mut scene, 3.0, 0.0, Some((hole, Solid::Subtract)));
        assert!((seen(&scene, &mut linked, body) - 1.0).abs() < 1e-4);
        // Oculto, el cuerpo no se calcula, pero al exportarlo no pierde sus piezas.
        scene.objects.retain(|o| o.id == body || o.id == hole);
        scene.get_mut(hole).unwrap().transform.position.x = 1.0;
        scene.get_mut(body).unwrap().hidden = true;
        assert!((volume(scene.flattened().unwrap().objects[0].base()) - 0.5).abs() < 1e-4);
    }
}
