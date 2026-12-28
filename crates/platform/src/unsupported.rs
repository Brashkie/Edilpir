use crate::{Answer, Event, FileKind, Font};
use std::path::PathBuf;

pub struct Window(());

impl Window {
    pub fn size(&self) -> (usize, usize) {
        (0, 0)
    }
    pub fn scale(&self) -> f32 {
        1.0
    }
    pub fn request_redraw(&self) {}
    pub fn waker(&self) -> impl Fn() + Send + Sync + use<> {
        || {}
    }
    pub fn set_title(&self, _title: &str) {}
    pub fn close(&self) {}
    pub fn present(&self, _pixels: &[u32], _width: usize, _height: usize) {}
    pub fn open_file(&self, _kind: FileKind) -> Option<PathBuf> {
        None
    }
    pub fn save_file(&self, _kind: FileKind) -> Option<PathBuf> {
        None
    }
    pub fn set_pointer(&self, _pointer: crate::Pointer) {}
    pub fn ask(&self, _question: &str) -> Answer {
        Answer::Cancel
    }
}

pub fn rasterize_font(_height: usize) -> Font {
    Font::default()
}

pub fn run(
    _title: &str,
    _width: i32,
    _height: i32,
    _handler: impl FnMut(&Window, Event) + 'static,
) -> Result<(), String> {
    Err("todavía no hay ventana para este sistema operativo".into())
}

pub fn memory_use() -> usize {
    0
}
