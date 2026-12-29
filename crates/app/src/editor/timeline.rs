//! Línea de tiempo: reproducción, fotogramas clave y curvas.
//!
//! El panel es del núcleo (`crates/kernels/native/timeline.zig`): lo dibuja y dice qué
//! se ha hecho en él. Aquí se le da lo que enseña y se aplica al documento.
//!
//! Los objetos con claves están siempre donde dice su animación. Por eso, al
//! mover uno cambia o aparece la clave del fotograma actual.

use super::{Editor, Request};
use edilpir_platform::Font;
use edilpir_scene::{Curves, Ease, Object, ObjectId, Shared, Side, Track};
use edilpir_ui::{Rect, Ui};
use std::collections::{BTreeSet, HashSet};
use std::f32::consts::TAU;
use std::ffi::c_void;
use std::time::{Duration, Instant};

/// Tamaños de las imágenes que se exportan, en el orden en que los nombra el núcleo.
const SIZES: [(usize, usize); 3] = [(1280, 720), (1920, 1080), (640, 360)];

/// Lo que se arrastra.
#[derive(Default)]
#[repr(C)]
struct Grab {
    what: u32,
    camera: bool,
    frame: u32,
    moving: bool,
    start: [i32; 2],
    offset: f32,
    side: u32,
}

/// La gráfica de las curvas.
#[derive(Default)]
#[repr(C)]
pub(super) struct Graph {
    pub open: bool,
    group: u32,
    /// Clave elegida: si hay, qué valor y en qué fotograma.
    chosen: bool,
    value: u32,
    frame: u32,
    grab: Grab,
    range: [f32; 2],
}

/// Estado del panel. Lo cambia el núcleo.
#[derive(Default)]
#[repr(C)]
pub(super) struct Panel {
    /// Pasos de rueda pendientes: de zoom y de desplazamiento.
    pub wheel: [f32; 2],
    /// Primer y último fotograma a la vista, si no se ven todos.
    zoomed: bool,
    view: [f32; 2],
    grab: Grab,
    pub size: u32,
    /// Por píxel, de las imágenes que se exportan.
    pub samples: u32,
    pub format: u32,
    pub graph: Graph,
}

/// Lo que enseña.
#[repr(C)]
struct Given {
    r: Rect,
    gap: i32,
    now: u32,
    end: u32,
    fps: u32,
    playing: bool,
    exporting: bool,
    camera_only: bool,
    ease: u32,
    name: *const u8,
    name_len: usize,
    keys: *const u32,
    key_count: usize,
    camera: *const c_void,
    curve: *const c_void,
    /// Cámara, hueso u objeto.
    kind: u32,
}

/// Lo que se ha hecho. Cada cosa vale si está su marca.
#[derive(Default)]
#[repr(C)]
struct Act {
    stop: bool,
    toggle: bool,
    send: bool,
    insert: bool,
    remove: bool,
    timing: bool,
    end: u32,
    fps: u32,
    go: bool,
    to: u32,
    ease: bool,
    new_ease: u32,
    shift: bool,
    camera: bool,
    from: u32,
    target: u32,
    graph: bool,
    set: bool,
    /// Un bit por lado de la clave.
    sides: u32,
    frame: u32,
    which: u32,
    value: f32,
    slope: f32,
}

unsafe extern "C" {
    fn edilpir_timeline_height(text: i32, gap: i32, curves: bool) -> i32;
    fn edilpir_timeline(ui: *mut c_void, panel: *mut Panel, given: *const Given, act: *mut Act);
    fn edilpir_playback(seconds: f64, from: u32, end: u32, fps: u32, wait: *mut f64) -> u32;
}

fn raw<const N: usize>(track: &Track<N>) -> *const c_void {
    std::ptr::from_ref(track).cast()
}

pub(super) struct Strip {
    pub open: bool,
    rect: Rect,
    /// Cuándo se empezó a reproducir y desde qué fotograma.
    playing: Option<(Instant, u32)>,
    pub panel: Panel,
}

impl Default for Strip {
    fn default() -> Self {
        let panel = Panel { samples: 32, ..Panel::default() };
        Strip { open: false, rect: Rect::default(), playing: None, panel }
    }
}

impl Strip {
    pub fn is_playing(&self) -> bool {
        self.playing.is_some()
    }

    pub fn stop(&mut self) {
        self.playing = None;
    }

    pub fn size(&self) -> (usize, usize) {
        SIZES[self.panel.size as usize % SIZES.len()]
    }

    pub fn contains(&self, at: (i32, i32)) -> bool {
        self.open && self.rect.contains(at)
    }
}

pub(super) fn height(font: &Font, gap: i32, curves: bool) -> i32 {
    // SAFETY: solo hace cuentas.
    unsafe { edilpir_timeline_height(font.height as i32, gap, curves) }
}

fn chosen<'a>(
    objects: &'a mut [Shared],
    ids: &'a HashSet<ObjectId>,
) -> impl Iterator<Item = &'a mut Object> {
    objects.iter_mut().filter(|o| ids.contains(&o.id)).map(Shared::make_mut)
}

impl Editor {
    pub(super) fn now(&self) -> u32 {
        self.document.frame() as u32
    }

    /// Pasa a un fotograma, con la cámara incluida si está animada.
    pub(super) fn go_to(&mut self, frame: u32) {
        self.document.set_frame(frame as f32);
        if let Some(values) = self.document.scene.timeline.camera.at(frame as f32) {
            self.main_orbit_mut().follow(values);
        }
    }

    pub(super) fn toggle_playback(&mut self) {
        (self.strip.open, self.graph.open) = (true, false);
        if self.strip.playing.take().is_some() {
            return;
        }
        if self.document.scene.is_animated() || self.document.scene.is_physical() {
            self.strip.playing = Some((Instant::now(), self.now()));
            self.message.clear();
        } else {
            self.message = "Todavía no hay claves: elige un fotograma, coloca un objeto y pulsa I".into();
        }
    }

    /// Devuelve si se está reproduciendo.
    pub(super) fn advance_playback(&mut self) -> bool {
        let Some((since, from)) = self.strip.playing else { return false };
        let t = &self.document.scene.timeline;
        let (end, fps, now) = (t.end, t.fps, self.now());
        let at = || {
            let mut wait = 0.0;
            // SAFETY: solo hace cuentas y escribe en `wait`.
            (unsafe { edilpir_playback(since.elapsed().as_secs_f64(), from, end, fps, &mut wait) }, wait)
        };
        let (mut frame, wait) = at();
        if frame == now {
            // Hasta el siguiente no hay nada nuevo que enseñar.
            std::thread::sleep(Duration::from_secs_f64(wait).min(Duration::from_millis(12)));
            frame = at().0;
        }
        if frame != self.now() {
            if !self.is_simulated(frame) {
                // Se espera a que se calcule, y el tiempo no corre mientras tanto.
                self.strip.playing = Some((Instant::now(), self.now()));
                std::thread::sleep(Duration::from_millis(5));
                return true;
            }
            self.go_to(frame);
        }
        true
    }

    /// Fija lo seleccionado donde está o, si no hay nada seleccionado, la cámara.
    pub(super) fn insert_key(&mut self) {
        let (ids, frame) = (self.document.selected(), self.now());
        let main = self.main_orbit().values();
        self.document.checkpoint();
        let scene = &mut self.document.scene;
        if ids.is_empty() {
            let mut values = main;
            if let Some(last) = scene.timeline.camera.at(frame as f32) {
                values[4] += ((last[4] - values[4]) / TAU).round() * TAU; // sin vueltas de más
            }
            scene.timeline.camera.set(frame, values);
            self.message = format!("Clave de la cámara en el fotograma {frame}");
        } else {
            let bones = self.skeleton.is_some();
            chosen(&mut scene.objects, &ids).for_each(|o| if bones { o.key_bones(frame) } else { o.set_key(frame) });
            self.message = format!("Clave en el fotograma {frame}");
        }
        (self.strip.open, self.graph.open) = (true, false);
    }

    fn remove_key(&mut self) {
        let (ids, frame) = (self.document.selected(), self.now());
        self.document.checkpoint();
        let scene = &mut self.document.scene;
        let removed = if ids.is_empty() {
            scene.timeline.camera.remove(frame) | scene.timeline.weather.remove(frame)
        } else {
            // Sin atajos: hay que quitarla de todos.
            chosen(&mut scene.objects, &ids).fold(false, |any, o| o.remove_key(frame) | any)
        };
        if removed {
            self.document.set_frame(frame as f32);
            self.message = "Clave quitada".into();
        } else {
            self.document.rollback();
            self.message = "No hay ninguna clave en este fotograma".into();
        }
    }

    /// Paso que sigue lo seleccionado en el fotograma actual.
    fn ease(&self) -> Option<Ease> {
        let scene = &self.document.scene;
        let frame = self.now();
        let found = match self.document.selection() {
            None => scene.timeline.camera.ease_at(frame).or_else(|| scene.timeline.weather.ease_at(frame)),
            Some(id) => scene.get(id)?.ease_at(frame),
        };
        found.map(|(_, ease)| ease)
    }

    fn set_ease(&mut self, ease: Ease) {
        let (ids, frame) = (self.document.selected(), self.now());
        self.document.checkpoint();
        let scene = &mut self.document.scene;
        if ids.is_empty() {
            let camera = &mut scene.timeline.camera;
            if let Some((key, _)) = camera.ease_at(frame) {
                camera.set_ease(key, ease);
            }
        } else {
            chosen(&mut scene.objects, &ids).for_each(|o| o.set_ease(frame, ease));
        }
        self.document.set_frame(frame as f32);
    }

    /// Mueve las claves que se ven en un fotograma. Si alguna caería sobre otra,
    /// no hace nada.
    pub(super) fn shift_keys(&mut self, camera: bool, from: u32, to: u32) -> bool {
        let ids = self.document.selected();
        let scene = &self.document.scene;
        let busy = if camera {
            scene.timeline.camera.has(to)
        } else if ids.is_empty() {
            scene.timeline.weather.has(to)
        } else {
            let mut objects = scene.objects.iter().filter(|o| ids.contains(&o.id));
            objects.any(|o| o.has_key(from) && o.has_key(to))
        };
        if busy {
            return false;
        }
        self.begin_change();
        let scene = &mut self.document.scene;
        if camera {
            scene.timeline.camera.shift(from, to);
            self.go_to(self.now());
        } else {
            if ids.is_empty() {
                scene.timeline.weather.shift(from, to);
            }
            chosen(&mut scene.objects, &ids).for_each(|o| o.shift_key(from, to));
            self.document.set_frame(self.document.frame());
        }
        true
    }

    /// Lo que se anima ahora: el hueso o el objeto elegido o, sin ninguno, la cámara.
    fn curve(&self) -> (Option<&dyn Curves>, *const c_void, u32) {
        let scene = &self.document.scene;
        let object = self.document.selection().map(|id| scene.get(id));
        match (object, self.posed_bone()) {
            (None, _) => (Some(&scene.timeline.camera), raw(&scene.timeline.camera), 0),
            (Some(Some(o)), Some(bone)) if let Some(b) = o.bones().get(bone) => (Some(&b.track), raw(&b.track), 1),
            (Some(Some(o)), None) => (Some(&o.motion), raw(&o.motion), 2),
            (_, bone) => (None, std::ptr::null(), if bone.is_some() { 1 } else { 2 }),
        }
    }

    fn change_curve(&mut self, change: impl FnOnce(&mut dyn Curves)) {
        self.begin_change();
        let (id, bone) = (self.document.selection(), self.posed_bone());
        let scene = &mut self.document.scene;
        match (id, bone) {
            (None, _) => change(&mut scene.timeline.camera),
            (Some(id), Some(bone)) => {
                if let Some(track) = scene.get_mut(id).and_then(|o| o.bone_track(bone)) {
                    change(track);
                }
            }
            (Some(id), None) => {
                if let Some(object) = scene.get_mut(id).filter(|o| !o.motion.is_empty()) {
                    change(&mut object.motion);
                }
            }
        }
        self.go_to(self.now());
    }

    pub(super) fn timeline(&mut self, ui: &mut Ui, r: Rect, gap: i32) -> Option<Request> {
        self.strip.rect = r;
        let ids = self.document.selected();
        let scene = &self.document.scene;
        let objects = scene.objects.iter().filter(|o| ids.contains(&o.id));
        let mut keys: BTreeSet<u32> = objects.flat_map(|o| o.key_frames()).collect();
        if ids.is_empty() {
            keys.extend(scene.timeline.weather.frames());
        }
        let keys: Vec<u32> = keys.into_iter().collect();
        let name = match (ids.len(), self.document.selection()) {
            (0, _) | (_, None) => "Cámara".into(),
            (1, Some(id)) => scene.get(id).map_or(String::new(), |o| o.name.to_string()),
            (n, _) => format!("{n} objetos"),
        };
        let (_, curve, kind) = self.curve();
        let given = Given {
            r,
            gap,
            now: self.now(),
            end: scene.timeline.end,
            fps: scene.timeline.fps,
            playing: self.strip.playing.is_some(),
            exporting: self.sequence.is_some(),
            camera_only: ids.is_empty(),
            ease: self.ease().map_or(u32::MAX, |e| e as u32),
            name: name.as_ptr(),
            name_len: name.len(),
            keys: keys.as_ptr(),
            key_count: keys.len(),
            camera: raw(&scene.timeline.camera),
            curve,
            kind,
        };
        let mut act = Act::default();
        let panel = &mut self.strip.panel;
        // SAFETY: las estructuras son las mismas en los dos lados. Las pistas son del
        // documento, que no cambia mientras tanto, y el núcleo solo las lee.
        ui.native(|ui| unsafe { edilpir_timeline(ui, panel, &given, &mut act) });
        self.apply(&act);
        act.send.then_some(Request::ExportSequence)
    }

    /// Aplica al documento lo que se ha hecho en el panel.
    fn apply(&mut self, act: &Act) {
        if act.toggle {
            self.toggle_playback();
        } else if act.stop {
            self.strip.stop();
        }
        if act.timing {
            self.begin_change();
            let timeline = &mut self.document.scene.timeline;
            (timeline.end, timeline.fps) = (act.end, act.fps);
            if self.now() > act.end {
                self.go_to(act.end);
            }
        }
        if act.go {
            self.go_to(act.to);
        }
        if act.insert {
            self.insert_key();
        }
        if act.remove {
            self.remove_key();
        }
        if act.ease {
            self.set_ease([Ease::Smooth, Ease::Linear, Ease::Hold][act.new_ease as usize]);
        }
        let mut frame = act.frame;
        if act.shift && self.shift_keys(act.camera, act.from, act.target) {
            let panel = &mut self.strip.panel;
            if act.graph {
                (panel.graph.frame, frame) = (act.target, act.target);
            } else {
                panel.grab.frame = act.target;
            }
        }
        let which = act.which as usize;
        if act.set && self.curve().0.is_some_and(|c| c.sample(frame as f32)[which] != act.value) {
            self.change_curve(|c| c.set_value(frame, which, act.value));
        }
        if act.sides != 0 {
            let sides = [Side::In, Side::Out].into_iter().filter(|&s| act.sides >> s as u32 & 1 != 0);
            let slope = Some(act.slope).filter(|s| s.is_finite());
            self.change_curve(|c| sides.for_each(|s| c.set_slope(frame, which, s, slope)));
        }
    }
}
