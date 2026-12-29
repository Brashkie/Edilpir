//! Modo escultura. Los trazos y los pinceles están en el núcleo (`stroke.zig`); aquí se
//! llevan al documento.

use super::{Editor, MAX_SUBDIVIDED};
use edilpir_geometry::Mesh;
use edilpir_kernels::sculpt::{BRUSHES, Pen, Sculpture};
use edilpir_math::Vec3;
use edilpir_platform::{Key, Modifiers};
use edilpir_scene::{Object, ObjectId};
use std::sync::Arc;

/// Con menos vértices los pinceles apenas tienen qué mover.
const COARSE: usize = 1000;

pub(super) struct Sculpt {
    id: ObjectId,
    /// Malla del documento a la que corresponde `shape`.
    source: Arc<Mesh>,
    shape: Sculpture,
    /// Los triángulos de `shape` ya no son los de `source`.
    reshaped: bool,
    stroking: bool,
}

impl Sculpt {
    fn new(id: ObjectId, source: &Arc<Mesh>) -> Result<Sculpt, String> {
        let count = source.triangles().len();
        if count > MAX_SUBDIVIDED {
            return Err(format!("La malla tiene demasiados triángulos para esculpirla ({count})"));
        }
        let shape = Sculpture::new(Vec3::arrays(source.positions()), source.triangles(), source.uvs());
        Ok(Sculpt { id, source: source.clone(), shape, reshaped: false, stroking: false })
    }

    /// Malla con lo esculpido hasta ahora.
    fn mesh(&self) -> Result<Mesh, String> {
        let positions = Vec3::list(self.shape.positions());
        if !self.reshaped {
            return self.source.with_positions(positions);
        }
        let mesh = Mesh::new(positions, self.shape.triangles().to_vec())?;
        match self.shape.uvs() {
            Some(uvs) => mesh.with_uvs(uvs.to_vec()),
            None => Ok(mesh),
        }
    }

    pub fn id(&self) -> ObjectId {
        self.id
    }

    pub fn vertices(&self) -> usize {
        self.shape.positions().len()
    }
}

impl Editor {
    pub(super) fn is_stroking(&self) -> bool {
        self.sculpt.as_ref().is_some_and(|s| s.stroking) || self.is_moving_joint() || self.is_moving_knot() || self.is_combing()
    }

    /// Si el ratón lleva un pincel, sea de lo que sea.
    pub(super) fn has_brush(&self) -> bool {
        self.sculpt.is_some() || self.combing.is_some() || self.is_painting()
    }

    /// Radio del círculo que acompaña al ratón, si hay que dibujarlo.
    pub(super) fn brush_radius(&self) -> Option<f32> {
        let shown = self.has_brush() && self.area.contains(self.input.mouse());
        shown.then_some(self.brush.size)
    }

    pub(super) fn sync_sculpt(&mut self) {
        let Some(sculpt) = &mut self.sculpt else { return };
        let active = self.document.selection() == Some(sculpt.id);
        match self.document.scene.get(sculpt.id).filter(|_| active) {
            Some(object) if Arc::ptr_eq(object.base(), &sculpt.source) => {}
            Some(object) => self.sculpt = Sculpt::new(object.id, object.base()).ok(),
            None => self.sculpt = None,
        }
    }

    pub(super) fn toggle_sculpt(&mut self) {
        self.end_stroke(true);
        if self.sculpt.take().is_some() || self.is_unseen() {
            return;
        }
        let Some((id, base)) = self.chosen_mesh() else { return };
        match Sculpt::new(id, &base) {
            Ok(sculpt) => {
                self.message = if sculpt.vertices() < COARSE && !self.brush.dynamic {
                    "La malla tiene pocos vértices: activa «Detalle dinámico» (D) para crearlos al esculpir".into()
                } else {
                    String::new()
                };
                self.sculpt = Some(sculpt);
                (self.edit, self.skeleton, self.combing) = (None, None, None);
                self.knife = None;
            }
            Err(error) => self.message = error,
        }
    }

    pub(super) fn sculpt_key(&mut self, key: Key) -> bool {
        if self.sculpt.is_none() {
            return false;
        }
        match key {
            Key::Char(c @ '1'..='9') if (c as u32 - '1' as u32) < BRUSHES => self.brush.kind = c as u32 - '1' as u32,
            Key::Char('D') if !self.is_stroking() => self.toggle_dynamic(),
            Key::Char('E') | Key::Tab | Key::Escape => self.toggle_sculpt(),
            // Lo que no cambia el objeto sigue valiendo.
            Key::Char('F' | 'V') | Key::Home | Key::F12 | Key::Space => return false,
            _ => {}
        }
        true
    }

    pub(super) fn toggle_dynamic(&mut self) {
        self.brush.dynamic = !self.brush.dynamic;
        self.message = if self.brush.dynamic {
            "Detalle dinámico: el pincel crea los triángulos que hacen falta".into()
        } else {
            String::new()
        };
    }

    /// Desde dónde se mira un objeto. Nada si la vista o el objeto no tienen tamaño.
    pub(super) fn pen(&self, object: &Object) -> Option<Pen> {
        let to_world = object.transform.matrix();
        let to_local = to_world.inverse()?;
        let list = |m: edilpir_math::Affine| [m.x, m.y, m.z, m.t].map(Vec3::to_array);
        let size = [self.area.w as f32, self.area.h as f32];
        (size[0] > 0.0 && size[1] > 0.0).then(|| Pen {
            camera: crate::orbit::native(&self.orbit.camera()),
            size,
            to_world: list(to_world),
            to_local: list(to_local),
        })
    }

    pub(super) fn in_area(&self, at: (i32, i32)) -> [f32; 2] {
        [(at.0 - self.area.x) as f32, (at.1 - self.area.y) as f32]
    }

    /// Empieza a esculpir si hay malla bajo el ratón.
    pub(super) fn start_stroke(&mut self, at: (i32, i32), modifiers: Modifiers) -> bool {
        let object = self.sculpt.as_ref().and_then(|s| self.document.scene.get(s.id));
        let Some(pen) = object.and_then(|o| self.pen(o)) else { return false };
        let at = self.in_area(at);
        let Some(sculpt) = &mut self.sculpt else { return false };
        sculpt.stroking = sculpt.shape.start(&pen, &self.brush, at, modifiers.shift, modifiers.ctrl);
        if !sculpt.stroking {
            return false;
        }
        self.strip.stop();
        self.message.clear();
        self.document.checkpoint();
        true
    }

    /// Lleva el pincel hasta donde está el ratón.
    pub(super) fn apply_stroke(&mut self) {
        let object = self.sculpt.as_ref().filter(|s| s.stroking).and_then(|s| self.document.scene.get(s.id));
        let Some(pen) = object.and_then(|o| self.pen(o)) else { return };
        let mouse = self.in_area(self.input.mouse());
        let Some(sculpt) = &mut self.sculpt else { return };
        let report = sculpt.shape.advance(&pen, &self.brush, mouse);
        sculpt.reshaped |= report.reshaped;
        if report.full {
            self.message = "La malla ha llegado al máximo de triángulos".into();
        }
        if !report.moved {
            return;
        }
        match sculpt.mesh() {
            Ok(mesh) => {
                sculpt.source = Arc::new(mesh);
                sculpt.reshaped = false;
                let (id, mesh) = (sculpt.id, sculpt.source.clone());
                self.set_object_mesh(id, mesh);
            }
            Err(error) => {
                self.end_stroke(false);
                self.message = error;
            }
        }
    }

    /// Termina lo que se esté haciendo sobre la vista.
    pub(super) fn end_stroke(&mut self, keep: bool) {
        self.drop_joint(keep);
        self.drop_knot(keep);
        self.end_painting(keep);
        self.end_combing(keep);
        if !self.is_stroking() {
            return;
        }
        if keep {
            self.apply_stroke();
        }
        let Some(sculpt) = &mut self.sculpt else { return };
        // Si no ha cambiado nada, tampoco debe quedar un paso en el historial.
        if std::mem::take(&mut sculpt.stroking) && !(sculpt.shape.finish() && keep) {
            self.document.rollback();
            self.sync_sculpt();
        }
    }
}
