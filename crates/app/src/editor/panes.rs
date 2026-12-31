//! La vista repartida en cuatro: la principal y tres de frente a los ejes.
//!
//! El editor trabaja siempre con una, la activa: su cámara, su sitio y su imagen son
//! los campos `orbit`, `area`, `view`, `shown` y `flight` de `Editor`. Las demás
//! esperan aquí y se cambian por ella al pasar el ratón, así que ninguna herramienta
//! tiene que saber que hay varias.

use super::{Editor, Image, Instant, Orbit, Rect, Shown, Soft, panels, project};
use edilpir_math::Vec3;
use edilpir_raster::Camera;
use edilpir_ui::Ui;
use std::mem::swap;

/// Arriba a la derecha: la única que se gira, se anima y se renderiza.
pub(super) const MAIN: usize = 1;
/// Lo que se ve en cada sitio, de `panels::STANDPOINTS`: arriba, frente y derecha.
const SIDES: [(usize, usize); 3] = [(0, 4), (2, 0), (3, 2)];
/// Entre una vista y otra, en píxeles.
const GAP: i32 = 2;

/// Una vista que no es la activa.
struct Pane {
    place: usize,
    orbit: Orbit,
    area: Rect,
    view: Image,
    shown: Option<(Shown, f32)>,
    soft: Soft,
    flight: Option<(Instant, [f32; 6], [f32; 6])>,
}

pub(super) struct Panes {
    /// Vacío si solo hay una.
    others: Vec<Pane>,
    /// Sitio de la activa: por filas, de izquierda a derecha.
    active: usize,
    /// Todas juntas, en la ventana.
    pub whole: Rect,
}

impl Default for Panes {
    fn default() -> Self {
        Panes { others: Vec::new(), active: MAIN, whole: Rect::default() }
    }
}

impl Panes {
    pub fn is_split(&self) -> bool {
        !self.others.is_empty()
    }

    /// Si la activa es una de las que miran de frente a un eje.
    pub fn is_side(&self) -> bool {
        self.active != MAIN
    }

    /// Olvida lo dibujado, que retiene la escena que se dibujó.
    pub fn forget(&mut self) {
        self.others.iter_mut().for_each(|p| p.shown = None);
    }

    fn main(&self) -> Option<&Pane> {
        self.others.iter().find(|p| p.place == MAIN)
    }

    fn place(&self, at: usize) -> Rect {
        let r = self.whole;
        if !self.is_split() {
            return r;
        }
        let (w, h) = (((r.w - GAP) / 2).max(0), ((r.h - GAP) / 2).max(0));
        let far = |on: bool, start: i32, half: i32, all: i32| {
            // Lo que sobra de un tamaño impar es para la segunda.
            if on { (start + half + GAP, (all - half - GAP).max(0)) } else { (start, half) }
        };
        let ((x, w), (y, h)) = (far(at % 2 == 1, r.x, w, r.w), far(at / 2 == 1, r.y, h, r.h));
        Rect::new(x, y, w, h)
    }
}

impl Editor {
    /// La cámara de la vista principal.
    pub(super) fn main_orbit(&self) -> &Orbit {
        self.panes.main().map_or(&self.orbit, |p| &p.orbit)
    }

    pub(super) fn main_orbit_mut(&mut self) -> &mut Orbit {
        self.panes.others.iter_mut().find(|p| p.place == MAIN).map_or(&mut self.orbit, |p| &mut p.orbit)
    }

    pub(super) fn main_view(&self) -> &Image {
        self.panes.main().map_or(&self.view, |p| &p.view)
    }

    fn activate(&mut self, place: usize) {
        let Some(other) = self.panes.others.iter_mut().find(|p| p.place == place) else { return };
        swap(&mut self.panes.active, &mut other.place);
        swap(&mut self.orbit, &mut other.orbit);
        swap(&mut self.area, &mut other.area);
        swap(&mut self.view, &mut other.view);
        swap(&mut self.shown, &mut other.shown);
        swap(&mut self.soft, &mut other.soft);
        swap(&mut self.flight, &mut other.flight);
    }

    /// Hace algo con cada vista como si fuera la activa. Recibe si lo es de verdad.
    pub(super) fn in_each(&mut self, mut work: impl FnMut(&mut Editor, bool)) {
        let active = self.panes.active;
        let count = if self.panes.is_split() { 4 } else { 1 };
        for place in (0..4).filter(|&p| count == 4 || p == active) {
            self.activate(place);
            work(self, place == active);
        }
        self.activate(active);
    }

    /// Hace algo con la principal.
    pub(super) fn in_main(&mut self, work: impl FnOnce(&mut Editor)) {
        let active = self.panes.active;
        self.activate(MAIN);
        work(self);
        self.activate(active);
    }

    /// Activa la vista que hay en ese punto, salvo que algo a medias sea de otra.
    pub(super) fn enter(&mut self, at: (i32, i32)) {
        let busy = self.modal.is_some()
            || self.press.is_some()
            || self.knife.as_ref().is_some_and(|k| k.start.is_some())
            || self.is_stroking()
            || self.input.is_dragging()
            || self.shell.is_open();
        if busy || self.area.contains(at) {
            return;
        }
        if let Some(place) = self.panes.others.iter().find(|p| p.area.contains(at)).map(|p| p.place) {
            self.activate(place);
        }
    }

    pub(super) fn toggle_split(&mut self) {
        self.activate(MAIN);
        if self.panes.is_split() {
            self.panes.others.clear();
            return;
        }
        let new = |(place, side): (usize, usize)| Pane {
            place,
            orbit: self.orbit.facing(panels::STANDPOINTS[side]),
            area: Rect::default(),
            view: Image::default(),
            shown: None,
            soft: Soft::default(),
            flight: None,
        };
        self.panes.others = SIDES.map(new).into();
    }

    /// Encuadra lo mismo en todas, de golpe.
    pub(super) fn frame_all(&mut self, bounds: Option<(Vec3, Vec3)>) {
        self.in_each(|e, _| {
            e.flight = None;
            if e.panes.is_side() { e.orbit.focus(bounds) } else { e.orbit = Orbit::framing(bounds) }
        });
    }

    /// Reparte el sitio.
    pub(super) fn lay_out(&mut self, whole: Rect) {
        self.panes.whole = whole;
        self.area = self.panes.place(self.panes.active);
        for i in 0..self.panes.others.len() {
            self.panes.others[i].area = self.panes.place(self.panes.others[i].place);
        }
    }

    /// Lo que separa las vistas, y cuál es la activa.
    pub(super) fn draw_borders(&self, ui: &mut Ui) {
        if !self.panes.is_split() {
            return;
        }
        let (r, first) = (self.panes.whole, self.panes.place(0));
        ui.canvas.fill(Rect::new(first.x + first.w, r.y, GAP.min(r.w), r.h), edilpir_ui::window());
        ui.canvas.fill(Rect::new(r.x, first.y + first.h, r.w, GAP.min(r.h)), edilpir_ui::window());
        let a = self.area;
        if a.w < 2 || a.h < 2 {
            return;
        }
        for (x, y, w, h) in
            [(a.x, a.y, a.w, 1), (a.x, a.y + a.h - 1, a.w, 1), (a.x, a.y, 1, a.h), (a.x + a.w - 1, a.y, 1, a.h)]
        {
            ui.canvas.fill(Rect::new(x, y, w, h), edilpir_ui::accent());
        }
    }

    pub(super) fn draw_axis(&self, ui: &mut Ui, camera: &Camera, origin: Vec3, direction: Vec3, color: u32) {
        let reach = (origin - camera.eye).length() * camera.tan_half_fov;
        let r = self.area;
        let at = |s: f32| {
            let p = origin + direction * (reach * s);
            project(camera, p, r.w as f32, r.h as f32).map(|(x, y)| (x + r.x as f32, y + r.y as f32))
        };
        if let (Some(a), Some(b)) = (at(-1.0), at(1.0)) {
            ui.canvas.line_in(r, a, b, color);
        }
    }
}
