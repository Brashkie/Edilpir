//! Ventana para Linux y los demás sistemas con X11. Habla el protocolo directamente, sin
//! ninguna biblioteca: es una conversación de mensajes de tamaño conocido por un
//! conector. Con Wayland funciona a través de XWayland, que casi todos llevan.
//!
//! Un hilo solo escucha al servidor y deja lo que llega en una cola, donde también avisan
//! los demás hilos. El de la ventana duerme en esa cola.

mod keys;
mod wire;

use crate::{Button, Event, Font, Glyph, Modifiers, Pointer};
use keys::{Keyboard, Typed};
use std::cell::{Cell, RefCell};
use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::sync::mpsc::{Receiver, Sender, channel};
use wire::{Out, Packet, Setup};

/// Lo que llega a la cola.
enum News {
    Packet(Packet),
    /// Otro hilo pide dibujar.
    Wake,
    /// El servidor ha cerrado.
    Lost,
}

/// Nombres que el servidor cambia por números.
struct Atoms {
    protocols: u32,
    delete: u32,
    net_name: u32,
    utf8: u32,
    aware: u32,
    enter: u32,
    position: u32,
    status: u32,
    drop: u32,
    finished: u32,
    selection: u32,
    copy: u32,
    uris: u32,
    landing: u32,
}

pub struct Window {
    out: RefCell<Out>,
    setup: Setup,
    news: Receiver<News>,
    sender: Sender<News>,
    /// Llegado mientras se esperaba una respuesta.
    later: RefCell<VecDeque<Packet>>,
    id: u32,
    context: u32,
    /// Uno por forma del puntero.
    pointers: [u32; 5],
    /// Desde dónde se mide lo que se mueve el ratón con el puntero escondido.
    last: Cell<(i32, i32)>,
    pointer: Cell<Pointer>,
    title: RefCell<String>,
    atoms: Atoms,
    keyboard: RefCell<Keyboard>,
    scale: f32,
    size: Cell<(usize, usize)>,
    dirty: Cell<bool>,
    open: Cell<bool>,
    /// Eventos que salen de un solo mensaje.
    ready: RefCell<VecDeque<Event>>,
    /// Ventana de la que viene lo que se arrastra.
    dragged: Cell<u32>,
}

const CLOSED: &str = "el servidor gráfico ha cerrado la conexión";

impl Window {
    fn open(title: &str, width: i32, height: i32) -> Result<Window, String> {
        let ((stream, mut input), setup) = wire::connect(std::env::var("DISPLAY").ok())?;
        Window::with(stream, move || Packet::read(&mut input), setup, title, width, height)
    }

    fn with(
        stream: Box<dyn std::io::Write>,
        mut read: impl FnMut() -> Option<Packet> + Send + 'static,
        setup: Setup,
        title: &str,
        width: i32,
        height: i32,
    ) -> Result<Window, String> {
        let (sender, news) = channel();
        let own = sender.clone();
        std::thread::Builder::new()
            .name("x11".into())
            .spawn(move || {
                while let Some(packet) = read() {
                    if own.send(News::Packet(packet)).is_err() {
                        return;
                    }
                }
                let _ = own.send(News::Lost);
            })
            .map_err(|e| e.to_string())?;
        let mut out = Out::new(stream, setup.first_id);
        let id = out.id();
        let context = out.id();
        let zero = Atoms {
            protocols: 0,
            delete: 0,
            net_name: 0,
            utf8: 0,
            aware: 0,
            enter: 0,
            position: 0,
            status: 0,
            drop: 0,
            finished: 0,
            selection: 0,
            copy: 0,
            uris: 0,
            landing: 0,
        };
        let mut window = Window {
            out: RefCell::new(out),
            setup,
            news,
            sender,
            later: RefCell::default(),
            id,
            context,
            pointers: [0; 5],
            last: Cell::default(),
            pointer: Cell::default(),
            title: RefCell::default(),
            atoms: zero,
            keyboard: RefCell::default(),
            scale: 1.0,
            size: Cell::new((width.max(1) as usize, height.max(1) as usize)),
            dirty: Cell::new(true),
            open: Cell::new(true),
            ready: RefCell::default(),
            dragged: Cell::new(0),
        };
        window.start(title)?;
        Ok(window)
    }

    fn start(&mut self, title: &str) -> Result<(), String> {
        let atom = |name| self.atom(name);
        self.atoms = Atoms {
            protocols: atom("WM_PROTOCOLS")?,
            delete: atom("WM_DELETE_WINDOW")?,
            net_name: atom("_NET_WM_NAME")?,
            utf8: atom("UTF8_STRING")?,
            aware: atom("XdndAware")?,
            enter: atom("XdndEnter")?,
            position: atom("XdndPosition")?,
            status: atom("XdndStatus")?,
            drop: atom("XdndDrop")?,
            finished: atom("XdndFinished")?,
            selection: atom("XdndSelection")?,
            copy: atom("XdndActionCopy")?,
            uris: atom("text/uri-list")?,
            landing: atom("EDILPIR_DROP")?,
        };
        self.learn_keyboard()?;
        // La escala la fija el escritorio en un texto que cuelga de la pantalla.
        let resources = self.property(self.setup.root, wire::RESOURCE_MANAGER, false)?;
        self.scale = scale(&String::from_utf8_lossy(&resources));

        let (w, h) = self.size.get();
        let bigger = |v: usize| ((v as f32 * self.scale) as usize).clamp(1, 16384);
        // Que quepa en la pantalla, con sitio para barras y bordes.
        let (sw, sh) = self.setup.screen;
        let (w, h) = (bigger(w).min(sw * 95 / 100).max(1), bigger(h).min(sh * 88 / 100).max(1));
        self.size.set((w, h));
        let mut out = self.out.borrow_mut();
        let colormap = out.id();
        out.create_colormap(colormap, self.setup.root, self.setup.visual);
        out.create_window(self.id, &self.setup, colormap, (w, h));
        out.create_context(self.context, self.id);
        // La letra de los punteros viene con todos los servidores.
        let font = out.id();
        out.open_font(font, "cursor");
        // Flecha, a los lados, arriba y abajo, y texto.
        for (pointer, shape) in self.pointers.iter_mut().zip([68, 108, 116, 152]) {
            *pointer = out.id();
            out.create_pointer(*pointer, font, shape);
        }
        self.pointers[4] = out.id();
        out.create_empty_pointer(self.pointers[4], self.id);
        out.set_pointer(self.id, self.pointers[0]);
        let words = |list: &[u32]| list.iter().flat_map(|v| v.to_le_bytes()).collect::<Vec<u8>>();
        out.set_property(self.id, self.atoms.protocols, wire::ATOM, 32, &words(&[self.atoms.delete]));
        out.set_property(self.id, self.atoms.aware, wire::ATOM, 32, &words(&[5]));
        out.set_property(self.id, wire::WM_CLASS, wire::STRING, 8, b"edilpir\0Edilpir\0");
        out.map(self.id);
        drop(out);
        self.set_title(title);
        self.flush();
        Ok(())
    }

    fn flush(&self) {
        // Si falla, el hilo que escucha también lo nota y avisa.
        let _ = self.out.borrow_mut().flush();
    }

    /// Lo siguiente que llega, durmiendo hasta entonces.
    fn wait(&self) -> Result<News, String> {
        self.news.recv().map_err(|_| CLOSED.to_string())
    }

    /// Envía lo pendiente y espera la respuesta a la última petición. Los eventos que
    /// lleguen antes se guardan en orden.
    fn reply(&self) -> Result<Packet, String> {
        self.flush();
        let number = self.out.borrow().sent();
        loop {
            match self.wait()? {
                News::Packet(p) if p.is_answer() => {
                    if p.number() == number {
                        return if p.is_error() { Err(p.failure()) } else { Ok(p) };
                    }
                }
                News::Packet(p) => self.later.borrow_mut().push_back(p),
                News::Wake => self.dirty.set(true),
                News::Lost => {
                    let _ = self.sender.send(News::Lost);
                    return Err(CLOSED.into());
                }
            }
        }
    }

    fn atom(&self, name: &str) -> Result<u32, String> {
        self.out.borrow_mut().intern(name);
        Ok(self.reply()?.long(8))
    }

    /// Contenido de una propiedad, hasta 4 MB. Con `take`, la borra.
    fn property(&self, window: u32, name: u32, take: bool) -> Result<Vec<u8>, String> {
        self.out.borrow_mut().get_property(window, name, take);
        let reply = self.reply()?;
        let unit = reply.byte(1) as usize / 8;
        let size = reply.long(16) as usize * unit;
        Ok(reply.extra().get(..size).unwrap_or_default().to_vec())
    }

    fn learn_keyboard(&self) -> Result<(), String> {
        let (low, high) = self.setup.keycodes;
        self.out.borrow_mut().get_keyboard(low, high - low + 1);
        let reply = self.reply()?;
        let symbols = reply.extra().as_chunks::<4>().0.iter().map(|b| u32::from_le_bytes(*b)).collect();
        self.keyboard.borrow_mut().learn(low, reply.byte(1) as usize, symbols);
        Ok(())
    }

    // ------------------------------------------------------- lo que usa el programa

    /// Tamaño en píxeles de la zona de dibujo.
    pub fn size(&self) -> (usize, usize) {
        self.size.get()
    }

    /// Varias peticiones seguidas producen un solo `Event::Redraw`.
    pub fn request_redraw(&self) {
        self.dirty.set(true);
    }

    /// Como `request_redraw`, pero se puede llamar desde cualquier hilo.
    pub fn waker(&self) -> impl Fn() + Send + Sync + use<> {
        let sender = std::sync::Mutex::new(self.sender.clone());
        move || {
            // Si la ventana ya no existe, no hay a quién avisar.
            let _ = sender.lock().unwrap_or_else(|e| e.into_inner()).send(News::Wake);
        }
    }

    pub fn set_title(&self, title: &str) {
        if self.title.replace(title.into()) == title {
            return;
        }
        let latin: Vec<u8> = title.chars().map(|c| u8::try_from(c).unwrap_or(b'?')).collect();
        let mut out = self.out.borrow_mut();
        out.set_property(self.id, wire::WM_NAME, wire::STRING, 8, &latin);
        out.set_property(self.id, self.atoms.net_name, self.atoms.utf8, 8, title.as_bytes());
    }

    pub fn set_pointer(&self, pointer: Pointer) {
        if self.pointer.replace(pointer) != pointer {
            let shape = match pointer {
                Pointer::Arrow => 0,
                Pointer::Wide => 1,
                Pointer::Tall => 2,
                Pointer::Text => 3,
                Pointer::Hidden => 4,
            };
            if pointer == Pointer::Hidden {
                self.recenter();
            }
            self.out.borrow_mut().set_pointer(self.id, self.pointers[shape]);
        }
    }

    fn middle(&self) -> (i32, i32) {
        let (w, h) = self.size.get();
        (w as i32 / 2, h as i32 / 2)
    }

    fn recenter(&self) {
        let (x, y) = self.middle();
        self.out.borrow_mut().move_pointer(self.id, x, y);
    }

    /// Lo que se ha movido el ratón hasta un sitio, con el puntero escondido.
    fn turn(&self, at: (i32, i32)) -> Option<(i32, i32)> {
        let last = self.last.replace(at);
        let middle = self.middle();
        if at == middle {
            // Es donde lo deja `recenter`.
            return None;
        }
        // Solo al alejarse, para no llenar el servidor de peticiones.
        if (at.0 - middle.0).abs() > middle.0 / 2 || (at.1 - middle.1).abs() > middle.1 / 2 {
            self.recenter();
        }
        Some((at.0 - last.0, at.1 - last.1))
    }

    /// Cierra la ventana, lo que termina `run`.
    pub fn close(&self) {
        self.open.set(false);
        self.out.borrow_mut().destroy(self.id);
        self.flush();
    }

    /// Escala de pantalla: 1 a 96 ppp.
    pub fn scale(&self) -> f32 {
        self.scale
    }

    /// Muestra una imagen `0x00RRGGBB`, fila superior primero.
    pub fn present(&self, pixels: &[u32], width: usize, height: usize) {
        assert_eq!(pixels.len(), width * height);
        if pixels.is_empty() || !self.open.get() {
            return;
        }
        self.out.borrow_mut().put_image(self.id, self.context, &self.setup, pixels, width);
        self.flush();
    }

    /// El siguiente evento, durmiendo hasta que lo haya. `Redraw` solo sale cuando no
    /// queda nada más por atender. `None` si se ha cerrado la ventana.
    pub fn next_event(&self) -> Result<Option<Event>, String> {
        loop {
            if !self.open.get() {
                return Ok(None);
            }
            // Todo lo que haya llegado ya, para juntar los movimientos del ratón.
            loop {
                let early = self.later.borrow_mut().pop_front();
                match early.map(News::Packet).or_else(|| self.news.try_recv().ok()) {
                    Some(news) => self.attend(news)?,
                    None => break,
                }
            }
            if let Some(event) = self.ready.borrow_mut().pop_front() {
                return Ok(Some(event));
            }
            if self.dirty.replace(false) {
                return Ok(Some(Event::Redraw));
            }
            self.flush();
            let news = self.wait()?;
            self.attend(news)?;
        }
    }

    fn attend(&self, news: News) -> Result<(), String> {
        match news {
            News::Packet(packet) => self.understand(&packet),
            News::Wake => {
                self.dirty.set(true);
                Ok(())
            }
            News::Lost => Err(CLOSED.into()),
        }
    }

    /// Pasa a `ready` lo que significa un mensaje.
    fn understand(&self, p: &Packet) -> Result<(), String> {
        let mut ready = self.ready.borrow_mut();
        let state = p.short(28);
        let modifiers = Modifiers { ctrl: state & keys::CONTROL != 0, shift: state & keys::SHIFT != 0 };
        let (x, y) = (p.short(24) as i16 as i32, p.short(26) as i16 as i32);
        match p.kind() {
            wire::KEY_PRESS => {
                let Typed { key, letter } = self.keyboard.borrow_mut().press(p.byte(1), state);
                ready.extend(key.map(|key| Event::Key(key, modifiers)));
                ready.extend(letter.map(Event::Text));
            }
            kind @ (wire::BUTTON_PRESS | wire::BUTTON_RELEASE) => {
                let button = match p.byte(1) {
                    1 => Button::Left,
                    2 => Button::Middle,
                    3 => Button::Right,
                    // La rueda son dos botones más; cada paso, una pulsación.
                    wheel @ (4 | 5) => {
                        if kind == wire::BUTTON_PRESS {
                            ready.push_back(Event::Wheel(if wheel == 4 { 1.0 } else { -1.0 }, modifiers));
                        }
                        return Ok(());
                    }
                    _ => return Ok(()),
                };
                ready.push_back(match kind {
                    wire::BUTTON_PRESS => Event::MouseDown { button, x, y, modifiers },
                    _ => Event::MouseUp { button, x, y },
                });
            }
            wire::KEY_RELEASE => ready.extend(self.keyboard.borrow_mut().release(p.byte(1), state).map(Event::KeyUp)),
            wire::FOCUS_OUT => ready.push_back(Event::Blur),
            wire::MOTION if self.pointer.get() == Pointer::Hidden => {
                if let Some((mut dx, mut dy)) = self.turn((x, y)) {
                    if let Some(&Event::Turn { dx: x, dy: y }) = ready.back() {
                        ready.pop_back();
                        (dx, dy) = (dx + x, dy + y);
                    }
                    ready.push_back(Event::Turn { dx, dy });
                }
            }
            wire::MOTION => {
                // Del movimiento solo cuenta el último sitio: llegan cientos.
                if matches!(ready.back(), Some(Event::MouseMove { .. })) {
                    ready.pop_back();
                }
                ready.push_back(Event::MouseMove { x, y, modifiers });
            }
            wire::EXPOSE => self.dirty.set(true),
            wire::CONFIGURE => {
                let size = (p.short(20) as usize, p.short(22) as usize);
                if self.size.replace(size) != size {
                    self.dirty.set(true);
                }
            }
            wire::MAPPING => {
                drop(ready);
                self.learn_keyboard()?;
            }
            wire::CLIENT_MESSAGE => {
                let (what, first) = (p.long(8), p.long(12));
                let a = &self.atoms;
                if what == a.protocols && first == a.delete {
                    ready.push_back(Event::CloseRequested);
                } else if what == a.enter {
                    self.dragged.set(first);
                } else if what == a.position {
                    // Se admite en cualquier sitio de la ventana.
                    let answer = [self.id, 1, 0, 0, a.copy];
                    self.out.borrow_mut().send_message(first, a.status, &answer);
                } else if what == a.drop {
                    self.dragged.set(first);
                    self.out.borrow_mut().convert(self.id, a.selection, a.uris, a.landing, p.long(20));
                }
            }
            wire::SELECTION => {
                drop(ready);
                let a = &self.atoms;
                // Sin propiedad, quien arrastra no ha querido darlo.
                let list = if p.long(20) == 0 { Vec::new() } else { self.property(self.id, a.landing, true)? };
                let answer = [self.id, 1, a.copy, 0, 0];
                self.out.borrow_mut().send_message(self.dragged.get(), a.finished, &answer);
                self.ready.borrow_mut().extend(dropped(&list).map(Event::FileDropped));
            }
            _ => {}
        }
        Ok(())
    }
}

/// `Xft.dpi` entre 96, que es como los escritorios dicen la escala en X11.
fn scale(resources: &str) -> f32 {
    let line = resources.lines().find_map(|l| l.strip_prefix("Xft.dpi:"));
    let dpi = line.and_then(|v| v.trim().parse::<f32>().ok()).filter(|d| d.is_finite());
    (dpi.unwrap_or(96.0) / 96.0).clamp(1.0, 4.0)
}

/// El primer archivo de una lista de direcciones, una por línea.
fn dropped(list: &[u8]) -> Option<PathBuf> {
    let line = list.split(|&b| b == b'\n' || b == b'\r').find_map(|l| l.strip_prefix(b"file://"))?;
    // Entre las barras puede ir el nombre del equipo.
    let path = &line[line.iter().position(|&b| b == b'/')?..];
    let mut bytes = Vec::with_capacity(path.len());
    let mut rest = path;
    while let [first, tail @ ..] = rest {
        let code = tail.get(..2).filter(|_| *first == b'%').and_then(|h| std::str::from_utf8(h).ok());
        if let Some(byte) = code.and_then(|h| u8::from_str_radix(h, 16).ok()) {
            bytes.push(byte);
            rest = &tail[2..];
        } else {
            bytes.push(*first);
            rest = tail;
        }
    }
    Some(path_of(bytes))
}

#[cfg(unix)]
fn path_of(bytes: Vec<u8>) -> PathBuf {
    use std::os::unix::ffi::OsStringExt;
    std::ffi::OsString::from_vec(bytes).into()
}

#[cfg(not(unix))]
fn path_of(bytes: Vec<u8>) -> PathBuf {
    String::from_utf8_lossy(&bytes).into_owned().into()
}

/// Abre la ventana y atiende eventos hasta que se cierra.
pub fn run(
    title: &str,
    width: i32,
    height: i32,
    mut handler: impl FnMut(&Window, Event) + 'static,
) -> Result<(), String> {
    if letters().is_none() {
        return Err("no hay ninguna letra TrueType instalada; instala una, por ejemplo Noto Sans o DejaVu Sans".into());
    }
    let window = Window::open(title, width, height)?;
    while let Some(event) = window.next_event()? {
        handler(&window, event);
    }
    Ok(())
}

// ------------------------------------------------------------------- la letra

/// Las que mejor se leen en una interfaz, por orden. En minúsculas y sin lo que va detrás
/// de un corchete, un guion o el punto.
const FAVORITES: &[&str] = &[
    "notosans",
    "inter",
    "adwaitasans",
    "opensans",
    "ubuntusans",
    "ubuntu",
    "roboto",
    "dejavusans",
    "liberationsans",
    "freesans",
    "arimo",
    "arial",
    "segoeui",
];

/// La fuente del sistema con la que se escribe, si hay alguna que sirva.
/// Archivo de una fuente TrueType del sistema, para hacer textos con volumen.
pub fn font_file() -> Option<&'static [u8]> {
    letters()
}

fn letters() -> Option<&'static [u8]> {
    static FOUND: OnceLock<Option<Vec<u8>>> = OnceLock::new();
    FOUND.get_or_init(|| find_letters(rank)).as_deref()
}

/// La de escribir código: todas miden igual. Sin ninguna, la de siempre.
fn code_letters() -> Option<&'static [u8]> {
    static FOUND: OnceLock<Option<Vec<u8>>> = OnceLock::new();
    FOUND.get_or_init(|| find_letters(|file| rank(file).filter(|_| file.to_lowercase().contains("mono")))).as_deref().or_else(letters)
}

fn find_letters(rank: impl Fn(&str) -> Option<usize> + Copy) -> Option<Vec<u8>> {
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
    let places = [
        home.join(".local/share/fonts"),
        home.join(".fonts"),
        "/usr/share/fonts".into(),
        "/usr/local/share/fonts".into(),
        "/run/current-system/sw/share/X11/fonts".into(),
        "/usr/share/X11/fonts".into(),
        "/System/Library/Fonts".into(),
        "/Library/Fonts".into(),
    ];
    let mut files = Vec::new();
    places.iter().for_each(|p| fonts(p, 6, rank, &mut files));
    files.sort();
    files.into_iter().find_map(|(_, path)| {
        std::fs::read(path).ok().filter(|data| edilpir_kernels::files::draw_font(data, 17).is_some())
    })
}

/// Apunta las fuentes de una carpeta, con lo que gustan: menos es mejor.
fn fonts(folder: &Path, depth: usize, rank: impl Fn(&str) -> Option<usize> + Copy, files: &mut Vec<(usize, PathBuf)>) {
    for entry in std::fs::read_dir(folder).into_iter().flatten().flatten() {
        let path = entry.path();
        if path.is_dir() {
            if depth > 0 {
                fonts(&path, depth - 1, rank, files);
            }
        } else if let Some(rank) = path.file_name().and_then(|n| rank(&n.to_string_lossy())) {
            files.push((rank, path));
        }
    }
}

fn rank(file: &str) -> Option<usize> {
    let file = file.to_lowercase();
    let name = file.strip_suffix(".ttf").or(file.strip_suffix(".ttc"))?;
    let (family, style) = name.split_at(name.find(['-', '[', '_']).unwrap_or(name.len()));
    let plain = matches!(style, "" | "-regular" | "-r" | "-book") || style.starts_with('[') || style.starts_with("-variable");
    let known = FAVORITES.iter().position(|f| *f == family).unwrap_or(FAVORITES.len());
    // Una negrita de las buenas se lee peor que una normal de las otras.
    Some(known + if plain { 0 } else { 100 })
}

/// Dibuja la letra a la altura de línea indicada, en píxeles.
pub fn rasterize_font(height: usize) -> Font {
    rasterize(letters(), height)
}

/// Lo mismo, con una letra en la que todas miden igual: para el código.
pub fn rasterize_code(height: usize) -> Font {
    rasterize(code_letters(), height)
}

/// Lo copiado aquí. Con otros programas aún no se comparte.
static COPIED: Mutex<Option<String>> = Mutex::new(None);

pub fn clipboard() -> Option<String> {
    COPIED.lock().ok()?.clone()
}

pub fn set_clipboard(text: &str) {
    if let Ok(mut copied) = COPIED.lock() {
        *copied = Some(text.to_owned());
    }
}

fn rasterize(letters: Option<&[u8]>, height: usize) -> Font {
    let Some((widths, coverage)) = letters.and_then(|data| edilpir_kernels::files::draw_font(data, height)) else {
        return Font::default();
    };
    let mut start = 0;
    let glyphs = widths
        .into_iter()
        .map(|width| {
            let glyph = Glyph { start, width };
            start += width * height as u32;
            glyph
        })
        .collect();
    Font { height, glyphs, coverage }
}

/// Memoria propia del proceso en bytes: la que ocupa menos la que comparte con otros.
pub fn memory_use() -> usize {
    let pages = std::fs::read_to_string("/proc/self/statm").unwrap_or_default();
    let mut numbers = pages.split_whitespace().skip(1).map(|n| n.parse::<usize>().unwrap_or(0));
    let (resident, shared) = (numbers.next().unwrap_or(0), numbers.next().unwrap_or(0));
    resident.saturating_sub(shared) * 4096
}

#[cfg(test)]
mod tests;
