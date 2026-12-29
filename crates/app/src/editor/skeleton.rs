//! Modo esqueleto: crear los huesos de un objeto y darle posturas.

use super::{Editor, MAX_SUBDIVIDED, weights};
use crate::project;
use edilpir_math::{Affine, Vec3, vec3};
use edilpir_platform::Key;
use edilpir_raster::Camera;
use edilpir_scene::{Bone, MAX_BONES, Object, ObjectId, Shared, WeightMode, through};
use edilpir_ui::{Rect, Ui};

/// Distancia a la que se acierta una articulación, en píxeles.
const NEAR: f32 = 12.0;
const LINE: u32 = 0xE4E8F0;
const EDGE: u32 = 0x101114;
const CHOSEN: u32 = 0xFFB02E;
/// Dos puntos más cerca que esto, en partes del tamaño de la malla, son el mismo.
const SAME: f32 = 1e-4;
/// Lo que queda tan cerca del plano de simetría se pone en él.
const CENTERED: f32 = 0.02;

/// Extremo de un hueso.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) enum Joint {
    Head(usize),
    Tail(usize),
}

impl Joint {
    pub fn bone(self) -> usize {
        match self {
            Joint::Head(b) | Joint::Tail(b) => b,
        }
    }

    fn place(self, bones: &[Bone]) -> Vec3 {
        match self {
            Joint::Head(b) => bones[b].head,
            Joint::Tail(b) => bones[b].tail,
        }
    }
}

/// Lo que se hace con los huesos.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(u32)]
pub(super) enum Task {
    Build,
    Pose,
    /// Retocar cuánto mueve cada uno.
    Paint,
}

/// Se recuerdan de una vez para otra. Los cambia también el núcleo desde el panel.
#[repr(C)]
pub(super) struct Settings {
    /// Crea y mueve también lo del otro lado del plano X = 0 del objeto.
    pub mirror: bool,
    /// Huesos que se doblan al tirar de uno.
    chain: u32,
    /// Del pincel de pesos.
    pub mode: WeightMode,
    pub strength: f32,
}

impl Default for Settings {
    fn default() -> Self {
        Settings { mirror: true, chain: 2, mode: WeightMode::Add, strength: 0.5 }
    }
}

pub(super) struct Skeleton {
    pub id: ObjectId,
    pub task: Task,
    pub chosen: Option<Joint>,
    /// Primer extremo de un hueso que aún no tiene el segundo.
    start: Option<Vec3>,
    drag: Option<Drag>,
    pub stroke: Option<weights::Stroke>,
    pub view: Option<weights::View>,
}

struct Drag {
    /// Como estaba al empezar.
    from: Shared,
    joint: Joint,
    /// Dónde estaba la articulación, en el mundo.
    place: Vec3,
    mouse: (i32, i32),
    last: (i32, i32),
    changed: bool,
}

impl Skeleton {
    /// El objeto que hay que mostrar en reposo.
    pub fn resting(&self) -> Option<ObjectId> {
        (!self.posing()).then_some(self.id)
    }

    fn posing(&self) -> bool {
        self.task == Task::Pose
    }

    pub fn is_started(&self) -> bool {
        self.start.is_some()
    }
}

fn mirrored(p: Vec3) -> Vec3 {
    vec3(-p.x, p.y, p.z)
}

/// Tamaño de la malla, para que las tolerancias valgan a cualquier escala.
pub(super) fn size(object: &Object) -> f32 {
    object.base().bounds().map_or(1.0, |(lo, hi)| (hi - lo).length().max(1e-6))
}

pub(super) fn same(a: Vec3, b: Vec3, size: f32) -> bool {
    (a - b).length() < size * SAME
}

/// Añade el hueso que va de `from` a `tail`, y su simétrico. Devuelve cuál es.
fn extend(bones: &mut Vec<Bone>, parent: Option<usize>, head: Vec3, mut tail: Vec3, mirror: bool, size: f32) -> usize {
    let number = 1 + bones.iter().filter_map(|b| b.name.split([' ', '.']).nth(1)?.parse::<u32>().ok()).max().unwrap_or(0);
    let double = mirror && tail.x.abs() > size * CENTERED;
    if mirror && !double {
        tail.x = 0.0;
    }
    let side = |x: f32| if x > 0.0 { ".I" } else { ".D" };
    let name = format!("Hueso {number}{}", if double { side(tail.x) } else { "" });
    let bone = Bone::new(&name, parent, head, tail);
    bones.push(bone.clone());
    if double {
        let head = mirrored(bone.head);
        let twin = |b: &Bone| same(b.tail, head, size);
        let parent = if same(head, bone.head, size) { parent } else { bones.iter().position(twin) };
        let name = format!("Hueso {number}{}", side(-tail.x));
        bones.push(Bone::new(&name, parent, head, mirrored(tail)));
    }
    bones.len() - 1 - double as usize
}

/// Lleva a otro sitio todos los extremos que están en un punto, y sus simétricos.
fn relocate(bones: &mut [Bone], from: Vec3, to: Vec3, mirror: bool, size: f32) {
    let centered = same(from, mirrored(from), size);
    let to = if mirror && centered { vec3(0.0, to.y, to.z) } else { to };
    for p in bones.iter_mut().flat_map(|b| [&mut b.head, &mut b.tail]) {
        if same(*p, from, size) {
            *p = to;
        } else if mirror && same(*p, mirrored(from), size) {
            *p = mirrored(to);
        }
    }
}

/// Quita un hueso con todo lo que cuelga de él.
fn prune(bones: &mut Vec<Bone>, gone: usize) {
    let mut slots: Vec<Option<usize>> = Vec::new();
    let mut kept = Vec::new();
    for (i, mut b) in std::mem::take(bones).into_iter().enumerate() {
        let parent = b.parent().map(|p| slots[p]);
        if i == gone || parent == Some(None) {
            slots.push(None);
        } else {
            slots.push(Some(kept.len()));
            b.set_parent(parent.flatten());
            kept.push(b);
        }
    }
    *bones = kept;
}

impl Editor {
    pub(super) fn rigged(&self) -> Option<(&Skeleton, &Object)> {
        let skeleton = self.skeleton.as_ref()?;
        Some((skeleton, self.document.scene.get(skeleton.id)?))
    }

    /// Hueso elegido mientras se dan posturas.
    pub(super) fn posed_bone(&self) -> Option<usize> {
        let (skeleton, object) = self.rigged()?;
        let bone = skeleton.chosen.filter(|_| skeleton.posing())?.bone();
        (bone < object.bones().len()).then_some(bone)
    }

    pub(super) fn is_moving_joint(&self) -> bool {
        self.skeleton.as_ref().is_some_and(|s| s.drag.is_some() || s.stroke.is_some())
    }

    pub(super) fn sync_skeleton(&mut self) {
        let Some(skeleton) = &mut self.skeleton else { return };
        let active = self.document.selection() == Some(skeleton.id);
        match self.document.scene.get(skeleton.id).filter(|_| active) {
            Some(object) => {
                let count = object.bones().len();
                skeleton.chosen.take_if(|j| j.bone() >= count);
                if count == 0 {
                    skeleton.task = Task::Build;
                }
            }
            None => self.skeleton = None,
        }
    }

    pub(super) fn toggle_skeleton(&mut self) {
        self.end_stroke(true);
        if self.skeleton.take().is_some() || self.is_unseen() {
            return;
        }
        let Some(object) = self.document.selection().and_then(|id| self.document.scene.get(id)) else {
            self.message = "Selecciona antes un objeto".into();
            return;
        };
        if object.base().triangles().len() > MAX_SUBDIVIDED {
            self.message = "La malla tiene demasiados triángulos para ponerle huesos".into();
            return;
        }
        let task = if object.bones().is_empty() { Task::Build } else { Task::Pose };
        let (id, scale) = (object.id, object.transform.scale);
        // Los huesos giran dentro del objeto: estirado, doblarían mal.
        let stretched = scale.x.abs() != scale.y.abs() || scale.y.abs() != scale.z.abs();
        self.skeleton = Some(Skeleton { id, task, chosen: None, start: None, drag: None, stroke: None, view: None });
        (self.edit, self.sculpt, self.knife) = (None, None, None);
        self.message.clear();
        if stretched && task == Task::Pose {
            self.message = "El objeto está estirado y doblará mal: sal y pulsa Ctrl + A".into();
        } else if stretched {
            self.document.checkpoint();
            match self.document.scene.get_mut(id).map(|o| o.apply_scale()) {
                Some(Ok(())) => self.message = "Escala aplicada a la malla, para que los huesos la doblen bien".into(),
                Some(Err(error)) => {
                    self.document.rollback();
                    self.message = error;
                }
                None => self.document.rollback(),
            }
        }
    }

    pub(super) fn set_task(&mut self, task: Task) {
        let empty = self.rigged().is_none_or(|(_, o)| o.bones().is_empty());
        if task != Task::Build && empty {
            self.message = "Crea antes algún hueso: pulsa sobre la malla".into();
        } else if let Some(skeleton) = &mut self.skeleton {
            (skeleton.task, skeleton.start) = (task, None);
            if task == Task::Paint {
                skeleton.chosen.get_or_insert(Joint::Tail(0));
            }
            self.message.clear();
        }
    }

    pub(super) fn skeleton_key(&mut self, key: Key) -> bool {
        let Some(skeleton) = &mut self.skeleton else { return false };
        match key {
            Key::Char(c @ '1'..='3') => self.set_task([Task::Build, Task::Pose, Task::Paint][c as usize - '1' as usize]),
            Key::Escape if skeleton.task != Task::Paint && (skeleton.start.is_some() || skeleton.chosen.is_some()) => {
                (skeleton.start, skeleton.chosen) = (None, None);
            }
            Key::Char('H') | Key::Tab | Key::Escape => self.toggle_skeleton(),
            Key::Char('X') | Key::Delete => self.delete_bone(),
            Key::Char('R') => self.reset_pose(),
            Key::Char('I') => self.key_pose(),
            Key::Char('F' | 'V') | Key::Home | Key::F12 | Key::Space => return false,
            _ => {}
        }
        true
    }

    pub(super) fn key_pose(&mut self) {
        if self.rigged().is_some_and(|(_, o)| !o.bones().is_empty()) {
            self.insert_key();
        } else {
            self.message = "No hay huesos que animar".into();
        }
    }

    /// Cambia los huesos en un paso del historial.
    fn change_bones(&mut self, change: impl FnOnce(&mut Vec<Bone>)) {
        let Some((skeleton, object)) = self.rigged() else { return };
        let (id, mut bones) = (skeleton.id, object.bones().to_vec());
        change(&mut bones);
        self.document.checkpoint();
        if let Some(object) = self.document.scene.get_mut(id)
            && let Err(error) = object.set_bones(bones)
        {
            self.document.rollback();
            self.message = error;
        }
    }

    pub(super) fn delete_bone(&mut self) {
        let Some((skeleton, object)) = self.rigged() else { return };
        let Some(joint) = skeleton.chosen.filter(|_| skeleton.task == Task::Build) else {
            self.message = "Elige antes una articulación, creando huesos (1)".into();
            return;
        };
        let (bone, size, mirror) = (joint.bone(), size(object), self.joints.mirror);
        let parent = object.bones()[bone].parent();
        self.change_bones(|bones| {
            let [a, b] = [bones[bone].head, bones[bone].tail].map(mirrored);
            prune(bones, bone);
            let twin = bones.iter().position(|b2| same(b2.head, a, size) && same(b2.tail, b, size));
            if let Some(twin) = twin.filter(|_| mirror) {
                prune(bones, twin);
            }
        });
        if let Some(skeleton) = &mut self.skeleton {
            // El padre va antes, así que conserva su número.
            skeleton.chosen = parent.map(Joint::Tail);
        }
        self.message = "Hueso borrado, con los que colgaban de él".into();
    }

    pub(super) fn reset_pose(&mut self) {
        let Some((skeleton, object)) = self.rigged() else { return };
        let (id, count, frame) = (skeleton.id, object.bones().len(), self.now());
        if object.bones().iter().all(|b| b.turn == Vec3::ZERO) {
            return;
        }
        self.document.checkpoint();
        if let Some(object) = self.document.scene.get_mut(id) {
            object.turn_bones(&vec![Vec3::ZERO; count], frame);
        }
        self.message = "Postura de reposo".into();
    }

    /// Las articulaciones y dónde se ven, en el mundo.
    fn joints(&self) -> Vec<(Joint, Vec3)> {
        let Some((skeleton, object)) = self.rigged() else { return Vec::new() };
        let to_world = object.transform.matrix();
        let bones = object.bones();
        let pose = if skeleton.posing() { object.bone_matrices() } else { Vec::new() };
        let place = |j: Joint| {
            let p = j.place(bones);
            to_world.point(pose.get(j.bone()).map_or(p, |m| m.point(p)))
        };
        // Los demás principios coinciden con el final de su padre.
        let heads = (0..bones.len()).filter(|&b| bones[b].parent().is_none()).map(Joint::Head);
        (0..bones.len()).map(Joint::Tail).chain(heads).map(|j| (j, place(j))).collect()
    }

    pub(super) fn joint_at(&self, (x, y): (i32, i32)) -> Option<(Joint, Vec3)> {
        let (w, h) = (self.area.w as f32, self.area.h as f32);
        let (x, y) = ((x - self.area.x) as f32, (y - self.area.y) as f32);
        let camera = self.orbit.camera();
        let away = |p: Vec3| project(&camera, p, w, h).map_or(f32::MAX, |(a, b)| (a - x).hypot(b - y));
        let all = self.joints().into_iter().map(|(j, p)| (away(p), j, p)).filter(|a| a.0 <= NEAR);
        all.min_by(|a, b| a.0.total_cmp(&b.0)).map(|(_, j, p)| (j, p))
    }

    /// Elige la articulación bajo el ratón y empieza a moverla.
    pub(super) fn grab_joint(&mut self, at: (i32, i32)) -> bool {
        if self.is_painting() {
            return false;
        }
        let Some((joint, place)) = self.joint_at(at) else { return false };
        let Some(id) = self.skeleton.as_ref().map(|s| s.id) else { return false };
        let Some(from) = self.document.scene.share(id) else { return false };
        self.strip.stop();
        self.document.checkpoint();
        if let Some(skeleton) = &mut self.skeleton {
            (skeleton.chosen, skeleton.start) = (Some(joint), None);
            skeleton.drag = Some(Drag { from, joint, place, mouse: at, last: at, changed: false });
        }
        true
    }

    /// Lleva la articulación que se arrastra hasta donde está el ratón.
    pub(super) fn move_joint(&mut self) {
        let (mouse, frame, height) = (self.input.mouse(), self.now(), self.area.h);
        let camera = self.orbit.camera();
        let Some(skeleton) = &mut self.skeleton else { return };
        let Some(drag) = skeleton.drag.as_mut().filter(|d| d.last != mouse && height > 0) else { return };
        // Un clic que tiembla no es un arrastre.
        let (dx, dy) = ((mouse.0 - drag.mouse.0) as f32, (mouse.1 - drag.mouse.1) as f32);
        if !drag.changed && dx.abs().max(dy.abs()) <= 3.0 {
            return;
        }
        drag.last = mouse;
        let depth = (drag.place - camera.eye).dot(camera.forward);
        let unit = 2.0 * camera.tan_half_fov * depth / height as f32;
        let goal = drag.place + (camera.right * dx - camera.up * dy) * unit;
        let Some(goal) = drag.from.transform.matrix().inverse().map(|m| m.point(goal)) else { return };
        let Some(object) = self.document.scene.get_mut(skeleton.id).filter(|_| goal.is_finite()) else { return };
        drag.changed = true;
        if skeleton.task == Task::Pose {
            // El principio de un esqueleto no se mueve de su sitio.
            if let Joint::Tail(bone) = drag.joint {
                object.turn_bones(&drag.from.reach(bone, self.joints.chain as usize, goal), frame);
            }
        } else {
            let mut bones = drag.from.bones().to_vec();
            let from = drag.joint.place(&bones);
            relocate(&mut bones, from, goal, self.joints.mirror, size(&drag.from));
            if let Err(error) = object.set_bones(bones) {
                self.message = error;
            }
        }
    }

    pub(super) fn drop_joint(&mut self, keep: bool) {
        if keep {
            self.move_joint();
        }
        let Some(drag) = self.skeleton.as_mut().and_then(|s| s.drag.take()) else { return };
        let bones = |o: &Object| o.bones().iter().map(|b| (b.head, b.tail, b.turn)).collect::<Vec<_>>();
        let moved = self.document.scene.get(drag.from.id).is_some_and(|o| bones(o) != bones(&drag.from));
        if !keep || !moved {
            self.document.rollback();
        }
    }

    /// Un clic en la malla añade una articulación en mitad de su grosor.
    pub(super) fn joint_click(&mut self, at: (i32, i32)) {
        if self.is_painting() {
            return;
        }
        let Some((skeleton, object)) = self.rigged() else { return };
        let (chosen, start) = (skeleton.chosen, skeleton.start);
        let hit = self.middle(at, object).filter(|_| !skeleton.posing());
        let (Some(point), false) = (hit, skeleton.posing()) else {
            if let Some(skeleton) = self.skeleton.as_mut().filter(|s| s.posing()) {
                skeleton.chosen = None;
            } else {
                self.message = "Pulsa sobre la malla".into();
            }
            return;
        };
        let (size, mirror, count) = (size(object), self.joints.mirror, object.bones().len());
        let snapped = if mirror && point.x.abs() <= size * CENTERED { vec3(0.0, point.y, point.z) } else { point };
        let (parent, head) = match (chosen, start) {
            (Some(j), _) => {
                let bone = j.bone();
                let parent = if j == Joint::Tail(bone) { Some(bone) } else { object.bones()[bone].parent() };
                (parent, j.place(object.bones()))
            }
            (None, Some(start)) => (None, start),
            (None, None) => {
                if let Some(skeleton) = &mut self.skeleton {
                    skeleton.start = Some(snapped);
                }
                return;
            }
        };
        self.message.clear();
        if count + 2 > MAX_BONES {
            self.message = format!("Un esqueleto admite {MAX_BONES} huesos como mucho");
            return;
        }
        if same(head, snapped, size) {
            return;
        }
        let mut new = 0;
        self.change_bones(|bones| new = extend(bones, parent, head, point, mirror, size));
        if let Some(skeleton) = &mut self.skeleton {
            (skeleton.chosen, skeleton.start) = (Some(Joint::Tail(new)), None);
        }
    }

    /// Punto de la malla en reposo bajo el ratón, a mitad de camino entre donde
    /// entra la vista y donde sale.
    fn middle(&self, (x, y): (i32, i32), object: &Object) -> Option<Vec3> {
        let camera = self.orbit.camera();
        let (w, h) = (self.area.w as f32, self.area.h as f32);
        let unit = 2.0 * camera.tan_half_fov / h;
        let (x, y) = ((x - self.area.x) as f32 - w * 0.5, (y - self.area.y) as f32 - h * 0.5);
        let ray = camera.forward + camera.right * (x * unit) - camera.up * (y * unit);
        let to_local: Affine = object.transform.matrix().inverse()?;
        let (origin, direction) = (to_local.point(camera.eye), to_local.vector(ray));
        let (near, far) = through(object.base(), origin, direction)?;
        Some(origin + direction * ((near + far) * 0.5)).filter(|p| p.is_finite())
    }

    // -------------------------------------------------------------- dibujo

    pub(super) fn draw_skeleton(&self, ui: &mut Ui, camera: &Camera) {
        let Some((skeleton, object)) = self.rigged() else { return };
        let area = self.area;
        let screen = |p: Vec3| {
            let (x, y) = project(camera, p, area.w as f32, area.h as f32)?;
            Some((x + area.x as f32, y + area.y as f32))
        };
        let joints = self.joints();
        let to_world = object.transform.matrix();
        let pose = if skeleton.posing() { object.bone_matrices() } else { Vec::new() };
        for (i, bone) in object.bones().iter().enumerate() {
            let at = |p: Vec3| screen(to_world.point(pose.get(i).map_or(p, |m| m.point(p))));
            let (Some(a), Some(b)) = (at(bone.head), at(bone.tail)) else { continue };
            let color = if skeleton.chosen == Some(Joint::Tail(i)) { CHOSEN } else { LINE };
            // Más ancho cerca del principio, para que se vea hacia dónde va.
            let (dx, dy) = (b.0 - a.0, b.1 - a.1);
            let length = dx.hypot(dy).max(1.0);
            let wide = (length * 0.1).min(9.0) / length;
            let (mx, my) = (a.0 + dx * 0.15, a.1 + dy * 0.15);
            for side in [-wide, wide] {
                let m = (mx - dy * side, my + dx * side);
                // Con borde oscuro, para que se vea también sobre una malla clara.
                for (shift, color) in [(-1.0, EDGE), (2.0, EDGE), (0.0, color), (1.0, color)] {
                    let near = |(x, y): (f32, f32)| if dx.abs() > dy.abs() { (x, y + shift) } else { (x + shift, y) };
                    ui.canvas.line_in(area, near(a), near(m), color);
                    ui.canvas.line_in(area, near(m), near(b), color);
                }
            }
        }
        let mut dot = |p: Vec3, color: u32, size: i32| {
            let Some((x, y)) = screen(p) else { return };
            let (x, y) = (x.round() as i32, y.round() as i32);
            for d in -size..=size {
                let half = ((size * size - d * d) as f32).sqrt().round() as i32;
                let from = (x - half).max(area.x);
                let to = (x + half + 1).min(area.x + area.w);
                if y + d >= area.y && y + d < area.y + area.h && to > from {
                    ui.canvas.fill(Rect::new(from, y + d, to - from, 1), color);
                }
            }
        };
        for (joint, p) in joints {
            let chosen = skeleton.chosen == Some(joint);
            dot(p, EDGE, 6);
            dot(p, if chosen { CHOSEN } else { LINE }, 4);
        }
        if let Some(start) = skeleton.start {
            dot(to_world.point(start), EDGE, 6);
            dot(to_world.point(start), CHOSEN, 4);
        }
    }

    pub(super) fn new_chain(&mut self) {
        if let Some(skeleton) = &mut self.skeleton {
            (skeleton.chosen, skeleton.start) = (None, None);
        }
    }

    /// Cambia la postura de un hueso, el elegido.
    pub(super) fn turn_bone(&mut self, id: ObjectId, turn: Vec3) {
        let bone = self.skeleton.as_ref().and_then(|s| s.chosen).map(Joint::bone);
        let bones = self.document.scene.get(id).map_or(&[][..], |o| o.bones());
        let mut turns: Vec<Vec3> = bones.iter().map(|b| b.turn).collect();
        let Some(own) = bone.and_then(|b| turns.get_mut(b)) else { return };
        *own = turn;
        self.begin_change();
        let frame = self.now();
        if let Some(object) = self.document.scene.get_mut(id) {
            object.turn_bones(&turns, frame);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn chain() -> Vec<Bone> {
        let mut bones = Vec::new();
        // Una columna y dos brazos.
        let spine = extend(&mut bones, None, Vec3::ZERO, vec3(0.001, 1.0, 0.0), true, 2.0);
        let top = bones[spine].tail;
        let arm = extend(&mut bones, Some(spine), top, vec3(0.5, 1.0, 0.0), true, 2.0);
        let elbow = bones[arm].tail;
        extend(&mut bones, Some(arm), elbow, vec3(1.0, 1.0, 0.0), true, 2.0);
        bones
    }

    #[test]
    fn bones_are_created_moved_and_removed_on_both_sides() {
        let mut bones = chain();
        let parents: Vec<_> = bones.iter().map(|b| b.parent()).collect();
        assert_eq!(parents, [None, Some(0), Some(0), Some(1), Some(2)]);
        assert_eq!((bones[0].tail.x, bones[4].tail), (0.0, vec3(-1.0, 1.0, 0.0)));
        assert_eq!((bones[3].name.as_str(), bones[4].name.as_str()), ("Hueso 3.I", "Hueso 3.D"));
        relocate(&mut bones, vec3(0.5, 1.0, 0.0), vec3(0.4, 0.8, 0.1), true, 2.0);
        assert_eq!((bones[1].tail, bones[3].head), (vec3(0.4, 0.8, 0.1), vec3(0.4, 0.8, 0.1)));
        assert_eq!((bones[2].tail, bones[4].head), (vec3(-0.4, 0.8, 0.1), vec3(-0.4, 0.8, 0.1)));
        prune(&mut bones, 1);
        let parents: Vec<_> = bones.iter().map(|b| b.parent()).collect();
        assert_eq!(parents, [None, Some(0), Some(1)]);
        prune(&mut bones, 0);
        assert!(bones.is_empty());
    }
}
