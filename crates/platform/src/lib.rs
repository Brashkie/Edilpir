//! Ventana, entrada, diálogos, tipografía y presentación de imágenes.
//!
//! El programa duerme hasta que llega un evento: en reposo no consume CPU.
//! Hay una implementación para Windows y otra para los sistemas con X11, como Linux.

#[cfg(windows)]
mod windows;
#[cfg(windows)]
pub use windows::{Window, font_file, memory_use, rasterize_code, rasterize_font, clipboard, set_clipboard, run};

// X11 también va por red: en Windows se prueba con un servidor de mentira.
#[cfg(any(not(windows), test))]
#[cfg_attr(windows, allow(dead_code))]
mod x11;
#[cfg(not(windows))]
pub use x11::{Window, font_file, memory_use, rasterize_code, rasterize_font, clipboard, set_clipboard, run};

mod audio;
pub use audio::Player;

use std::path::PathBuf;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Button {
    Left,
    Middle,
    Right,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Modifiers {
    pub ctrl: bool,
    pub shift: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Event {
    /// Hay que dibujar y llamar a `Window::present`.
    Redraw,
    MouseMove { x: i32, y: i32, modifiers: Modifiers },
    MouseDown { button: Button, x: i32, y: i32, modifiers: Modifiers },
    MouseUp { button: Button, x: i32, y: i32 },
    /// Positivo al alejar la rueda del usuario.
    Wheel(f32, Modifiers),
    Key(Key, Modifiers),
    /// Letra escrita, con sus mayúsculas y acentos. Llega después de su `Key`.
    Text(char),
    KeyUp(Key),
    /// Lo que se ha movido el ratón con el puntero escondido (`Pointer::Hidden`).
    Turn { dx: i32, dy: i32 },
    /// Se ha pasado a otra ventana: ya no llegará si se suelta una tecla.
    Blur,
    FileDropped(PathBuf),
    /// El usuario quiere cerrar; la ventana sigue abierta hasta `Window::close`.
    CloseRequested,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Key {
    /// Letra mayúscula, cifra, `.` o `-`.
    Char(char),
    Home,
    End,
    PageUp,
    PageDown,
    Escape,
    Enter,
    Delete,
    Backspace,
    Tab,
    Space,
    Shift,
    Up,
    Down,
    Left,
    Right,
    F2,
    F3,
    F4,
    F5,
    F12,
    /// Cifra o punto del teclado numérico.
    Pad(char),
}

/// Forma del puntero del ratón.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Pointer {
    #[default]
    Arrow,
    /// Se arrastra a los lados, o arriba y abajo.
    Wide,
    Tall,
    /// Se escribe.
    Text,
    /// No se ve ni sale de la ventana: el ratón solo dice cuánto se mueve.
    Hidden,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Answer {
    Yes,
    No,
    Cancel,
}

/// Tipo de archivo de un diálogo.
#[derive(Clone, Copy, Debug)]
pub struct FileKind {
    pub name: &'static str,
    /// Sin punto. La primera se añade al guardar si falta.
    pub extensions: &'static [&'static str],
}

/// Caracteres 32 a 255 (Latin-1), que cubren el español.
#[derive(Clone, Debug, Default)]
pub struct Font {
    pub height: usize,
    pub glyphs: Vec<Glyph>,
    /// Opacidad de los `width * height` píxeles de cada letra, seguidos.
    pub coverage: Vec<u8>,
}

#[derive(Clone, Copy, Debug, Default)]
#[repr(C)]
pub struct Glyph {
    /// Dónde empieza en `Font::coverage`.
    pub start: u32,
    pub width: u32,
}
