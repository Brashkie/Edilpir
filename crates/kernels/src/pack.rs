//! Vídeo `.mp4` con su sonido, escrito sobre la marcha.

use crate::files::list;
use std::ffi::c_void;

unsafe extern "C" {
    fn edilpir_pack_open(
        width: usize,
        height: usize,
        fps: u32,
        level: u32,
        sound: *const [i16; 2],
        count: usize,
    ) -> *mut c_void;
    fn edilpir_pack_add(pack: *mut c_void, pixels: *const u32, out: *mut *const u8, size: *mut usize) -> bool;
    fn edilpir_pack_end(
        pack: *mut c_void,
        out: *mut *const u8,
        size: *mut usize,
        first: *mut *const u8,
        first_size: *mut usize,
    );
    fn edilpir_pack_close(pack: *mut c_void);
}

/// Lo que cabe en un vídeo que cualquiera pueda abrir.
const LARGEST: usize = 4096 * 2304;

pub struct Pack {
    own: *mut c_void,
    size: (usize, usize),
    /// Lo usa el núcleo: no puede cambiar mientras dure.
    _sound: Vec<[i16; 2]>,
}

// SAFETY: lo que hay detrás no es de ningún hilo en particular, y solo se toca con `&mut`.
unsafe impl Send for Pack {}

impl Pack {
    /// `level` va de 0 a 51: cuanto más, menos ocupa y peor se ve. `sound` es la mezcla
    /// entera, a 44100, o nada.
    pub fn new(size: (usize, usize), fps: u32, level: u32, sound: Vec<[i16; 2]>) -> Result<Pack, String> {
        let (w, h) = size;
        if w == 0 || h == 0 || w.max(h) > 4096 || w.next_multiple_of(16) * h.next_multiple_of(16) > LARGEST {
            return Err("un vídeo MP4 no puede medir tanto: el máximo es 4096 x 2304".into());
        }
        assert!((1..=1000).contains(&fps) && level <= 51);
        // SAFETY: el sonido vive en `Pack`, y moverlo no cambia dónde está lo que guarda.
        let own = unsafe { edilpir_pack_open(w, h, fps, level, sound.as_ptr(), sound.len()) };
        Ok(Pack { own, size, _sound: sound })
    }


    /// Lo que hay que escribir a continuación por una imagen `0x00RRGGBB` más.
    pub fn add(&mut self, pixels: &[u32]) -> Result<&[u8], String> {
        assert_eq!(pixels.len(), self.size.0 * self.size.1);
        let (mut out, mut size) = (std::ptr::null(), 0);
        // SAFETY: tamaño comprobado; lo que devuelve dura hasta la llamada siguiente.
        unsafe {
            if !edilpir_pack_add(self.own, pixels.as_ptr(), &mut out, &mut size) {
                return Err("no se pudo escribir el vídeo".into());
            }
            Ok(list(out, size))
        }
    }

    /// Lo último que hay que escribir, y lo que va encima del principio.
    pub fn finish(&mut self) -> (&[u8], &[u8]) {
        let (mut out, mut size) = (std::ptr::null(), 0);
        let (mut first, mut first_size) = (std::ptr::null(), 0);
        // SAFETY: como en `add`.
        unsafe {
            edilpir_pack_end(self.own, &mut out, &mut size, &mut first, &mut first_size);
            (list(out, size), list(first, first_size))
        }
    }
}

impl Drop for Pack {
    fn drop(&mut self) {
        // SAFETY: es suyo y no se usa después.
        unsafe { edilpir_pack_close(self.own) }
    }
}
