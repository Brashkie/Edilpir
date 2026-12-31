//! Padres e hijos: un objeto que depende de otro lo sigue al moverlo, girarlo o cambiar
//! su tamaño. Las cuentas son del núcleo (`Family` en `crates/kernels/native/scene.zig`).

use crate::store::NONE;
use crate::{Clones, Ease, Motion, Object, ObjectId, Scene, Shared, Swarm, Transform};

use std::borrow::Cow;
use std::collections::HashSet;

/// Es la estructura `Family` del núcleo.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Family {
    parent: u32,
    hold: [f32; 9],
    own: [f32; 9],
    placed: [f32; 9],
    anchor: [f32; 9],
}

impl Default for Family {
    fn default() -> Self {
        Family { parent: NONE, hold: [0.0; 9], own: [0.0; 9], placed: [0.0; 9], anchor: [0.0; 9] }
    }
}

impl Family {
    /// Lo que se guarda en el archivo: el resto se calcula.
    pub(crate) fn to_values(self) -> (u32, [f32; 9]) {
        (self.parent, self.hold)
    }

    pub(crate) fn from_values(parent: u32, hold: [f32; 9]) -> Family {
        // Con un sitio imposible, el núcleo cree que lo han movido y calcula lo demás.
        Family { parent, hold, placed: [f32::NAN; 9], ..Family::default() }
    }
}

#[allow(improper_ctypes)] // `Scene` es la misma estructura en los dos lados
unsafe extern "C" {
    fn edilpir_scene_follow(scene: *mut Scene);
    fn edilpir_scene_parent(scene: *mut Scene, id: u32, parent: u32) -> bool;
    fn edilpir_scene_rescaled(scene: *mut Scene, id: u32, before: *const [f32; 3]);
    fn edilpir_scene_path(scene: *const Scene, id: u32, first: f32, step: f32, out: *mut [f32; 9], count: usize) -> bool;
}

impl Object {
    /// De quién depende. Puede que ya no exista.
    pub fn parent(&self) -> Option<ObjectId> {
        (self.family.parent != NONE).then_some(ObjectId(self.family.parent))
    }

    /// Si depende de otro, y del mismo sitio de ese otro.
    pub(crate) fn hangs_like(&self, o: &Object) -> bool {
        self.family.parent == o.family.parent && (self.family.parent == NONE || self.family.hold == o.family.hold)
    }
    /// Si está en el mismo sitio respecto a su padre.
    pub(crate) fn hangs_at(&self, o: &Object) -> bool {
        self.parent().is_some() && self.family.own == o.family.own
    }
}

impl Scene {
    /// Lleva a los hijos detrás de sus padres. Hay que llamarla tras mover algo.
    pub fn follow(&mut self) {
        // SAFETY: es la misma estructura en los dos lados.
        unsafe { edilpir_scene_follow(self) };
    }

    /// Hace a un objeto hijo de otro, o lo suelta, sin moverlo. Falso si alguno no existe
    /// o el padre depende de él.
    pub fn set_parent(&mut self, id: ObjectId, parent: Option<ObjectId>) -> bool {
        // SAFETY: véase `follow`.
        unsafe { edilpir_scene_parent(self, id.0, parent.map_or(NONE, |p| p.0)) }
    }

    /// Cuelga la copia de un hijo de la copia de su padre, y respecto a ella está como el
    /// original respecto al suyo.
    pub fn rehang(&mut self, id: ObjectId, parent: ObjectId) {
        if let Some(o) = self.get_mut(id)
            && o.parent().is_some()
        {
            o.family.parent = parent.0;
        }
    }

    /// Pasa la escala de un objeto a su malla sin que lo noten sus hijos. Si falla, nada
    /// cambia.
    pub fn apply_scale(&mut self, id: ObjectId) -> Result<(), String> {
        self.follow();
        let Some(object) = self.get_mut(id) else { return Ok(()) };
        let before = object.transform.scale.to_array();
        object.apply_scale()?;
        // SAFETY: véase `follow`.
        unsafe { edilpir_scene_rescaled(self, id.0, &before) };
        Ok(())
    }

    /// Los que dependen de alguno de estos, directamente o por medio de otros.
    pub fn descendants(&self, of: &HashSet<ObjectId>) -> HashSet<ObjectId> {
        let mut found = HashSet::new();
        if self.objects.iter().all(|o| o.parent().is_none()) {
            return found;
        }
        // Un hijo puede ir antes que su padre en la lista: se repasa hasta que no salga nadie más.
        loop {
            let before = found.len();
            for o in &self.objects {
                if o.parent().is_some_and(|p| of.contains(&p) || found.contains(&p)) {
                    found.insert(o.id);
                }
            }
            if found.len() == before {
                return found;
            }
        }
    }

    /// Dónde está un hijo en `count` instantes, contando con sus padres. Nada si no depende
    /// de nadie, o si ni él ni ellos tienen claves.
    pub(crate) fn path(&self, object: &Object, first: f32, step: f32, count: usize) -> Option<Vec<Transform>> {
        object.parent()?;
        let mut out = vec![[0.0; 9]; count];
        // SAFETY: hay sitio para `count`, y el núcleo no cambia la escena.
        let moves = unsafe { edilpir_scene_path(self, object.id.0, first, step, out.as_mut_ptr(), count) };
        moves.then(|| out.into_iter().map(Transform::from_values).collect())
    }

    /// Si se mueve con las claves de un padre.
    pub(crate) fn is_led(&self, object: &Object) -> bool {
        self.path(object, 0.0, 0.0, 0).is_some()
    }

    /// La misma escena sin padres: cada uno con sus propias claves en el mundo. Para lo que
    /// no los entiende, como los archivos de otros programas.
    pub fn loose(&self) -> Cow<'_, Scene> {
        if self.objects.iter().all(|o| o.parent().is_none()) {
            return Cow::Borrowed(self);
        }
        let mut whole = self.clone();
        whole.follow();
        let count = self.timeline.end as usize + 1;
        let paths: Vec<_> = whole.objects.iter().map(|o| whole.path(o, 0.0, 1.0, count)).collect();
        for (i, path) in paths.into_iter().enumerate().filter(|(i, _)| self.objects[*i].parent().is_some()) {
            let o = Shared::make_mut(&mut whole.objects[i]);
            o.family = Family::default();
            let Some(path) = path else { continue };
            let mut motion = Motion::default();
            for (f, t) in (0..).zip(&path) {
                motion.set(f, t.to_values());
                motion.set_ease(f, Ease::Linear);
            }
            o.motion = motion;
        }
        Cow::Owned(whole)
    }

    /// Añade copias de objetos de otra escena. Lo que dependía de otros de ellos (padres,
    /// piezas que cortan, clones, partículas) pasa a depender de sus copias, y lo que dependía
    /// de los que no vienen queda suelto.
    pub fn graft(&mut self, from: &Scene, ids: &HashSet<ObjectId>) -> Vec<ObjectId> {
        let olds: Vec<&Shared> = from.objects.iter().filter(|o| ids.contains(&o.id)).collect();
        let news: Vec<ObjectId> = olds.iter().map(|o| self.adopt(o)).collect();
        let found = |id: ObjectId| olds.iter().position(|o| o.id == id).map(|i| news[i]);
        let number = |id: u32| found(ObjectId(id)).map_or(NONE, |id| id.0);
        for (old, &new) in olds.iter().zip(&news) {
            if let Some(object) = self.get_mut(new) {
                object.set_link(old.link().and_then(|(with, how)| Some((found(with)?, how))));
                if let Some(clones) = old.clones() {
                    object.set_clones(Some(Clones { onto: number(clones.onto), field: number(clones.field), ..*clones }));
                }
                if let Some(swarm) = old.swarm() {
                    object.set_swarm(Some(Swarm { piece: number(swarm.piece), ..*swarm }));
                }
            }
            if let Some(parent) = old.parent().and_then(found) {
                self.set_parent(new, Some(parent));
            }
        }
        news
    }

    /// Añade un objeto sin malla que lleva a otros, en el centro de todos ellos.
    pub fn group(&mut self, ids: &HashSet<ObjectId>) -> Option<ObjectId> {
        self.follow();
        // Los que ya dependen de otro de los elegidos siguen con él.
        let inside = self.descendants(ids);
        let tops: Vec<ObjectId> = self.objects.iter().map(|o| o.id).filter(|id| ids.contains(id) && !inside.contains(id)).collect();
        let (lo, hi) = Scene::bounds(self.objects.iter().filter(|o| ids.contains(&o.id)))
            .or_else(|| self.get(*tops.first()?).map(|o| (o.transform.position, o.transform.position)))?;
        // Si todos cuelgan del mismo, el grupo también.
        let above = self.get(tops[0])?.parent();
        let above = above.filter(|_| tops.iter().all(|&t| self.get(t).is_some_and(|o| o.parent() == above)));
        let group = self.add("Grupo", empty(), false);
        group.transform.position = (lo + hi) * 0.5;
        let id = group.id;
        if above.is_some() {
            self.set_parent(id, above);
        }
        for top in tops {
            self.set_parent(top, Some(id));
        }
        Some(id)
    }
}

fn empty() -> std::sync::Arc<edilpir_geometry::Mesh> {
    std::sync::Arc::new(edilpir_geometry::Mesh::new(Vec::new(), Vec::new()).expect("una malla sin nada es válida"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_geometry::cube;
    use edilpir_math::vec3;
    use std::sync::Arc;

    #[test]
    fn what_is_copied_to_another_scene_keeps_its_ties() {
        let mut scene = Scene::default();
        let mesh = Arc::new(cube(1.0));
        let ids: Vec<ObjectId> = (0..4)
            .map(|i| {
                let o = scene.add("Cubo", mesh.clone(), false);
                o.transform.position = vec3(i as f32 * 3.0, 0.0, 0.0);
                o.id
            })
            .collect();
        scene.set_parent(ids[1], Some(ids[0]));
        scene.set_parent(ids[2], Some(ids[3]));
        let o = scene.get_mut(ids[2]).unwrap();
        o.set_link(Some((ids[1], edilpir_geometry::Solid::Subtract)));
        o.set_clones(Some(Clones { onto: ids[0].0, field: ids[3].0, ..Clones::default() }));
        scene.get_mut(ids[0]).unwrap().transform.position.y = 2.0;
        scene.follow();

        let mut other = Scene::default();
        other.add("Cubo", mesh.clone(), false);
        other.add("Otro", mesh, false);
        // El cuarto se queda, y con él su hijo pierde a su padre y su campo.
        let news = other.graft(&scene, &HashSet::from([ids[0], ids[1], ids[2]]));
        let at = |i: usize| other.get(news[i]).unwrap();
        assert_eq!((at(1).parent(), at(2).parent()), (Some(news[0]), None));
        assert_eq!(at(2).link().map(|l| l.0), Some(news[1]));
        assert_eq!(at(2).clones().map(|c| (c.onto, c.field)), Some((news[0].0, NONE)));
        assert_eq!(at(1).transform.position, vec3(3.0, 2.0, 0.0));
        let names: HashSet<&str> = other.objects.iter().map(|o| &*o.name).collect();
        assert_eq!(names.len(), 5, "ningún nombre se repite");
        other.get_mut(news[0]).unwrap().transform.position.y = 5.0;
        other.follow();
        assert_eq!(other.get(news[1]).unwrap().transform.position, vec3(3.0, 5.0, 0.0));
    }

    #[test]
    fn groups_follow_and_flatten_with_their_animation() {
        let mut scene = Scene::default();
        let mesh = Arc::new(cube(1.0));
        let [a, b] = [0.0, 4.0].map(|x| {
            let o = scene.add("Cubo", mesh.clone(), false);
            o.transform.position = vec3(x, 0.0, 0.0);
            o.id
        });
        let g = scene.group(&HashSet::from([a, b])).unwrap();
        assert_eq!(scene.get(g).unwrap().transform.position, vec3(2.0, 0.0, 0.0));
        assert_eq!(scene.descendants(&HashSet::from([g])), HashSet::from([a, b]));
        // Media vuelta en diez fotogramas: los cubos se cambian el sitio.
        let o = scene.get_mut(g).unwrap();
        o.set_key(0);
        o.transform.rotation.y = std::f32::consts::PI;
        o.set_key(10);
        scene.pose(10.0);
        let at = |s: &Scene, id| s.get(id).unwrap().transform.position;
        assert!((at(&scene, a) - vec3(4.0, 0.0, 0.0)).length() < 1e-4);
        scene.pose(5.0);
        assert!((at(&scene, a) - vec3(2.0, 0.0, 2.0)).length() < 1e-4, "{:?}", at(&scene, a));
        // Sin padres se mueve igual.
        scene.timeline.end = 10;
        let mut loose = scene.loose().into_owned();
        assert!(loose.objects.iter().all(|o| o.parent().is_none()));
        for f in [0.0, 3.0, 5.0, 10.0] {
            loose.pose(f);
            scene.pose(f);
            for id in [a, b] {
                assert!((at(&loose, id) - at(&scene, id)).length() < 1e-4, "{f}");
            }
        }
        // Y va y vuelve por el archivo.
        let file = std::env::temp_dir().join(format!("edilpir-familia-{}.edil", std::process::id()));
        crate::save(&scene, &file).unwrap();
        let mut back = crate::load(&file).unwrap();
        std::fs::remove_file(&file).unwrap();
        back.pose(10.0);
        scene.pose(10.0);
        let links = |s: &Scene| s.objects.iter().map(|o| (o.parent(), o.family.hold)).collect::<Vec<_>>();
        assert_eq!(links(&back), links(&scene));
        assert!((at(&back, a) - at(&scene, a)).length() < 1e-4);
        back.pose(5.0);
        assert!((at(&back, a) - vec3(2.0, 0.0, 2.0)).length() < 1e-4);
    }

    #[test]
    fn applying_the_scale_of_a_parent_does_not_move_its_children() {
        let mut scene = Scene::default();
        let mesh = Arc::new(cube(1.0));
        let a = scene.add("Cubo", mesh.clone(), false).id;
        let b = scene.add("Cubo", mesh, false);
        b.transform.position = vec3(3.0, 0.0, 0.0);
        let b = b.id;
        assert!(scene.set_parent(b, Some(a)));
        scene.get_mut(a).unwrap().transform.scale = vec3(2.0, 2.0, 2.0);
        scene.follow();
        let there = scene.get(b).unwrap().transform;
        assert_eq!((there.position, there.scale), (vec3(6.0, 0.0, 0.0), vec3(2.0, 2.0, 2.0)));
        scene.apply_scale(a).unwrap();
        scene.follow();
        assert_eq!(scene.get(b).unwrap().transform, there);
        scene.get_mut(a).unwrap().transform.scale = vec3(0.5, 0.5, 0.5);
        scene.follow();
        assert_eq!(scene.get(b).unwrap().transform.position, vec3(3.0, 0.0, 0.0));
    }
}
