//! Interfaz de modo inmediato: cada fotograma describe los controles y recibe
//! en el acto si se han usado. Está en el núcleo en Zig
//! (`crates/kernels/native/ui.zig`); aquí está su entrada segura.

// Enlaza la biblioteca con el núcleo.
use edilpir_kernels as _;
use edilpir_platform::{Font, Glyph, Key};
use std::ffi::c_void;
use std::marker::PhantomData;

pub const TEXT: u32 = 0xDCDEE3;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(C)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

impl Rect {
    pub fn new(x: i32, y: i32, w: i32, h: i32) -> Rect {
        Rect { x, y, w, h }
    }

    pub fn contains(&self, (x, y): (i32, i32)) -> bool {
        x >= self.x && y >= self.y && x < self.x + self.w && y < self.y + self.h
    }
}

/// La letra tal como la lee el núcleo.
#[derive(Clone, Copy)]
#[repr(C)]
pub struct RawFont {
    glyphs: *const Glyph,
    count: usize,
    coverage: *const u8,
    height: usize,
}

impl RawFont {
    /// La letra debe vivir mientras se use.
    pub fn new(font: &Font) -> RawFont {
        let fits = |g: &Glyph| g.start as usize + g.width as usize * font.height <= font.coverage.len();
        assert!(font.height <= i32::MAX as usize && font.glyphs.iter().all(fits));
        RawFont {
            glyphs: font.glyphs.as_ptr(),
            count: font.glyphs.len(),
            coverage: font.coverage.as_ptr(),
            height: font.height,
        }
    }
}

/// El color que se ve entre los paneles, según el tema.
pub fn window() -> u32 {
    // SAFETY: solo lee un número.
    unsafe { edilpir_ui_window() }
}

/// El que destaca lo que está en uso.
pub fn accent() -> u32 {
    // SAFETY: véase `window`.
    unsafe { edilpir_ui_accent() }
}

unsafe extern "C" {
    fn edilpir_ui_accent() -> u32;
    fn edilpir_ui_window() -> u32;
    fn edilpir_ui_mask(canvas: *const Canvas, r: *const Rect, radius: i32);
    fn edilpir_ui_fill(canvas: *const Canvas, r: *const Rect, color: u32);
    fn edilpir_ui_text(
        canvas: *const Canvas,
        font: *const RawFont,
        x: i32,
        y: i32,
        limit: i32,
        text: *const u8,
        len: usize,
        color: u32,
    ) -> i32;
    fn edilpir_ui_width(font: *const RawFont, text: *const u8, len: usize) -> i32;
    fn edilpir_ui_line(canvas: *const Canvas, r: *const Rect, a: *const [f32; 2], b: *const [f32; 2], color: u32);
    fn edilpir_ui_digit(digits: *mut Digits, key: u32) -> bool;
    fn edilpir_ui_key(input: *mut Input, key: u32);
    fn edilpir_ui_end(input: *mut Input);
    fn edilpir_ui_watch();
    fn edilpir_ui_spot(name: *const u8, len: usize, nth: usize, out: *mut Rect) -> bool;
    fn edilpir_words_add(words: *mut Words, letter: u32);
    fn edilpir_ui_label(ui: *mut Raw, r: *const Rect, text: *const u8, len: usize, color: u32);
    fn edilpir_ui_button(ui: *mut Raw, r: *const Rect, text: *const u8, len: usize, on: bool) -> bool;
    fn edilpir_ui_hold(ui: *mut Raw, r: *const Rect) -> bool;
    fn edilpir_ui_number(
        ui: *mut Raw,
        r: *const Rect,
        name: *const u8,
        len: usize,
        value: *mut f32,
        speed: f32,
        range: *const [f32; 2],
    ) -> bool;
    fn edilpir_ui_whole(
        ui: *mut Raw,
        r: *const Rect,
        name: *const u8,
        len: usize,
        value: *mut u32,
        range: *const [u32; 2],
        speed: f32,
    ) -> bool;
}

/// Superficie de dibujo `0x00RRGGBB`. Todo se recorta a sus límites.
#[repr(C)]
pub struct Canvas<'a> {
    pixels: *mut u32,
    width: usize,
    height: usize,
    /// Lo que se puede dibujar: aquí, siempre todo.
    clip: Rect,
    life: PhantomData<&'a mut [u32]>,
}

impl<'a> Canvas<'a> {
    pub fn new(pixels: &'a mut [u32], width: usize, height: usize) -> Canvas<'a> {
        assert!(width.max(height) <= i32::MAX as usize && width.checked_mul(height) == Some(pixels.len()));
        let clip = Rect::new(0, 0, width as i32, height as i32);
        Canvas { pixels: pixels.as_mut_ptr(), width, height, clip, life: PhantomData }
    }
}

// En lo que sigue, la superficie, la letra y los textos vienen de `Canvas::new`,
// `RawFont::new` y `&str`: el núcleo solo toca lo que hay dentro.
impl Canvas<'_> {
    pub fn width(&self) -> usize {
        self.width
    }

    pub fn height(&self) -> usize {
        self.height
    }

    pub fn pixels(&mut self) -> &mut [u32] {
        // SAFETY: es la lista con la que se creó, prestada mientras viva.
        unsafe { std::slice::from_raw_parts_mut(self.pixels, self.width * self.height) }
    }

    pub fn fill(&mut self, r: Rect, color: u32) {
        // SAFETY: véase la nota de este bloque.
        unsafe { edilpir_ui_fill(self, &r, color) };
    }

    /// Redondea las esquinas de un panel ya dibujado.
    pub fn mask(&mut self, r: Rect, radius: i32) {
        // SAFETY: véase la nota de este bloque.
        unsafe { edilpir_ui_mask(self, &r, radius) };
    }

    /// Escribe hasta `limit` (coordenada X) y devuelve dónde ha terminado.
    pub fn text(&mut self, font: &Font, x: i32, y: i32, limit: i32, text: &str, color: u32) -> i32 {
        // SAFETY: véase la nota de este bloque.
        unsafe { edilpir_ui_text(self, &RawFont::new(font), x, y, limit, text.as_ptr(), text.len(), color) }
    }

    pub fn line(&mut self, a: (f32, f32), b: (f32, f32), color: u32) {
        self.line_in(Rect::new(0, 0, self.width as i32, self.height as i32), a, b, color);
    }

    /// Solo la parte que queda dentro de `r`.
    pub fn line_in(&mut self, r: Rect, a: (f32, f32), b: (f32, f32), color: u32) {
        // SAFETY: véase la nota de este bloque.
        unsafe { edilpir_ui_line(self, &r, &a.into(), &b.into(), color) };
    }
}

pub fn text_width(font: &Font, text: &str) -> i32 {
    // SAFETY: como en `Canvas::text`.
    unsafe { edilpir_ui_width(&RawFont::new(font), text.as_ptr(), text.len()) }
}

/// Empieza a apuntar dónde está cada control que se dibuja en este hilo, olvidando los
/// que haya. Es para que las pruebas los usen por su nombre.
pub fn watch() {
    // SAFETY: solo toca una lista propia del hilo.
    unsafe { edilpir_ui_watch() };
}

/// Lo que se ve del control apuntado con ese nombre, contando desde 0 si hay varios.
/// Sin nombre vale cualquiera.
pub fn spot(name: &str, nth: usize) -> Option<Rect> {
    let mut r = Rect::default();
    // SAFETY: el texto y `r` viven durante la llamada.
    unsafe { edilpir_ui_spot(name.as_ptr(), name.len(), nth, &mut r) }.then_some(r)
}

/// Texto que se escribe letra a letra.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Words {
    text: [u8; 64],
    len: u32,
}

impl Default for Words {
    fn default() -> Self {
        Words { text: [0; 64], len: 0 }
    }
}

impl Words {
    /// Con lo que quepa de `text`.
    pub fn new(text: &str) -> Words {
        let mut words = Words::default();
        text.chars().for_each(|c| words.add(c));
        words
    }

    pub fn add(&mut self, letter: char) {
        // SAFETY: es la misma estructura en los dos lados.
        unsafe { edilpir_words_add(self, letter as u32) };
    }
}

impl std::ops::Deref for Words {
    type Target = str;

    fn deref(&self) -> &str {
        // El núcleo solo pone y quita letras enteras.
        std::str::from_utf8(&self.text[..self.len as usize]).unwrap_or("")
    }
}

/// Código de una tecla para el núcleo.
pub fn code(key: Key) -> u32 {
    const OTHER: u32 = 1 << 24;
    match key {
        Key::Char(c) | Key::Pad(c) => c as u32,
        Key::Backspace => OTHER,
        Key::Enter => OTHER + 1,
        Key::Tab => OTHER + 2,
        Key::Escape => OTHER + 3,
        Key::Up => OTHER + 5,
        Key::Down => OTHER + 6,
        _ => OTHER + 4,
    }
}

/// La tecla que corresponde a un código de un botón del núcleo.
pub fn key(code: u32) -> Key {
    match char::from_u32(code) {
        Some(c) => Key::Char(c),
        None if code == self::code(Key::Tab) => Key::Tab,
        None => Key::Delete,
    }
}

/// Número que se escribe tecla a tecla.
#[derive(Clone, Copy, Debug, Default)]
#[repr(C)]
pub struct Digits {
    text: [u8; 11],
    len: u8,
}

impl Digits {
    /// Añade una tecla. Devuelve false si no sirve para escribir un número.
    pub fn key(&mut self, key: Key) -> bool {
        // SAFETY: es la misma estructura en los dos lados.
        unsafe { edilpir_ui_digit(self, code(key)) }
    }
}

impl std::ops::Deref for Digits {
    type Target = str;

    fn deref(&self) -> &str {
        // Solo contiene cifras, un punto y un signo.
        std::str::from_utf8(&self.text[..self.len as usize]).unwrap_or("")
    }
}

/// Ámbito y posición de un control.
#[derive(Clone, Copy, Debug, Default)]
#[repr(C)]
struct Id {
    scope: u64,
    index: u32,
}

#[derive(Clone, Copy, Debug, Default)]
#[repr(C)]
struct Typing {
    id: Id,
    text: Digits,
    on: bool,
    commit: bool,
    advance: bool,
    alive: bool,
}

/// Estado del ratón, del teclado y del control que se está usando.
#[derive(Clone, Debug, Default)]
#[repr(C)]
pub struct Input {
    pub mouse: [i32; 2],
    /// Desplazamiento acumulado desde el fotograma anterior, hacia la derecha y
    /// hacia abajo.
    pub drag: [f32; 2],
    /// Ocurridos desde el fotograma anterior.
    pub pressed: bool,
    pub released: bool,
    /// Con Mayús, los valores cambian más despacio.
    pub fine: bool,
    /// Lo pulsado es la segunda vez seguida en el mismo sitio.
    pub twice: bool,
    busy: bool,
    moved: bool,
    active: Id,
    pending: f32,
    typing: Typing,
}

impl Input {
    pub fn mouse(&self) -> (i32, i32) {
        self.mouse.into()
    }

    /// Llamar tras cada fotograma.
    pub fn end_frame(&mut self) {
        // SAFETY: es la misma estructura en los dos lados.
        unsafe { edilpir_ui_end(self) };
    }

    pub fn is_dragging(&self) -> bool {
        self.busy
    }

    pub fn is_typing(&self) -> bool {
        self.typing.on
    }

    /// Tecla para el campo en el que se escribe.
    pub fn type_key(&mut self, key: Key) {
        // SAFETY: como en `end_frame`.
        unsafe { edilpir_ui_key(self, code(key)) };
    }

    /// Acepta lo escrito, si hay algo.
    pub fn commit_typing(&mut self) {
        self.typing.commit |= self.typing.on;
    }

    pub fn cancel_typing(&mut self) {
        self.typing.on = false;
    }
}

/// Lo que recibe el núcleo.
#[repr(C)]
struct Raw {
    canvas: Canvas<'static>,
    font: RawFont,
    input: *mut Input,
    next: Id,
}

pub struct Ui<'a> {
    pub canvas: Canvas<'a>,
    pub font: &'a Font,
    pub input: &'a mut Input,
    raw: RawFont,
    next: Id,
}

impl<'a> Ui<'a> {
    pub fn new(canvas: Canvas<'a>, font: &'a Font, input: &'a mut Input) -> Ui<'a> {
        Ui { canvas, font, input, raw: RawFont::new(font), next: Id::default() }
    }

    /// Los controles siguientes pertenecen a `scope`, por ejemplo un objeto.
    pub fn scope(&mut self, scope: u64) {
        self.next = Id { scope, index: 0 };
    }

    fn call<T>(&mut self, run: impl FnOnce(*mut Raw) -> T) -> T {
        let Canvas { pixels, width, height, clip, .. } = self.canvas;
        let canvas = Canvas { pixels, width, height, clip, life: PhantomData };
        let mut raw = Raw { canvas, font: self.raw, input: &mut *self.input, next: self.next };
        let result = run(&mut raw);
        self.next = raw.next;
        result
    }

    /// Para los paneles que dibuja el propio núcleo: les da su `Ui`.
    pub fn native<T>(&mut self, run: impl FnOnce(*mut c_void) -> T) -> T {
        self.call(|ui| run(ui.cast()))
    }

    pub fn label(&mut self, r: Rect, text: &str, color: u32) {
        // SAFETY: `call` da punteros a lo que `self` tiene prestado, como en lo que sigue.
        self.call(|ui| unsafe { edilpir_ui_label(ui, &r, text.as_ptr(), text.len(), color) });
    }

    /// Devuelve true al pulsar.
    pub fn button(&mut self, r: Rect, text: &str, on: bool) -> bool {
        // SAFETY: véase `label`.
        self.call(|ui| unsafe { edilpir_ui_button(ui, &r, text.as_ptr(), text.len(), on) })
    }

    /// Zona en la que se pulsa y se arrastra. Devuelve si se está usando.
    pub fn hold(&mut self, r: Rect) -> bool {
        // SAFETY: véase `label`.
        self.call(|ui| unsafe { edilpir_ui_hold(ui, &r) })
    }

    /// Zona que se arrastra en las dos direcciones. Devuelve lo que se ha movido.
    pub fn pad(&mut self, r: Rect) -> (f32, f32) {
        if !self.hold(r) {
            return (0.0, 0.0);
        }
        let speed = if self.input.fine { 0.1 } else { 1.0 };
        self.input.drag.map(|d| d * speed).into()
    }

    /// Valor que se cambia arrastrando en horizontal o, con un clic, escribiendo.
    /// Con `range` se comporta como deslizador. Devuelve true si ha cambiado.
    pub fn drag(&mut self, r: Rect, name: &str, value: &mut f32, speed: f32, range: Option<(f32, f32)>) -> bool {
        let range: Option<[f32; 2]> = range.map(|r| r.into());
        let ends = range.as_ref().map_or(std::ptr::null(), std::ptr::from_ref);
        // SAFETY: véase `label`.
        self.call(|ui| unsafe { edilpir_ui_number(ui, &r, name.as_ptr(), name.len(), value, speed, ends) })
    }

    /// Como `drag`, para una cantidad entera entre los extremos de `range`.
    pub fn count(&mut self, r: Rect, name: &str, value: &mut u32, range: (u32, u32)) -> bool {
        self.whole(r, name, value, range, None)
    }

    /// Cantidad entera. Con `speed`, unidades por píxel en vez de deslizador.
    pub fn whole(
        &mut self,
        r: Rect,
        name: &str,
        value: &mut u32,
        range: (u32, u32),
        speed: Option<f32>,
    ) -> bool {
        let (ends, speed) = ([range.0, range.1], speed.unwrap_or(0.0));
        assert!(range.0 < range.1 && range.1 < 1 << 24);
        // SAFETY: véase `label`.
        self.call(|ui| unsafe { edilpir_ui_whole(ui, &r, name.as_ptr(), name.len(), value, &ends, speed) })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn drawing_outside_the_canvas_is_clipped() {
        let mut pixels = vec![0; 100];
        let mut canvas = Canvas::new(&mut pixels, 10, 10);
        canvas.fill(Rect::new(-5, -5, 8, 8), 1);
        canvas.fill(Rect::new(20, 20, 5, 5), 1);
        canvas.fill(Rect::new(3, 3, -9, 4), 1);
        canvas.line((-1e9, 5.0), (1e9, 5.0), 0xFFFFFF);
        canvas.line((f32::NAN, 0.0), (1.0, 1.0), 0xFFFFFF);
        assert_eq!(pixels.iter().filter(|&&p| p == 1).count(), 9);
        assert!(pixels[50..60].iter().all(|&p| p != 0));
    }

    #[test]
    fn dragging_keeps_the_control_until_release() {
        let font = Font::default();
        let mut pixels = vec![0; 100 * 40];
        let mut input = Input::default();
        let (mut a, mut b) = (0.0, 0.5);
        let mut frame = |input: &mut Input| {
            let canvas = Canvas::new(&mut pixels, 100, 40);
            let mut ui = Ui::new(canvas, &font, input);
            ui.drag(Rect::new(0, 0, 100, 20), "a", &mut a, 0.5, None);
            ui.drag(Rect::new(0, 20, 100, 20), "b", &mut b, 0.0, Some((0.0, 1.0)));
            input.end_frame();
            (a, b)
        };
        (input.mouse, input.pressed) = ([10, 10], true);
        frame(&mut input);
        // El ratón pasa por encima de `b`, pero sigue mandando `a`.
        (input.mouse, input.drag) = ([14, 30], [4.0, 0.0]);
        assert_eq!(frame(&mut input), (2.0, 0.5));
        input.released = true;
        frame(&mut input);
        input.drag = [9.0, 0.0];
        assert_eq!(frame(&mut input), (2.0, 0.5));
    }

    #[test]
    fn a_click_lets_you_type_and_tab_goes_on() {
        let font = Font::default();
        let mut pixels = vec![0; 100 * 40];
        let mut input = Input::default();
        let (mut a, mut b) = (1.0, 0.5);
        let mut frame = |input: &mut Input| {
            let canvas = Canvas::new(&mut pixels, 100, 40);
            let mut ui = Ui::new(canvas, &font, input);
            ui.drag(Rect::new(0, 0, 100, 20), "a", &mut a, 0.5, None);
            ui.drag(Rect::new(0, 20, 100, 20), "b", &mut b, 0.0, Some((0.0, 1.0)));
            input.end_frame();
            (a, b)
        };
        // Un temblor de dos píxeles sigue siendo un clic.
        (input.mouse, input.pressed) = ([10, 10], true);
        frame(&mut input);
        (input.drag, input.released) = ([2.0, 0.0], true);
        assert_eq!(frame(&mut input), (1.0, 0.5));
        assert!(input.is_typing());
        for c in "3x.25-".chars() {
            input.type_key(Key::Char(c));
        }
        input.type_key(Key::Backspace);
        input.type_key(Key::Tab);
        assert_eq!(frame(&mut input), (-3.2, 0.5));
        // Ahora escribe en `b`, que limita el valor.
        input.type_key(Key::Char('7'));
        input.type_key(Key::Enter);
        assert_eq!(frame(&mut input), (-3.2, 1.0));
        assert!(!input.is_typing());
    }
}
