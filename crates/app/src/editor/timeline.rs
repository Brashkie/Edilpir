//! Línea de tiempo: reproducción, fotogramas clave y curvas.
//!
//! El panel es del núcleo (`crates/kernels/native/timeline.zig`): lo dibuja y dice qué
//! se ha hecho en él. Aquí se le da lo que enseña y se aplica al documento.
//!
//! Los objetos con claves están siempre donde dice su animación. Por eso, al
//! mover uno cambia o aparece la clave del fotograma actual.

use super::{Editor, Request};
use edilpir_platform::Font;
use edilpir_scene::{Clip, ClipKind, Curves, Ease, Object, ObjectId, Shared, Side, Sound, Timeline, Track};
use edilpir_ui::{Rect, Ui};
use std::collections::{BTreeSet, HashSet};
use std::f32::consts::TAU;
use std::ffi::c_void;
use std::time::{Duration, Instant};

/// Tamaños de las imágenes que se exportan, en el orden en que los nombra el núcleo.
const SIZES: [(usize, usize); 3] = [(1280, 720), (1920, 1080), (640, 360)];

const EASES: [Ease; 3] = [Ease::Smooth, Ease::Linear, Ease::Hold];

/// En lugar de un objeto, se escribe el texto del título elegido.
pub(super) const TITLE: ObjectId = ObjectId(u32::MAX - 1);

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
    held: [f32; 2],
}

/// La gráfica de las curvas.
#[derive(Default)]
#[repr(C)]
pub(super) struct Graph {
    pub open: bool,
    group: u32,
    /// Se ve el material o la luz, y no el movimiento.
    look: bool,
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
    /// Sonido elegido, contando desde 1.
    sound: u32,
    /// Lo elegido en el montaje, igual.
    pub clip: u32,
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
    /// Cámara, hueso, objeto, material, mundo o algo del montaje.
    kind: u32,
    both: bool,
    sounds: *const Sound,
    clips: *const Clip,
    writing: bool,
    words: *const u8,
    word_len: usize,
}

/// Lo que se puede cambiar de algo del montaje.
#[derive(Default)]
#[repr(C)]
struct Looks {
    start: u32,
    length: u32,
    blend: u32,
    skip: f32,
    rise: f32,
    fall: f32,
    opacity: f32,
    at: [f32; 2],
    size: f32,
    zoom: f32,
    key: f32,
    color: [f32; 3],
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
    sound: bool,
    mute: bool,
    split: bool,
    which_sound: u32,
    start: u32,
    volume: f32,
    skip: f32,
    keep: f32,
    rise: f32,
    fall: f32,
    look: bool,
    cut: bool,
    raise: bool,
    drop: bool,
    write: bool,
    /// Poner o quitar su clave, cambiar su paso o moverla.
    key: bool,
    step: bool,
    slide: bool,
    which_clip: u32,
    looks: Looks,
}

unsafe extern "C" {
    fn edilpir_timeline_height(text: i32, gap: i32, curves: bool, sounds: *const Sound, clips: *const Clip, chosen: bool, fps: u32) -> i32;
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
    pub(super) playing: Option<(Instant, u32)>,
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

/// `chosen`: hay algo elegido en el montaje.
pub(super) fn height(font: &Font, gap: i32, curves: bool, chosen: bool, timeline: &Timeline) -> i32 {
    let (sounds, clips) = (timeline.sounds.as_ptr(), timeline.clips.as_ptr());
    // SAFETY: solo hace cuentas, y las dos listas son tan largas como espera.
    unsafe { edilpir_timeline_height(font.height as i32, gap, curves, sounds, clips, chosen, timeline.fps) }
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
        let scene = &self.document.scene;
        if scene.is_animated() || scene.is_physical() || scene.timeline.has_sound() || scene.timeline.has_clips() || scene.timeline.has_moves() {
            self.strip.playing = Some((Instant::now(), self.now()));
            self.message.clear();
        } else {
            self.message = "Todavía no hay claves: elige un fotograma, coloca un objeto y pulsa I".into();
        }
    }

    /// Añade un sonido que empieza en el fotograma actual.
    pub fn add_sound(&mut self, path: &std::path::Path) {
        let start = self.now();
        let name = path.file_stem().map_or("Sonido".into(), |n| n.to_string_lossy().into_owned());
        let read = || {
            let data = std::fs::read(path).map_err(|e| e.to_string())?;
            Sound::new(&name, &edilpir_kernels::sound::read(&data)?, start)
        };
        self.document.checkpoint();
        match read().and_then(|sound| self.document.scene.add_sound(sound)) {
            Ok(at) => {
                (self.strip.open, self.graph.open) = (true, false);
                (self.strip.panel.sound, self.strip.panel.clip) = (at as u32 + 1, 0);
                self.message = format!("«{name}» empieza en el fotograma {start}. Arrástralo en la línea de tiempo");
            }
            Err(error) => {
                self.document.rollback();
                self.message = format!("{}: {error}", path.display());
            }
        }
    }

    /// Lo que se ve y se puede cambiar del montaje: solo con la animación a la vista, para
    /// que un vídeo no tape la escena mientras se trabaja en ella.
    pub(super) fn shows_montage(&self) -> bool {
        self.strip.open && self.document.scene.timeline.has_clips() && self.edit.is_none() && !self.is_shaping()
    }

    /// Si hay algo elegido en el montaje.
    pub(super) fn chosen_clip(&self) -> Option<usize> {
        let i = (self.strip.panel.clip as usize).checked_sub(1)?;
        self.document.scene.timeline.clips.get(i).filter(|c| !c.is_empty()).map(|_| i)
    }

    /// Pone en el montaje una imagen o un vídeo, que empieza en el fotograma actual.
    pub fn add_clip(&mut self, path: &std::path::Path) {
        let name = crate::file_name(path);
        let (start, t) = (self.now(), &self.document.scene.timeline);
        let (fps, length) = (t.fps, t.end.saturating_sub(start).saturating_add(1).min(t.fps * 4));
        let film = crate::is_film(path);
        let read = || {
            let data = std::fs::read(path).map_err(|e| e.to_string())?;
            if film {
                let (clip, reel) = Clip::film(&name, &data, start, fps)?;
                // Un sonido que no se entiende no impide ver el vídeo.
                let heard = reel.listen(&data).map(|heard| heard.and_then(|s| Sound::new(&name, &s, start)));
                Ok((clip, heard))
            } else {
                Clip::picture(&name, &data, start, length).map(|clip| (clip, None))
            }
        };
        match read() {
            Ok((clip, heard)) => {
                let end = clip.start + clip.length;
                self.place_clip(clip);
                let mute = heard.and_then(|s| s.and_then(|s| self.document.scene.add_sound(s)).err());
                if end > self.document.scene.timeline.end + 1 && film {
                    self.message = format!("«{name}» dura hasta el fotograma {end}: cambia «Final» si lo quieres entero");
                }
                if let Some(error) = mute {
                    self.message = format!("«{name}» se ha quedado mudo: {error}");
                }
            }
            Err(error) => self.message = format!("{}: {error}", path.display()),
        }
    }

    /// Lo pone encima de lo demás y lo deja elegido.
    fn place_clip(&mut self, clip: Clip) -> bool {
        self.document.checkpoint();
        let name = clip.name().to_owned();
        match self.document.scene.add_clip(clip) {
            Ok(at) => {
                (self.strip.open, self.graph.open) = (true, false);
                (self.strip.panel.clip, self.strip.panel.sound) = (at as u32 + 1, 0);
                self.message = format!("«{name}» está en el montaje. Muévelo o recórtalo en la línea de tiempo");
                true
            }
            Err(error) => {
                self.document.rollback();
                self.message = error;
                false
            }
        }
    }

    /// Un título que se escribe a continuación, o un color que tapa todo.
    pub(super) fn add_plain_clip(&mut self, title: bool) {
        let (start, t) = (self.now(), &self.document.scene.timeline);
        let length = t.fps * if title { 3 } else { 1 };
        if !title {
            self.place_clip(Clip::card([0.0; 3], start, length));
        } else if self.place_clip(Clip::title("Título", start, length)) {
            self.write_title("");
        }
    }

    fn write_title(&mut self, text: &str) {
        self.shell.name(Some((TITLE, text)));
        self.message = "Escribe el título y pulsa Intro".into();
    }

    /// Pone el texto escrito en el título elegido.
    pub(super) fn finish_title(&mut self, text: &str) {
        let Some(i) = self.chosen_clip() else { return };
        let clip = &self.document.scene.timeline.clips[i];
        if !text.is_empty() && clip.kind() == ClipKind::Title && clip.name() != text {
            self.document.checkpoint();
            self.document.scene.timeline.clips[i].rename(text);
        }
        self.message.clear();
    }

    /// Lo que suena desde un fotograma. Solo con ventana: las pruebas no hacen ruido.
    fn play_sound(&mut self, frame: u32) {
        self.player = None;
        self.heard = self.document.scene.timeline.sounds.clone();
        if self.physics.has_window() && self.document.scene.timeline.has_sound() {
            self.player = edilpir_platform::Player::start(self.document.scene.timeline.mixed(frame), edilpir_kernels::sound::RATE);
        }
    }

    /// Devuelve si se está reproduciendo.
    pub(super) fn advance_playback(&mut self) -> bool {
        let Some((since, from)) = self.strip.playing else {
            self.player = None;
            return false;
        };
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
                self.player = None;
                std::thread::sleep(Duration::from_millis(5));
                return true;
            }
            // Al empezar, al dar la vuelta y después de una espera.
            // Y si se cambia un sonido, al soltar el ratón.
            let changed = self.heard != self.document.scene.timeline.sounds && !self.editing;
            if self.player.is_none() || frame < self.now() || changed {
                self.play_sound(frame);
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
            let Timeline { camera, weather, .. } = &mut scene.timeline;
            if let Some((key, _)) = camera.ease_at(frame) {
                camera.set_ease(key, ease);
            }
            if let Some((key, _)) = weather.ease_at(frame) {
                weather.set_ease(key, ease);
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

    /// Mueve una clave de algo del montaje. Si caería sobre otra, no hace nada.
    fn shift_clip_key(&mut self, which: usize, from: u32, to: u32) -> bool {
        let keys = &self.document.scene.timeline.clips[which].keys;
        if !keys.has(from) || keys.has(to) {
            return false;
        }
        self.begin_change();
        self.document.scene.timeline.clips[which].keys.shift(from, to)
    }

    /// Si lo que manda tiene claves de movimiento, y si las tiene de material o de luz.
    fn curve_kinds(&self) -> (bool, bool) {
        let scene = &self.document.scene;
        match self.document.selection().map(|id| scene.get(id)) {
            None => (!scene.timeline.camera.is_empty(), !scene.timeline.weather.is_empty()),
            Some(Some(o)) if self.posed_bone().is_none() => (!o.motion.is_empty(), !o.tints.is_empty()),
            _ => (true, false),
        }
    }

    /// Si la gráfica enseña el material o la luz: porque se ha pedido o porque no hay más.
    fn sees_look(&self) -> bool {
        let (moves, look) = self.curve_kinds();
        look && (self.strip.panel.graph.look || !moves)
    }

    /// Lo que se ve en la gráfica: el hueso o el objeto elegido o, sin ninguno, la cámara; o
    /// el material de uno y la luz de la otra.
    pub(super) fn curve(&self) -> (Option<&dyn Curves>, *const c_void, u32) {
        let scene = &self.document.scene;
        if let Some(i) = self.chosen_clip() {
            let keys = &scene.timeline.clips[i].keys;
            return (Some(keys), raw(keys), 5);
        }
        let object = self.document.selection().map(|id| scene.get(id));
        if self.sees_look() {
            return match object.flatten() {
                Some(o) => (Some(&o.tints), raw(&o.tints), 3),
                None => (Some(&scene.timeline.weather), raw(&scene.timeline.weather), 4),
            };
        }
        match (object, self.posed_bone()) {
            (None, _) => (Some(&scene.timeline.camera), raw(&scene.timeline.camera), 0),
            (Some(Some(o)), Some(bone)) if let Some(b) = o.bones().get(bone) => (Some(&b.track), raw(&b.track), 1),
            (Some(Some(o)), None) => (Some(&o.motion), raw(&o.motion), 2),
            (_, bone) => (None, std::ptr::null(), if bone.is_some() { 1 } else { 2 }),
        }
    }

    fn change_curve(&mut self, change: impl FnOnce(&mut dyn Curves)) {
        self.begin_change();
        if let Some(i) = self.chosen_clip() {
            return change(&mut self.document.scene.timeline.clips[i].keys);
        }
        let (id, bone, look) = (self.document.selection(), self.posed_bone(), self.sees_look());
        let scene = &mut self.document.scene;
        match (id, bone) {
            (None, _) if look => change(&mut scene.timeline.weather),
            (Some(id), _) if look => {
                if let Some(object) = scene.get_mut(id) {
                    change(&mut object.tints);
                }
            }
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
        let words = self.shell.words.to_string();
        let (_, curve, kind) = self.curve();
        let (moves, look) = self.curve_kinds();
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
            both: moves && look && kind != 5,
            sounds: scene.timeline.sounds.as_ptr(),
            clips: scene.timeline.clips.as_ptr(),
            writing: self.shell.naming() == Some(TITLE),
            words: words.as_ptr(),
            word_len: words.len(),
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
        let which = act.which_clip as usize;
        if act.drop {
            self.document.checkpoint();
            self.document.scene.remove_clip(which);
            self.strip.panel.clip = 0;
            self.message = "Quitado del montaje".into();
        } else if act.raise {
            self.document.checkpoint();
            self.strip.panel.clip = self.document.scene.raise_clip(which) as u32 + 1;
        } else if act.cut {
            self.document.checkpoint();
            match self.document.scene.split_clip(which, self.now()) {
                Ok(at) => self.strip.panel.clip = at as u32 + 1,
                Err(error) => {
                    self.document.rollback();
                    self.message = format!("No se ha partido: {error}");
                }
            }
        } else if act.write {
            let text = self.document.scene.timeline.clips[which].name().to_owned();
            self.write_title(&text);
        } else if act.look {
            self.begin_change();
            let now = self.now();
            let (clip, l) = (&mut self.document.scene.timeline.clips[which], &act.looks);
            // Antes de moverlo: son los valores de donde estaba.
            let [r, g, b] = l.color;
            clip.set_look([l.opacity, l.at[0], l.at[1], l.size, l.key, r, g, b], now);
            // Al recortarlo por delante las claves se quedan donde estaban.
            if l.length == clip.length {
                clip.move_to(l.start);
            }
            (clip.start, clip.length, clip.blend) = (l.start, l.length, l.blend);
            (clip.skip, clip.rise, clip.fall, clip.zoom) = (l.skip, l.rise, l.fall, l.zoom);
        } else if act.key {
            self.document.checkpoint();
            let now = self.now();
            let clip = &mut self.document.scene.timeline.clips[which];
            let (at, look) = (clip.near(now), clip.look(now));
            // Sin la última se queda como estaba en ella.
            if clip.keys.has(at) {
                clip.keys.remove(at);
                if clip.keys.is_empty() {
                    clip.set_look(look, now);
                }
                self.message = "Clave quitada".into();
            } else {
                clip.keys.set(at, look);
                self.message = format!("Clave de «{}» en el fotograma {at}", clip.name());
            }
        } else if act.step {
            let now = self.now();
            self.document.checkpoint();
            let clip = &mut self.document.scene.timeline.clips[which];
            if let Some((at, _)) = clip.keys.ease_at(clip.near(now)) {
                clip.keys.set_ease(at, EASES[act.new_ease as usize]);
            }
        } else if act.slide && self.shift_clip_key(which, act.from, act.target) {
            self.strip.panel.grab.frame = act.target;
        }
        if act.mute {
            self.document.checkpoint();
            self.document.scene.timeline.sounds[act.which_sound as usize] = Sound::default();
            self.message = "Sonido quitado".into();
        } else if act.sound {
            self.begin_change();
            let sound = &mut self.document.scene.timeline.sounds[act.which_sound as usize];
            (sound.start, sound.volume) = (act.start, act.volume);
            (sound.skip, sound.keep, sound.rise, sound.fall) = (act.skip, act.keep, act.rise, act.fall);
        } else if act.split {
            self.document.checkpoint();
            match self.document.scene.split_sound(act.which_sound as usize, self.now()) {
                Ok(at) => self.strip.panel.sound = at as u32 + 1,
                Err(error) => {
                    self.document.rollback();
                    self.message = format!("No se ha partido: {error}");
                }
            }
        }
        if act.insert {
            self.insert_key();
        }
        if act.remove {
            self.remove_key();
        }
        if act.ease {
            self.set_ease(EASES[act.new_ease as usize]);
        }
        let mut frame = act.frame;
        let shifted = act.shift
            && match self.chosen_clip().filter(|_| act.graph) {
                Some(i) => self.shift_clip_key(i, act.from, act.target),
                None => self.shift_keys(act.camera, act.from, act.target),
            };
        if shifted {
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
