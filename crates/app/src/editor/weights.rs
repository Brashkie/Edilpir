//! Pincel de pesos: retoca cuánto mueve cada hueso a cada parte de la malla.

use super::Editor;
use super::sculpt::{mirrored, share};
use super::skeleton::{Joint, Skeleton, Task, same, size};
use edilpir_geometry::Mesh;
use edilpir_kernels::sculpt::Sculpture;
use edilpir_math::{Affine, Vec3};
use edilpir_platform::Modifiers;
use edilpir_raster::{Look, Paint, Picture};
use edilpir_scene::{Bone, Object, ObjectId, Shared, Weight, WeightMode, WeightStroke};
use std::rc::Rc;
use std::sync::{Arc, LazyLock};

/// Distancia entre pinceladas, en radios.
const SPACING: f32 = 0.15;
/// Lo que se puede mover el ratón sin que un clic deje de serlo.
const STILL: f32 = 3.0;

/// Pincelada en curso.
pub(super) struct Stroke {
    mode: WeightMode,
    /// Articulación bajo el primer clic: si no se arrastra, la elige.
    joint: Option<Joint>,
    start: (f32, f32),
    last: Option<(f32, f32)>,
    to_world: Affine,
    to_local: Affine,
    changed: bool,
}

/// La malla con el peso de un hueso en lugar de sus UV.
pub(super) struct View {
    object: Shared,
    weights: Vec<Weight>,
    bone: usize,
    mesh: Arc<Mesh>,
    /// Para buscar deprisa el punto bajo el ratón.
    shape: Rc<Sculpture>,
}

/// De azul, nada, a rojo, todo.
static COLORS: LazyLock<[Picture; 1]> = LazyLock::new(|| {
    let stops = [[24, 36, 110], [20, 130, 200], [50, 180, 80], [240, 205, 40], [225, 45, 30]];
    let pixel = |i: usize| {
        let at = i as f32 / 255.0 * (stops.len() - 1) as f32;
        let k = (at as usize).min(stops.len() - 2);
        let mix = |c: usize| (stops[k][c] as f32 + (stops[k + 1][c] - stops[k][c]) as f32 * (at - k as f32)) as u32;
        mix(0) | mix(1) << 8 | mix(2) << 16
    };
    [(256, 1, (0..256).map(pixel).collect())]
});

pub(super) fn look() -> Look<'static> {
    let one = [1.0; 3];
    Look { paint: Paint::Image(&*COLORS), color: one, second: one, scale: 1.0, mapped: true, average: [0.5; 3] }
}

fn part(w: &Weight, bone: usize) -> f32 {
    w.bones.iter().zip(w.parts).filter(|(b, _)| **b as usize == bone).map(|(_, p)| p).sum()
}

fn colored(mesh: &Mesh, weights: &[Weight], bone: usize) -> Option<Arc<Mesh>> {
    // En el centro de los píxeles: la imagen se repite por los lados.
    let at = |w: &Weight| [(part(w, bone).clamp(0.0, 1.0) * 255.0 + 0.5) / 256.0, 0.5];
    let all: Vec<[f32; 2]> = weights.iter().map(at).collect();
    let uvs = mesh.triangles().iter().map(|t| t.map(|v| all[v as usize])).collect();
    // Sin las caras, que para verla no hacen falta.
    let shown = Mesh::new(mesh.positions().to_vec(), mesh.triangles().to_vec()).ok()?;
    Some(Arc::new(shown.with_uvs(uvs).ok()?))
}

/// El hueso del otro lado, o el mismo si no lo hay.
fn twin(bones: &[Bone], bone: usize, size: f32) -> usize {
    let [head, tail] = [bones[bone].head, bones[bone].tail].map(mirrored);
    bones.iter().position(|b| same(b.head, head, size) && same(b.tail, tail, size)).unwrap_or(bone)
}

impl Editor {
    fn painted(&self) -> Option<(&Skeleton, &Object)> {
        self.rigged().filter(|(s, _)| s.task == Task::Paint)
    }

    pub(super) fn is_painting(&self) -> bool {
        self.painted().is_some()
    }

    /// Hueso cuyos pesos se ven y se pintan.
    pub(super) fn painted_bone(&self) -> Option<usize> {
        let (skeleton, object) = self.painted()?;
        skeleton.chosen.map(Joint::bone).filter(|&b| b < object.bones().len())
    }

    /// Malla que se muestra en lugar de la del objeto, con sus pesos como color.
    pub(super) fn weight_view(&mut self) -> Option<(ObjectId, Arc<Mesh>)> {
        let Some(bone) = self.painted_bone() else {
            if let Some(skeleton) = &mut self.skeleton {
                skeleton.view = None;
            }
            return None;
        };
        let id = self.skeleton.as_ref()?.id;
        let object = self.document.scene.share(id)?;
        let skeleton = self.skeleton.as_mut()?;
        let old = skeleton.view.take();
        let shape = match &old {
            Some(v) if Arc::ptr_eq(v.object.base(), object.base()) => v.shape.clone(),
            _ => Rc::new(Sculpture::new(Vec3::arrays(object.base().positions()), object.base().triangles(), None)),
        };
        let old = old.filter(|v| v.object == object);
        let view = match old {
            Some(v) if v.bone == bone => v,
            old => {
                let weights = match old {
                    Some(v) => v.weights,
                    None => {
                        // La copia guarda el reparto sin tocar el documento.
                        let mut own = object.clone();
                        Shared::make_mut(&mut own).weights()?.to_vec()
                    }
                };
                View { mesh: colored(object.base(), &weights, bone)?, object, weights, bone, shape }
            }
        };
        let mesh = view.mesh.clone();
        skeleton.view = Some(view);
        Some((id, mesh))
    }

    /// Punto de la malla en reposo bajo el ratón, y el radio del pincel en ella.
    fn weight_hit(&self, (x, y): (f32, f32), to_world: &Affine, to_local: &Affine) -> Option<(Vec3, f32)> {
        let (skeleton, _) = self.painted()?;
        let camera = self.orbit.camera();
        let (w, h) = (self.area.w as f32, self.area.h as f32);
        let unit = 2.0 * camera.tan_half_fov / h;
        let ray = camera.forward + camera.right * ((x - w * 0.5) * unit) - camera.up * ((y - h * 0.5) * unit);
        let (origin, direction) = (to_local.point(camera.eye), to_local.vector(ray));
        let shape = &skeleton.view.as_ref()?.shape;
        let (depth, _) = shape.pick(origin.to_array(), direction.to_array())?;
        let radius = self.brush.size * unit * depth / to_world.determinant().abs().cbrt();
        let center = origin + direction * depth;
        (radius > 0.0 && radius.is_finite() && center.is_finite()).then_some((center, radius))
    }

    /// Empieza a pintar, o a elegir la articulación que hay bajo el ratón.
    pub(super) fn start_painting(&mut self, at: (i32, i32), modifiers: Modifiers) -> bool {
        let Some((_, object)) = self.painted() else { return false };
        let to_world = object.transform.matrix();
        let Some(to_local) = to_world.inverse() else { return false };
        let joint = self.joint_at(at).map(|(j, _)| j);
        let start = self.in_area(at);
        let hit = self.weight_hit(start, &to_world, &to_local).is_some();
        if joint.is_none() && (!hit || self.painted_bone().is_none()) {
            if hit {
                self.message = "Elige antes un hueso: pulsa en una articulación".into();
            }
            return false;
        }
        let mode = match (modifiers.ctrl, modifiers.shift) {
            (true, _) if self.joints.mode == WeightMode::Remove => WeightMode::Add,
            (true, _) => WeightMode::Remove,
            (_, true) => WeightMode::Even,
            _ => self.joints.mode,
        };
        self.strip.stop();
        self.message.clear();
        self.document.checkpoint();
        if let Some(skeleton) = &mut self.skeleton {
            skeleton.stroke = Some(Stroke { mode, joint, start, last: None, to_world, to_local, changed: false });
        }
        true
    }

    /// Lleva el pincel hasta donde está el ratón.
    pub(super) fn paint_on(&mut self) {
        if self.area.w <= 0 || self.area.h <= 0 {
            return;
        }
        let Some(mut stroke) = self.skeleton.as_mut().and_then(|s| s.stroke.take()) else { return };
        let mouse = self.in_area(self.input.mouse());
        let away = (mouse.0 - stroke.start.0).abs().max((mouse.1 - stroke.start.1).abs());
        if away > STILL {
            stroke.joint = None;
        }
        if stroke.joint.is_none()
            && let Some(bone) = self.painted_bone()
        {
            let strokes = self.touches(&mut stroke, mouse, bone);
            let id = self.skeleton.as_ref().map(|s| s.id);
            if !strokes.is_empty()
                && let Some(object) = id.and_then(|id| self.document.scene.get_mut(id))
            {
                stroke.changed |= object.paint_weights(&strokes);
            }
        }
        if let Some(skeleton) = &mut self.skeleton {
            skeleton.stroke = Some(stroke);
        }
    }

    /// Toques desde el último hasta el ratón.
    fn touches(&self, stroke: &mut Stroke, mouse: (f32, f32), bone: usize) -> Vec<WeightStroke> {
        let Some((_, object)) = self.painted() else { return Vec::new() };
        let mut places = Vec::new();
        let last = *stroke.last.get_or_insert_with(|| {
            places.push(stroke.start);
            stroke.start
        });
        let (dx, dy) = (mouse.0 - last.0, mouse.1 - last.1);
        let length = dx.hypot(dy);
        // Buscar el punto bajo el pincel recorre toda la malla.
        let triangles = object.base().triangles().len();
        let most = (4_000_000 / triangles.max(1)).clamp(4, 64) as f32;
        let step = (self.brush.size * SPACING).max(1.0).max(length / most);
        for i in 1..=(length / step + 1e-3) as usize {
            let t = i as f32 * step / length;
            let at = (last.0 + dx * t, last.1 + dy * t);
            places.push(at);
            stroke.last = Some(at);
        }
        let mirror = self.joints.mirror;
        let other = twin(object.bones(), bone, size(object));
        let mut all = Vec::new();
        for (center, radius) in
            places.into_iter().filter_map(|at| self.weight_hit(at, &stroke.to_world, &stroke.to_local))
        {
            let amount = 0.5 * self.joints.strength * share(mirror, center, radius);
            let touch = WeightStroke { center, radius, bone, amount, mode: stroke.mode };
            all.push(touch);
            if mirror {
                all.push(WeightStroke { center: mirrored(center), bone: other, ..touch });
            }
        }
        all
    }

    pub(super) fn end_painting(&mut self, keep: bool) {
        if keep {
            self.paint_on();
        }
        let Some(skeleton) = &mut self.skeleton else { return };
        let Some(stroke) = skeleton.stroke.take() else { return };
        if keep && stroke.joint.is_some() {
            skeleton.chosen = stroke.joint;
        }
        if !keep || !stroke.changed {
            self.document.rollback();
        }
    }

    /// Vuelve al reparto que se calcula solo.
    pub(super) fn forget_weights(&mut self) {
        let Some((skeleton, object)) = self.rigged() else { return };
        let id = skeleton.id;
        if !object.is_painted() {
            self.message = "El reparto ya es el automático".into();
            return;
        }
        self.document.checkpoint();
        if let Some(object) = self.document.scene.get_mut(id) {
            let _ = object.set_weights(None); // sin lista no falla
        }
        self.message = "Reparto automático".into();
    }
}
