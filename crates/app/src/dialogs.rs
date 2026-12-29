//! Diálogos dibujados con la interfaz de Edilpir, para los sistemas que no los traen:
//! elegir un archivo, ponerle nombre a uno nuevo y preguntar.
//!
//! Cada uno recibe eventos y se dibuja encima de la última imagen del editor. No saben
//! nada de la ventana, así que se prueban en cualquier sistema.

use edilpir_platform::{Answer, Button, Event, FileKind, Font, Key, rasterize_font};
use edilpir_ui::{Canvas, Input, Rect, TEXT, Ui, text_width};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant};

const DIM: u32 = 0x969BA6;
const ACCENT: u32 = 0x3D7BD9;
const PANEL: u32 = 0x282A2F;
const BACK: u32 = 0x1D1F23;
const OUTLINE: u32 = 0x0F1012;
const HOVERED: u32 = 0x32353C;
const FOLDER: u32 = 0xD9A94E;

/// Un diálogo: mientras no dé resultado, sigue abierto.
pub trait Dialog {
    type Result;
    fn event(&mut self, event: &Event) -> Option<Self::Result>;
    /// `unit` es un píxel de una pantalla normal; `twice`, si lo pulsado es un doble clic.
    fn draw(&mut self, ui: &mut Ui, unit: f32, twice: bool) -> Option<Self::Result>;
}

/// Lo que comparten: el fondo, el ratón y la letra.
pub struct Host {
    background: (Vec<u32>, usize),
    frame: Vec<u32>,
    font: Font,
    input: Input,
    last: Option<(Instant, (i32, i32))>,
}

impl Host {
    /// Con la imagen que había, de `width` píxeles de ancho, oscurecida.
    pub fn new(frame: &[u32], width: usize) -> Host {
        let dark = frame.iter().map(|p| p >> 1 & 0x7F_7F7F).collect();
        Host { background: (dark, width.max(1)), frame: Vec::new(), font: Font::default(), input: Input::default(), last: None }
    }

    /// Devuelve lo que haya decidido el usuario.
    pub fn event<D: Dialog>(&mut self, dialog: &mut D, event: &Event) -> Option<D::Result> {
        match *event {
            Event::MouseMove { x, y, .. } => {
                let [a, b] = self.input.mouse;
                self.input.drag[0] += (x - a) as f32;
                self.input.drag[1] += (y - b) as f32;
                self.input.mouse = [x, y];
            }
            Event::MouseDown { button: Button::Left, x, y, .. } => {
                self.input.mouse = [x, y];
                self.input.pressed = true;
                let near = |(ax, ay): (i32, i32)| (ax - x).abs().max((ay - y).abs()) < 5;
                let again = |(time, at): (Instant, _)| time.elapsed() < Duration::from_millis(450) && near(at);
                self.input.twice = self.last.is_some_and(again);
                self.last = (!self.input.twice).then(|| (Instant::now(), (x, y)));
            }
            Event::MouseUp { button: Button::Left, x, y } => {
                self.input.mouse = [x, y];
                self.input.released = true;
            }
            _ => {}
        }
        dialog.event(event)
    }

    /// La imagen, y lo que se haya decidido al pulsar.
    pub fn draw<D: Dialog>(&mut self, dialog: &mut D, (w, h): (usize, usize), scale: f32) -> (&[u32], Option<D::Result>) {
        let height = (17.0 * scale).round() as usize;
        if self.font.height != height {
            self.font = rasterize_font(height);
        }
        self.frame.clear();
        self.frame.resize(w * h, BACK);
        let (old, wide) = &self.background;
        for (row, old) in self.frame.chunks_mut(w.max(1)).zip(old.chunks(*wide)) {
            let n = row.len().min(old.len());
            row[..n].copy_from_slice(&old[..n]);
        }
        let twice = self.input.twice && self.input.pressed;
        let mut ui = Ui::new(Canvas::new(&mut self.frame, w, h), &self.font, &mut self.input);
        let result = dialog.draw(&mut ui, scale, twice);
        self.input.end_frame();
        (&self.frame, result)
    }
}

/// Cuadro centrado, con su borde y su título. Devuelve lo de dentro.
fn window(ui: &mut Ui, (w, h): (i32, i32), title: &str, unit: f32) -> Rect {
    let px = |v: f32| (v * unit).round() as i32;
    let (sw, sh) = (ui.canvas.width() as i32, ui.canvas.height() as i32);
    let (w, h) = (w.min(sw - px(16.0)), h.min(sh - px(16.0)));
    let r = Rect::new((sw - w) / 2, (sh - h) / 2, w, h);
    ui.canvas.fill(Rect::new(r.x - 1, r.y - 1, w + 2, h + 2), OUTLINE);
    ui.canvas.fill(r, PANEL);
    let bar = Rect::new(r.x, r.y, w, px(32.0));
    ui.canvas.fill(bar, HOVERED);
    let pad = px(12.0);
    ui.label(Rect::new(r.x + pad, r.y, w - 2 * pad, bar.h), title, TEXT);
    Rect::new(r.x + pad, r.y + bar.h + pad, w - 2 * pad, h - bar.h - 2 * pad)
}

/// Botones de abajo a la derecha, el primero el más a la izquierda. El marcado es el que
/// se elige con Entrar. Devuelve el pulsado y dónde empiezan.
fn buttons(ui: &mut Ui, inside: Rect, names: &[&str], marked: usize, unit: f32) -> (Option<usize>, i32) {
    let px = |v: f32| (v * unit).round() as i32;
    let mut pressed = None;
    let mut x = inside.x + inside.w;
    for (i, name) in names.iter().enumerate().rev() {
        let w = (text_width(ui.font, name) + px(24.0)).max(px(88.0));
        x -= w;
        if ui.button(Rect::new(x, inside.y + inside.h - px(28.0), w, px(28.0)), name, i == marked) {
            pressed = Some(i);
        }
        x -= px(8.0);
    }
    (pressed, x)
}

/// Corta un texto en renglones de hasta `width`, por los espacios.
fn wrap(font: &Font, text: &str, width: i32) -> Vec<String> {
    let mut lines = vec![String::new()];
    for word in text.split_whitespace() {
        let line = lines.last_mut().unwrap();
        let longer = if line.is_empty() { word.into() } else { format!("{line} {word}") };
        if line.is_empty() || text_width(font, &longer) <= width {
            *line = longer;
        } else {
            lines.push(word.into());
        }
    }
    lines
}

// ------------------------------------------------------------------- preguntar

/// Pregunta con sí, no y cancelar.
pub struct Question {
    text: String,
}

impl Question {
    pub fn new(text: &str) -> Question {
        Question { text: text.into() }
    }

    fn boxed(ui: &mut Ui, title: &str, text: &str, names: &[&str], unit: f32) -> Option<usize> {
        let px = |v: f32| (v * unit).round() as i32;
        let lines = wrap(ui.font, text, px(420.0));
        let step = ui.font.height as i32 + px(4.0);
        let r = window(ui, (px(444.0), px(108.0) + step * lines.len() as i32), title, unit);
        for (i, line) in lines.iter().enumerate() {
            ui.label(Rect::new(r.x, r.y + step * i as i32, r.w, step), line, TEXT);
        }
        buttons(ui, r, names, 0, unit).0
    }
}

impl Dialog for Question {
    type Result = Answer;

    fn event(&mut self, event: &Event) -> Option<Answer> {
        match event {
            Event::Key(Key::Enter | Key::Char('S'), _) => Some(Answer::Yes),
            Event::Key(Key::Char('N'), _) => Some(Answer::No),
            Event::Key(Key::Escape, _) | Event::CloseRequested => Some(Answer::Cancel),
            _ => None,
        }
    }

    fn draw(&mut self, ui: &mut Ui, unit: f32, _twice: bool) -> Option<Answer> {
        let pressed = Question::boxed(ui, "Edilpir", &self.text, &["Sí", "No", "Cancelar"], unit)?;
        Some([Answer::Yes, Answer::No, Answer::Cancel][pressed])
    }
}

// ------------------------------------------------------------------- archivos

struct Entry {
    name: String,
    path: PathBuf,
    folder: bool,
    size: u64,
}

/// Elige un archivo que existe o el sitio y el nombre de uno nuevo.
pub struct Chooser {
    kind: FileKind,
    saving: bool,
    folder: PathBuf,
    entries: Vec<Entry>,
    places: Vec<(String, PathBuf)>,
    chosen: Option<usize>,
    /// Lo escrito: un nombre o una ruta.
    name: String,
    /// Primera fila que se ve y cuántas caben.
    first: usize,
    seen: usize,
    message: String,
    /// Archivo que se va a reemplazar si se confirma.
    replace: Option<PathBuf>,
}

/// Carpeta en la que se eligió el último archivo.
static LAST: Mutex<Option<PathBuf>> = Mutex::new(None);

/// Más largo que esto no lo admite ningún sistema de archivos.
const LONGEST: usize = 4096;

impl Chooser {
    /// Empieza en la carpeta de `near`, en la última usada o en la personal.
    pub fn new(kind: FileKind, saving: bool, near: Option<&Path>) -> Chooser {
        let last = LAST.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let own = near.and_then(Path::parent).map(Path::to_path_buf);
        let start = [last, own, home()].into_iter().flatten().find(|p| p.is_absolute() && p.is_dir());
        let mut c = Chooser {
            kind,
            saving,
            folder: PathBuf::new(),
            entries: Vec::new(),
            places: places(),
            chosen: None,
            name: String::new(),
            first: 0,
            seen: 1,
            message: String::new(),
            replace: None,
        };
        c.enter(start.unwrap_or_else(|| "/".into()));
        if saving {
            let name = near.and_then(Path::file_stem).map_or("sin título".into(), |n| n.to_string_lossy());
            c.name = format!("{name}.{}", kind.extensions[0]);
        }
        c
    }

    fn fits(&self, name: &str) -> bool {
        let extension = Path::new(name).extension().and_then(|e| e.to_str());
        extension.is_some_and(|e| self.kind.extensions.iter().any(|k| k.eq_ignore_ascii_case(e)))
    }

    /// Pasa a otra carpeta, si se puede leer.
    fn enter(&mut self, folder: PathBuf) {
        self.message.clear();
        let list = match std::fs::read_dir(&folder) {
            Ok(list) => list,
            Err(error) => {
                self.message = format!("No se puede abrir la carpeta: {error}");
                return;
            }
        };
        self.entries.clear();
        for entry in list.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            // El tipo viene con la lista; lo demás hay que pedirlo archivo a archivo, y en
            // una carpeta grande se nota.
            let Ok(kind) = entry.file_type() else { continue };
            if name.starts_with('.') || kind.is_file() && !self.fits(&name) {
                continue;
            }
            let path = entry.path();
            // Siguiendo los enlaces, que pueden llevar a una carpeta.
            let about = if kind.is_dir() { None } else { std::fs::metadata(&path).ok() };
            let folder = kind.is_dir() || about.as_ref().is_some_and(|a| a.is_dir());
            if folder || about.is_some() && self.fits(&name) {
                self.entries.push(Entry { name, path, folder, size: about.map_or(0, |a| a.len()) });
            }
        }
        self.entries.sort_by_cached_key(|e| (!e.folder, e.name.to_lowercase()));
        (self.folder, self.chosen, self.first) = (folder, None, 0);
        if !self.saving {
            self.name.clear();
        }
    }

    fn up(&mut self) {
        let Some(parent) = self.folder.parent().map(Path::to_path_buf) else { return };
        let from = std::mem::replace(&mut self.folder, PathBuf::new());
        self.enter(parent);
        if self.folder.as_os_str().is_empty() {
            self.folder = from;
        } else {
            // Se queda marcada la carpeta de la que se sale.
            self.choose(self.entries.iter().position(|e| e.path == from));
        }
    }

    /// Marca una fila y la deja a la vista.
    fn choose(&mut self, row: Option<usize>) {
        self.chosen = row;
        if let Some(row) = row {
            self.first = self.first.clamp((row + 1).saturating_sub(self.seen), row);
        }
    }

    fn pick(&mut self, row: usize) {
        self.choose(Some(row));
        let entry = &self.entries[row];
        if !entry.folder {
            self.name = entry.name.clone();
        } else if !self.saving {
            self.name.clear();
        }
    }

    fn step(&mut self, by: isize) {
        if let Some(last) = self.entries.len().checked_sub(1) {
            let next = self.chosen.map_or(if by > 0 { 0 } else { last }, |c| c.saturating_add_signed(by).min(last));
            self.pick(next);
        }
    }

    /// Lo escrito manda; si no hay nada, la fila marcada.
    fn accept(&mut self) -> Option<PathBuf> {
        let chosen = self.chosen.and_then(|c| self.entries.get(c));
        if let Some(entry) = chosen.filter(|e| e.folder) {
            let path = entry.path.clone();
            self.enter(path);
            return None;
        }
        let name = self.name.trim();
        if name.is_empty() {
            return None;
        }
        // La ruta de la fila es la exacta, aunque su nombre no se pueda escribir.
        let same = chosen.filter(|e| e.name == name).map(|e| e.path.clone());
        let mut path = same.unwrap_or_else(|| match (name.strip_prefix('~'), home()) {
            (Some(rest), Some(home)) if rest.is_empty() || rest.starts_with('/') => home.join(rest.trim_start_matches('/')),
            _ => self.folder.join(name),
        });
        if path.is_dir() {
            self.enter(path);
            self.name.clear();
            return None;
        }
        if !self.saving {
            if path.is_file() {
                return self.finish(path);
            }
            self.message = format!("No existe «{name}»");
            return None;
        }
        if !self.fits(name) {
            let mut whole = path.into_os_string();
            whole.push(".");
            whole.push(self.kind.extensions[0]);
            path = whole.into();
        }
        if path.parent().is_none_or(|p| !p.is_dir()) {
            self.message = "Esa carpeta no existe".into();
            return None;
        }
        if path.exists() {
            self.replace = Some(path);
            return None;
        }
        self.finish(path)
    }

    fn finish(&self, path: PathBuf) -> Option<PathBuf> {
        *LAST.lock().unwrap_or_else(|e| e.into_inner()) = path.parent().map(Path::to_path_buf);
        Some(path)
    }

    /// Al escribir marca lo primero que empieza igual.
    fn typed(&mut self) {
        self.message.clear();
        let start = self.name.to_lowercase();
        let found = self.entries.iter().position(|e| e.name.to_lowercase().starts_with(&start));
        self.choose(found.filter(|_| !self.saving && !start.is_empty()));
    }
}

/// `None` si se cancela.
impl Dialog for Chooser {
    type Result = Option<PathBuf>;

    fn event(&mut self, event: &Event) -> Option<Option<PathBuf>> {
        if self.replace.is_some() {
            match event {
                Event::Key(Key::Enter, _) => return self.replace.take().and_then(|p| self.finish(p)).map(Some),
                Event::Key(Key::Escape, _) | Event::CloseRequested => self.replace = None,
                _ => {}
            }
            return None;
        }
        match *event {
            Event::Key(Key::Escape, _) | Event::CloseRequested => return Some(None),
            Event::Key(Key::Enter, _) => return self.accept().map(Some),
            Event::Key(Key::Up | Key::Backspace, m) if m.ctrl => self.up(),
            Event::Key(Key::Up, _) => self.step(-1),
            Event::Key(Key::Down, _) => self.step(1),
            Event::Key(Key::Backspace, _) => {
                // Sin nada que borrar no hace nada: al dejarla pulsada cambiaría de carpeta.
                self.name.pop();
                self.typed();
            }
            Event::Text(letter) if !letter.is_control() && self.name.len() < LONGEST => {
                self.name.push(letter);
                self.typed();
            }
            Event::Wheel(steps, _) => {
                let most = self.entries.len().saturating_sub(self.seen);
                self.first = self.first.saturating_add_signed(-(steps * 3.0) as isize).min(most);
            }
            _ => {}
        }
        None
    }

    fn draw(&mut self, ui: &mut Ui, unit: f32, twice: bool) -> Option<Option<PathBuf>> {
        let px = |v: f32| (v * unit).round() as i32;
        // Con una pregunta encima, lo de debajo no ve el ratón.
        let covered = self.replace.is_some().then_some((ui.input.mouse, ui.input.pressed));
        if covered.is_some() {
            (ui.input.mouse, ui.input.pressed) = ([-1, -1], false);
        }
        let mut result = None;
        let title = format!("{}: {}", if self.saving { "Guardar" } else { "Abrir" }, self.kind.name);
        let r = window(ui, (px(780.0), px(540.0)), &title, unit);
        let (line, gap) = (px(26.0), px(8.0));

        if ui.button(Rect::new(r.x, r.y, px(64.0), line), "Subir", false) {
            self.up();
        }
        let path = self.folder.display().to_string();
        let room = Rect::new(r.x + px(64.0) + gap, r.y, r.w - px(64.0) - gap, line);
        ui.label(room, tail(ui.font, &path, room.w), DIM);

        let foot = 2 * line + 2 * gap + px(6.0);
        let body = Rect::new(r.x, r.y + line + gap, r.w, (r.h - line - gap - foot).max(line));
        let side = px(150.0).min(r.w / 3);
        let mut go = None;
        for (i, (name, path)) in self.places.iter().enumerate() {
            let place = Rect::new(body.x, body.y + (line + px(2.0)) * i as i32, side, line);
            if place.y + line <= body.y + body.h && ui.button(place, name, *path == self.folder) {
                go = Some(path.clone());
            }
        }

        let list = Rect::new(body.x + side + gap, body.y, body.w - side - gap, body.h);
        ui.canvas.fill(list, BACK);
        self.seen = (list.h / line).max(1) as usize;
        self.first = self.first.min(self.entries.len().saturating_sub(self.seen));
        if self.entries.is_empty() {
            ui.label(Rect::new(list.x + gap, list.y, list.w - gap, line), "No hay nada de este tipo aquí", DIM);
        }
        let mouse = ui.input.mouse();
        let mut pressed = None;
        for (row, entry) in self.entries.iter().enumerate().skip(self.first).take(self.seen) {
            let at = Rect::new(list.x, list.y + line * (row - self.first) as i32, list.w, line);
            if self.chosen == Some(row) {
                ui.canvas.fill(at, ACCENT);
            } else if at.contains(mouse) {
                ui.canvas.fill(at, HOVERED);
            }
            if at.contains(mouse) && ui.input.pressed {
                pressed = Some(row);
            }
            let icon = px(14.0);
            let (x, y) = (at.x + gap, at.y + (line - px(11.0)) / 2);
            if entry.folder {
                ui.canvas.fill(Rect::new(x, y, icon / 2, px(3.0)), FOLDER);
                ui.canvas.fill(Rect::new(x, y + px(2.0), icon, px(9.0)), FOLDER);
            }
            let size = if entry.folder { String::new() } else { human(entry.size) };
            let wide = text_width(ui.font, &size);
            let end = at.x + at.w - gap - wide;
            let quiet = if self.chosen == Some(row) { TEXT } else { DIM };
            ui.label(Rect::new(end, at.y, wide + gap, line), &size, quiet);
            let from = x + icon + gap;
            ui.label(Rect::new(from, at.y, end - gap - from, line), &entry.name, TEXT);
        }
        // Qué parte de la lista se ve.
        let (seen, all) = (self.seen as i32, self.entries.len() as i32);
        if all > seen {
            let tall = (list.h * seen / all).max(px(16.0));
            let y = list.y + (list.h - tall) * self.first as i32 / (all - seen);
            ui.canvas.fill(Rect::new(list.x + list.w - px(4.0), y, px(4.0), tall), DIM);
        }

        let field = Rect::new(r.x, body.y + body.h + gap, r.w, line);
        ui.canvas.fill(field, ACCENT);
        ui.canvas.fill(Rect::new(field.x + 1, field.y + 1, field.w - 2, field.h - 2), BACK);
        let inside = Rect::new(field.x + gap, field.y, field.w - 2 * gap, field.h);
        let shown = tail(ui.font, &self.name, inside.w);
        ui.label(inside, if shown.is_empty() { "Nombre del archivo" } else { shown }, if shown.is_empty() { DIM } else { TEXT });
        let caret = inside.x + text_width(ui.font, shown);
        ui.canvas.fill(Rect::new(caret, field.y + px(5.0), px(1.0).max(1), field.h - 2 * px(5.0)), TEXT);

        let accept = if self.saving { "Guardar" } else { "Abrir" };
        let (button, end) = buttons(ui, r, &[accept, "Cancelar"], 0, unit);
        let note = Rect::new(r.x, r.y + r.h - px(28.0), end - r.x, px(28.0));
        if self.message.is_empty() {
            let kinds: Vec<String> = self.kind.extensions.iter().map(|e| format!(".{e}")).collect();
            ui.label(note, &format!("Tipos: {}", kinds.join(" ")), DIM);
        } else {
            ui.label(note, &self.message, FOLDER);
        }
        if let Some((mouse, pressed)) = covered {
            (ui.input.mouse, ui.input.pressed) = (mouse, pressed);
            let name = self.replace.as_ref().and_then(|p| p.file_name()).unwrap_or_default().to_string_lossy();
            let text = format!("«{name}» ya existe. ¿Quieres reemplazarlo?");
            match Question::boxed(ui, "Reemplazar", &text, &["Reemplazar", "Volver"], unit) {
                Some(0) => return self.replace.take().and_then(|p| self.finish(p)).map(Some),
                Some(_) => self.replace = None,
                None => {}
            }
            return None;
        }

        if let Some(folder) = go {
            self.enter(folder);
        }
        if let Some(row) = pressed {
            self.pick(row);
            if twice {
                result = self.accept().map(Some);
            }
        }
        match button {
            Some(0) => self.accept().map(Some),
            Some(_) => Some(None),
            None => result,
        }
    }
}

/// El final de un texto, lo que quepa.
fn tail<'a>(font: &Font, text: &'a str, width: i32) -> &'a str {
    let mut left = width - 2;
    let mut start = text.len();
    for (i, c) in text.char_indices().rev() {
        left -= text_width(font, &text[i..i + c.len_utf8()]);
        if left < 0 {
            break;
        }
        start = i;
    }
    &text[start..]
}

fn human(size: u64) -> String {
    match size {
        0..1024 => format!("{size} B"),
        1024..1_048_576 => format!("{} KB", size / 1024),
        _ => format!("{:.1} MB", size as f64 / 1_048_576.0).replace('.', ","),
    }
}

fn home() -> Option<PathBuf> {
    let name = if cfg!(windows) { "USERPROFILE" } else { "HOME" };
    std::env::var_os(name).map(PathBuf::from).filter(|h| h.is_absolute())
}

/// Sitios a los que se va con un clic.
fn places() -> Vec<(String, PathBuf)> {
    let mut list = Vec::new();
    if let Some(home) = home() {
        // El escritorio apunta aquí cómo se llaman sus carpetas en cada idioma.
        let config = std::env::var_os("XDG_CONFIG_HOME").map_or(home.join(".config"), PathBuf::from);
        let text = std::fs::read_to_string(config.join("user-dirs.dirs")).unwrap_or_default();
        list.push(("Personal".into(), home.clone()));
        list.extend(own_folders(&text, &home));
    }
    list.push(("Equipo".into(), if cfg!(windows) { "C:\\" } else { "/" }.into()));
    list.retain(|(_, path)| path.is_dir());
    list
}

fn own_folders(text: &str, home: &Path) -> Vec<(String, PathBuf)> {
    let known = [
        ("Escritorio", "DESKTOP", "Desktop"),
        ("Documentos", "DOCUMENTS", "Documents"),
        ("Descargas", "DOWNLOAD", "Downloads"),
        ("Imágenes", "PICTURES", "Pictures"),
    ];
    let find = |key: &str| {
        let value = text.lines().find_map(|l| l.trim().strip_prefix(&format!("XDG_{key}_DIR="))?.trim().strip_prefix('"')?.strip_suffix('"'))?;
        Some(value.strip_prefix("$HOME").map_or(value.into(), |rest| home.join(rest.trim_start_matches('/'))))
    };
    let all = known.into_iter().map(|(name, key, usual)| (name.into(), find(key).unwrap_or_else(|| home.join(usual))));
    // Las que se han quitado apuntan a la personal.
    all.filter(|(_, path): &(String, PathBuf)| path != home).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_platform::Modifiers;

    const KIND: FileKind = FileKind { name: "Modelo", extensions: &["glb", "obj"] };

    /// Carpeta de prueba que se borra al acabar.
    struct Folder(PathBuf);

    impl Folder {
        fn new(name: &str) -> Folder {
            let path = std::env::temp_dir().join(format!("edilpir-{name}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&path);
            std::fs::create_dir_all(path.join("Zona")).unwrap();
            for (name, size) in [("b.glb", 2000), ("A.OBJ", 10), ("nota.txt", 3), (".oculto.glb", 3), ("Zona/dentro.obj", 1)] {
                std::fs::write(path.join(name), vec![0; size]).unwrap();
            }
            Folder(path)
        }

        fn chooser(&self, saving: bool) -> Chooser {
            let mut c = Chooser::new(KIND, saving, Some(&self.0.join("casa.edil")));
            c.enter(self.0.clone());
            c
        }
    }

    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn key<D: Dialog>(d: &mut D, key: Key) -> Option<D::Result> {
        d.event(&Event::Key(key, Modifiers::default()))
    }

    fn write(c: &mut Chooser, text: &str) {
        text.chars().for_each(|l| assert!(c.event(&Event::Text(l)).is_none()));
    }

    #[test]
    fn only_what_can_be_opened_is_listed() {
        let f = Folder::new("lista");
        let mut c = f.chooser(false);
        let names: Vec<&str> = c.entries.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names, ["Zona", "A.OBJ", "b.glb"]);
        // Bajar, entrar en la carpeta, elegir y volver.
        key(&mut c, Key::Down);
        assert_eq!(key(&mut c, Key::Enter), None);
        assert_eq!(c.folder, f.0.join("Zona"));
        key(&mut c, Key::Backspace);
        assert_eq!(c.folder, f.0.join("Zona"));
        c.event(&Event::Key(Key::Backspace, Modifiers { ctrl: true, shift: false }));
        assert_eq!((&c.folder, c.chosen), (&f.0, Some(0)));
        key(&mut c, Key::Down);
        key(&mut c, Key::Down);
        assert_eq!(key(&mut c, Key::Enter), Some(Some(f.0.join("b.glb"))));
        assert_eq!(key(&mut c, Key::Escape), Some(None));
    }

    #[test]
    fn a_name_or_a_path_can_be_written() {
        let f = Folder::new("nombre");
        let mut c = f.chooser(false);
        write(&mut c, "b.g");
        assert_eq!(c.chosen, Some(2));
        write(&mut c, "x");
        assert_eq!(key(&mut c, Key::Enter), None);
        assert_eq!(c.message, "No existe «b.gx»");
        c.name = f.0.join("Zona").display().to_string();
        assert_eq!(key(&mut c, Key::Enter), None);
        assert_eq!((c.folder.clone(), c.name.as_str()), (f.0.join("Zona"), ""));
        write(&mut c, "dentro.obj");
        assert_eq!(key(&mut c, Key::Enter), Some(Some(f.0.join("Zona/dentro.obj"))));
    }

    #[test]
    fn saving_adds_the_extension_and_asks_before_replacing() {
        let f = Folder::new("guardar");
        let mut c = f.chooser(true);
        assert_eq!(c.name, "casa.glb");
        c.name = "nueva.v2".into();
        assert_eq!(key(&mut c, Key::Enter), Some(Some(f.0.join("nueva.v2.glb"))));
        c.name = "b".into();
        assert_eq!(key(&mut c, Key::Enter), None);
        assert!(c.replace.is_some());
        key(&mut c, Key::Escape);
        assert!(c.replace.is_none());
        key(&mut c, Key::Enter);
        assert_eq!(key(&mut c, Key::Enter), Some(Some(f.0.join("b.glb"))));
        c.name = "no/hay/esto".into();
        assert_eq!(key(&mut c, Key::Enter), None);
        assert_eq!(c.message, "Esa carpeta no existe");
    }

    #[test]
    fn the_mouse_chooses_and_a_double_click_opens() {
        let f = Folder::new("raton");
        let mut c = f.chooser(false);
        let mut host = Host::new(&[0xFFFFFF; 40], 10);
        let none = Modifiers::default();
        edilpir_ui::watch();
        assert!(host.draw(&mut c, (900, 700), 1.0).1.is_none());
        // La fila de `b.glb`, buscando la que se marca.
        let press = |host: &mut Host, c: &mut Chooser, x, y| {
            host.event(c, &Event::MouseDown { button: Button::Left, x, y, modifiers: none });
            host.draw(c, (900, 700), 1.0).1
        };
        let y = (100..600).step_by(9).find(|&y| {
            press(&mut host, &mut c, 500, y);
            c.chosen == Some(2)
        });
        assert_eq!(c.name, "b.glb");
        assert_eq!(press(&mut host, &mut c, 500, y.unwrap()), Some(Some(f.0.join("b.glb"))));
        let cancel = edilpir_ui::spot("Cancelar", 0).unwrap();
        assert_eq!(press(&mut host, &mut c, cancel.x + 5, cancel.y + 5), Some(None));
        // En cualquier tamaño, también uno en el que no cabe.
        for size in [(1, 1), (60, 40), (300, 90), (3000, 1500)] {
            for scale in [1.0, 3.0] {
                assert_eq!(host.draw(&mut c, size, scale).0.len(), size.0 * size.1);
                host.draw(&mut Question::new("¿Sí?"), size, scale);
            }
        }
    }

    #[test]
    fn questions_are_answered_with_keys_and_buttons() {
        let mut q = Question::new("Hay cambios sin guardar. ¿Quieres guardarlos?");
        assert_eq!(key(&mut q, Key::Enter), Some(Answer::Yes));
        assert_eq!(key(&mut q, Key::Char('N')), Some(Answer::No));
        assert_eq!(q.event(&Event::CloseRequested), Some(Answer::Cancel));
        let mut host = Host::new(&[], 0);
        edilpir_ui::watch();
        host.draw(&mut q, (800, 600), 1.0);
        let no = edilpir_ui::spot("No", 0).unwrap();
        let down = Event::MouseDown { button: Button::Left, x: no.x + 3, y: no.y + 3, modifiers: Modifiers::default() };
        assert!(host.event(&mut q, &down).is_none());
        assert_eq!(host.draw(&mut q, (800, 600), 1.0).1, Some(Answer::No));
    }

    #[test]
    fn the_desktop_says_where_its_folders_are() {
        let text = "# nota\nXDG_DOWNLOAD_DIR=\"$HOME/Bajadas\"\nXDG_DESKTOP_DIR=\"$HOME/\"\nXDG_PICTURES_DIR=\"/fotos\"\n";
        let list = own_folders(text, Path::new("/casa"));
        let wanted = [("Documentos", "/casa/Documents"), ("Descargas", "/casa/Bajadas"), ("Imágenes", "/fotos")];
        assert_eq!(list, wanted.map(|(n, p)| (n.to_string(), PathBuf::from(p))));
        assert_eq!((human(3), human(2048), human(3 << 19)), ("3 B".into(), "2 KB".into(), "1,5 MB".into()));
    }
}
