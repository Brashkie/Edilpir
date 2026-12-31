//! Lo que cada uno prefiere, y dónde se guarda de una vez para otra.
//!
//! La ventana es del núcleo (`crates/kernels/native/settings.zig`).

use super::Editor;
use edilpir_raster::Style;
use std::path::PathBuf;

#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub(super) struct Taste {
    pub theme: u32,
    pub tint: u32,
    /// Tamaño de la interfaz, en tantos por ciento.
    pub size: u32,
    pub creases: bool,
    pub soft: bool,
    pub grid: bool,
    pub figures: bool,
}

impl Default for Taste {
    fn default() -> Self {
        Taste { theme: 0, tint: 0, size: 100, creases: true, soft: true, grid: true, figures: false }
    }
}

unsafe extern "C" {
    fn edilpir_ui_theme(which: u32, tint: u32);
}

impl Taste {
    fn apply(&self) {
        // SAFETY: cambia colores que solo lee el hilo que dibuja, que es este.
        unsafe { edilpir_ui_theme(self.theme, self.tint) };
    }
}

/// Los nombres con los que se escriben, en el orden de `values`.
const NAMES: [&str; 11] = ["tema", "color", "tamaño", "rincones", "suavizar", "cuadrícula", "vista", "biblioteca", "inicio", "cifras", "panel"];

/// La carpeta de cada sistema para estas cosas.
fn place() -> Option<PathBuf> {
    let var = |name| std::env::var_os(name).filter(|v| !v.is_empty()).map(PathBuf::from);
    let folder = if cfg!(windows) { var("APPDATA") } else { var("XDG_CONFIG_HOME").or_else(|| Some(var("HOME")?.join(".config"))) };
    Some(folder?.join("Edilpir").join("preferencias.txt"))
}

impl Editor {
    fn values(&self) -> [u32; 11] {
        let t = &self.taste;
        let style = self.style as u32;
        [t.theme, t.tint, t.size, t.creases as u32, t.soft as u32, t.grid as u32, style, self.shelf.open as u32, self.start.always as u32, t.figures as u32, (self.side.width * 100.0) as u32]
    }

    /// Recupera las preferencias, y a partir de ahora las guarda al cambiarlas.
    pub fn remember(&mut self) {
        let Some(path) = place() else { return };
        self.start.always = true;
        if let Ok(text) = std::fs::read_to_string(&path) {
            self.read_taste(&text);
        }
        if let Some(folder) = path.parent() {
            self.keep_in(folder.to_owned(), super::start::EVERY);
        }
        self.kept = Some((path, self.values()));
        self.taste.apply();
    }

    /// Lo que no se entienda se queda como estaba.
    pub(super) fn read_taste(&mut self, text: &str) {
        for (name, value) in text.lines().filter_map(|l| l.split_once('=')) {
            let (Some(which), Ok(n)) = (NAMES.iter().position(|x| *x == name.trim()), value.trim().parse::<u32>()) else { continue };
            let t = &mut self.taste;
            match which {
                0 => t.theme = n.min(3),
                1 => t.tint = n.min(6),
                2 => t.size = n.clamp(80, 150),
                3 => t.creases = n != 0,
                4 => t.soft = n != 0,
                5 => t.grid = n != 0,
                6 => self.style = [Style::Solid, Style::Material, Style::Wire][n.min(2) as usize],
                7 => self.shelf.open = n != 0,
                8 => self.start.always = n != 0,
                9 => t.figures = n != 0,
                _ => self.side.width = (n as f32 / 100.0).clamp(12.0, 40.0),
            }
        }
    }

    pub(super) fn write_taste(&self) -> String {
        NAMES.iter().zip(self.values()).map(|(name, value)| format!("{name} = {value}\n")).collect()
    }

    /// Las escribe si han cambiado. Mientras se arrastra algo, espera.
    pub(super) fn keep_taste(&mut self, old: Taste) {
        if old != self.taste {
            self.taste.apply();
        }
        let now = self.values();
        if self.input.is_dragging() || self.kept.as_ref().is_none_or(|(_, last)| *last == now) {
            return;
        }
        let text = self.write_taste();
        if let Some((path, last)) = &mut self.kept {
            *last = now;
            // Si no se puede, se pierden al cerrar, y nada más.
            let _ = path.parent().map(std::fs::create_dir_all);
            let _ = std::fs::write(path, text);
        }
    }
}
