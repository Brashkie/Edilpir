//! Modo peinado: el pelo se tumba, se corta y se alarga con un pincel.

use super::{Editor, MAX_SUBDIVIDED};
use edilpir_geometry::Mesh;
use edilpir_kernels::hair::{Comb, Dab};
use edilpir_kernels::sculpt::{Path, Sculpture};
use edilpir_math::{Vec3, vec3};
use edilpir_platform::{Key, Modifiers};
use edilpir_scene::ObjectId;
use std::sync::Arc;

/// En el orden de los botones.
const COMBS: [Comb; 5] = [Comb::Lean, Comb::Cut, Comb::Grow, Comb::Lift, Comb::Smooth];

pub(super) struct Combing {
    id: ObjectId,
    /// Malla en reposo de la que sale el pelo.
    source: Arc<Mesh>,
    /// Para buscar deprisa el punto bajo el ratón.
    shape: Sculpture,
    stroke: Option<Stroke>,
}

struct Stroke {
    kind: Comb,
    path: Path,
    /// Dónde ha caído el último toque.
    last: Option<Vec3>,
    changed: bool,
}

impl Combing {
    fn new(id: ObjectId, source: &Arc<Mesh>) -> Combing {
        let shape = Sculpture::new(Vec3::arrays(source.positions()), source.triangles(), None);
        Combing { id, source: source.clone(), shape, stroke: None }
    }

    pub fn id(&self) -> ObjectId {
        self.id
    }
}

fn mirrored(v: Vec3) -> Vec3 {
    vec3(-v.x, v.y, v.z)
}

impl Editor {
    pub(super) fn is_combing(&self) -> bool {
        self.combing.as_ref().is_some_and(|c| c.stroke.is_some())
    }

    pub(super) fn toggle_comb(&mut self) {
        self.end_stroke(true);
        if self.combing.take().is_some() || self.is_unseen() {
            return;
        }
        let Some((id, _)) = self.chosen_mesh() else { return };
        let Some(object) = self.document.scene.get(id) else { return };
        // Con la postura puesta, la malla cambia al ponerla en reposo: `sync_comb` la sigue.
        let mesh = object.mesh.clone();
        if mesh.triangles().len() > MAX_SUBDIVIDED {
            self.message = format!("La malla tiene demasiados triángulos para peinarla ({})", mesh.triangles().len());
            return;
        }
        self.message.clear();
        if object.hair().is_none() {
            self.document.checkpoint();
            if let Some(object) = self.document.scene.get_mut(id) {
                object.set_hair(Some(object.fitting_hair()));
            }
            self.message = "No tenía pelo: se le ha puesto".into();
        }
        self.combing = Some(Combing::new(id, &mesh));
        (self.edit, self.sculpt, self.skeleton, self.knife) = (None, None, None, None);
        // Es donde están los ajustes del pincel.
        self.side.tab = super::panels::Tab::Object;
    }

    pub(super) fn sync_comb(&mut self) {
        let Some(combing) = &mut self.combing else { return };
        let active = self.document.selection() == Some(combing.id);
        let object = self.document.scene.get(combing.id).filter(|o| active && !o.hidden && o.hair().is_some());
        match object {
            Some(object) if Arc::ptr_eq(&object.mesh, &combing.source) => {}
            Some(object) => {
                let stroke = combing.stroke.take();
                *combing = Combing { stroke, ..Combing::new(object.id, &object.mesh) };
            }
            None => self.combing = None,
        }
    }

    pub(super) fn comb_key(&mut self, key: Key) -> bool {
        if self.combing.is_none() {
            return false;
        }
        match key {
            Key::Char(c @ '1'..='5') => self.brush.comb = c as u32 - '1' as u32,
            Key::Char('P') | Key::Tab | Key::Escape => self.toggle_comb(),
            // Lo que no cambia el objeto sigue valiendo.
            Key::Char('F' | 'V') | Key::Home | Key::F12 | Key::Space => return false,
            _ => {}
        }
        true
    }

    /// Empieza a peinar si el objeto está bajo el ratón.
    pub(super) fn start_combing(&mut self, at: (i32, i32), modifiers: Modifiers) -> bool {
        let start = self.in_area(at);
        let object = self.combing.as_ref().and_then(|c| self.document.scene.get(c.id));
        let Some(pen) = object.and_then(|o| self.pen(o)) else { return false };
        let Some(combing) = &mut self.combing else { return false };
        if !combing.shape.is_under(&pen, start, self.brush.size) {
            return false;
        }
        let kind = COMBS[(self.brush.comb as usize).min(4)];
        let kind = match (modifiers.shift, modifiers.ctrl) {
            (true, _) => Comb::Smooth,
            (_, true) => match kind {
                Comb::Lean => Comb::Lift,
                Comb::Lift => Comb::Lean,
                Comb::Cut => Comb::Grow,
                Comb::Grow => Comb::Cut,
                Comb::Smooth => Comb::Smooth,
            },
            _ => kind,
        };
        combing.stroke = Some(Stroke { kind, path: Path::new(start), last: None, changed: false });
        self.strip.stop();
        self.message.clear();
        self.document.checkpoint();
        true
    }

    /// Lleva el pincel hasta donde está el ratón.
    pub(super) fn comb_on(&mut self) {
        let mouse = self.in_area(self.input.mouse());
        let object = self.combing.as_ref().filter(|c| c.stroke.is_some()).and_then(|c| self.document.scene.get(c.id));
        let Some(pen) = object.and_then(|o| self.pen(o)) else { return };
        let Some(combing) = &mut self.combing else { return };
        let Some(stroke) = &mut combing.stroke else { return };
        let brush = &self.brush;
        let mut dabs = Vec::new();
        for touch in combing.shape.touches(&pen, &mut stroke.path, mouse, brush.size, brush.mirror) {
            let center = Vec3::from_array(touch.center);
            // Del borde de una parte al de otra que está detrás no se ha arrastrado nada.
            let way = stroke.last.map_or(Vec3::ZERO, |last| center - last);
            let way = if way.length() > touch.radius * 2.0 { Vec3::ZERO } else { way };
            stroke.last = Some(center);
            // Con la fuerza a la mitad, uno entero.
            let amount = (2.0 * brush.strength * touch.share).min(1.0);
            let mut dab = |center: Vec3, way: Vec3| {
                let (center, way) = (center.to_array(), way.to_array());
                dabs.push(Dab { center, radius: touch.radius, way, amount, kind: stroke.kind });
            };
            dab(center, way);
            if brush.mirror {
                dab(mirrored(center), mirrored(way));
            }
        }
        if let Some(object) = self.document.scene.get_mut(combing.id) {
            stroke.changed |= object.comb(&dabs);
        }
    }

    pub(super) fn end_combing(&mut self, keep: bool) {
        if keep {
            self.comb_on();
        }
        let Some(stroke) = self.combing.as_mut().and_then(|c| c.stroke.take()) else { return };
        if !keep || !stroke.changed {
            self.document.rollback();
        }
    }
}
