//! Modo escultura. Los pinceles se calculan en el núcleo en Zig.

use super::{Editor, MAX_SUBDIVIDED};
use edilpir_geometry::Mesh;
use edilpir_kernels::sculpt::{
    BRUSH_FLATTEN, BRUSH_INFLATE, BRUSH_PINCH, BRUSH_SMOOTH, Brush, Detail, Sculpture,
};
use edilpir_math::{Affine, Vec3, vec3};
use edilpir_platform::{Key, Modifiers};
use edilpir_scene::ObjectId;
use std::sync::Arc;

/// Distancia entre pinceladas, en radios.
const SPACING: f32 = 0.15;
const SIZES: (f32, f32) = (5.0, 400.0);
/// Con menos vértices los pinceles apenas tienen qué mover.
const COARSE: usize = 1000;

/// El orden es el de los botones del núcleo.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(u32)]
pub(super) enum Kind {
    Inflate,
    Smooth,
    Grab,
    Flatten,
    Pinch,
}

pub(super) const KINDS: [Kind; 5] = [Kind::Inflate, Kind::Smooth, Kind::Grab, Kind::Flatten, Kind::Pinch];

/// Se recuerdan de una vez para otra. Los cambia también el núcleo desde el panel.
#[repr(C)]
pub(super) struct Settings {
    pub kind: Kind,
    /// Radio en píxeles.
    pub size: f32,
    strength: f32,
    /// Repite la pincelada al otro lado del plano X = 0 del objeto.
    mirror: bool,
    /// Crea bajo el pincel los triángulos que falten.
    dynamic: bool,
    pub detail: f32,
    /// Además une los que sean mucho más pequeños.
    pub simplify: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Settings { kind: Kind::Inflate, size: 60.0, strength: 0.5, mirror: true, dynamic: false, detail: 10.0, simplify: false }
    }
}

impl Settings {
    pub fn resize(&mut self, steps: f32) {
        self.size = (self.size * 1.1f32.powf(steps)).clamp(SIZES.0, SIZES.1);
    }
}

pub(super) struct Sculpt {
    id: ObjectId,
    /// Malla del documento a la que corresponde `shape`.
    source: Arc<Mesh>,
    shape: Sculpture,
    /// Los triángulos de `shape` ya no son los de `source`.
    reshaped: bool,
    stroke: Option<Stroke>,
}

struct Stroke {
    kind: Kind,
    /// -1 para hundir o separar.
    sign: f32,
    /// Dónde fue la última pincelada, en píxeles; `None` si aún no hay ninguna.
    last: Option<(f32, f32)>,
    /// Forma al empezar.
    from: Vec<[f32; 3]>,
    start: (f32, f32),
    /// Al arrastrar siempre se tira de la misma zona. Con detalle dinámico la
    /// zona va con el ratón, de modo que se puede sacar un cuerno.
    hit: Hit,
    dynamic: bool,
    /// Si ha cambiado algún triángulo.
    reshaped: bool,
    to_world: Affine,
    to_local: Affine,
}

/// Punto de la malla bajo el ratón, en el espacio del objeto.
#[derive(Clone, Copy)]
struct Hit {
    center: Vec3,
    normal: Vec3,
    radius: f32,
    /// Distancia a la cámara, en el mundo.
    depth: f32,
}

impl Sculpt {
    fn new(id: ObjectId, source: &Arc<Mesh>) -> Result<Sculpt, String> {
        let count = source.triangles().len();
        if count > MAX_SUBDIVIDED {
            return Err(format!("La malla tiene demasiados triángulos para esculpirla ({count})"));
        }
        let shape = Sculpture::new(Vec3::arrays(source.positions()), source.triangles(), source.uvs());
        Ok(Sculpt { id, source: source.clone(), shape, reshaped: false, stroke: None })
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
        self.sculpt.as_ref().is_some_and(|s| s.stroke.is_some()) || self.is_moving_joint()
    }

    /// Radio del círculo que acompaña al ratón, si hay que dibujarlo.
    pub(super) fn brush_radius(&self) -> Option<f32> {
        let shown = (self.sculpt.is_some() || self.is_painting()) && self.area.contains(self.input.mouse());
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
        let object = self.document.selection().and_then(|id| self.document.scene.get(id));
        let Some(object) = object else {
            self.message = "Selecciona antes un objeto".into();
            return;
        };
        match Sculpt::new(object.id, object.base()) {
            Ok(sculpt) => {
                self.message = if sculpt.vertices() < COARSE && !self.brush.dynamic {
                    "La malla tiene pocos vértices: activa «Detalle dinámico» (D) para crearlos al esculpir".into()
                } else {
                    String::new()
                };
                self.sculpt = Some(sculpt);
                (self.edit, self.skeleton) = (None, None);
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
            Key::Char(c @ '1'..='5') => self.brush.kind = KINDS[c as usize - '1' as usize],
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

    fn hit(&self, (x, y): (f32, f32), to_world: &Affine, to_local: &Affine) -> Option<Hit> {
        let sculpt = self.sculpt.as_ref()?;
        let camera = self.orbit.camera();
        let (w, h) = (self.area.w as f32, self.area.h as f32);
        let unit = 2.0 * camera.tan_half_fov / h;
        let ray = camera.forward + camera.right * ((x - w * 0.5) * unit) - camera.up * ((y - h * 0.5) * unit);
        let (origin, direction) = (to_local.point(camera.eye), to_local.vector(ray));
        let (depth, triangle) = sculpt.shape.pick(origin.to_array(), direction.to_array())?;
        let [a, b, c] = sculpt.shape.triangles()[triangle].map(|v| {
            let [x, y, z] = sculpt.shape.positions()[v as usize];
            vec3(x, y, z)
        });
        let radius = self.brush.size * unit * depth / to_world.determinant().abs().cbrt();
        let center = origin + direction * depth;
        (radius > 0.0 && radius.is_finite() && center.is_finite()).then(|| Hit {
            center,
            normal: (b - a).cross(c - a).normalized(),
            radius,
            depth,
        })
    }

    pub(super) fn in_area(&self, at: (i32, i32)) -> (f32, f32) {
        ((at.0 - self.area.x) as f32, (at.1 - self.area.y) as f32)
    }

    /// Empieza a esculpir si hay malla bajo el ratón.
    pub(super) fn start_stroke(&mut self, at: (i32, i32), modifiers: Modifiers) -> bool {
        let Some(sculpt) = &self.sculpt else { return false };
        let Some(object) = self.document.scene.get(sculpt.id) else { return false };
        let to_world = object.transform.matrix();
        let Some(to_local) = to_world.inverse() else { return false };
        let start = self.in_area(at);
        let Some(hit) = self.hit(start, &to_world, &to_local) else { return false };
        let kind = if modifiers.shift { Kind::Smooth } else { self.brush.kind };
        let sign = if modifiers.ctrl { -1.0 } else { 1.0 };
        self.strip.stop();
        self.message.clear();
        self.document.checkpoint();
        if let Some(sculpt) = &mut self.sculpt {
            let from = sculpt.shape.positions().to_vec();
            let dynamic = self.brush.dynamic;
            sculpt.stroke =
                Some(Stroke { kind, sign, last: None, from, start, hit, dynamic, reshaped: false, to_world, to_local });
        }
        true
    }

    /// Lleva el pincel hasta donde está el ratón.
    pub(super) fn apply_stroke(&mut self) {
        if self.area.w <= 0 || self.area.h <= 0 {
            return;
        }
        let Some(mut stroke) = self.sculpt.as_mut().and_then(|s| s.stroke.take()) else { return };
        let moved = self.advance_stroke(&mut stroke);
        let Some(sculpt) = &mut self.sculpt else { return };
        sculpt.stroke = Some(stroke);
        if !moved {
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

    /// Devuelve si ha cambiado la forma.
    fn advance_stroke(&mut self, stroke: &mut Stroke) -> bool {
        let mouse = self.in_area(self.input.mouse());
        if stroke.kind == Kind::Grab {
            if stroke.last.unwrap_or(stroke.start) == mouse {
                return false;
            }
            let last = stroke.last.replace(mouse).unwrap_or(stroke.start);
            if stroke.dynamic {
                return self.pull(stroke, (mouse.0 - last.0, mouse.1 - last.1));
            }
            let camera = self.orbit.camera();
            let unit = 2.0 * camera.tan_half_fov * stroke.hit.depth / self.area.h as f32;
            let (dx, dy) = (mouse.0 - stroke.start.0, mouse.1 - stroke.start.1);
            let pull = stroke.to_local.vector((camera.right * dx - camera.up * dy) * unit);
            let Hit { center, radius, .. } = stroke.hit;
            let share = share(self.brush.mirror, center, radius);
            let Some(sculpt) = &mut self.sculpt else { return false };
            sculpt.shape.set_positions(&stroke.from);
            sculpt.shape.grab(Some(&stroke.from), center.to_array(), radius, (pull * share).to_array());
            if self.brush.mirror {
                let (center, pull) = (mirrored(center), mirrored(pull * share));
                sculpt.shape.grab(Some(&stroke.from), center.to_array(), radius, pull.to_array());
            }
            return true;
        }

        let Some(last) = stroke.last else {
            stroke.last = Some(stroke.start);
            return self.dab(stroke, stroke.start);
        };
        let (dx, dy) = (mouse.0 - last.0, mouse.1 - last.1);
        let length = dx.hypot(dy);
        // Buscar el punto bajo el pincel recorre toda la malla.
        let triangles = self.sculpt.as_ref().map_or(0, |s| s.shape.triangles().len());
        let most = (4_000_000 / triangles.max(1)).clamp(4, 64) as f32;
        let step = (self.brush.size * SPACING).max(1.0).max(length / most);
        let count = (length / step + 1e-3) as usize;
        let mut changed = false;
        for i in 1..=count {
            let t = i as f32 * step / length;
            let at = (last.0 + dx * t, last.1 + dy * t);
            changed |= self.dab(stroke, at);
            stroke.last = Some(at);
        }
        changed
    }

    /// Tira de la superficie, que va ganando triángulos según se estira.
    fn pull(&mut self, stroke: &mut Stroke, (dx, dy): (f32, f32)) -> bool {
        let camera = self.orbit.camera();
        let unit = 2.0 * camera.tan_half_fov * stroke.hit.depth / self.area.h as f32;
        let pull = stroke.to_local.vector((camera.right * dx - camera.up * dy) * unit);
        let radius = stroke.hit.radius;
        let count = (pull.length() / (radius * 0.25)).ceil().clamp(1.0, 64.0);
        let step = pull * (1.0 / count);
        for _ in 0..count as usize {
            self.refine(stroke, stroke.hit.center, radius);
            let center = stroke.hit.center;
            let own = step * share(self.brush.mirror, center, radius);
            let Some(sculpt) = &mut self.sculpt else { return false };
            sculpt.shape.grab(None, center.to_array(), radius, own.to_array());
            if self.brush.mirror {
                sculpt.shape.grab(None, mirrored(center).to_array(), radius, mirrored(own).to_array());
            }
            stroke.hit.center = center + step;
        }
        self.refine(stroke, stroke.hit.center, radius);
        true
    }

    /// Ajusta los triángulos de una zona, y de la simétrica, al detalle pedido.
    fn refine(&mut self, stroke: &mut Stroke, center: Vec3, radius: f32) {
        let Some(sculpt) = &mut self.sculpt else { return };
        let zone = |center: Vec3| Detail {
            center: center.to_array(),
            radius,
            length: radius * self.brush.detail / self.brush.size,
            join: self.brush.simplify as u32,
            limit: MAX_SUBDIVIDED,
        };
        let mut changes = sculpt.shape.adjust(&zone(center));
        if self.brush.mirror {
            changes += sculpt.shape.adjust(&zone(mirrored(center)));
        }
        if changes > 0 {
            (sculpt.reshaped, stroke.reshaped) = (true, true);
        }
        if sculpt.shape.triangles().len() >= MAX_SUBDIVIDED {
            self.message = "La malla ha llegado al máximo de triángulos".into();
        }
    }

    fn dab(&mut self, stroke: &mut Stroke, at: (f32, f32)) -> bool {
        let Some(hit) = self.hit(at, &stroke.to_world, &stroke.to_local) else { return false };
        if stroke.dynamic {
            self.refine(stroke, hit.center, hit.radius);
        }
        let s = self.brush.strength;
        let (kind, strength) = match stroke.kind {
            Kind::Inflate => (BRUSH_INFLATE, 0.12 * s * stroke.sign),
            Kind::Smooth => (BRUSH_SMOOTH, s),
            Kind::Flatten => (BRUSH_FLATTEN, 0.6 * s),
            Kind::Pinch => (BRUSH_PINCH, 0.25 * s * stroke.sign),
            Kind::Grab => return false,
        };
        let share = share(self.brush.mirror, hit.center, hit.radius);
        let brush = |center: Vec3, normal: Vec3| Brush {
            center: center.to_array(),
            radius: hit.radius,
            normal: normal.to_array(),
            strength: strength * share,
            kind,
        };
        let Some(sculpt) = &mut self.sculpt else { return false };
        let mut touched = sculpt.shape.brush(&brush(hit.center, hit.normal));
        if self.brush.mirror {
            touched += sculpt.shape.brush(&brush(mirrored(hit.center), mirrored(hit.normal)));
        }
        touched > 0
    }

    /// Termina lo que se esté haciendo sobre la vista.
    pub(super) fn end_stroke(&mut self, keep: bool) {
        self.drop_joint(keep);
        self.end_painting(keep);
        if !self.is_stroking() {
            return;
        }
        if keep {
            self.apply_stroke();
        }
        let Some(sculpt) = &mut self.sculpt else { return };
        // Si no ha cambiado nada, tampoco debe quedar un paso en el historial.
        if let Some(stroke) = sculpt.stroke.take()
            && (!keep || !stroke.reshaped && sculpt.shape.positions() == stroke.from)
        {
            self.document.rollback();
            self.sync_sculpt();
        }
    }
}

pub(super) fn mirrored(v: Vec3) -> Vec3 {
    vec3(-v.x, v.y, v.z)
}

/// Cerca del plano de simetría las dos pinceladas se solapan: se reparten la
/// fuerza para que juntas valgan como una.
pub(super) fn share(mirror: bool, center: Vec3, radius: f32) -> f32 {
    let apart = 2.0 * center.x / radius;
    let overlap = (1.0 - apart * apart).max(0.0).powi(2);
    if mirror { 1.0 / (1.0 + overlap) } else { 1.0 }
}
