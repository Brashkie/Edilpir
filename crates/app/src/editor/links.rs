//! Sólidos sin aplicar en el editor: enlazar piezas, soltarlas, aplicarlas, y su
//! contorno, que es lo único que se ve de ellas.

use super::Editor;
use crate::orbit::native;
use edilpir_geometry::{Mesh, Solid};
use edilpir_kernels::view::Camera;
use edilpir_math::Affine;
use edilpir_scene::{Linked, Object, ObjectId, Scene, Sight};
use edilpir_ui::{Rect, Ui};
use std::collections::{HashMap, HashSet};
use std::ffi::c_void;
use std::sync::Arc;

const COLOR: u32 = 0x8FA3B8;
const CHOSEN: u32 = 0xFF9A3C;
/// Píxeles alrededor de una línea en los que se puede pulsar.
const REACH: f32 = 5.0;

unsafe extern "C" {
    fn edilpir_outline_open(positions: *const [f32; 3], count: usize, triangles: *const [u32; 3], triangle_count: usize) -> *mut c_void;
    fn edilpir_outline_close(outline: *mut c_void);
    fn edilpir_outline_draw(ui: *mut c_void, outline: *const c_void, area: *const Rect, camera: *const Camera, to_world: *const Affine, color: u32);
    fn edilpir_outline_near(outline: *const c_void, area: *const Rect, camera: *const Camera, to_world: *const Affine, mouse: *const [i32; 2]) -> f32;
}

/// Las líneas de una malla, que vive mientras se usen.
struct Outline {
    lines: *mut c_void,
    mesh: Arc<Mesh>,
}

impl Outline {
    fn new(mesh: &Arc<Mesh>) -> Option<Outline> {
        let (p, t) = (mesh.positions(), mesh.triangles());
        // SAFETY: son las listas de una malla, con sus índices comprobados; `Vec3` son
        // tres `f32`.
        let lines = unsafe { edilpir_outline_open(p.as_ptr().cast(), p.len(), t.as_ptr(), t.len()) };
        (!lines.is_null()).then(|| Outline { lines, mesh: mesh.clone() })
    }
}

impl Drop for Outline {
    fn drop(&mut self) {
        // SAFETY: lo abrió `new` y nadie más lo tiene.
        unsafe { edilpir_outline_close(self.lines) };
    }
}

#[derive(Default)]
pub(super) struct State {
    linked: Linked,
    outlines: HashMap<ObjectId, Outline>,
    /// El último fallo del que se ha avisado.
    told: Option<String>,
}

impl Editor {
    /// El objeto que se está modelando, que se ve entero y sin cortar.
    pub(super) fn shaped(&self) -> Option<ObjectId> {
        // Al peinar hay que ver el pelo.
        let shaping = (self.is_shaping() && self.combing.is_none()).then(|| self.document.selection()).flatten();
        self.edit.as_ref().map(|e| e.id).or(shaping)
    }

    /// Aplica las piezas en una escena que solo es para verla.
    pub(super) fn resolve_links(&mut self, scene: &mut Scene) {
        // El render en vivo necesita todos los pelos con su grosor.
        let working = self.edit.is_some() || self.is_shaping();
        let camera = self.main_orbit().camera();
        let pixel = 2.0 * camera.tan_half_fov / self.area.h.max(1) as f32;
        let sight = (!self.is_live || working).then_some(Sight { eye: camera.eye, pixel });
        self.links.linked.look_from(sight);
        self.links.linked.go_to(self.document.frame());
        self.links.linked.resolve(scene, self.shaped());
        let problem = self.links.linked.problem().map(str::to_owned);
        if problem != self.links.told {
            if let Some(problem) = &problem {
                self.message = problem.clone();
            }
            self.links.told = problem;
        }
    }

    /// Las piezas que se ven, con su sitio y su malla en `scene`, que es la que se enseña.
    fn seen_cutters(&mut self, scene: &Scene) -> Vec<ObjectId> {
        let (own, shaped) = (&self.document.scene, self.shaped());
        let is_seen = |o: &&Object| {
            let target = o.link().and_then(|(with, _)| own.get(with));
            !o.hidden && target.is_some() && shaped != Some(o.id) && scene.get(o.id).is_some_and(|s| s.hidden)
        };
        let ids: Vec<ObjectId> = own.objects.iter().map(|o| &**o).filter(is_seen).map(|o| o.id).collect();
        let outlines = &mut self.links.outlines;
        outlines.retain(|id, o| ids.contains(id) && scene.get(*id).is_some_and(|s| Arc::ptr_eq(&s.mesh, &o.mesh)));
        for &id in &ids {
            if !outlines.contains_key(&id)
                && let Some(new) = scene.get(id).and_then(|o| Outline::new(&o.mesh))
            {
                outlines.insert(id, new);
            }
        }
        ids
    }

    pub(super) fn draw_cutters(&mut self, ui: &mut Ui, scene: &Scene) {
        let (camera, chosen) = (native(&self.orbit.camera()), self.document.selected());
        for id in self.seen_cutters(scene) {
            let (Some(o), Some(object)) = (self.links.outlines.get(&id), scene.get(id)) else { continue };
            let (to_world, color) = (object.transform.matrix(), if chosen.contains(&id) { CHOSEN } else { COLOR });
            // SAFETY: las líneas están abiertas, y lo demás son valores propios.
            ui.native(|ui| unsafe { edilpir_outline_draw(ui, o.lines, &self.area, &camera, &to_world, color) });
        }
    }

    /// La pieza cuyo contorno está bajo el ratón.
    pub(super) fn cutter_at(&mut self, scene: &Scene, (x, y): (i32, i32)) -> Option<ObjectId> {
        let camera = native(&self.orbit.camera());
        let ids = self.seen_cutters(scene);
        let near = ids.into_iter().filter_map(|id| {
            let (o, to_world) = (self.links.outlines.get(&id)?, scene.get(id)?.transform.matrix());
            // SAFETY: como en `draw_cutters`.
            let away = unsafe { edilpir_outline_near(o.lines, &self.area, &camera, &to_world, &[x, y]) };
            (away <= REACH).then_some((away, id))
        });
        near.min_by(|a, b| a.0.total_cmp(&b.0)).map(|(_, id)| id)
    }

    /// Las piezas cuyo centro cae en una parte de la vista.
    pub(super) fn cutters_in(&mut self, scene: &Scene, inside: impl Fn(f32, f32) -> bool) -> Vec<ObjectId> {
        let (camera, r) = (self.orbit.camera(), self.area);
        let mut ids = self.seen_cutters(scene);
        ids.retain(|&id| {
            let bounds = Scene::bounds(scene.objects.iter().filter(|o| o.id == id));
            let at = bounds.and_then(|(a, b)| super::project(&camera, (a + b) * 0.5, r.w as f32, r.h as f32));
            at.is_some_and(|(x, y)| inside(x, y))
        });
        ids
    }

    /// Los demás elegidos pasan a cortar al activo, y se quedan elegidos para moverlos.
    pub(super) fn link(&mut self, how: Solid) {
        let mut others = self.document.selected();
        let Some(active) = self.document.selection().filter(|_| others.len() > 1) else {
            self.message = "Elige dos o más objetos: los primeros cambian al último".into();
            return;
        };
        others.remove(&active);
        self.document.checkpoint();
        let scene = &mut self.document.scene;
        // Si el activo cortaba a uno de ellos, ahora es al revés.
        let circle = others.iter().any(|&id| scene.cutters(id).contains(&active));
        if circle && let Some(object) = scene.get_mut(active) {
            object.set_link(None);
        }
        let mut ids: Vec<ObjectId> = others.into_iter().collect();
        ids.sort_unstable();
        for &id in &ids {
            if let Some(object) = scene.get_mut(id) {
                object.set_link(Some((active, how)));
            }
        }
        self.document.select_all(ids);
        self.message = "Sin aplicar: mueve la pieza y el resultado la sigue".into();
    }

    /// Cambia cómo corta la pieza elegida, o la suelta.
    pub(super) fn relink(&mut self, how: Option<Solid>) {
        let Some(id) = self.document.selection() else { return };
        let Some((with, _)) = self.document.scene.get(id).and_then(|o| o.link()) else { return };
        self.document.checkpoint();
        if let Some(object) = self.document.scene.get_mut(id) {
            object.set_link(how.map(|how| (with, how)));
        }
    }

    /// Deja en la malla del objeto elegido lo que se ve, y quita las piezas.
    pub(super) fn apply_links(&mut self) {
        let Some(id) = self.document.selection() else { return };
        let scene = &self.document.scene;
        let cutters: HashSet<ObjectId> = scene.cutters(id);
        if cutters.is_empty() {
            return;
        }
        let mesh = match scene.solved(id) {
            Ok(mesh) if mesh.face_count() > 0 => mesh,
            Ok(_) => return self.message = "No queda nada: las piezas se lo llevan todo".into(),
            Err(error) => return self.message = error,
        };
        self.document.checkpoint();
        let done = self.document.scene.get_mut(id).map_or(Ok(()), |o| o.replace_mesh(mesh));
        if let Err(error) = done {
            self.document.rollback();
            self.message = error;
            return;
        }
        self.document.scene.objects.retain(|o| !cutters.contains(&o.id));
        self.message = format!("Piezas aplicadas: {}", cutters.len());
    }
}
