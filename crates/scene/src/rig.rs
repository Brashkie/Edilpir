//! Esqueletos de los objetos. El cálculo está en el núcleo en Zig.

use crate::store::Bones;
use crate::{Bone, Ease, Object, Track};
use edilpir_geometry::Mesh;
use edilpir_kernels::skeleton::{self, Joint, NONE, Paint, Weights};
use edilpir_math::{Affine, Vec3};
use std::sync::Arc;

pub use edilpir_kernels::skeleton::{MAX_BONES, Weight};

/// Reparto de una malla, para no repetirlo en cada postura.
#[derive(Debug)]
pub(crate) struct Skin {
    base: Arc<Mesh>,
    /// En reposo.
    joints: Vec<Joint>,
    painted: Option<Arc<Painted>>,
    weights: Weights,
}

/// Reparto hecho a mano o que venía en un archivo.
#[derive(Debug)]
pub(crate) struct Painted {
    /// La malla a la que corresponde. Si se edita, cada vértice nuevo toma el del
    /// más cercano de los viejos.
    base: Arc<Mesh>,
    weights: Weights,
    /// De los huesos, que así se pueden añadir y quitar.
    names: Vec<String>,
}

/// Toque del pincel de pesos, en el espacio del objeto en reposo.
#[derive(Clone, Copy, Debug)]
pub struct WeightStroke {
    pub center: Vec3,
    pub radius: f32,
    pub bone: usize,
    /// De 0 a 1.
    pub amount: f32,
    pub mode: Paint,
}

impl Painted {
    /// Lo que ocupa sin lo que comparte con otro.
    pub fn bytes(&self, other: Option<&Painted>) -> usize {
        self.weights.bytes(other.map(|p| &p.weights))
    }

    /// El reparto de otra malla con otros huesos. Donde ya no quede ninguno de los
    /// que había, el automático.
    fn resolve(&self, base: &Arc<Mesh>, bones: &[Bone], joints: &[Joint]) -> Weights {
        let (from, to) = (Vec3::arrays(self.base.positions()), Vec3::arrays(base.positions()));
        let same = Arc::ptr_eq(&self.base, base)
            || (from.len() == to.len() && self.base.triangles() == base.triangles());
        // Si hay nombres repetidos, cada uno con el que va en el mismo puesto.
        let slot = |(i, name): (usize, &String)| {
            let before = self.names[..i].iter().filter(|n| *n == name).count();
            let mut all = bones.iter().enumerate().filter(|(_, b)| *b.name == **name);
            all.nth(before).map(|(i, _)| i as u8)
        };
        let slots: Vec<Option<u8>> = self.names.iter().enumerate().map(slot).collect();
        let moved = slots.iter().enumerate().any(|(i, s)| *s != Some(i as u8));
        if same && !moved {
            return self.weights.with_bones(bones.len());
        }
        let mut list = self.weights.list();
        if !same && !from.is_empty() {
            list = skeleton::nearest(from, to).into_iter().map(|i| list[i as usize]).collect();
        }
        if moved {
            let mut automatic = None;
            for (v, w) in list.iter_mut().enumerate() {
                for (b, p) in w.bones.iter_mut().zip(&mut w.parts) {
                    match slots.get(*b as usize).copied().flatten() {
                        Some(slot) if *p > 0.0 => *b = slot,
                        _ => (*b, *p) = (0, 0.0),
                    }
                }
                if w.parts.iter().sum::<f32>() < 0.01 {
                    *w = automatic.get_or_insert_with(|| Weights::new(to, base.triangles(), joints)).list()[v];
                }
            }
        }
        Weights::from_list(list, bones.len()).unwrap_or_else(|| Weights::new(to, base.triangles(), joints))
    }
}

pub use edilpir_kernels::skeleton::Paint as WeightMode;

fn joints(bones: &[Bone], posed: bool) -> Vec<Joint> {
    let joint = |b: &Bone| Joint {
        parent: b.parent().map_or(NONE, |p| p as u32),
        head: b.head.to_array(),
        tail: b.tail.to_array(),
        turn: if posed { b.turn.to_array() } else { [0.0; 3] },
    };
    bones.iter().map(joint).collect()
}

impl Object {
    /// Los huesos con su postura, en el orden de `bones`.
    pub fn joints(&self) -> Vec<Joint> {
        joints(self.bones(), true)
    }

    pub fn bones(&self) -> &[Bone] {
        &self.bones
    }

    /// Cambia el esqueleto. Si no es válido el objeto no cambia.
    pub fn set_bones(&mut self, bones: Vec<Bone>) -> Result<(), String> {
        if bones.len() > MAX_BONES {
            return Err(format!("un esqueleto admite {MAX_BONES} huesos como mucho"));
        }
        for (i, b) in bones.iter().enumerate() {
            if b.parent().is_some_and(|p| p >= i) {
                return Err("un hueso va antes que su padre".into());
            }
            if ![b.head, b.tail, b.turn].iter().all(|v| v.is_finite()) {
                return Err("hay un hueso con medidas no finitas".into());
            }
        }
        if bones.is_empty() {
            (self.painted, self.skin) = (None, None);
        }
        self.bones = Bones::from(bones);
        self.refresh(self.resting);
        Ok(())
    }

    /// Transformación de cada hueso desde el reposo hasta su postura.
    pub fn bone_matrices(&self) -> Vec<Affine> {
        let affine = |m: [[f32; 3]; 4]| {
            let [x, y, z, t] = m.map(Vec3::from_array);
            Affine { x, y, z, t }
        };
        skeleton::pose(&joints(self.bones(), true)).into_iter().map(affine).collect()
    }

    /// Reparto de la malla sin modificadores entre los huesos, si los hay.
    pub fn weights(&mut self) -> Option<Vec<Weight>> {
        let base = self.base().clone();
        self.bind(&base).map(|s| s.weights.list())
    }

    /// El mismo objeto en reposo.
    pub fn at_rest(&self) -> crate::Shared {
        let mut rest = self.copy();
        crate::Shared::make_mut(&mut rest).refresh(true);
        rest
    }

    /// Si el reparto de la malla no es el automático.
    pub fn is_painted(&self) -> bool {
        self.painted.is_some()
    }

    /// Fija el reparto de la malla sin modificadores, uno por vértice, o con `None`
    /// vuelve al automático.
    pub fn set_weights(&mut self, list: Option<Vec<Weight>>) -> Result<(), String> {
        self.painted = match list {
            None => None,
            Some(list) if list.len() != self.base.positions().len() || self.bones.is_empty() => {
                return Err("los pesos no corresponden a la malla".into());
            }
            Some(list) => {
                let weights = Weights::from_list(list, self.bones.len()).ok_or("hay vértices sin hueso")?;
                self.keep_weights(weights);
                return Ok(());
            }
        };
        self.repose();
        Ok(())
    }

    /// Fija un reparto que ya corresponde a la malla y a los huesos.
    fn keep_weights(&mut self, weights: Weights) {
        let names = self.bones.iter().map(|b| b.name.to_string()).collect();
        let painted = Arc::new(Painted { base: self.base.clone(), weights: weights.clone(), names });
        let (base, joints) = (self.base.clone(), joints(&self.bones, false));
        self.skin = Some(Arc::new(Skin { base, joints, painted: Some(painted.clone()), weights }));
        self.painted = Some(painted);
        self.repose();
    }

    /// Los pesos hechos a mano, si los hay, para la malla y los huesos actuales.
    pub(crate) fn painted_weights(&self) -> Option<Vec<Weight>> {
        let painted = self.painted.as_ref().filter(|_| !self.bones.is_empty())?;
        Some(painted.resolve(&self.base, &self.bones, &joints(&self.bones, false)).list())
    }

    /// Pinta los pesos. Devuelve si ha cambiado algo.
    pub fn paint_weights(&mut self, strokes: &[WeightStroke]) -> bool {
        let base = self.base.clone();
        let Some(skin) = self.bind(&base) else { return false };
        let mut weights = skin.weights.clone();
        let mut changed = false;
        for s in strokes.iter().filter(|s| s.bone < self.bones.len() && s.center.is_finite()) {
            let spare = self.bones[s.bone].parent().unwrap_or(if s.bone == 0 { 1 } else { 0 });
            let spare = spare.min(self.bones.len() - 1);
            let positions = Vec3::arrays(base.positions());
            changed |= weights.paint(positions, s.center.to_array(), s.radius, s.bone, spare, s.amount, s.mode);
        }
        if changed {
            self.keep_weights(weights);
        }
        changed
    }

    /// Rehace la malla con la misma postura.
    fn repose(&mut self) {
        if !self.shown.is_empty() {
            let _ = self.set_base(self.base.clone());
        }
    }

    fn bind(&mut self, base: &Arc<Mesh>) -> Option<&Skin> {
        let rest = joints(self.bones(), false);
        if rest.is_empty() {
            return None;
        }
        let painted = self.painted.as_ref();
        let good = self.skin.as_ref().is_some_and(|s| {
            let same = s.painted.as_ref().map(Arc::as_ptr) == painted.map(Arc::as_ptr);
            same && Arc::ptr_eq(&s.base, base) && s.joints == rest
        });
        if !good {
            let weights = match painted {
                Some(p) => p.resolve(base, self.bones(), &rest),
                None => Weights::new(Vec3::arrays(base.positions()), base.triangles(), &rest),
            };
            self.skin = Some(Arc::new(Skin { base: base.clone(), joints: rest, painted: painted.cloned(), weights }));
        }
        self.skin.as_deref()
    }

    /// La malla en su postura, y con qué huesos.
    pub(crate) fn posed(&mut self, base: &Arc<Mesh>) -> (Arc<Mesh>, Bones) {
        if self.resting || self.bones.iter().all(|b| b.turn == Vec3::ZERO) {
            return (base.clone(), Bones::default());
        }
        let bones = self.bones.clone();
        let matrices = skeleton::pose(&joints(self.bones(), true));
        let Some(skin) = self.bind(base) else { return (base.clone(), Bones::default()) };
        let moved = skin.weights.deform(Vec3::arrays(base.positions()), &matrices);
        // Solo falla si algún vértice se va al infinito: mejor verla en reposo.
        let mesh = base.with_positions(Vec3::list(&moved)).map_or_else(|_| base.clone(), Arc::new);
        (mesh, bones)
    }

    /// Muestra la postura actual, o la de reposo mientras se edita.
    pub(crate) fn refresh(&mut self, resting: bool) {
        self.resting = resting;
        if self.is_stale(resting) {
            // Los modificadores ya funcionaban con esta malla.
            let _ = self.set_base(self.base().clone());
        }
    }

    /// Cambia la postura. Si está animada, en una clave.
    pub fn turn_bones(&mut self, turns: &[Vec3], frame: u32) {
        self.set_turns(turns, frame);
        self.refresh(self.resting);
    }

    /// Pone una clave con la postura actual de todos los huesos.
    pub fn key_bones(&mut self, frame: u32) {
        self.key_turns(frame);
        self.refresh(self.resting);
    }

    /// Gira el hueso `last` y los que lo preceden, `length` en total, para llevar
    /// su punta a un sitio del objeto. Devuelve los giros de todos.
    pub fn reach(&self, last: usize, length: usize, goal: Vec3) -> Vec<Vec3> {
        let mut all = joints(self.bones(), true);
        if last < all.len() && goal.is_finite() {
            skeleton::reach(&mut all, last, length.max(1), goal.to_array());
        }
        all.iter().map(|j| Vec3::from_array(j.turn)).collect()
    }

}

/// Dónde entra una recta en una malla y dónde sale, en veces `direction`. Sin
/// salida, los dos son la entrada.
pub fn through(mesh: &Mesh, origin: Vec3, direction: Vec3) -> Option<(f32, f32)> {
    let positions = Vec3::arrays(mesh.positions());
    skeleton::through(positions, mesh.triangles(), origin.to_array(), direction.to_array())
}

/// Claves de un objeto: las de su sitio y las de sus huesos.
impl Object {
    pub fn is_animated(&self) -> bool {
        !self.motion.is_empty() || !self.tints.is_empty() || self.bones().iter().any(|b| !b.track.is_empty())
    }

    /// Animación de un hueso, para editarla.
    pub fn bone_track(&mut self, bone: usize) -> Option<&mut Track<3>> {
        self.bones.get_mut(bone).map(|b| &mut b.track)
    }

    /// Fotogramas con clave, sin orden y quizá repetidos.
    pub fn key_frames(&self) -> impl Iterator<Item = u32> {
        let bones = self.bones().iter().flat_map(|b| b.track.frames());
        self.motion.frames().chain(self.tints.frames()).chain(bones)
    }

    pub fn has_key(&self, frame: u32) -> bool {
        self.key_frames().any(|f| f == frame)
    }

    /// Como `Track::ease_at`, de la primera animación que tenga.
    pub fn ease_at(&self, frame: u32) -> Option<(u32, Ease)> {
        self.motion.ease_at(frame).or_else(|| self.tints.ease_at(frame)).or_else(|| self.bones().iter().find_map(|b| b.track.ease_at(frame)))
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::{Document, Scene, Shared, Transform};
    use edilpir_geometry::{Modifiers, cylinder};
    use edilpir_math::vec3;

    fn bone(name: &str, parent: Option<usize>, from: f32, to: f32) -> Bone {
        let (head, tail) = (vec3(0.0, from, 0.0), vec3(0.0, to, 0.0));
        Bone::new(name, parent, head, tail)
    }

    /// Un cilindro alto con dos huesos.
    pub fn scene() -> Scene {
        let mut scene = Scene::default();
        let mesh = cylinder(0.3, 2.0, 16).subdivided().subdivided();
        let (lo, hi) = mesh.bounds().unwrap();
        let o = scene.add("Brazo", Arc::new(mesh), true);
        let middle = (lo.y + hi.y) * 0.5;
        o.set_bones(vec![bone("a", None, lo.y, middle), bone("b", Some(0), middle, hi.y)]).unwrap();
        scene
    }

    fn top(o: &Object) -> Vec3 {
        o.mesh.positions().iter().copied().fold(Vec3::ZERO, |s, p| if p.x > s.x { p } else { s })
    }

    #[test]
    fn a_pose_bends_the_mesh_and_keeps_the_base() {
        let mut scene = scene();
        let o = Shared::make_mut(&mut scene.objects[0]);
        let rest = o.mesh.clone();
        assert!(Arc::ptr_eq(&rest, o.base()));
        o.turn_bones(&[Vec3::ZERO, vec3(0.0, 0.0, -1.5)], 0);
        assert!(top(o).x > 0.7 && Arc::ptr_eq(&rest, o.base()), "{:?} {:?}", top(o), rest.bounds());
        // Los modificadores van después de la postura.
        o.set_modifiers(Modifiers { count: 2, offset: vec3(10.0, 0.0, 0.0), ..Default::default() }).unwrap();
        assert!(top(o).x > 10.7 && Arc::ptr_eq(&rest, o.base()));
        o.refresh(true);
        assert!(top(o).x < 10.5 && !o.bones[1].track.has(0));
        o.refresh(false);
        // Aplicarlos no aplica la postura.
        o.apply_modifiers();
        assert!(!Arc::ptr_eq(&o.mesh, o.base()) && (o.base().bounds().unwrap().1.x - 10.28).abs() < 0.01);
        o.turn_bones(&[Vec3::ZERO; 2], 0);
        assert!(Arc::ptr_eq(&o.mesh, o.base()));
        assert!(o.set_bones(vec![bone("a", Some(0), 0.0, 1.0)]).is_err() && o.bones().len() == 2);
    }

    #[test]
    fn bones_are_animated_and_undone() {
        let mut doc = Document::new(scene());
        let id = doc.scene.objects[0].id;
        doc.checkpoint();
        doc.scene.get_mut(id).unwrap().key_bones(0);
        doc.scene.get_mut(id).unwrap().turn_bones(&[Vec3::ZERO, vec3(0.0, 0.0, -1.0)], 10);
        assert!(doc.scene.is_animated() && doc.scene.objects[0].has_key(10));
        doc.mark_saved();
        doc.set_frame(5.0);
        let turn = |d: &Document| d.scene.objects[0].bones()[1].turn.z;
        assert!((turn(&doc) + 0.5).abs() < 1e-4 && !doc.has_unsaved_changes());
        let half = top(&doc.scene.objects[0]).x;
        doc.set_frame(10.0);
        assert!(top(&doc.scene.objects[0]).x > half + 0.1);
        doc.rest(Some(id));
        assert!(Arc::ptr_eq(&doc.scene.objects[0].mesh, doc.scene.objects[0].base()));
        doc.rest(None);
        assert!(top(&doc.scene.objects[0]).x > half + 0.1);
        let o = doc.scene.get_mut(id).unwrap();
        o.shift_key(10, 20);
        o.set_ease(15, Ease::Hold);
        assert!(o.has_key(20) && !o.has_key(10) && o.ease_at(3) == Some((0, Ease::Hold)));
        assert!(o.remove_key(20) && !o.remove_key(20));
        assert!(doc.undo() && !doc.scene.is_animated());
        assert!(Arc::ptr_eq(&doc.scene.objects[0].mesh, doc.scene.objects[0].base()));
        assert!(doc.redo());
        assert_eq!(doc.scene.objects[0].transform, Transform::default());
    }

    #[test]
    fn painted_weights_survive_edits_and_new_bones() {
        let mut scene = scene();
        let o = Shared::make_mut(&mut scene.objects[0]);
        let (lo, hi) = o.base().bounds().unwrap();
        let bend = [Vec3::ZERO, vec3(0.0, 0.0, -1.5)];
        o.turn_bones(&bend, 0);
        assert!(top(o).x > 0.7 && !o.is_painted());
        // Todo para el hueso de abajo: el de arriba ya no mueve nada.
        let center = (lo + hi) * 0.5;
        let all = |mode| WeightStroke { center, radius: 1e4, bone: 1, amount: 1.0, mode };
        assert!(o.paint_weights(&[all(WeightMode::Remove)]) && o.is_painted());
        assert!((top(o).x - hi.x).abs() < 1e-3, "{:?}", top(o));
        let low = |o: &mut Object| o.weights().unwrap().iter().all(|w| w.bones[0] == 0 && w.parts[0] > 0.99);
        assert!(low(o));
        // Con otra malla y un hueso más, delante, sigue igual.
        o.set_base(Arc::new(o.base().subdivided())).unwrap();
        assert!(low(o));
        let mut bones = o.bones().to_vec();
        for b in &mut bones {
            b.set_parent(b.parent().map(|p| p + 1));
        }
        bones.insert(0, bone("nuevo", None, lo.y, hi.y));
        o.set_bones(bones).unwrap();
        assert!(o.weights().unwrap().iter().all(|w| w.bones[0] == 1));
        // Si se quita el hueso que lo llevaba todo, vuelve el automático.
        o.set_bones(vec![bone("nuevo", None, lo.y, center.y), bone("otro", Some(0), center.y, hi.y)]).unwrap();
        assert!(o.weights().unwrap().iter().any(|w| w.bones[0] == 1));
        assert!(o.set_weights(Some(Vec::new())).is_err() && o.set_weights(None).is_ok() && !o.is_painted());
    }

    #[test]
    fn reaching_moves_the_tip() {
        let mut scene = scene();
        let o = Shared::make_mut(&mut scene.objects[0]);
        let goal = vec3(0.9, o.bones()[0].head.y + 1.0, 0.3);
        let turns = o.reach(1, 2, goal);
        o.turn_bones(&turns, 0);
        let tip = o.bone_matrices()[1].point(o.bones()[1].tail);
        assert!((tip - goal).length() < 0.01, "{tip:?}");
    }
}
