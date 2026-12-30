//! La simulación en el editor: se calcula en segundo plano y solo cambia lo que se
//! ve, nunca el documento.

use super::{Editor, project};
use edilpir_geometry::Mesh;
use edilpir_math::Vec3;
use edilpir_pathtrace::Waker;
use edilpir_raster::Camera;
use edilpir_scene::{Bake, Object, PhysicsKind, Scene};
use edilpir_ui::{Rect, Ui};

const PIN: u32 = 0xFF5050;

#[derive(Default)]
pub(super) struct State {
    bake: Option<Bake>,
    pub waker: Option<Waker>,
    /// Escena del documento, fotograma que se enseña y cómo se ve.
    shown: Option<(Scene, u32, Scene)>,
}

impl State {
    /// Si hay una ventana detrás, y no una prueba.
    pub fn has_window(&self) -> bool {
        self.waker.is_some()
    }

    pub fn bake(&self) -> Option<&Bake> {
        self.bake.as_ref()
    }

    /// Fotogramas calculados, si aún faltan.
    pub fn pending(&self) -> Option<u32> {
        self.bake.as_ref().filter(|b| !b.is_done()).map(Bake::ready)
    }
}

impl Editor {
    /// La simulación de la escena actual, ya empezada.
    fn bake(&mut self) -> Option<&Bake> {
        let scene = &self.document.scene;
        if !scene.is_physical() {
            self.physics = State { waker: self.physics.waker.take(), ..State::default() };
            return None;
        }
        if !self.physics.bake.as_ref().is_some_and(|b| b.is_for(scene)) {
            // La anterior se para antes de empezar la nueva.
            (self.physics.bake, self.physics.shown) = (None, None);
            self.physics.bake = Some(Bake::new(scene, self.pool.clone(), self.physics.waker.clone()));
        }
        self.physics.bake.as_ref()
    }

    /// La escena tal como se ve, con lo simulado en su sitio y las piezas aplicadas.
    pub fn display(&mut self) -> Scene {
        let mut scene = self.simulated();
        self.resolve_links(&mut scene);
        scene
    }

    fn simulated(&mut self) -> Scene {
        let frame = self.now();
        // Mientras se cambia algo se ve cómo empieza, que es lo que se está cambiando.
        let changing = self.edit.is_some() || self.is_shaping() || self.modal.is_some() || self.editing;
        if frame == 0 || changing {
            return self.document.scene.clone();
        }
        let Some(bake) = self.bake() else { return self.document.scene.clone() };
        // Si falta por calcular, el último que haya.
        let at = if bake.is_done() { frame } else { frame.min(bake.ready().saturating_sub(1)) };
        if let Some((from, f, scene)) = &self.physics.shown
            && *f == at
            && *from == self.document.scene
        {
            return scene.clone();
        }
        let mut scene = self.document.scene.clone();
        if let Some(bake) = &self.physics.bake
            && bake.show(at, &mut scene)
        {
            self.physics.shown = Some((self.document.scene.clone(), at, scene.clone()));
        }
        scene
    }

    /// Si se puede pasar a un fotograma o hay que esperar a que se calcule.
    pub(super) fn is_simulated(&mut self, frame: u32) -> bool {
        self.bake().is_none_or(|b| b.is_done() || frame < b.ready())
    }

    /// Antes de mover algo simulado se vuelve al principio, que es lo que se mueve.
    pub(super) fn rewind_physics(&mut self) {
        let ids = self.document.selected();
        let moves = |o: &Object| matches!(o.physics.kind, PhysicsKind::Cloth | PhysicsKind::Liquid) || o.physics.kind.is_rigid();
        if self.now() > 0 && self.document.scene.objects.iter().any(|o| ids.contains(&o.id) && moves(o)) {
            self.go_to(0);
        }
    }

    /// Se queda con lo simulado en el fotograma actual: un cuerpo, en claves, y una tela,
    /// en su malla. Devuelve si ha cambiado el objeto.
    pub(super) fn keep_physics(&mut self, object: &mut Object) -> bool {
        let frame = self.now();
        let bake = self.physics.bake.as_ref().filter(|b| frame > 0 && b.is_done());
        let Some(bake) = bake else {
            self.message = "Antes hay que calcularla: pulsa Espacio y para donde quieras".into();
            return false;
        };
        if object.clones().is_some() && object.physics.kind.is_rigid() {
            self.message = "Son copias: conviértelas antes en objetos, en la página Clones".into();
            return false;
        }
        if object.physics.kind.is_rigid() {
            let changed = bake.keys(object, frame);
            if changed {
                self.message = "Su movimiento ya está en claves, y los demás siguen chocando con él".into();
            }
            return changed;
        }
        match bake.apply(object, frame) {
            Ok(()) => true,
            Err(error) => {
                self.message = error;
                false
            }
        }
    }

    /// Marca los vértices que sujetan a la tela elegida.
    pub(super) fn draw_pins(&self, ui: &mut Ui, camera: &Camera, scene: &Scene) {
        if self.side.tab != super::panels::Tab::Physics || self.is_shaping() {
            return;
        }
        let Some(object) = self.document.selection().and_then(|id| scene.get(id)) else { return };
        if object.physics.kind != PhysicsKind::Cloth {
            return;
        }
        let (r, m) = (self.area, object.transform.matrix());
        // Con modificadores la que se ve tiene otros vértices.
        let mesh: &Mesh = if object.modifiers().is_active() { object.base() } else { &object.mesh };
        for v in object.pinned().into_iter().take(4000) {
            let Some(&p) = mesh.positions().get(v as usize) else { continue };
            if let Some((x, y)) = project(camera, m.point(p), r.w as f32, r.h as f32) {
                let (x, y) = (x as i32 + r.x, y as i32 + r.y);
                if r.contains((x - 2, y - 2)) && r.contains((x + 2, y + 2)) {
                    ui.canvas.fill(Rect::new(x - 2, y - 2, 5, 5), 0);
                    ui.canvas.fill(Rect::new(x - 1, y - 1, 3, 3), PIN);
                }
            }
        }
    }
}

/// Lo más alto de una tela o, si está tendida, uno de sus lados.
pub(super) fn upper(object: &Object) -> Vec<Vec3> {
    let m = object.transform.matrix();
    let points = object.base().positions();
    let side = |of: fn(Vec3) -> f32| {
        let all = || points.iter().map(|&p| of(m.point(p)));
        let (low, high) = (all().fold(f32::INFINITY, f32::min), all().fold(f32::NEG_INFINITY, f32::max));
        let near = high - (high - low) * 0.02;
        let chosen: Vec<Vec3> = points.iter().copied().filter(|&p| of(m.point(p)) >= near).collect();
        (high - low, chosen)
    };
    let (height, top) = side(|p| p.y);
    let (width, edge) = side(|p| -p.x);
    if height > width * 0.02 { top } else { edge }
}
