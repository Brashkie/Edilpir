//! Entrada segura al montaje del núcleo: abre lo que se pone (`native/reel.zig`) y lo mezcla
//! con la imagen (`native/montage.zig`).

use crate::files::{Arena, Level, Opened, list};
use crate::tasks::{Pool, Raw};
use std::ffi::c_void;
use std::ops::Range;
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;

#[repr(C)]
struct Placed {
    levels: *const Level,
    count: usize,
    at: [f32; 2],
    size: [f32; 2],
    opacity: f32,
    blend: u32,
}

#[derive(Clone, Copy)]
#[repr(C)]
struct Part {
    from: usize,
    len: usize,
}

#[repr(C)]
struct RawReel {
    frames: *const Part,
    frame_count: usize,
    sound: *const Part,
    sound_count: usize,
    format: Part,
    rate: f32,
    woven: bool,
    message: *const u8,
    message_size: usize,
}

unsafe extern "C" {
    fn edilpir_layer_open(data: *const u8, size: usize, key: f32, out: *mut Opened) -> *mut c_void;
    fn edilpir_title_open(
        face: *const u8, size: usize, height: usize, text: *const u8, len: usize, color: *const [f32; 3], out: *mut Opened,
    ) -> *mut c_void;
    fn edilpir_reel_open(data: *const u8, size: usize, out: *mut RawReel) -> *mut c_void;
    fn edilpir_film_open(data: *const u8, size: usize) -> *mut c_void;
    fn edilpir_film_close(film: *mut c_void);
    fn edilpir_film_frame(film: *mut c_void, data: *const u8, size: usize, index: usize, key: f32, out: *mut Opened) -> *mut c_void;
    fn edilpir_montage_draw(pool: *mut Raw, out: *mut u32, width: usize, height: usize, layer: *const Placed);
}

/// Una imagen lista para ponerla encima de otra, con sus reducciones.
pub struct Layer {
    levels: Vec<Level>,
    /// Los dueños de los píxeles.
    _arena: Option<Arena>,
    _plain: Vec<u32>,
}

// SAFETY: es la única dueña de sus píxeles, y no cambian.
unsafe impl Send for Layer {}
// SAFETY: como lo anterior.
unsafe impl Sync for Layer {}

/// Dónde y cómo se pone, en píxeles.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Place {
    pub at: [f32; 2],
    pub size: [f32; 2],
    pub opacity: f32,
    /// Normal, sumar, multiplicar o trama.
    pub blend: u32,
}

impl Layer {
    fn open(call: impl FnOnce(*mut Opened) -> *mut c_void) -> Result<Layer, String> {
        let mut out = Opened::empty();
        let arena = Arena::new(call(&mut out));
        if out.count == 0 {
            // SAFETY: el texto dura lo que la respuesta.
            return Err(String::from_utf8_lossy(unsafe { list(out.message, out.message_size) }).into_owned());
        }
        Ok(Layer { levels: out.levels[..out.count].to_vec(), _arena: Some(arena), _plain: Vec::new() })
    }

    /// Un PNG o un JPEG. Con `key` se quita el color de su esquina y los parecidos: más,
    /// cuanto mayor sea, hasta 1.
    pub fn picture(data: &[u8], key: f32) -> Result<Layer, String> {
        // SAFETY: solo se leen `data.len()` bytes.
        Layer::open(|out| unsafe { edilpir_layer_open(data.as_ptr(), data.len(), key, out) })
    }

    /// Una línea de texto de `height` píxeles de alto.
    pub fn title(font: &[u8], height: usize, text: &str, color: [f32; 3]) -> Result<Layer, String> {
        // SAFETY: como en `picture`.
        Layer::open(|out| unsafe { edilpir_title_open(font.as_ptr(), font.len(), height, text.as_ptr(), text.len(), &color, out) })
    }

    /// Un color liso.
    pub fn card(color: [f32; 3]) -> Layer {
        let [r, g, b] = color.map(|c| (c.clamp(0.0, 1.0) * 255.0).round() as u32);
        let pixel = vec![0xFF00_0000 | r << 16 | g << 8 | b];
        Layer { levels: vec![Level { pixels: pixel.as_ptr(), width: 1, height: 1 }], _arena: None, _plain: pixel }
    }

    pub fn size(&self) -> (usize, usize) {
        (self.levels[0].width as usize, self.levels[0].height as usize)
    }

    /// Si no deja ver nada de lo que tiene detrás.
    pub fn is_solid(&self) -> bool {
        let (w, h) = self.size();
        // SAFETY: ese es su tamaño.
        unsafe { list(self.levels[0].pixels, w * h) }.iter().all(|p| p >> 24 == 255)
    }

    /// La pone sobre una imagen `0x00RRGGBB`.
    pub fn draw(&self, pool: &Pool, image: &mut [u32], (width, height): (usize, usize), place: &Place) {
        assert!(image.len() == width * height && place.blend < 4);
        let Place { at, size, opacity, blend } = *place;
        let placed = Placed { levels: self.levels.as_ptr(), count: self.levels.len(), at, size, opacity, blend };
        // SAFETY: la imagen mide lo que se dice, y el núcleo recorta lo que se sale.
        unsafe { edilpir_montage_draw(pool.raw(), image.as_mut_ptr(), width, height, &placed) };
    }
}

/// Un vídeo en el que cada imagen depende de otras. Recuerda por dónde iba.
struct Film(*mut c_void);

// SAFETY: es el único que lo usa, y puede hacerlo desde cualquier hilo.
unsafe impl Send for Film {}

impl Drop for Film {
    fn drop(&mut self) {
        // SAFETY: lo abrió el núcleo, y se cierra una sola vez.
        unsafe { edilpir_film_close(self.0) }
    }
}

impl Film {
    fn frame(&self, data: &[u8], at: usize, key: f32) -> Result<Layer, String> {
        // SAFETY: solo se leen `data.len()` bytes, y quien llama es el único que lo tiene.
        Layer::open(|out| unsafe { edilpir_film_frame(self.0, data.as_ptr(), data.len(), at, key, out) })
    }
}

/// Un fotograma que se prepara mientras se enseña el anterior.
struct Ahead {
    at: usize,
    key: f32,
    worker: JoinHandle<Result<Layer, String>>,
}

/// Dónde están los fotogramas y el sonido dentro de un vídeo.
pub struct Reel {
    pub frames: Vec<Range<usize>>,
    film: Option<Arc<Mutex<Film>>>,
    ahead: Option<Ahead>,
    /// El último que se pidió.
    last: usize,
    /// Fotogramas por segundo.
    pub rate: f32,
    /// El sonido de un AVI, como un WAV.
    sound: Option<Vec<u8>>,
}

impl Reel {
    pub fn open(data: &[u8]) -> Result<Reel, String> {
        let none = Part { from: 0, len: 0 };
        let null = std::ptr::null();
        let mut out = RawReel {
            frames: null, frame_count: 0, sound: null, sound_count: 0, format: none, rate: 0.0, woven: false, message: null.cast(), message_size: 0,
        };
        // SAFETY: solo se leen `data.len()` bytes.
        let _arena = Arena::new(unsafe { edilpir_reel_open(data.as_ptr(), data.len(), &mut out) });
        if out.frame_count == 0 {
            // SAFETY: el texto dura lo que la respuesta.
            return Err(String::from_utf8_lossy(unsafe { list(out.message, out.message_size) }).into_owned());
        }
        // SAFETY: las listas duran lo que la respuesta.
        let (frames, sound) = unsafe { (list(out.frames, out.frame_count), list(out.sound, out.sound_count)) };
        let range = |p: &Part| p.from..p.from + p.len;
        let sound = (!sound.is_empty()).then(|| {
            let size: usize = sound.iter().map(|p| p.len).sum();
            let mut wav = Vec::with_capacity(size + 64);
            let mut put = |tag: &[u8], size: usize| {
                wav.extend(tag);
                wav.extend((size as u32).to_le_bytes());
            };
            put(b"RIFF", size + out.format.len + 20);
            put(b"WAVEfmt ", out.format.len);
            wav.extend(&data[range(&out.format)]);
            wav.extend(b"data");
            wav.extend((size as u32).to_le_bytes());
            sound.iter().for_each(|p| wav.extend(&data[range(p)]));
            wav
        });
        let film = if out.woven {
            // SAFETY: como arriba.
            let film = unsafe { edilpir_film_open(data.as_ptr(), data.len()) };
            Some(Arc::new(Mutex::new((!film.is_null()).then_some(Film(film)).ok_or("el vídeo está vacío o dañado")?)))
        } else {
            None
        };
        Ok(Reel { frames: frames.iter().map(range).collect(), film, ahead: None, last: usize::MAX, rate: out.rate, sound })
    }

    /// Un fotograma, listo para ponerlo. `data` es el vídeo con el que se abrió. Con `key`,
    /// como en `Layer::picture`.
    pub fn frame(&mut self, data: &[u8], at: usize, key: f32) -> Result<Layer, String> {
        let at = at.min(self.frames.len() - 1);
        match &self.film {
            Some(film) => film.lock().map_err(|_| "el vídeo está dañado")?.frame(data, at, key),
            None => Layer::picture(data.get(self.frames[at].clone()).ok_or("no es el mismo vídeo")?, key),
        }
    }

    /// Como `frame`, para cuando se va hacia delante: mientras se enseña este ya se prepara el
    /// siguiente, y así lo que tarda no se suma a lo que tarda la escena.
    pub fn play(&mut self, data: impl AsRef<[u8]> + Send + 'static, at: usize, key: f32) -> Result<Layer, String> {
        let at = at.min(self.frames.len() - 1);
        let ready = self.ahead.take().and_then(|a| {
            let layer = a.worker.join();
            (a.at == at && a.key == key).then_some(layer)
        });
        let layer = match ready {
            Some(layer) => layer.map_err(|_| "el vídeo está dañado")?,
            None => self.frame(data.as_ref(), at, key),
        };
        let step = at.wrapping_sub(self.last);
        self.last = at;
        let next = at.saturating_add(step);
        if let (Some(film), 1..=4, true) = (&self.film, step, next < self.frames.len()) {
            let (film, at) = (film.clone(), next);
            let work = move || film.lock().map_err(|_| "el vídeo está dañado")?.frame(data.as_ref(), at, key);
            // Si no se puede, se hará cuando toque.
            self.ahead = std::thread::Builder::new().stack_size(4 << 20).spawn(work).ok().map(|worker| Ahead { at, key, worker });
        }
        layer
    }

    /// Lo que se oye, si se oye algo.
    pub fn listen(&self, data: &[u8]) -> Option<Result<crate::sound::Clip, String>> {
        match (&self.sound, &self.film) {
            (Some(wav), _) => Some(crate::sound::read(wav)),
            _ if data.starts_with(b"RIFF") => None,
            _ => match crate::sound::read(data) {
                // No tiene, o no se entiende.
                Err(error) if !error.contains("largo") => None,
                heard => Some(heard),
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pixels(layer: &Layer) -> Vec<u32> {
        let (w, h) = layer.size();
        // SAFETY: ese es su tamaño.
        unsafe { list(layer.levels[0].pixels, w * h) }.to_vec()
    }

    #[test]
    fn preparing_the_next_frame_changes_nothing() {
        for data in [&include_bytes!("../native/bright.mp4")[..], include_bytes!("../native/lined.mp4"), include_bytes!("../native/folded.mp4")] {
            let mut one = Reel::open(data).unwrap();
            let mut two = Reel::open(data).unwrap();
            // Seguidos, de dos en dos, quieto, hacia atrás y a saltos.
            for at in [0, 1, 2, 3, 5, 7, 9, 9, 8, 7, 0, 1, 2, 11, 12, 4] {
                let want = pixels(&one.frame(data, at, 0.0).unwrap());
                assert!(pixels(&two.play(data.to_vec(), at, 0.0).unwrap()) == want, "{at}");
            }
            assert!(pixels(&one.frame(data, 4, 0.3).unwrap()) == pixels(&two.play(data.to_vec(), 4, 0.3).unwrap()));
        }
    }
}
