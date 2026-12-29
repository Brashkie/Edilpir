//! Curvas: sus puntos se ven y se arrastran con el objeto elegido, sin entrar en otro modo.

use super::panels::NONE;
use super::Editor;
use crate::orbit::project;
use edilpir_math::Vec3;
use edilpir_platform::{Key, Modifiers};
use edilpir_scene::{Curve, CurveKind, Ease, Knot, ObjectId, Track, between, starting};
use edilpir_ui::{Rect, Ui};

/// En el orden de los menús.
const KINDS: [CurveKind; 4] = [CurveKind::Tube, CurveKind::Ribbon, CurveKind::Lathe, CurveKind::Solid];
/// Lo que se puede fallar al pulsar un punto o la línea, en píxeles.
const REACH: f32 = 9.0;
const LINE: u32 = 0xFFC864;
const POINT: u32 = 0xFFE6B0;
const CHOSEN: u32 = 0x4A9EFF;
/// Claves de la cámara al recorrer una curva.
const SHOTS: u32 = 60;

#[derive(Default)]
pub(super) struct State {
    /// De quién es el punto elegido, que está en el panel.
    id: Option<ObjectId>,
    drag: Option<Drag>,
}

struct Drag {
    knots: Vec<Knot>,
    knot: usize,
    /// Dónde estaba el punto, en el mundo, y el ratón.
    place: Vec3,
    mouse: (i32, i32),
    last: ((i32, i32), bool),
    changed: bool,
}

impl Editor {
    /// La curva elegida, si no se está haciendo otra cosa con el ratón.
    fn curved(&self) -> Option<(ObjectId, Curve, &[Knot])> {
        if self.edit.is_some() || self.is_shaping() || self.modal.is_some() || self.document.selected().len() != 1 {
            return None;
        }
        let object = self.document.scene.get(self.document.selection()?).filter(|o| !o.hidden)?;
        object.curve().map(|(c, knots)| (object.id, *c, knots))
    }

    /// El punto elegido, si lo hay.
    fn knot(&self) -> Option<usize> {
        (self.side.knot != NONE).then_some(self.side.knot as usize)
    }

    pub(super) fn sync_curve(&mut self) {
        let own = self.document.selection().and_then(|id| self.document.scene.get(id));
        let count = own.and_then(|o| o.curve()).map_or(0, |(_, knots)| knots.len());
        let id = own.map(|o| o.id);
        if id != self.curves.id || self.knot().is_some_and(|k| k >= count) {
            self.side.knot = NONE;
        }
        self.curves.id = id;
    }

    pub(super) fn is_moving_knot(&self) -> bool {
        self.curves.drag.is_some()
    }

    fn on_screen(&self, p: Vec3) -> Option<(f32, f32)> {
        let r = self.area;
        project(&self.orbit.camera(), p, r.w as f32, r.h as f32).map(|(x, y)| (x + r.x as f32, y + r.y as f32))
    }

    /// Sitio de la vista donde cae un punto del mundo, si se ve. Lo usa el programa de aguante.
    pub fn spot_of(&self, p: Vec3) -> Option<(i32, i32)> {
        self.on_screen(p).map(|(x, y)| (x.round() as i32, y.round() as i32)).filter(|&at| self.area.contains(at))
    }

    /// Punto de la curva bajo el ratón. De varios, el más cercano al ratón.
    fn knot_at(&self, at: (i32, i32)) -> Option<usize> {
        let (id, _, knots) = self.curved()?;
        let m = self.document.scene.get(id)?.transform.matrix();
        let far = |k: &Knot| {
            let (x, y) = self.on_screen(m.point(Vec3::from_array(k.at)))?;
            Some((x - at.0 as f32).hypot(y - at.1 as f32))
        };
        let near = knots.iter().enumerate().filter_map(|(i, k)| Some((far(k)?, i)));
        near.filter(|(d, _)| *d <= REACH).min_by(|a, b| a.0.total_cmp(&b.0)).map(|(_, i)| i)
    }

    /// Sitio de la línea bajo el ratón, en los ejes del objeto, y tras qué punto está.
    fn line_at(&self, at: (i32, i32)) -> Option<(usize, Vec3)> {
        let (id, curve, _) = self.curved()?;
        let object = self.document.scene.get(id)?;
        let m = object.transform.matrix();
        let mut rows = object.trail();
        if curve.loops() && let (Some(&first), Some(last)) = (rows.first(), rows.last().copied()) {
            rows.push(edilpir_scene::Row { knot: last.knot, ..first });
        }
        let mouse = (at.0 as f32, at.1 as f32);
        let mut best = (REACH, None);
        for pair in rows.windows(2) {
            let [p, q] = [pair[0].at, pair[1].at].map(Vec3::from_array);
            let (Some(a), Some(b)) = (self.on_screen(m.point(p)), self.on_screen(m.point(q))) else { continue };
            let (dx, dy) = (b.0 - a.0, b.1 - a.1);
            let long = dx * dx + dy * dy;
            let share = if long > 0.0 { (((mouse.0 - a.0) * dx + (mouse.1 - a.1) * dy) / long).clamp(0.0, 1.0) } else { 0.0 };
            let far = (a.0 + dx * share - mouse.0).hypot(a.1 + dy * share - mouse.1);
            if far < best.0 {
                best = (far, Some((pair[0].knot as usize, p + (q - p) * share)));
            }
        }
        best.1
    }

    /// Elige el punto bajo el ratón y empieza a moverlo. Un doble clic en la línea pone otro.
    pub(super) fn grab_knot(&mut self, at: (i32, i32), modifiers: Modifiers) -> bool {
        if modifiers.shift || modifiers.ctrl || self.box_armed {
            return false;
        }
        let Some((id, curve, knots)) = self.curved() else { return false };
        let mut knots = knots.to_vec();
        let found = self.knot_at(at);
        let new = if found.is_none() && self.input.twice { self.line_at(at) } else { None };
        let Some(knot) = found.or(new.map(|(after, _)| after + 1)) else { return false };
        self.strip.stop();
        self.document.checkpoint();
        if let Some((after, place)) = new {
            let near = between(&curve, &knots, after).unwrap_or(knots[after]);
            knots.insert(knot, Knot { at: place.to_array(), ..near });
            self.shape_curve(id, curve, knots.clone());
        }
        let Some(m) = self.document.scene.get(id).map(|o| o.transform.matrix()) else { return false };
        self.side.knot = knot as u32;
        let place = m.point(Vec3::from_array(knots[knot].at));
        self.message.clear();
        self.curves.drag = Some(Drag { knots, knot, place, mouse: at, last: (at, false), changed: new.is_some() });
        true
    }

    /// Lleva el punto que se arrastra hasta donde está el ratón: de frente a la vista o, con
    /// Mayús, sin cambiar de altura. Los de un torno o un perfil no salen de su plano.
    pub(super) fn move_knot(&mut self) {
        let (mouse, height) = (self.input.mouse(), self.area.h);
        let now = (mouse, self.input.fine);
        let camera = self.orbit.camera();
        let Some(drag) = self.curves.drag.as_mut().filter(|d| d.last != now && height > 0) else { return };
        let (dx, dy) = ((mouse.0 - drag.mouse.0) as f32, (mouse.1 - drag.mouse.1) as f32);
        if !drag.changed && dx.abs().max(dy.abs()) <= 3.0 {
            return;
        }
        drag.last = now;
        let Some(id) = self.curves.id else { return };
        let Some(object) = self.document.scene.get(id) else { return };
        let Some((&curve, _)) = object.curve() else { return };
        let m = object.transform.matrix();
        let Some(back) = m.inverse() else { return };
        let depth = (drag.place - camera.eye).dot(camera.forward);
        let unit = 2.0 * camera.tan_half_fov * depth / height as f32;
        let mut goal = drag.place + (camera.right * dx - camera.up * dy) * unit;
        let normal = if curve.is_flat() { Some(m.x.cross(m.y)) } else { now.1.then_some(edilpir_math::vec3(0.0, 1.0, 0.0)) };
        if let Some(normal) = normal {
            let ray = goal - camera.eye;
            let along = (drag.place - camera.eye).dot(normal) / ray.dot(normal);
            // De canto al plano no se sabe dónde cae.
            if !along.is_finite() || along <= 0.0 || (ray * along).length() > depth.abs() * 20.0 {
                return;
            }
            goal = camera.eye + ray * along;
        }
        let goal = back.point(goal);
        if !goal.is_finite() {
            return;
        }
        let mut knots = drag.knots.clone();
        let z = knots[drag.knot].at[2];
        knots[drag.knot].at = goal.to_array();
        if curve.is_flat() {
            knots[drag.knot].at[2] = z;
        }
        drag.changed = true;
        self.shape_curve(id, curve, knots);
    }

    pub(super) fn drop_knot(&mut self, keep: bool) {
        if keep {
            self.move_knot();
        }
        let Some(drag) = self.curves.drag.take() else { return };
        if !keep || !drag.changed {
            self.document.rollback();
        }
    }

    /// Rehace una curva dentro del paso del historial que esté abierto. Devuelve si se ha podido.
    fn shape_curve(&mut self, id: ObjectId, curve: Curve, knots: Vec<Knot>) -> bool {
        let done = self.document.scene.get_mut(id).map(|o| o.set_curve(curve, knots));
        match done {
            Some(Err(error)) => {
                self.message = error;
                false
            }
            done => done.is_some(),
        }
    }

    /// Cambia los puntos en un paso del historial.
    fn change_knots(&mut self, change: impl FnOnce(&Curve, &mut Vec<Knot>) -> Result<Option<usize>, &'static str>) {
        let Some((id, curve, knots)) = self.curved() else {
            self.message = "Elige antes una curva".into();
            return;
        };
        let mut knots = knots.to_vec();
        match change(&curve, &mut knots) {
            Err(error) => self.message = error.into(),
            Ok(chosen) => {
                self.document.checkpoint();
                if self.shape_curve(id, curve, knots) {
                    self.side.knot = chosen.map_or(NONE, |k| k as u32);
                    self.message.clear();
                } else {
                    self.document.rollback();
                }
            }
        }
    }

    pub(super) fn add_knot(&mut self) {
        let chosen = self.knot();
        self.change_knots(|curve, knots| {
            let after = chosen.unwrap_or(knots.len() - 1);
            // Desde el primero de una abierta se alarga por delante.
            if after == 0 && chosen.is_some() && !curve.loops() && knots.len() > 1 {
                let [a, b] = [knots[0], knots[1]];
                knots.insert(0, Knot { at: [0, 1, 2].map(|i| a.at[i] * 2.0 - b.at[i]), ..a });
                return Ok(Some(0));
            }
            knots.insert(after + 1, between(curve, knots, after).ok_or("No cabe otro punto ahí")?);
            Ok(Some(after + 1))
        });
    }

    pub(super) fn remove_knot(&mut self) {
        let Some(chosen) = self.knot() else {
            self.message = "Pulsa antes el punto que sobra".into();
            return;
        };
        self.change_knots(|curve, knots| {
            if knots.len() <= if curve.loops() { 3 } else { 2 } {
                return Err("No se pueden quitar más puntos");
            }
            knots.remove(chosen);
            Ok(Some(chosen.min(knots.len() - 1)))
        });
    }

    /// Pone todos los puntos suaves o todos en esquina.
    pub(super) fn round_knots(&mut self, sharp: u32) {
        let chosen = self.knot();
        self.change_knots(|_, knots| {
            knots.iter_mut().for_each(|k| k.sharp = sharp);
            Ok(chosen)
        });
    }

    pub(super) fn knot_key(&mut self, key: Key) -> bool {
        if self.knot().is_none() || self.curved().is_none() {
            return false;
        }
        match key {
            Key::Escape => self.side.knot = NONE,
            Key::Char('X') | Key::Delete => self.remove_knot(),
            Key::Char('E') => self.add_knot(),
            _ => return false,
        }
        true
    }

    pub(super) fn add_curve(&mut self, kind: usize) {
        let (name, curve, knots) = starting(KINDS[kind.min(3)]);
        self.document.checkpoint();
        match self.document.scene.add_curve(name, curve, knots) {
            Ok(id) => {
                self.document.select(Some(id));
                self.side.tab = super::panels::Tab::Object;
                self.message = "Arrastra los puntos; doble clic en la línea pone otro".into();
            }
            Err(error) => {
                self.document.rollback();
                self.message = error;
            }
        }
    }

    /// Lleva los demás elegidos por la curva activa durante toda la animación.
    pub(super) fn ride(&mut self) {
        let Some(path) = self.document.selection() else { return };
        let mut ids: Vec<_> = self.document.selected().into_iter().filter(|&id| id != path).collect();
        ids.sort_unstable();
        if ids.is_empty() {
            self.message = "Elige primero lo que se mueve y, con Mayús, la curva; y vuelve a pulsar".into();
            return;
        }
        self.document.checkpoint();
        for id in ids {
            if let Err(error) = self.document.scene.ride(id, path) {
                self.document.rollback();
                self.message = error;
                return;
            }
        }
        let now = self.now();
        self.document.set_frame(now as f32);
        self.strip.open = true;
        self.message = "Pulsa Espacio para verlo moverse".into();
    }

    /// Lleva la cámara por la curva activa, mirando hacia donde va.
    pub(super) fn ride_camera(&mut self) {
        let end = self.document.scene.timeline.end.max(1);
        let count = end.min(SHOTS);
        let object = self.document.selection().and_then(|id| self.document.scene.get(id));
        let stops = object.map(|o| o.stops(count as usize + 1)).unwrap_or_default();
        if stops.is_empty() {
            self.message = "Elige antes una curva".into();
            return;
        }
        let mut camera = Track::default();
        let mut last = self.main_orbit().values();
        for (i, stop) in (0..).zip(&stops) {
            let way = stop.way * (1.0 / stop.way.length().max(1e-9));
            let flat = way.x.hypot(way.z);
            // La cámara mira desde su distancia hacia el punto de delante.
            let distance = 1.0;
            let mut yaw = if flat > 1e-3 { (-way.x).atan2(-way.z) } else { last[4] };
            yaw += ((last[4] - yaw) / std::f32::consts::TAU).round() * std::f32::consts::TAU;
            let target = stop.at + way * distance;
            last = [target.x, target.y, target.z, distance, yaw, (-way.y).atan2(flat)];
            camera.set(i * end / count, last);
            camera.set_ease(i * end / count, Ease::Linear);
        }
        self.document.checkpoint();
        self.document.scene.timeline.camera = camera;
        self.strip.open = true;
        self.message = "Pulsa Espacio para recorrerla. Las claves son de la cámara".into();
    }

    /// La línea y sus puntos, encima de la vista.
    pub(super) fn draw_curve(&self, ui: &mut Ui) {
        let Some((id, curve, knots)) = self.curved() else { return };
        let Some(object) = self.document.scene.get(id) else { return };
        let (r, m) = (self.area, object.transform.matrix());
        let place = |p: [f32; 3]| self.on_screen(m.point(Vec3::from_array(p)));
        let line: Vec<_> = object.trail().iter().map(|row| place(row.at)).collect();
        let back = if curve.loops() { line.first().copied() } else { None };
        for (a, b) in line.iter().zip(line.iter().skip(1).chain(&back)) {
            if let (Some(a), Some(b)) = (a, b) {
                ui.canvas.line_in(r, *a, *b, LINE);
            }
        }
        for (i, k) in knots.iter().enumerate() {
            let Some((x, y)) = place(k.at) else { continue };
            let (x, y) = (x.round() as i32, y.round() as i32);
            // Las esquinas, cuadradas; lo suave, con las puntas cortadas.
            let cut = if k.sharp != 0 { 0 } else { 1 };
            if !r.contains((x - 5, y - 5)) || !r.contains((x + 5, y + 5)) {
                continue;
            }
            let color = if self.side.knot == i as u32 { CHOSEN } else { POINT };
            for (size, color) in [(5, 0), (4, color)] {
                ui.canvas.fill(Rect::new(x - size + cut, y - size, 2 * (size - cut) + 1, 2 * size + 1), color);
                ui.canvas.fill(Rect::new(x - size, y - size + cut, 2 * size + 1, 2 * (size - cut) + 1), color);
            }
        }
    }
}
