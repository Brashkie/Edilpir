//! El panel de código: escribir los scripts, comprobarlos mientras se escribe y prepararlos
//! para jugar.
//!
//! El texto que se edita, los colores y las teclas son del núcleo
//! (`crates/kernels/native/code.zig`). Aquí se lleva a los objetos y al compilador.

use super::panels::{Act, Shell, Text};
use super::{Editor, Request};
use crate::script::{self, Fault, Source};
use edilpir_platform::{Font, Key, clipboard, rasterize_code, set_clipboard};
use edilpir_scene::{ObjectId, Shared, Tongue};
use edilpir_ui::{RawFont, Rect, Ui};
use std::collections::HashSet;
use std::ffi::c_void;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::mpsc::{Receiver, channel};
use std::time::Duration;

/// Lo que se espera sin escribir para comprobarlo.
const PAUSE: Duration = Duration::from_millis(500);
/// Si ya estaba compilado, está listo antes de esto y no hay que avisar de nada.
const AT_ONCE: Duration = Duration::from_millis(150);
/// Líneas escritas por los scripts que se enseñan.
const MOST_NOTES: usize = 5;

#[repr(C)]
struct Raw {
    _private: [u8; 0],
}

/// Una tecla para el texto. El orden es el del núcleo.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(u32)]
enum Move {
    Left,
    Right,
    Up,
    Down,
    Home,
    End,
    PageUp,
    PageDown,
    Back,
    Delete,
    Enter,
    Tab,
    Undo,
    Redo,
    All,
    Line,
}

#[repr(C)]
struct Mistake {
    line: u32,
    text: Text,
}

#[repr(C)]
struct Given {
    gap: i32,
    name: Text,
    tongue: u32,
    shared: u32,
    state: u32,
    focused: bool,
    faults: *const Mistake,
    fault_count: usize,
    notes: *const Text,
    note_count: usize,
}

#[allow(improper_ctypes)] // las estructuras son del núcleo
unsafe extern "C" {
    fn edilpir_code_open() -> *mut Raw;
    fn edilpir_code_close(code: *mut Raw);
    fn edilpir_code_load(code: *mut Raw, data: *const u8, len: usize);
    fn edilpir_code_text(code: *const Raw, out: *mut Text);
    fn edilpir_code_chosen(code: *const Raw, out: *mut Text);
    fn edilpir_code_press(code: *mut Raw, key: Move, ctrl: bool, shift: bool) -> bool;
    fn edilpir_code_type(code: *mut Raw, unit: u32);
    fn edilpir_code_paste(code: *mut Raw, data: *const u8, len: usize);
    fn edilpir_code_go(code: *mut Raw, line: u32);
    fn edilpir_code_wheel(code: *mut Raw, steps: f32, sideways: bool);
    fn edilpir_code_height(text: i32, gap: i32) -> i32;
    fn edilpir_code_panel(ui: *mut c_void, r: *const Rect, mono: *const RawFont, code: *mut Raw, given: *const Given, shell: *mut Shell, act: *mut Act);
}

/// El texto que se está escribiendo.
struct Page(*mut Raw);

impl Drop for Page {
    fn drop(&mut self) {
        // SAFETY: se cierra una vez.
        unsafe { edilpir_code_close(self.0) };
    }
}

impl Page {
    fn new() -> Page {
        // SAFETY: nunca devuelve nulo: sin memoria se para el programa.
        Page(unsafe { edilpir_code_open() })
    }

    fn load(&mut self, text: &str) {
        // SAFETY: el núcleo copia el texto.
        unsafe { edilpir_code_load(self.0, text.as_ptr(), text.len()) };
    }

    fn read(&self, chosen: bool) -> String {
        let mut out = Text::NONE;
        // SAFETY: lo devuelto vale hasta que el texto cambie, y se copia ya. Solo se guardan
        // letras enteras.
        unsafe {
            if chosen { edilpir_code_chosen(self.0, &mut out) } else { edilpir_code_text(self.0, &mut out) }
            out.stay().to_owned()
        }
    }

    fn press(&mut self, key: Move, ctrl: bool, shift: bool) -> bool {
        // SAFETY: es un texto vivo.
        unsafe { edilpir_code_press(self.0, key, ctrl, shift) }
    }

    fn paste(&mut self, text: &str) {
        // SAFETY: el núcleo copia el texto.
        unsafe { edilpir_code_paste(self.0, text.as_ptr(), text.len()) };
    }

    fn go(&mut self, line: u32) {
        // SAFETY: es un texto vivo.
        unsafe { edilpir_code_go(self.0, line) };
    }
}

type Checked = Result<(), Vec<Fault>>;
type Built = Result<PathBuf, Vec<Fault>>;

#[derive(Default)]
pub(super) struct Coder {
    pub open: bool,
    /// Se escribe en él.
    focused: bool,
    rect: Rect,
    page: Option<Page>,
    font: Font,
    /// De quién es lo que se ve, y lo último que se llevó a los objetos.
    shown: Option<ObjectId>,
    kept: Option<Source>,
    /// Lo escrito aún no está en los objetos.
    dirty: bool,
    /// Ya hay un paso de historial para lo que se escribe.
    stepped: bool,
    /// Crece con cada cambio: una comprobación vieja no vale.
    version: Arc<AtomicU64>,
    checking: Option<(u64, Receiver<Checked>)>,
    checked: bool,
    faults: Vec<Fault>,
    pub notes: Vec<String>,
    building: Option<(Vec<Source>, Receiver<Built>)>,
    /// Los que se pueden ejecutar: los escritos aquí y los que ha aceptado quien lo usa.
    trusted: HashSet<u64>,
    /// Ha dicho que no a los de este proyecto.
    pub refused: bool,
}

fn seal((tongue, text): &Source) -> u64 {
    script::mark(&[tongue.suffix(), text])
}

impl Coder {
    pub fn trusts(&self, sources: &[Source]) -> bool {
        sources.iter().all(|s| self.trusted.contains(&seal(s)))
    }

    pub fn trust(&mut self, sources: &[Source]) {
        self.trusted.extend(sources.iter().map(seal));
    }

    pub fn contains(&self, at: (i32, i32)) -> bool {
        self.open && self.rect.contains(at)
    }

    #[cfg(test)]
    pub fn is_building(&self) -> bool {
        self.building.is_some()
    }

    pub fn wheel(&mut self, steps: f32, sideways: bool) {
        if let Some(page) = &self.page {
            // SAFETY: es un texto vivo.
            unsafe { edilpir_code_wheel(page.0, steps, sideways) };
        }
    }

    /// Lo que está escrito ahora.
    fn source(&self) -> Option<Source> {
        Some((self.kept.as_ref()?.0, self.page.as_ref()?.read(false)))
    }
}

pub(super) fn height(text: usize, gap: i32) -> i32 {
    // SAFETY: solo hace cuentas.
    unsafe { edilpir_code_height(text as i32, gap) }
}

impl Editor {
    pub(super) fn is_coding(&self) -> bool {
        self.code.open && self.code.focused && self.code.shown.is_some() && !self.shell.is_open() && self.shell.naming().is_none() && !self.input.is_typing()
    }

    pub(super) fn toggle_code(&mut self) {
        if self.code.open {
            return self.close_code();
        }
        (self.strip.open, self.graph.open) = (false, false);
        self.strip.stop();
        (self.code.open, self.code.focused) = (true, true);
        self.sync_code();
        if self.code.shown.is_none() {
            self.message = "Elige un objeto y ponle un script en la página «Al jugar» de la derecha".into();
        }
    }

    pub(super) fn close_code(&mut self) {
        self.commit_code();
        // Fuera de la vista no gasta memoria.
        let code = &mut self.code;
        (code.open, code.focused, code.page, code.font) = (false, false, None, Font::default());
        (code.shown, code.kept) = (None, None);
        code.faults.clear();
    }

    /// Se abre otro proyecto.
    pub(super) fn forget_code(&mut self) {
        let (open, notes) = (self.code.open, Vec::new());
        self.code = Coder { open, notes, ..Coder::default() };
    }

    /// El teclado va al texto al pulsar en él, y a la escena al pulsar fuera.
    pub(super) fn focus_code(&mut self, at: (i32, i32)) {
        if self.code.open {
            self.code.focused = self.code.contains(at);
            if !self.code.focused {
                self.commit_code();
            }
        }
    }

    /// Pone un ejemplo en los elegidos y lo abre.
    pub fn write_script(&mut self, value: u32) {
        let tongue = Tongue::ALL[(value % 4) as usize % 3];
        let Some((name, text)) = script::EXAMPLES.get(value as usize / 4).and_then(|(name, all)| Some((name, all.iter().find(|e| e.0 == tongue)?.1))) else { return };
        let ids = self.document.selected();
        if ids.is_empty() {
            return;
        }
        self.commit_code();
        self.document.checkpoint();
        for o in self.document.scene.objects.iter_mut().filter(|o| ids.contains(&o.id)) {
            Shared::make_mut(o).set_script(Some((tongue, text)));
        }
        self.code.trust(&[(tongue, text.to_owned())]);
        self.message = format!("Script «{name}» puesto. F5 para verlo en marcha");
        if !self.code.open {
            self.toggle_code();
        }
        self.sync_code();
        self.code.focused = true;
    }

    pub(super) fn drop_script(&mut self) {
        let ids = self.document.selected();
        self.commit_code();
        self.document.checkpoint();
        for o in self.document.scene.objects.iter_mut().filter(|o| ids.contains(&o.id)) {
            Shared::make_mut(o).set_script(None);
        }
        self.close_code();
    }

    /// Enseña el script del objeto elegido, y recoge lo que haya cambiado en otra parte.
    fn sync_code(&mut self) {
        let id = self.document.selection().filter(|&id| self.document.scene.get(id).is_some_and(|o| o.script().is_some()));
        // Sin otro con script a la vista, sigue el de antes.
        let id = id.or(self.code.shown).filter(|&id| self.document.scene.get(id).is_some());
        if id != self.code.shown {
            self.commit_code();
        }
        let now: Option<Source> = id.and_then(|id| self.document.scene.get(id)?.script().map(|(t, s)| (t, s.to_owned())));
        if now.is_none() {
            (self.code.shown, self.code.kept, self.code.dirty) = (None, None, false);
            return;
        }
        let code = &mut self.code;
        if code.shown != id || (!code.dirty && code.kept != now) {
            let page = code.page.get_or_insert_with(Page::new);
            page.load(now.as_ref().map_or("", |n| &n.1));
            (code.shown, code.kept) = (id, now);
            (code.dirty, code.stepped, code.checked) = (false, false, false);
            code.faults.clear();
            code.version.fetch_add(1, Relaxed);
            code.checking = None;
        }
    }

    /// Lleva lo escrito a todos los objetos que tienen ese script.
    pub fn commit_code(&mut self) {
        if !std::mem::take(&mut self.code.dirty) {
            return;
        }
        let (Some(id), Some(old), Some(new)) = (self.code.shown, self.code.kept.clone(), self.code.source()) else { return };
        self.code.stepped &= self.code.focused;
        if old == new {
            return;
        }
        if !std::mem::replace(&mut self.code.stepped, true) {
            self.document.checkpoint();
        }
        let scene = &mut self.document.scene;
        let Some(first) = scene.get_mut(id) else { return };
        first.set_script(Some((new.0, &new.1)));
        let first = scene.objects.iter().find(|o| o.id == id).cloned();
        for o in scene.objects.iter_mut().filter(|o| o.id != id && o.script() == Some((old.0, &old.1))) {
            if let Some(first) = &first {
                Shared::make_mut(o).share_script(first);
            }
        }
        // Se ha escrito aquí, así que ya no hay que preguntar por él.
        self.code.trust(std::slice::from_ref(&new));
        self.code.kept = Some(new);
    }

    /// Lo escrito ha cambiado: se comprueba cuando se pare de escribir.
    fn code_changed(&mut self) {
        let Some(source) = self.code.source() else { return };
        let code = &mut self.code;
        (code.dirty, code.checked) = (true, false);
        let version = code.version.fetch_add(1, Relaxed) + 1;
        let (send, from) = channel();
        let (now, waker) = (code.version.clone(), self.physics.waker.clone());
        let work = move || {
            std::thread::sleep(PAUSE);
            if now.load(Relaxed) == version {
                let _ = send.send(script::check(&source));
                waker.inspect(|w| w());
            }
        };
        // Sin hilo solo falta la comprobación, que se hace igual al jugar.
        code.checking = std::thread::Builder::new().name("código".into()).spawn(work).ok().map(|_| (version, from));
    }

    pub(super) fn type_code(&mut self, letter: char) {
        if letter < ' ' || letter == '\u{7F}' {
            return;
        }
        if let Some(page) = &self.code.page {
            // SAFETY: es un texto vivo.
            unsafe { edilpir_code_type(page.0, letter as u32) };
            self.code_changed();
        }
    }

    /// Una tecla para el texto. Devuelve si era para él.
    pub(super) fn code_key(&mut self, key: Key, ctrl: bool, shift: bool) -> bool {
        if !self.is_coding() || matches!(key, Key::F2 | Key::F3 | Key::F4 | Key::F5 | Key::F12) {
            return false;
        }
        let Some(page) = &mut self.code.page else { return false };
        let key = match key {
            Key::Escape => {
                self.code.focused = false;
                self.commit_code();
                return true;
            }
            Key::Left => Move::Left,
            Key::Right => Move::Right,
            Key::Up => Move::Up,
            Key::Down => Move::Down,
            Key::Home => Move::Home,
            Key::End => Move::End,
            Key::PageUp => Move::PageUp,
            Key::PageDown => Move::PageDown,
            Key::Backspace => Move::Back,
            Key::Delete => Move::Delete,
            Key::Enter => Move::Enter,
            Key::Tab => Move::Tab,
            Key::Char('Z') if ctrl => if shift { Move::Redo } else { Move::Undo },
            Key::Char('Y') if ctrl => Move::Redo,
            Key::Char('A') if ctrl => Move::All,
            Key::Char('D') if ctrl => Move::Line,
            Key::Char(c @ ('C' | 'X')) if ctrl => {
                let chosen = page.read(true);
                if !chosen.is_empty() {
                    set_clipboard(&chosen);
                    if c == 'X' && page.press(Move::Delete, false, false) {
                        self.code_changed();
                    }
                }
                return true;
            }
            Key::Char('V') if ctrl => {
                if let Some(text) = clipboard() {
                    page.paste(&text);
                    self.code_changed();
                }
                return true;
            }
            // Guardar, abrir y lo demás sigue siendo del editor.
            Key::Char('S' | 'O' | 'N') if ctrl => return false,
            // Lo que se escribe llega como texto.
            _ => return true,
        };
        if page.press(key, ctrl, shift) {
            self.code_changed();
        }
        true
    }

    /// Compila los scripts y, en cuanto estén, empieza la partida.
    pub(super) fn prepare(&mut self, sources: Vec<Source>) {
        let (send, from) = channel();
        let (own, waker) = (sources.clone(), self.physics.waker.clone());
        let work = move || {
            let _ = send.send(script::build(&own, true));
            waker.inspect(|w| w());
        };
        if let Err(error) = std::thread::Builder::new().name("scripts".into()).spawn(work) {
            self.message = error.to_string();
            return;
        }
        match from.recv_timeout(AT_ONCE) {
            Ok(built) => self.built(sources, built),
            Err(_) => {
                self.message = "Preparando los scripts...".into();
                self.code.building = Some((sources, from));
            }
        }
    }

    fn built(&mut self, sources: Vec<Source>, built: Built) {
        match built {
            Ok(program) => {
                self.message.clear();
                self.begin_game(Some((program, sources)));
            }
            Err(faults) => self.show_faults(&sources, faults),
        }
    }

    /// Recoge lo que hayan terminado los hilos.
    pub(super) fn poll_code(&mut self) {
        if let Some((sources, from)) = self.code.building.take() {
            match from.try_recv() {
                Ok(built) => self.built(sources, built),
                Err(std::sync::mpsc::TryRecvError::Empty) => self.code.building = Some((sources, from)),
                Err(_) => {}
            }
        }
        let Some((version, from)) = &self.code.checking else { return };
        if *version != self.code.version.load(Relaxed) {
            return;
        }
        if let Ok(checked) = from.try_recv() {
            self.code.checking = None;
            self.code.checked = checked.is_ok();
            self.code.faults = checked.err().unwrap_or_default();
            // Una pausa es buen momento para llevarlo a la escena.
            self.commit_code();
            self.code.dirty = false;
        }
    }

    /// Abre el script que ha fallado en su línea, y lo cuenta.
    pub(super) fn show_faults(&mut self, sources: &[Source], faults: Vec<Fault>) {
        let Some(first) = faults.first().cloned() else { return };
        let place = if first.line > 0 { format!(", línea {}", first.line) } else { String::new() };
        let named = first.object.as_ref().map_or(String::new(), |o| format!(" de «{o}»"));
        let which = first.script.and_then(|i| sources.get(i));
        // Un fallo sin archivo dice al menos de quién es.
        let has = |o: &Shared| which.map_or_else(|| first.object.as_deref() == Some(&*o.name) && o.script().is_some(), |s| o.script() == Some((s.0, &s.1)));
        let id = self.document.scene.objects.iter().find(|o| has(o)).map(|o| o.id);
        self.message = if id.is_some() { format!("El script{named} ha fallado{place}: {}", first.text) } else { first.text.clone() };
        let Some(id) = id else { return };
        self.document.select(Some(id));
        if !self.code.open {
            self.toggle_code();
        }
        self.sync_code();
        self.code.faults = faults.into_iter().filter(|f| f.script == first.script).collect();
        self.code.checked = false;
        self.code.focused = true;
        if let Some(page) = self.code.page.as_mut().filter(|_| first.line > 0) {
            page.go(first.line);
        }
    }

    pub(super) fn draw_code(&mut self, ui: &mut Ui, r: Rect, gap: i32) -> Option<Request> {
        self.sync_code();
        self.code.rect = r;
        if self.code.font.height != ui.font.height {
            self.code.font = rasterize_code(ui.font.height);
        }
        let code = &self.code;
        let object = code.shown.and_then(|id| self.document.scene.get(id));
        let shared = object.map_or(0, |o| self.document.scene.objects.iter().filter(|x| x.id != o.id && x.has_script_of(o)).count());
        let faults: Vec<Mistake> = code.faults.iter().map(|f| Mistake { line: f.line, text: f.text.as_str().into() }).collect();
        let notes: Vec<Text> = code.notes.iter().rev().take(MOST_NOTES).rev().map(|n| n.as_str().into()).collect();
        let state = match () {
            _ if code.building.is_some() => 4,
            _ if !faults.is_empty() => 3,
            _ if code.checking.is_some() => 1,
            _ if code.checked => 2,
            _ => 0,
        };
        let given = Given {
            gap,
            name: object.map_or(Text::NONE, |o| Text::from(&*o.name)),
            tongue: code.kept.as_ref().map_or(0, |k| k.0 as u32),
            shared: shared as u32,
            state,
            focused: self.is_coding(),
            faults: faults.as_ptr(),
            fault_count: faults.len(),
            notes: notes.as_ptr(),
            note_count: notes.len(),
        };
        let page = self.code.page.get_or_insert_with(Page::new).0;
        let (shell, font) = (&mut self.shell, RawFont::new(&self.code.font));
        let mut act = Act::default();
        // SAFETY: las estructuras son las mismas en los dos lados, y los textos y la letra
        // viven hasta después de la llamada.
        ui.native(|ui| unsafe { edilpir_code_panel(ui, &r, &font, page, &given, shell, &mut act) });
        self.obey(act)
    }
}
